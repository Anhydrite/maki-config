-- Production runtime for the Metronome tools and commands.
--
-- tools.lua and commands.lua are thin adapters: they shape a call and forward
-- it to a runtime table. This module is that table. It owns the only stateful
-- decisions in the plugin: where the project state lives, which modules a
-- phase gets, and how a submit turns into a sequence of pipeline steps.
--
-- Two runners share one code path:
--   * the real runner opens a maki subagent session through runner.lua;
--   * a scripted runner, selected by METRONOME_E2E_SCRIPT, returns the same
--     shapes without a model. The tmux/GitHub end-to-end test uses it so the
--     orchestration, git, PR, merge and deploy are real while the model turns
--     stay deterministic.
--
-- Everything returns (value, err) or a result table, never raises into maki.

local M = {}

local fs = maki.fs
local json = maki.json

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- One line per finding, in the shape review.lua wrote it: severity, path:line,
-- message. The runtime composes a failure reason from this evidence so an
-- escalation names the finding it is about instead of a bare round count.
local function describe_review_findings(findings)
  local parts = {}
  for _, finding in ipairs(type(findings) == "table" and findings or {}) do
    if type(finding) == "table" then
      local where = ""
      if is_non_empty(finding.path) then
        where = " " .. tostring(finding.path)
        if type(finding.line) == "number" then
          where = where .. ":" .. tostring(finding.line)
        end
      end
      parts[#parts + 1] = string.format("%s%s — %s",
        tostring(finding.severity or "finding"), where,
        tostring(finding.message or ""))
    end
  end
  return table.concat(parts, "; ")
end

-- The review causes a step may hand back verbatim. They are authoritative over
-- the text classifier, but no other step's cause (convergence, checks, fetch)
-- travels through this channel: those keep their diagnosis/classification
-- retry contract untouched.
local REVIEW_TYPED_CAUSES = {
  review_invalid = true,
  review_stuck = true,
  review_escalated = true,
}

local function log(paths, message)
  if paths and paths.root then
    pcall(fs.append, fs.joinpath(paths.root, "runtime.log"),
      string.format("[%s] %s\n", os.date("!%Y-%m-%dT%H:%M:%SZ"), tostring(message)))
  end
end

local function slug_of(path)
  local slug = tostring(path or "project"):gsub("[/\\]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  if slug == "" then
    slug = "project"
  end
  return slug
end

-- The branch a task is cut from and merges into.
--
-- A subtask of a multi-task intention carries `base_ref = <epic branch>`: its
-- worktree, its PR base, its merge target and its diff base are all the epic
-- branch, never the project base. Everything else falls back to the project
-- base, which is why the whole pipeline reads this one helper instead of
-- `cfg.project.base_ref` directly.
function M.task_base(task, cfg)
  if type(task) == "table" and is_non_empty(task.base_ref) then
    return task.base_ref
  end
  return cfg and cfg.project and cfg.project.base_ref or "main"
end

-- Sequencing defects ---------------------------------------------------------

-- The journal refuses a move that is not legal from the task's current status,
-- and names the cause with this prefix. A refusal like that, raised inside the
-- runtime, is a defect in the runtime's own sequencing: another driver moved
-- the task while this one was working. It is not a fault of the task, and it
-- must never be recorded as one.
local function is_illegal_transition(message)
  return tostring(message or ""):match("^%s*illegal transition") ~= nil
end

-- Statuses in which another pilot already owns the task: a review round, a fix
-- round, a check run, a pull request waiting on a human, a merge or a deploy.
local OWNED_STATUSES = {
  awaiting_answers = true,
  verifying = true,
  reviewing = true,
  changes_requested = true,
  pr_open = true,
  merging = true,
  merged = true,
  deploying = true,
  deployed = true,
}

-- Statuses that prove a review round's fix turn is no longer ours: the task was
-- resumed by another driver, shipped, or parked while the round was running.
local REVIEW_ROUND_LOST = {
  running = true,
  pr_open = true,
  merging = true,
  merged = true,
  deploying = true,
  deployed = true,
  failed = true,
  abandoned = true,
}

-- Paths ---------------------------------------------------------------------

function M.paths(opts)
  opts = type(opts) == "table" and opts or {}
  local repo = opts.repo or maki.uv.cwd()
  local root = opts.root
  if not root then
    local base = maki.env.state_dir()
    root = fs.joinpath(base, "metronome", slug_of(repo))
  end
  return {
    repo = repo,
    root = root,
    tasks = fs.joinpath(root, "tasks"),
    worktrees = fs.joinpath(root, "worktrees"),
    runs = fs.joinpath(root, "runs"),
    prompts = fs.joinpath(root, "prompts"),
    config = fs.joinpath(root, "config.toml"),
  }
end

-- Resolve the maki agent context for a runtime call.
--
-- tools.lua forwards the context as the second argument (`fn(input, ctx)`),
-- while a slash command has no context at all. The positional argument wins,
-- then `input.ctx`, then the focused session id (the form
-- `maki.agent.session` accepts without a ctx). A missing context must not
-- reach `maki.agent.session(nil, ...)`: that raises a LuaCtx conversion error
-- before the pipeline even starts.
function M.resolve_ctx(input, ctx)
  ctx = ctx or (type(input) == "table" and input.ctx) or nil
  if ctx == nil and maki.session and type(maki.session.current) == "function" then
    local ok, sid = pcall(maki.session.current)
    if ok and sid then
      ctx = { session = sid }
    end
  end
  return ctx
end

local DEFAULT_ROLES = {
  qualifier = { model = "ocgo/deepseek-v4.1-flash", thinking = "high" },
  analyst = { model = "ocgo/deepseek-v4.1-flash", thinking = "medium" },
  implementer = { model = "opencode-go/kimi-k3", thinking = "max" },
  reviewer = { model = "ocgo/deepseek-v4-pro", thinking = "high" },
  deployer = { model = "ocgo/deepseek-v4.1-flash", thinking = "medium" },
}

local ROLE_ORDER = { "qualifier", "analyst", "implementer", "reviewer", "deployer" }

local function toml_string(value)
  return '"' .. tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function toml_array(values)
  local parts = {}
  for _, value in ipairs(values) do
    parts[#parts + 1] = toml_string(value)
  end
  return "[" .. table.concat(parts, ", ") .. "]"
end

-- The questions `/metronome init` asks before it writes anything. Every answer
-- has a default, so the user only overrides what they care about.
local function init_questions(repo, current)
  current = type(current) == "table" and current or {}
  local current_roles = type(current.roles) == "table" and current.roles or {}
  local checks = type(current.checks) == "table" and table.concat(current.checks, ", ") or "npm test"
  local questions = {
    { key = "repo", question = "repository path", default = current.repo or repo },
    { key = "base_ref", question = "base branch", default = current.base_ref or "main" },
    { key = "checks", question = "checks, comma separated", default = checks },
    { key = "max_parallel", question = "max parallel tasks", default = tostring(current.max_parallel or 1) },
    { key = "max_parallel_qualifiers", question = "max parallel qualifier sessions", default = tostring(current.max_parallel_qualifiers or 4) },
  }
  for _, role in ipairs(ROLE_ORDER) do
    local role_current = current_roles[role] or {}
    questions[#questions + 1] = {
      key = role .. "_model",
      question = role .. " model",
      default = role_current.model or DEFAULT_ROLES[role].model,
    }
    questions[#questions + 1] = {
      key = role .. "_thinking",
      question = role .. " thinking",
      default = role_current.thinking or DEFAULT_ROLES[role].thinking,
    }
  end
  questions[#questions + 1] = {
    key = "auto_merge",
    question = "merge PRs automatically (true/false)",
    default = tostring(current.auto_merge == true),
  }
  questions[#questions + 1] = {
    key = "auto_deploy",
    question = "deploy automatically (true/false)",
    default = tostring(current.auto_deploy == true),
  }
  return questions
end

local function truthy(value)
  return value == true or value == "true" or value == "yes" or value == "1" or value == "on"
end

local function split_checks(value)
  if type(value) == "table" then
    return value
  end
  if type(value) ~= "string" or trim(value) == "" then
    return { "npm test" }
  end
  local checks = {}
  for piece in value:gmatch("[^,]+") do
    local check = trim(piece)
    if check ~= "" then
      checks[#checks + 1] = check
    end
  end
  if #checks == 0 then
    checks[1] = "npm test"
  end
  return checks
end

-- Merge the answers with the defaults. `input.answers` is the normal shape;
-- a flat table of key=value pairs is accepted too.
-- `current` is the config already on disk, when there is one: an answer that
-- is not supplied keeps the current value instead of falling back to the
-- hardcoded default. That makes a model change safe: it does not reset the
-- checks, the base branch or the merge/deploy policy.
-- Flatten a nested answers table and dotted keys into one map, so
-- `{review={max_rounds=6}}` and `{["review.max_rounds"]=6}` mean the same
-- thing. Arrays are kept as values, not descended into.
local function flatten_answers(input, prefix, out)
  out = out or {}
  for key, value in pairs(input or {}) do
    local name = prefix and (prefix .. "." .. tostring(key)) or tostring(key)
    if type(value) == "table" and value[1] == nil and next(value) ~= nil then
      flatten_answers(value, name, out)
    else
      out[name] = value
    end
  end
  return out
end

local function pick(flat, current_section, key, default)
  local dotted = flat[key]
  if dotted ~= nil then
    return dotted
  end
  local leaf = key:match("([^.]+)$") or key
  if type(current_section) == "table" then
    if current_section[key] ~= nil then
      return current_section[key]
    end
    if current_section[leaf] ~= nil then
      return current_section[leaf]
    end
  end
  return default
end

local function as_number(value, default)
  local n = tonumber(value)
  if n == nil then
    return default
  end
  return n
end

-- Merge the answers with the defaults. `input.answers` is the normal shape;
-- a flat table of key=value pairs is accepted too, and a key may be nested or
-- dotted (`review.max_rounds`). `current` is the config already on disk, when
-- there is one: an answer that is not supplied keeps the current value
-- instead of falling back to the hardcoded default.
local function normalize_init(input, paths, current)
  current = type(current) == "table" and current or {}
  local current_roles = type(current.roles) == "table" and current.roles or {}
  local answers = type(input) == "table" and (input.answers or input) or {}
  local flat = flatten_answers(answers)

  local function value(key)
    if flat[key] ~= nil then
      return flat[key]
    end
    -- Accept the unqualified spelling too: `auto_merge` means
    -- `merge.auto_merge`, `max_rounds` means `review.max_rounds`.
    local leaf = key:match("([^.]+)$")
    if leaf and leaf ~= key and flat[leaf] ~= nil then
      return flat[leaf]
    end
    return nil
  end

  local function bool(key, current_value, default)
    local v = value(key)
    if v ~= nil then
      return truthy(v)
    end
    if current_value ~= nil then
      return current_value == true
    end
    return default
  end

  local checks
  if value("checks") ~= nil then
    checks = split_checks(value("checks"))
  elseif type(current.checks) == "table" then
    checks = current.checks
  else
    checks = { "npm test" }
  end

  local current_review = type(current.review) == "table" and current.review or {}
  local current_merge = type(current.merge) == "table" and current.merge or {}
  local current_deploy = type(current.deploy) == "table" and current.deploy or {}
  local current_quality = type(current.quality) == "table" and current.quality or {}
  local current_limits = type(current.limits) == "table" and current.limits or {}

  local deploy_confirm
  if value("deploy.confirm") ~= nil then
    deploy_confirm = truthy(value("deploy.confirm"))
  elseif value("deploy_confirm") ~= nil then
    deploy_confirm = truthy(value("deploy_confirm"))
  elseif current_deploy.confirm ~= nil then
    deploy_confirm = current_deploy.confirm == true
  elseif current.deploy_confirm ~= nil then
    deploy_confirm = current.deploy_confirm == true
  else
    deploy_confirm = true
  end

  local normalized = {
    repo = value("repo") or current.repo or paths.repo,
    base_ref = value("base_ref") or current.base_ref or "main",
    max_parallel = as_number(value("max_parallel"), current.max_parallel or 1),
    max_parallel_qualifiers = as_number(value("max_parallel_qualifiers"), current.max_parallel_qualifiers or 4),
    checks = checks,
    auto_merge = bool("merge.auto_merge", current_merge.auto_merge ~= nil and current_merge.auto_merge or current.auto_merge, false),
    auto_deploy = bool("deploy.auto_deploy", current_deploy.auto_deploy ~= nil and current_deploy.auto_deploy or current.auto_deploy, false),
    deploy_confirm = deploy_confirm,
    roles = {},
    review = {
      engine = pick(flat, current_review, "review.engine", "model"),
      no_mistakes_bin = pick(flat, current_review, "review.no_mistakes_bin", "no-mistakes"),
      max_rounds = as_number(pick(flat, current_review, "review.max_rounds", 3), 3),
      require_checks_green = pick(flat, current_review, "review.require_checks_green", true) == true
        or pick(flat, current_review, "review.require_checks_green", true) == "true",
      -- The severities that alone re-open a round live in the config so the
      -- policy is visible in the generated file; the review module keeps the
      -- same default, and code is the authority once the config names it.
      gating_severities = pick(flat, current_review, "review.gating_severities",
        { "blocking", "major" }),
      protected_paths = pick(flat, current_review, "review.protected_paths",
        { "review-rules.md", "AGENTS.md", ".metronome/", "deploy.md" }),
      max_diff_lines = as_number(pick(flat, current_review, "review.max_diff_lines", 0), 0),
    },
    merge = {
      method = pick(flat, current_merge, "merge.method", "squash"),
      auto_rebase = pick(flat, current_merge, "merge.auto_rebase", true) == true
        or pick(flat, current_merge, "merge.auto_rebase", true) == "true",
    },
    deploy = {
      plan_file = pick(flat, current_deploy, "deploy.plan_file", "deploy.md"),
    },
    quality = {
      variants = as_number(pick(flat, current_quality, "quality.variants", 1), 1),
      stall_minutes = as_number(pick(flat, current_quality, "quality.stall_minutes", 20), 20),
      drain_guard_minutes = as_number(
        pick(flat, current_quality, "quality.drain_guard_minutes", 5), 5),
    },
    limits = {
      max_task_cost_usd = as_number(pick(flat, current_limits, "limits.max_task_cost_usd", 5.0), 5.0),
      timeout_minutes = as_number(pick(flat, current_limits, "limits.timeout_minutes", 30), 30),
      max_questions_per_round = as_number(pick(flat, current_limits, "limits.max_questions_per_round", 15), 15),
    },
  }
  for _, role in ipairs(ROLE_ORDER) do
    local default = DEFAULT_ROLES[role]
    local role_current = current_roles[role] or {}
    normalized.roles[role] = {
      model = value(role .. "_model") or value("roles." .. role .. ".model")
        or role_current.model or default.model,
      thinking = value(role .. "_thinking") or value("roles." .. role .. ".thinking")
        or role_current.thinking or default.thinking,
    }
  end
  return normalized
end

local function render_config(answers)
  local review = type(answers.review) == "table" and answers.review or {}
  local merge = type(answers.merge) == "table" and answers.merge or {}
  local deploy = type(answers.deploy) == "table" and answers.deploy or {}
  local quality = type(answers.quality) == "table" and answers.quality or {}
  local limits = type(answers.limits) == "table" and answers.limits or {}
  local function s(v) return tostring(v) end
  local function b(v) return v == true and "true" or "false" end
  local lines = {
    "[project]",
    "repo = " .. toml_string(answers.repo),
    "base_ref = " .. toml_string(answers.base_ref),
    "max_parallel = " .. s(answers.max_parallel),
    "max_parallel_qualifiers = " .. s(answers.max_parallel_qualifiers),
    "",
    "[git]",
    'branch_prefix = "metronome/"',
    'commit_style = "conventional"',
    "pr_draft = false",
    "",
  }
  for _, role in ipairs(ROLE_ORDER) do
    lines[#lines + 1] = "[roles." .. role .. "]"
    lines[#lines + 1] = "model = " .. toml_string(answers.roles[role].model)
    lines[#lines + 1] = "thinking = " .. toml_string(answers.roles[role].thinking)
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = "[checks]"
  lines[#lines + 1] = "default = " .. toml_array(answers.checks)
  lines[#lines + 1] = "re_run_after_merge = true"
  lines[#lines + 1] = "timeout_secs = 600"
  lines[#lines + 1] = ""
  lines[#lines + 1] = "[review]"
  lines[#lines + 1] = "engine = " .. toml_string(review.engine or "model")
  lines[#lines + 1] = "no_mistakes_bin = " .. toml_string(review.no_mistakes_bin or "no-mistakes")
  lines[#lines + 1] = "max_rounds = " .. s(review.max_rounds or 3)
  lines[#lines + 1] = "max_diff_lines = " .. s(review.max_diff_lines or 0)
  lines[#lines + 1] = "require_checks_green = " .. b(review.require_checks_green ~= false)
  lines[#lines + 1] = "gating_severities = " .. toml_array(review.gating_severities
    or { "blocking", "major" })
  lines[#lines + 1] = "protected_paths = " .. toml_array(review.protected_paths
    or { "review-rules.md", "AGENTS.md", ".metronome/", "deploy.md" })
  lines[#lines + 1] = ""
  lines[#lines + 1] = "[merge]"
  lines[#lines + 1] = "auto_merge = " .. b(answers.auto_merge)
  lines[#lines + 1] = "method = " .. toml_string(merge.method or "squash")
  lines[#lines + 1] = "auto_rebase = " .. b(merge.auto_rebase ~= false)
  lines[#lines + 1] = "max_conflict_retries = " .. s(merge.max_conflict_retries or 2)
  lines[#lines + 1] = ""
  lines[#lines + 1] = "[deploy]"
  lines[#lines + 1] = "auto_deploy = " .. b(answers.auto_deploy)
  lines[#lines + 1] = "confirm = " .. b(answers.deploy_confirm)
  lines[#lines + 1] = "plan_file = " .. toml_string(deploy.plan_file or "deploy.md")
  lines[#lines + 1] = ""
  lines[#lines + 1] = "[quality]"
  lines[#lines + 1] = "variants = " .. s(quality.variants or 1)
  lines[#lines + 1] = "stall_minutes = " .. s(quality.stall_minutes or 20)
  lines[#lines + 1] = "drain_guard_minutes = " .. s(quality.drain_guard_minutes or 5)
  lines[#lines + 1] = ""
  lines[#lines + 1] = "[limits]"
  lines[#lines + 1] = "max_task_cost_usd = " .. s(limits.max_task_cost_usd or 5.0)
  lines[#lines + 1] = "timeout_minutes = " .. s(limits.timeout_minutes or 30)
  lines[#lines + 1] = "max_questions_per_round = " .. s(limits.max_questions_per_round or 15)
  return table.concat(lines, "\n") .. "\n"
end

M.DEFAULT_ROLES = DEFAULT_ROLES
M.ROLE_ORDER = ROLE_ORDER
M.init_questions = init_questions
M.normalize_init = normalize_init
M.render_config = render_config

local DEFAULT_PROMPTS = {
  _global = "# Metronome global rules\n\nYou are one role in an autonomous delivery pipeline. Follow the task sheet, keep the diff inside the declared files, and answer in the requested format.\n",
  qualifier = "# Role — chef de pupitre (qualifier)\n\nTurn the intention into task sheets and blocking questions.\n",
  analyst = "# Role — harmoniste (analyst)\n\nCheck the task sheets against each other before any code is written.\n",
  implementer = "# Role — instrumentiste (implementer)\n\nMake the change on the task branch and leave the worktree committable.\n",
  reviewer = "# Role — critique (reviewer)\n\nReview the exact commit SHA and return findings.\n",
  deployer = "# Role — timbalier (deployer)\n\nRun the deployment plan from deploy.md.\n",
}

local function write_prompts(dir)
  fs.mkdir(dir, { parents = true })
  for name, text in pairs(DEFAULT_PROMPTS) do
    local path = fs.joinpath(dir, name .. ".md")
    if not fs.read(path) then
      fs.write(path, text)
    end
  end
end

-- Constructor ---------------------------------------------------------------

-- `deps` carries the pipeline modules. They are injected so the runtime can be
-- exercised without a model, a repository or a live session.
function M.new(deps)
  deps = type(deps) == "table" and deps or {}
  local required = {
    "config", "state", "roles", "runner", "git", "qualify", "questions",
    "analyze", "implement", "checks", "converge", "review", "merge",
    "deploy", "calibrate", "pipeline", "fence", "mode",
  }
  for _, name in ipairs(required) do
    if type(deps[name]) ~= "table" then
      return nil, "runtime is missing module: " .. name
    end
  end

  local runtime = {
    deps = deps,
    running = false,
    panel = nil,
  }

  local function p(opts)
    if type(deps.paths) == "function" then
      local injected = deps.paths(opts)
      if injected then
        return injected
      end
    end
    return M.paths(opts)
  end

  local function load_config(opts)
    local paths = p(opts)
    local cfg, errors = deps.config.load(paths.config)
    if not cfg then
      return nil, table.concat(errors or { "cannot load config" }, "; ")
    end
    -- The project is the repo the config names, never the directory the plugin
    -- happens to be loaded in. Branches, worktrees and pull requests belong to
    -- that repo: a Metronome session started in the plugin's own checkout must
    -- still work on the shop.
    local repo = cfg.project and cfg.project.repo
    if type(repo) == "string" and repo ~= "" and repo ~= paths.repo then
      paths = M.paths({ repo = repo, root = paths.root })
    end
    -- A bound project needs its role prompts on disk. `init` writes them, but a
    -- state directory that only carries a config (a copied project, a partial
    -- restore) would otherwise fail mid-run with a raw "missing prompt" error.
    -- The write is idempotent and never overwrites a prompt the user edited.
    if type(paths.prompts) == "string" and paths.prompts ~= "" then
      write_prompts(paths.prompts)
    end
    return cfg, nil, paths
  end

  -- Paths whose `repo` is the project's, for the calls that touch git. Falls
  -- back to the working directory when the project is not bound yet.
  local function project_paths(opts)
    local cfg, _, paths = load_config(opts)
    if paths then
      return paths, cfg
    end
    return p(opts), nil
  end

  -- The config already on disk, shaped like the init answers. An update keeps
  -- every value the caller does not override instead of resetting it.
  local function current_answers(paths)
    if not fs.read(paths.config) then
      return nil
    end
    local cfg, errors = deps.config.load(paths.config)
    if not cfg then
      return nil, table.concat(errors or { "invalid config" }, "; ")
    end
    return {
      repo = cfg.project and cfg.project.repo,
      base_ref = cfg.project and cfg.project.base_ref,
      max_parallel = cfg.project and cfg.project.max_parallel,
      checks = cfg.checks and cfg.checks.default,
      auto_merge = cfg.merge and cfg.merge.auto_merge,
      auto_deploy = cfg.deploy and cfg.deploy.auto_deploy,
      deploy_confirm = cfg.deploy and cfg.deploy.confirm,
      roles = cfg.roles,
      -- Keep the sections an update does not name, so changing a model never
      -- resets the review, merge, deploy, quality or limits policy.
      review = cfg.review,
      merge = cfg.merge,
      deploy = cfg.deploy,
      quality = cfg.quality,
      limits = cfg.limits,
    }
  end

  -- The preflight gate. `init` and `config` run it on the prospective answers
  -- before anything is written: a project bound with a missing checker, no git
  -- identity or no origin branch would only fail on the first task, far from
  -- the command that created it. Returns nil when the environment is green, or
  -- the refusal table (with the preflight verdict attached) to return as is.
  local function preflight_refusal(answers)
    local mod = deps.preflight
    if type(mod) ~= "table" or type(mod.run) ~= "function" then
      return {
        ok = false,
        error = "preflight is not wired: refusing to bind the project without an environment check",
      }
    end
    local result = mod.run({
      repo = answers.repo,
      base_ref = answers.base_ref,
      checks = answers.checks,
    })
    if type(result) ~= "table" then
      return { ok = false, error = "preflight returned no verdict: refusing to bind the project" }
    end
    if result.ok == true then
      return nil
    end
    local text = type(mod.format) == "function" and mod.format(result) or nil
    if type(text) ~= "string" or text == "" then
      text = result.message
    end
    if type(text) ~= "string" or text == "" then
      text = "preflight refused the binding"
    end
    return { ok = false, error = text, preflight = result }
  end

  local function session_opts(config, role, paths)
    return deps.roles.session_opts(config, role, paths.prompts, nil)
  end

  -- Scripted runner ---------------------------------------------------------

  local function load_script(paths)
    local path = fs.joinpath(paths.root, "e2e-script.json")
    if not fs.read(path) then
      return nil
    end
    local text, err = fs.read(path)
    if not text then
      return nil, "cannot read script " .. path .. ": " .. tostring(err)
    end
    local ok, decoded = pcall(json.decode, text)
    if not ok or type(decoded) ~= "table" then
      return nil, "cannot decode script " .. path
    end
    return decoded
  end

  local function scripted_runner(script, paths)
    local by_title = {}
    for _, task in ipairs(script.tasks or {}) do
      by_title[task.title] = task
    end

    return function(request)
      local role = request.role
      if role == "qualifier" then
        return { ok = true, text = json.encode({ tasks = script.tasks or {} }) }
      end
      if role == "analyst" then
        return { ok = true, text = '{"findings":[]}' }
      end
      if role == "implementer" then
        local loaded = deps.state.load(paths.root)
        local task = loaded and loaded.tasks and loaded.tasks[request.task_id]
        local spec = task and by_title[task.title] or nil
        local worktree = deps.implement.worktree_path(paths.root, request.task_id, {})
        for file, content in pairs((spec and spec.write) or {}) do
          local target = fs.joinpath(worktree, file)
          local dir = target:match("^(.*)/[^/]+$")
          if dir then
            fs.mkdir(dir, { parents = true })
          end
          fs.write(target, content)
        end
        return { ok = true, text = "wrote the declared files" }
      end
      if role == "reviewer" then
        return { ok = true, text = '{"findings":[]}' }
      end
      if role == "deployer" then
        return { ok = true, text = "deployed" }
      end
      return { ok = true, text = "noop" }
    end
  end

  -- Real runner -------------------------------------------------------------

  local function real_runner(opts)
    return function(request)
      local enter = deps.mode and deps.mode.enter_subagent
      local leave = deps.mode and deps.mode.leave_subagent
      if type(enter) == "function" then
        enter()
      end
      local ok, result = pcall(deps.runner.run, {
        role = request.role,
        task_id = request.task_id,
        phase = request.phase,
        prompt = request.prompt,
        system = request.system,
        model_spec = request.model_spec,
        thinking = request.thinking,
        tools = request.tools,
        state_root = opts.state_root or p(opts).runs,
        -- The request carries the ctx of the task being run. The runner was
        -- built once in `prepare`, before `background_ctx` turned the tool ctx
        -- into a `{ session = sid }` table, so reading only the captured
        -- `opts.ctx` would drop the session id and cancel the role session.
        ctx = request.ctx or opts.ctx,
        max_attempts = opts.max_attempts or 3,
        deadline_secs = opts.deadline_secs,
      })
      if type(leave) == "function" then
        leave()
      end
      if not ok then
        error(result)
      end
      return result
    end
  end

  -- One task through the whole pipeline -------------------------------------

  -- Two tasks merging at once would rebase onto the same base and race on the
  -- server. A merge is short (a rebase and a squash merge), so one permit is
  -- enough: implementation, checks and review still run in parallel.
  local merge_gate = (type(deps.join) == "function"
    and maki.async and type(maki.async.semaphore) == "function")
    and maki.async.semaphore(1) or nil

  local function with_merge_gate(fn)
    if not merge_gate then
      return fn()
    end
    local permit = merge_gate:acquire()
    local ok, result = pcall(fn)
    permit:release()
    if not ok then
      return nil, result
    end
    return result
  end

  -- Qualifier concurrency. Every submit spawns its own background job, so
  -- without a gate N submits would open N qualifier sessions at once. The cap
  -- is `project.max_parallel_qualifiers`; the semaphore is cached per limit so
  -- a config change never leaks permits.
  local qualify_gates = {}
  local function qualifier_gate(limit)
    if not (deps.async == true and maki.async and type(maki.async.semaphore) == "function") then
      return nil
    end
    limit = tonumber(limit) or 4
    if limit < 1 then
      limit = 1
    end
    if not qualify_gates[limit] then
      qualify_gates[limit] = maki.async.semaphore(limit)
    end
    return qualify_gates[limit]
  end

  -- Id allocation is a read-modify-write: `next_id` reads the max, `apply`
  -- creates the tasks. Two qualifiers finishing together would compute the
  -- same ids and one would fail on "task already exists". One permit
  -- serialises that short section; the model calls stay parallel.
  local id_gate = (deps.async == true and maki.async and type(maki.async.semaphore) == "function")
    and maki.async.semaphore(1) or nil

  local function with_id_gate(fn)
    if not id_gate then
      return fn()
    end
    local permit = id_gate:acquire()
    local ok, first, second = pcall(fn)
    permit:release()
    if not ok then
      return nil, first
    end
    return first, second
  end

  -- A qualification run needs its own artifact directory. `runs/<key>/...` is
  -- keyed by this id, so two concurrent qualifiers must not share "qualify".
  local qualify_seq = 0
  local function next_qualify_key()
    qualify_seq = qualify_seq + 1
    return string.format("qualify-%d-%d", os.time(), qualify_seq)
  end

  -- How many times a task may be redone on a fresh base. A base that keeps
  -- moving is a real situation (several PRs merging), so the bound is a count,
  -- not a lifetime flag: a task that repaired one conflict can still repair
  -- the next one. The bound is the project's (`merge.max_conflict_retries`,
  -- default 2), never a constant here: a project that wants a tighter or a
  -- looser repair budget must be able to say so.
  local DEFAULT_CONFLICT_RETRIES = 2

  local function conflict_retry_bound(cfg)
    local configured = cfg and cfg.merge and tonumber(cfg.merge.max_conflict_retries)
    if configured ~= nil then
      return configured
    end
    return DEFAULT_CONFLICT_RETRIES
  end

  local function conflict_repairs(task)
    local n = tonumber(task and task.conflict_retries)
    if n then
      return n
    end
    return (task and task.conflict_retried) and 1 or 0
  end

  -- Git ref-lock replay helpers: `run_epic` and `run_task` both use them, so
  -- they are declared before either and defined with the other diagnosis
  -- helpers below.
  local git_lock_sleep
  local retry_git_lock
  local git_lock_diagnosis
  local git_lock_error_diag
  local git_error_diag
  local replay_merge
  local later
  local retry_attempts

  -- The facts a conflict carries, in one shape. The journal note the runtime
  -- writes, the prompt the implementer reads and the escalation the human
  -- reads are all built from this table, so they cannot disagree about the
  -- files, the hunk or the base.
  local function conflict_file_list(result)
    local files = result and result.conflict_file_list
    if type(files) == "table" and #files > 0 then
      return files
    end
    local raw = result and (result.conflict_files or result.conflict) or nil
    if type(raw) == "table" then
      return raw
    end
    local out = {}
    if type(raw) == "string" then
      for piece in raw:gmatch("[^,]+") do
        local name = trim(piece)
        if name ~= "" then
          out[#out + 1] = name
        end
      end
    end
    -- `conflict = true` names no file: the hunks git reported do.
    if #out == 0 then
      local hunks = type(result.conflict_hunks) == "table" and result.conflict_hunks
        or (type(result.hunks) == "table" and result.hunks or nil)
      for _, hunk in ipairs(hunks or {}) do
        if type(hunk) == "table" and is_non_empty(hunk.file) then
          out[#out + 1] = hunk.file
        end
      end
    end
    return out
  end

  -- Two shapes reach this function: the `merge.run` result (`conflict_hunks`,
  -- `conflict_commit`, `rebase_command`) and the `merge.rebase` diagnostic
  -- (`hunks`, `commit`, `command`). Both describe the same conflict, so the
  -- aliases are normalised here rather than at every call site: a rebase that
  -- conflicts during implement must carry the same hunks and faulty commit as
  -- one that conflicts during merge, or the note and the implementer prompt
  -- would silently lose them.
  local function conflict_details(result, base)
    result = type(result) == "table" and result or {}
    local upstream = is_non_empty(result.upstream) and result.upstream
      or ("origin/" .. tostring(is_non_empty(base) and base or "main"))
    local hunks = type(result.conflict_hunks) == "table" and result.conflict_hunks
      or (type(result.hunks) == "table" and result.hunks or nil)
    local commit = is_non_empty(result.conflict_commit) and result.conflict_commit
      or (is_non_empty(result.commit) and result.commit or nil)
    local command = is_non_empty(result.rebase_command) and result.rebase_command
      or (is_non_empty(result.command) and result.command or nil)
    return {
      files = conflict_file_list(result),
      hunks = hunks,
      base = is_non_empty(result.base) and result.base or (is_non_empty(base) and base or nil),
      base_sha = is_non_empty(result.base_sha) and result.base_sha or nil,
      upstream = upstream,
      commit = commit,
      command = command or ("git rebase " .. upstream),
    }
  end

  -- The facts a note states, without claiming the task is dead: the conflict is
  -- being repaired, and the implementer will read the same lines.
  local function conflict_note(details)
    local files = #details.files > 0 and table.concat(details.files, ", ") or "unknown"
    local parts = {
      string.format("rebase conflict with %s will be redone on the fresh base",
        details.upstream or "origin/main"),
      "files: " .. files,
      "command: `" .. details.command .. "`",
    }
    if details.base_sha then
      parts[#parts + 1] = "base sha: " .. details.base_sha
    end
    if details.commit then
      parts[#parts + 1] = "commit: " .. details.commit
    end
    return table.concat(parts, "; ")
  end

  -- Beyond the bound the reader must get the means to act: the files, the base
  -- (with its SHA), the exact command and the commit git could not replay.
  local function conflict_escalation(details)
    local files = #details.files > 0 and table.concat(details.files, ", ") or "unknown"
    local parts = {
      string.format("rebase conflict on %s cannot be repaired automatically",
        details.upstream or "origin/main"),
      "files: " .. files,
      "command: `" .. details.command .. "`",
    }
    if details.base_sha then
      parts[#parts + 1] = "base sha: " .. details.base_sha
    end
    if details.commit then
      parts[#parts + 1] = "commit: " .. details.commit
    end
    return table.concat(parts, "; ")
  end

  -- The typed facts of a conflict failure. A conflict that reaches a human is
  -- never rendered as "no error details": the cause says what it is and the
  -- message carries the files, the base and the command verbatim, so neither
  -- the journal nor the panel can lose them.
  local function conflict_diagnosis(message)
    return {
      cause = "conflict",
      message = message,
      remedy = "resolve the merge/rebase conflict in the worktree, then retry.",
      transient = false,
      retryable = false,
      remediable = true,
    }
  end

  -- Journal the conflict as a `note` event: files, hunks, base and the faulty
  -- commit, quoted as evidence. Never raises: a journal that cannot take the
  -- note must not stop the repair.
  local function journal_conflict(state, root_path, task_id, details, summary)
    if type(state) ~= "table" or type(state.append) ~= "function" then
      return
    end
    local lines = { summary or conflict_note(details) }
    for _, hunk in ipairs(details.hunks or {}) do
      if type(hunk) == "table" then
        lines[#lines + 1] = string.format("--- %s:%s\n%s",
          tostring(hunk.file or "unknown"), tostring(hunk.start or "?"), tostring(hunk.text or ""))
      end
    end
    pcall(state.append, root_path, {
      kind = "note",
      task_id = task_id,
      text = table.concat(lines, "\n"),
    })
  end

  -- The durable half of a red verdict. The failure message sends the operator to
  -- `checks/<task>.json`, so the report has to be on disk *before* the failure
  -- is returned: a path cited by a message that does not exist is a dead end.
  -- `checks.write_report` is the single writer for both verdicts; it returns the
  -- absolute path it wrote, or nil and the reason it could not write.
  local function write_checks_report(root, task_id, result)
    if type(deps.checks.write_report) ~= "function" then
      return nil, "the checks module has no write_report"
    end
    local path, err = deps.checks.write_report(root, task_id, result, {})
    if is_non_empty(path) then
      return path, nil
    end
    return nil, tostring(err or "unknown error")
  end

  -- The failure a red verdict returns. The error keeps the "checks failed"
  -- wording `recover` classifies as `checks_failed` and cites the report's real
  -- path; the diagnosis carries the same path in its message and its remedy, so
  -- `recover.describe` names a file that exists instead of the generic "read
  -- the checks report" sentence.
  --
  -- `describe` bounds its message at 160 chars, and a deep state root can push
  -- the path past that bound: the diagnosis message therefore puts the path
  -- right after a short head ("checks failed; report: <path>"), so as much of
  -- it as possible survives the journal's rendering (see `describe_failure`,
  -- which appends a clipped path whole). When the write itself failed, no path
  -- is cited: the message says so and the remedy points at the journal and the
  -- run transcript instead of a report that was never written.
  local function red_checks_failure(kind, result, report_path, report_err, where)
    local cause = type(result) == "table" and is_non_empty(result.error) and result.error or nil
    if cause == kind or cause == "checks failed" then
      cause = nil
    end
    local head = kind .. (cause and (" (" .. cause .. ")") or "")
    if not is_non_empty(report_path) then
      where = type(where) == "table" and where or {}
      local error_text = head .. "; the checks report could not be written: " .. tostring(report_err)
      return {
        error = error_text,
        diagnosis = {
          cause = "checks_failed",
          message = error_text,
          -- The journal and the transcript come first: `describe` caps the
          -- remedy at 160 chars, and those are the artefacts that still exist.
          remedy = "the checks report could not be written; read the journal at "
            .. tostring(where.journal or "the state journal")
            .. " and the run transcript under " .. tostring(where.runs or "the runs directory")
            .. " instead, then fix the failing checks (" .. tostring(report_err) .. ").",
          transient = false,
          retryable = false,
          remediable = true,
        },
      }
    end
    local error_text = head .. ": read the checks report at " .. report_path
    return {
      error = error_text,
      checks_report = report_path,
      diagnosis = {
        cause = "checks_failed",
        -- The short head keeps the path as early as `describe` allows.
        message = kind .. "; report: " .. report_path,
        checks_report = report_path,
        remedy = "read the checks report at " .. report_path
          .. " and fix the failing checks; the last checkpoint is still available.",
        transient = false,
        retryable = false,
        remediable = true,
      },
    }
  end

  -- `[deploy] confirm` is the human gate. Auto-deploy may answer it on the
  -- human's behalf only when the project explicitly set `confirm = false`
  -- (the unattended harness path); any other value — including a missing
  -- deploy section — keeps the deploy waiting for a human. `deploy.run` then
  -- returns `needs_confirmation`, and the task stays `merged`.
  local function deploy_without_prompt(cfg)
    return type(cfg) == "table"
      and type(cfg.deploy) == "table"
      and cfg.deploy.confirm == false
  end

  local function deploy_awaiting_confirmation(deployed)
    return type(deployed) == "table"
      and deployed.needs_confirmation == true
      and deployed.ok ~= true
  end

  -- An epic task owns the single PR from the epic branch to the project base.
  --
  -- It has no implementation, no checks and no review of its own: the subtasks
  -- already ran those on the epic branch, and the scheduler only starts the
  -- epic once every one of them is `merged`. So this path is: push the branch
  -- (it exists from qualification), open the PR, merge it, re-run the declared
  -- checks on the merged base, and only then deploy. Implement, converge and
  -- review are never called.
  local function run_epic(opts, task_id, paths, cfg, runner, session)
    local state = deps.state
    local loaded = state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[task_id]
    if not task then
      return { ok = false, error = "unknown task: " .. tostring(task_id) }
    end
    local base = M.task_base(task, cfg)
    local branch = is_non_empty(task.branch) and task.branch or nil
    if not branch then
      return { ok = false, error = "epic task " .. task_id .. " has no branch" }
    end

    -- A resumed epic whose PR is already merged only has the post-merge
    -- verification and the deploy left: re-opening or re-merging the PR would
    -- be refused. This is the path a deploy that failed for a missing checks
    -- report takes on retry.
    local already_merged = type(task.pr) == "table" and task.pr.state == "merged"
    local pr = task.pr
    local merged = nil

    if not already_merged then
      local moved, merr = state.transition(paths.root, task_id, "running", { phase = "merge" })
      if not moved then
        return { ok = false, error = merr or "cannot start the epic" }
      end

      -- The epic branch lives on the remote: qualification pushed it, and
      -- every subtask merge landed there through GitHub. The local ref is
      -- therefore behind after a squash merge, and pushing it as-is is refused
      -- as non-fast-forward. Fetch, move the local ref to the remote tip, and
      -- push only when the remote does not have the branch yet.
      if deps.git and type(deps.git.fetch) == "function" then
        pcall(deps.git.fetch, paths.repo, "origin")
      end
      local remote_ref = "origin/" .. branch
      local remote_sha = type(deps.git.rev_parse) == "function"
        and deps.git.rev_parse(paths.repo, remote_ref) or nil
      if remote_sha then
        if type(deps.git.branch_reset) == "function" then
          local aligned, aerr, adiag = retry_git_lock(opts, function()
            return deps.git.branch_reset(paths.repo, branch, remote_ref)
          end)
          if not aligned then
            return {
              ok = false,
              error = "cannot align the epic branch: " .. tostring(aerr),
              diagnosis = git_lock_diagnosis(adiag),
            }
          end
        end
      elseif type(deps.git.push_branch) == "function" then
        local pushed, perr, pdiag = retry_git_lock(opts, function()
          return deps.git.push_branch(paths.repo, branch, { remote = "origin" })
        end)
        if not pushed then
          return {
            ok = false,
            error = "cannot push the epic branch: " .. tostring(perr),
            diagnosis = git_lock_diagnosis(pdiag),
          }
        end
      end

      local pr_err
      pr, pr_err = deps.git.pr_open(state, paths.root, task_id, {
        repo = paths.repo,
        worktree = paths.repo,
        base = base,
        head = branch,
        title = task.title,
        body = "Metronome epic " .. task_id,
        gh = "gh",
        attach_only = true,
      })
      if not pr then
        -- The gh reason (cause, command, detail) is the diagnosis: a generic
        -- "cannot open" sentence sends the reader to the transcript for
        -- nothing.
        return { ok = false, error = "cannot open the epic pull request: "
          .. tostring(pr_err or "unknown gh error") }
      end

      local opened, oerr = state.transition(paths.root, task_id, "pr_open", { phase = "merge" })
      if not opened then
        return { ok = false, error = oerr or "cannot mark the epic pr_open" }
      end

      -- `auto_merge` off means a human merges the epic PR; the pipeline stops
      -- here with the PR open, exactly like a normal task.
      if not (cfg.merge and cfg.merge.auto_merge) then
        return { ok = true, task_id = task_id, pr = pr, pr_open = true, epic = true }
      end

      -- The epic branch is never checked out, so the merge needs a worktree
      -- that holds it: rebasing from the project's own checkout would move
      -- whatever branch happens to be checked out there instead. Without a
      -- worktree the rebase is skipped and GitHub judges the merge.
      local epic_wt = fs.joinpath(paths.worktrees, task_id)
      local worktree = paths.repo
      local auto_rebase = cfg.merge.auto_rebase
      if type(deps.git.worktree_add) == "function" then
        local added = deps.git.worktree_add(paths.repo, epic_wt, branch, nil, { existing = true })
        if added then
          worktree = epic_wt
        else
          auto_rebase = false
        end
      else
        auto_rebase = false
      end

      -- A conflict on the epic branch is repaired exactly like one on a task
      -- branch: an implementer turn on that branch, with the conflict facts as
      -- data, then the same PR is updated and the merge is retried. An epic
      -- has no implementation of its own, but it has a branch to reconcile, and
      -- that is the work the implementer does here. Bounded by
      -- `merge.max_conflict_retries` and counted in the persisted counter, so a
      -- reload cannot restart the budget.
      local repairs = conflict_repairs(task)
      local repair_bound = conflict_retry_bound(cfg)
      while true do
        local merge_err, merge_diag
        merged, merge_err, merge_diag = replay_merge(opts, state, task_id, function(merge_state)
          return deps.merge.run({
            task = task_id,
            -- The PR this run just read back from gh, never a PR supposed from
            -- the state loaded at the start of the run.
            pr = type(pr) == "table" and (pr.number or pr.url) or pr,
            worktree = worktree,
            repo = paths.repo,
            git = deps.git,
            state = merge_state,
            root = paths.root,
            remote = "origin",
            base = base,
            checks = deps.checks,
            gh = "gh",
            method = cfg.merge.method,
            auto_rebase = auto_rebase,
            verify = cfg.checks.re_run_after_merge ~= false,
            commands = task.checks or cfg.checks.default,
            -- The project suite gates the base itself, before and after.
            suite = cfg.checks.suite or {},
          })
        end)
        if not merged then
          return {
            ok = false,
            error = tostring(merge_err or "epic merge failed"),
            diagnosis = git_lock_diagnosis(merge_diag),
          }
        end
        if merged.ok then
          break
        end

        -- Any of the three shapes flags a repairable conflict: `conflict =
        -- true`, `conflict` as the file list, or `conflict_files` alone.
        local details = (merged.conflict or merged.conflict_files)
          and conflict_details(merged, base) or nil
        if not details then
          -- A red base or a refused merge is a real failure: there is no
          -- conflict to reconcile, and the failure keeps its own message.
          if worktree == epic_wt and type(deps.git.worktree_remove) == "function" then
            pcall(deps.git.worktree_remove, paths.repo, epic_wt, { force = true })
          end
          if not is_non_empty(merged.error) and not is_non_empty(merged.reason) then
            local message = string.format(
              "epic merge failed without details on origin/%s; command: `git rebase origin/%s`",
              tostring(base), tostring(base))
            journal_conflict(state, paths.root, task_id, conflict_details(merged, base), message)
            return {
              ok = false,
              error = message,
              diagnosis = {
                cause = "unknown",
                message = message,
                remedy = "inspect the transcript and the worktree, then retry.",
                transient = false,
                retryable = false,
                remediable = true,
              },
              phase = "merge",
              task_id = task_id,
              epic = true,
            }
          end
          -- A first-time epic merge whose post-merge checks are red lands here:
          -- `merge.run` ran the checks and handed back the red result without a
          -- conflict to reconcile. The epic has no verify phase, so this is the
          -- only place the report can be written, and it must happen before
          -- the failure can cite it. `merge.fail_task` has already moved the
          -- task to failed with a bare reason; the runtime re-synthesizes that
          -- reason from the diagnosis, so it names the same path.
          if merged.error == "post-merge checks failed" and type(merged.checks) == "table" then
            local report_path, report_err = write_checks_report(paths.root, task_id, merged.checks)
            local fields = red_checks_failure("post-merge checks failed", merged.checks,
              report_path, report_err, {
                journal = fs.joinpath(paths.root, "state.jsonl"),
                runs = paths.runs and fs.joinpath(paths.runs, task_id) or nil,
              })
            return {
              ok = false,
              error = fields.error,
              rebase = merged.rebase,
              merge = merged.merge,
              branch_cleanup = merged.branch_cleanup,
              checks = merged.checks,
              checks_report = fields.checks_report,
              diagnosis = fields.diagnosis,
            }
          end
          return merged
        end

        local repaired = false
        local impl_err = nil
        if repairs < repair_bound
          and worktree == epic_wt
          and deps.implement and type(deps.implement.run) == "function" then
          -- The implementer prompt, the journal note and the escalation are
          -- built from the same facts, so the base travels with its SHA even
          -- when `merge.run` could not resolve it: a human is never asked to
          -- resolve a conflict on a base named "unknown".
          local base_sha = type(deps.git.rev_parse) == "function"
            and deps.git.rev_parse(worktree, "origin/" .. base) or nil
          if is_non_empty(base_sha) then
            details.base_sha = details.base_sha or base_sha
          elseif is_non_empty(details.base_sha) then
            -- The remote ref may be unresolvable (never fetched, or pruned from
            -- this worktree): the SHA the merge already carried names the same
            -- fresh base, so reset onto it instead of breaking to escalation.
            base_sha = details.base_sha
          end
          details.base = details.base or base
          -- `merging` has no edge back to `running`: the repair continues the
          -- turn, so the status and the phase are written before the
          -- implementer runs, and a reload resumes in implement with the
          -- conflict already journalled.
          pcall(state.set_fields, paths.root, task_id, {
            status = "running",
            phase = "implement",
          })
          -- The epic has no implementation of its own: the branch itself is
          -- the work. Each attempt puts the conflicted branch back on the
          -- fresh base — the SHA of `origin/<base>`, never its own remote tip
          -- — so the implementer redoes it on a clean history instead of
          -- replaying the same conflicting one, with the conflict facts as
          -- data.
          --
          -- The reset stays local: the remote is pushed only after the
          -- implementer has actually redone the branch (below). A turn that
          -- fails, is interrupted or commits nothing therefore leaves the work
          -- its subtasks merged untouched on `origin` — a human is never asked
          -- to resolve a conflict on a branch whose content has already been
          -- wiped, and the prompt can tell the implementer to recover that work
          -- from `origin/<branch>`.
          --
          -- Under the bound a failed or no-op turn re-enters the cycle instead
          -- of failing the epic: only an exhausted budget escalates. Each
          -- attempt spends one unit of the persisted budget, whether or not it
          -- redid the branch, so a reload — or a loop of no-op turns — cannot
          -- restart it. The merge is relaunched only for an attempt that
          -- actually moved the branch off the fresh base: relaunching it on an
          -- unchanged branch would merge the bare base and deploy the epic
          -- without the work its subtasks merged.
          while repairs < repair_bound and not repaired do
            local fresh = false
            local reset_err
            if is_non_empty(base_sha) and type(deps.git.reset_hard) == "function" then
              local reset
              reset, reset_err = deps.git.reset_hard(epic_wt, base_sha)
              fresh = reset and true or false
            elseif is_non_empty(base_sha) then
              reset_err = "no reset_hard available"
            else
              reset_err = "cannot resolve origin/" .. tostring(base)
            end
            if not fresh then
              -- The branch cannot even be put on the fresh base: no
              -- implementer turn can redo it, so retrying would only spin.
              log(paths, "epic " .. task_id .. ": cannot put " .. branch
                .. " on origin/" .. tostring(base) .. ": " .. tostring(reset_err))
              impl_err = reset_err
              break
            end
            local impl = deps.implement.run({
              task = task,
              repo = paths.repo,
              state = state,
              root = paths.root,
              git = deps.git,
              worktree_root = paths.worktrees,
              tasks_dir = paths.tasks,
              remote = "origin",
              base_ref = base,
              runner = runner,
              session_opts = session.implementer,
              state_root = paths.runs,
              ctx = opts.ctx,
              max_attempts = 1,
              deadline_secs = opts.deadline_secs,
              conflict = details,
              -- The branch must not be pushed by the implementer yet: right
              -- after the reset it is still on the fresh base, and `run_impl`
              -- pushes even a no-op turn, which would force `origin/<branch>`
              -- back to the base and wipe the work the subtasks merged. The
              -- runtime pushes once the turn has actually redone the branch.
              push = false,
            }) or nil
            repairs = repairs + 1
            -- The attempt is spent now, and persisted with the boolean
            -- fallback so a reload continues from the same count.
            pcall(state.set_fields, paths.root, task_id, {
              conflict_retried = true,
              conflict_retries = repairs,
            })
            if impl and impl.ok then
              -- A turn that makes no commit is not a repair: `run_impl`
              -- returns `ok = true, no_changes = true` when the tree was
              -- already clean, and right after the reset the local branch sits
              -- exactly on `origin/<base>`. The head must differ from the
              -- fresh base before the merge is relaunched.
              local impl_wt = impl.ctx and impl.ctx.worktree or epic_wt
              local head = is_non_empty(impl.sha) and impl.sha or nil
              if not head and type(deps.git.head_sha) == "function" then
                head = deps.git.head_sha(impl_wt)
              end
              if not head and type(deps.git.rev_parse) == "function" then
                head = deps.git.rev_parse(impl_wt, branch)
              end
              local redone = not impl.no_changes
                and is_non_empty(head) and head ~= base_sha
              if redone then
                -- The PR is the same PR: the repaired branch is pushed onto
                -- it, so no second PR is opened. The repairable note is
                -- written only now: the implementer has actually redone the
                -- branch, so a "will be redone" note can never be followed by
                -- a `failed` on the same turn.
                local pushed, push_err = true, nil
                if type(deps.git.push) == "function" then
                  pushed, push_err = deps.git.push(impl_wt, branch, { remote = "origin", force = true })
                else
                  pushed, push_err = false, "no push available"
                end
                if pushed then
                  journal_conflict(state, paths.root, task_id, details,
                    "merge conflict (repairable): " .. conflict_note(details))
                  log(paths, "epic " .. task_id .. " conflicted on "
                    .. (#details.files > 0 and table.concat(details.files, ", ") or "unknown")
                    .. "; the implementer redid the branch and the merge is retried")
                  repaired = true
                else
                  -- The redone branch never reached `origin`: relaunching the
                  -- merge would replay the old conflicting tip. Retry under
                  -- the bound with the push failure as the reason.
                  impl_err = "cannot push the redone epic branch: " .. tostring(push_err)
                  log(paths, "epic " .. task_id .. ": repair attempt "
                    .. tostring(repairs) .. " could not push " .. branch .. ": "
                    .. tostring(push_err))
                end
              else
                impl_err = string.format(
                  "the implementer made no commit on %s; the branch is still at the fresh base %s",
                  tostring(branch), tostring(base_sha))
                log(paths, "epic " .. task_id .. ": repair attempt "
                  .. tostring(repairs) .. " made no commit on " .. branch)
              end
            else
              -- The implementer could not redo the branch: the attempt is
              -- spent, and the cycle re-enters while the bound has room. Only
              -- an exhausted budget escalates, with the reason attached.
              if type(impl) == "table" then
                impl_err = impl.error or impl.reason
              else
                impl_err = reset_err
              end
              log(paths, "epic " .. task_id .. ": repair attempt "
                .. tostring(repairs) .. " failed: " .. tostring(impl_err))
            end
          end
        end

        if repaired then
          -- The implementer resolved the branch: the retry re-enters the epic
          -- merge path from the status it left (`running`).
          local moved, moerr = state.transition(paths.root, task_id, "pr_open", { phase = "merge" })
          if not moved then
            return { ok = false, error = moerr or "cannot mark the epic pr_open after the repair" }
          end
        else
          -- Beyond the bound (or with no implementer to hand the branch to) the
          -- human gets the means to act: the files, the base with its SHA and
          -- the exact command — never a failure without a message.
          local message = conflict_escalation(details)
          local diagnosis = conflict_diagnosis(message)
          if is_non_empty(impl_err) then
            -- When the repair turn itself failed under the bound, the human
            -- must know why no repair happened. The reason goes into the
            -- remedy rather than the message: the failure line caps each field
            -- separately, and appending to the message would truncate the
            -- files, the base SHA or the command away.
            diagnosis.remedy = string.format(
              "%s (the implementer could not redo the branch: %s)",
              diagnosis.remedy, tostring(impl_err))
          end
          journal_conflict(state, paths.root, task_id, details, message)
          if worktree == epic_wt and type(deps.git.worktree_remove) == "function" then
            pcall(deps.git.worktree_remove, paths.repo, epic_wt, { force = true })
          end
          return {
            ok = false,
            error = message,
            diagnosis = diagnosis,
            phase = "merge",
            task_id = task_id,
            epic = true,
            conflict = true,
            -- `conflict_details` exposes the file names under `files`: derive
            -- the caller-facing field from it, never from a key it lacks.
            conflict_files = (#details.files > 0) and details.files or nil,
          }
        end
      end
    end

    -- The deploy guard reads `checks/<task>.json`, which the normal flow
    -- writes during its verify phase. An epic has no verify phase, so the
    -- post-merge result is written here; a resumed epic re-runs the checks on
    -- the merged base to produce it.
    local checks_result = merged and merged.checks or nil
    if already_merged then
      -- A retry walks the task back to `running` before dispatching it, but
      -- the deploy guard only deploys from `merged`. Walk it forward again
      -- through the epic's legal path; the PR is already merged, so no work
      -- is redone.
      local current = state.load(paths.root)
      local status = current and current.tasks and current.tasks[task_id]
        and current.tasks[task_id].status or nil
      if status ~= "merged" then
        for _, step in ipairs({ "pr_open", "merging", "merged" }) do
          local ok, serr = state.transition(paths.root, task_id, step, { phase = "merge" })
          if not ok then
            return { ok = false, error = serr or ("cannot restore the epic to merged") }
          end
        end
      end
      if type(deps.merge.verify_after_merge) ~= "function" then
        return { ok = false, error = "cannot verify the merged base" }
      end
      local cres, cerr = deps.merge.verify_after_merge({
        git = deps.git,
        checks = deps.checks,
        repo = paths.repo,
        root = paths.root,
        task_id = task_id,
        base = base,
        remote = "origin",
        commands = task.checks or cfg.checks.default,
      })
      if not cres then
        return { ok = false, error = "cannot verify the merged base: " .. tostring(cerr) }
      end
      if cres.ok == false then
        -- The epic has no verify phase, so the report the deploy guard and the
        -- operator read is written here, before the failure can cite it.
        local report_path, report_err = write_checks_report(paths.root, task_id, cres)
        local fields = red_checks_failure("post-merge checks failed", cres, report_path, report_err, {
          journal = fs.joinpath(paths.root, "state.jsonl"),
          runs = paths.runs and fs.joinpath(paths.runs, task_id) or nil,
        })
        return {
          ok = false,
          error = fields.error,
          checks = cres,
          checks_report = fields.checks_report,
          diagnosis = fields.diagnosis,
        }
      end
      checks_result = cres
    end
    -- The report is the durable half of the verdict: write it on green AND on
    -- red, before the deploy guard reads it. A red post-merge run returns after
    -- the write, so its error can name the file a human will read.
    local checks_report_path = nil
    if checks_result and type(deps.checks.write_report) == "function" then
      checks_report_path = deps.checks.write_report(paths.root, task_id, checks_result)
    end
    if checks_result and checks_result.ok == false then
      local reason = "post-merge checks failed"
      if is_non_empty(checks_result.error) then
        reason = checks_result.error
      end
      if is_non_empty(checks_report_path) then
        reason = reason .. "\nreport: " .. checks_report_path
      end
      return {
        ok = false,
        error = reason,
        checks = checks_result,
        report_path = checks_report_path,
      }
    end

    if cfg.deploy and cfg.deploy.auto_deploy then
      local silent = deploy_without_prompt(cfg)
      local deployed = deps.deploy.run({
        task = task_id,
        root = paths.root,
        state = state,
        repo = paths.repo,
        plan_path = fs.joinpath(paths.repo, cfg.deploy.plan_file or "deploy.md"),
        runner = runner,
        script = true,
        -- deploy.run asks unless `confirm` is false, so the human gate is
        -- `confirm = true`: passing `confirmed = false` keeps it waiting.
        confirm = not silent,
        confirmed = false,
        session_opts = session.deployer,
        state_root = paths.runs,
        ctx = opts.ctx,
        checks = deps.checks,
      })
      if deploy_awaiting_confirmation(deployed) then
        -- The human gate held: the task stays `merged` and deploy.run has
        -- journaled the wait. That is a successful merge, not a failure.
        return { ok = true, task_id = task_id, pr = pr, merged = merged,
          deploy_awaiting_confirmation = true, deployed = deployed, epic = true }
      end
      if not deployed.ok then
        return {
          ok = false,
          error = "deploy failed: " .. tostring(deployed.error),
          task_id = task_id,
          pr = pr,
          merged = merged,
          deployed = deployed,
          epic = true,
        }
      end
      return { ok = true, task_id = task_id, pr = pr, merged = merged, deployed = deployed, epic = true }
    end

    return { ok = true, task_id = task_id, pr = pr, merged = merged, epic = true }
  end

  -- Typed-failure helpers, defined below the drain they are shared with.
  -- `run_task` already diagnoses the failures it can name (a fetch that never
  -- started), so the locals have to exist before it is defined.
  local recover_module
  local recover_opts
  local describe_failure
  local typed_failure
  local fetch_diagnosis

  -- Exit guard: a turn never hands back a task it was piloting ---------------
  --
  -- A pilot that ends its turn while the task is still in one of these statuses
  -- leaves it with no driver at all: `pipeline.tick` only selects `ready`,
  -- retryable `failed` and `slot_wait` tasks, `mark_stalled` only runs with
  -- `stall = false` from `after_questions`, and a retry refuses a `running`
  -- status. The task, and every dependent waiting on it, freezes silently.
  --
  -- The list is exactly the statuses in which this pilot was the driver. Every
  -- other status is a legitimate hand-back (`pr_open`, `merged`, `deployed`,
  -- `failed`, `abandoned`, `changes_requested`, `stalled`, `ready`): the guard
  -- must then do nothing at all — no note, no field, no dispatch.
  local RESIDUAL_ACTIVE = {
    running = true,
    verifying = true,
    reviewing = true,
    merging = true,
  }

  -- Filled in with `schedule_job` once the drain exists (it is defined further
  -- down, next to the scheduler state). The release arms the drain through it so
  -- the re-dispatch does not depend on the ending turn's completion path.
  local arm_drain

  -- Parse the journal's UTC timestamps (`YYYY-MM-DDTHH:MM:SSZ`) into an epoch
  -- `os.time()` can subtract from. The journal writes UTC (`os.date("!...")`)
  -- but `os.time(table)` reads its fields as *local* time, so the raw value is
  -- off by the host's UTC offset: `os.time()` returns an absolute epoch while
  -- the parsed table is shifted. Correct it with the offset read at that same
  -- instant, exactly as `pipeline.parse_utc` does, so the age is right on any
  -- host zone instead of `95 min ± tz_offset`.
  local function utc_epoch(stamp)
    local year, month, day, hour, minute, second =
      tostring(stamp or ""):match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)")
    if not year then
      return nil
    end
    local as_local = os.time({
      year = tonumber(year), month = tonumber(month), day = tonumber(day),
      hour = tonumber(hour), min = tonumber(minute), sec = tonumber(second),
      isdst = false,
    })
    if not as_local then
      return nil
    end
    -- `os.time` on the UTC breakdown of `as_local`, interpreted as local, is
    -- `as_local - offset`; the difference is the host's offset at that instant.
    local utc = os.date("!*t", as_local)
    local round_trip = os.time({
      year = utc.year, month = utc.month, day = utc.day,
      hour = utc.hour, min = utc.min, sec = utc.sec, isdst = false,
    })
    if not round_trip then
      return nil
    end
    return as_local + os.difftime(as_local, round_trip)
  end

  -- Age of the task's last journal write, in whole minutes: the release note
  -- says how long the task has been sitting there, which is what tells a frozen
  -- task apart from one whose turn just ended.
  local function task_age_minutes(task)
    local stamp = type(task) == "table" and (task.updated_at or task.created_at) or nil
    local then_epoch = utc_epoch(stamp)
    if not then_epoch then
      return nil
    end
    local age = math.floor(os.difftime(os.time(), then_epoch) / 60)
    if age < 0 then
      age = 0
    end
    return age
  end

  -- Release the task this turn drove, then stop.
  --
  -- The release action is the existing dispatch ticket — `slot_wait = true` with
  -- `phase = "implement"`, i.e. a full re-dispatch (verify + implement) from the
  -- last checkpoint — written in ONE append with its note, and the drain armed.
  -- `pipeline.tick` already treats a `slot_wait` task as a candidate whatever
  -- its status and walks it back through `RESUME_PATH`, so `max_parallel` is
  -- obeyed with no change to `pipeline.lua`, and no second pilot is started from
  -- inside a returning turn.
  --
  -- If the journal refuses the ticket, the task is not left untouched either:
  -- it is parked `stalled` (still with `slot_wait`, so the tick picks it up —
  -- a plain `stalled` task is only revived by a human resume) and the same
  -- note/log line carries the cause and the age. The status move uses the legal
  -- transition where an edge exists, otherwise a single `set_fields` write, as
  -- the merge repair already does.
  --
  -- Nothing is reset, removed, cleaned or recreated here: the next dispatch
  -- resumes the same worktree, branch, checkpoints and transcript.
  local function release_pilot_turn(opts, paths, cfg, runner, session, task_id, status, cause, task)
    local st = deps.state
    local now = os.date("!%Y-%m-%dT%H:%M:%SZ")
    local ticket = { slot_wait = true, slot_wait_since = now, phase = "implement" }
    local line = string.format(
      "pilot returned with task %s still in %s: re-dispatching (%s)",
      tostring(task_id), tostring(status), tostring(cause))

    -- Arm the drain like `redrain` does: only in the async path, where the
    -- drain that dispatched this task returned long ago and nothing else would
    -- notice that a task became dispatchable again. In the synchronous path the
    -- drain is still on the stack and re-reads the journal on its next tick.
    local function arm()
      if not deps.async then
        return
      end
      if type(arm_drain) == "function" then
        pcall(arm_drain, opts, paths, cfg, runner, session)
      end
    end

    local parked = nil
    if type(st.append) == "function" then
      parked = st.append(paths.root, {
        { kind = "field", task_id = task_id, fields = ticket },
        { kind = "note", task_id = task_id, text = line },
      })
    elseif type(st.set_fields) == "function" then
      -- A caller-injected state without `append` (a scripted driver) still gets
      -- the ticket; the note then lives in `runtime.log` alone.
      parked = st.set_fields(paths.root, task_id, ticket)
    end

    if parked then
      log(paths, line)
      arm()
      return true
    end

    -- The ticket was refused. Park the task so the existing resume machinery
    -- takes it, with the same cause and the age that proves it is frozen.
    local age = task_age_minutes(task)
    local released = string.format(
      "pilot returned with task %s still in %s: releasing (%s%s)",
      tostring(task_id), tostring(status), tostring(cause),
      age and string.format(", age %d minutes", age) or "")
    local moved = nil
    if status == "running" and type(st.transition) == "function" then
      local called, value = pcall(st.transition, paths.root, task_id, "stalled", {
        phase = "implement",
        fields = { slot_wait = true, slot_wait_since = now },
      })
      if called and value then
        moved = value
      end
    end
    if not moved and type(st.set_fields) == "function" then
      local called, value = pcall(st.set_fields, paths.root, task_id, {
        status = "stalled",
        slot_wait = true,
        slot_wait_since = now,
        phase = "implement",
      })
      if called and value then
        moved = value
      end
    end
    log(paths, released)
    if type(st.append) == "function" then
      pcall(st.append, paths.root, { kind = "note", task_id = task_id, text = released })
    end
    arm()
    return moved ~= nil
  end

  -- The single choke point: every `return` of `run_task_body` passes through
  -- here. It re-reads the projection — never the copy loaded at the start of the
  -- turn — and releases the task only when this pilot was its driver and it is
  -- still in a residual active status. A failure is left to the failure policy
  -- (`apply_failure`, retry accounting, `max_attempts`): this case is not the
  -- task's fault, and a nested re-dispatch would bypass that policy entirely.
  local function exit_guard(opts, paths, cfg, runner, session, task_id, result, drove, cause)
    if not drove or type(result) ~= "table" or result.ok ~= true then
      return result
    end
    local called, loaded = pcall(deps.state.load, paths.root)
    local task = called and type(loaded) == "table" and type(loaded.tasks) == "table"
      and loaded.tasks[task_id] or nil
    if type(task) ~= "table" then
      return result
    end
    local status = tostring(task.status or "unknown")
    if not RESIDUAL_ACTIVE[status] then
      return result
    end
    -- Already parked: the drain is going to re-dispatch it. Writing a second
    -- ticket and a second note would report the same release twice.
    if task.slot_wait then
      return result
    end
    local released = release_pilot_turn(opts, paths, cfg, runner, session,
      task_id, status, cause, task)
    if released then
      result.released = true
      result.released_status = status
    end
    return result
  end

  -- Name the cause in the release note, so the line is a diagnosis and not a
  -- restatement of the status.
  local function release_cause(result)
    if type(result) ~= "table" then
      return "turn ended"
    end
    if result.stale or result.discarded then
      return "stale review verdict"
    end
    if result.skipped then
      return "ownership skip"
    end
    if result.reconciled or result.recovered then
      return "recovered error"
    end
    return "turn ended"
  end

  local function run_task_body(opts, task_id, paths, cfg, runner, session)
    local state = deps.state
    local loaded = state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[task_id]
    if not task then
      return { ok = false, error = "unknown task: " .. tostring(task_id) }
    end

    -- One pilot per task. Another driver — a second dispatch, a late resume, a
    -- review round that outlived its turn — may have moved the task on while
    -- this one was starting. Re-read the journal here, at the entry point, and
    -- abandon quietly: running both would redo the same worktree twice and race
    -- the branch. Nothing was attempted, so the result is not a failure.
    -- An epic is exempt: its dispatch is a merge-and-deploy driver over the same
    -- PR, and a resumed epic legitimately restarts from its merged state.
    local entry_status = tostring(task.status or "unknown")
    if task.kind ~= "epic" and OWNED_STATUSES[entry_status] then
      local reason = "task already owned: status=" .. entry_status
      log(paths, "task " .. tostring(task_id) .. " not dispatched: " .. reason)
      return {
        ok = true,
        skipped = true,
        task_id = task_id,
        status = entry_status,
        reason = reason,
      }
    end

    -- An epic is a different shape of work: one PR, no implementation. The
    -- dispatch lives here so every caller (scheduler, retry, resume) gets the
    -- same behaviour.
    if task.kind == "epic" then
      return run_epic(opts, task_id, paths, cfg, runner, session)
    end

    -- Every base-dependent step below reads this, not cfg.project.base_ref: a
    -- subtask of an epic is cut from, reviewed against, merged into and
    -- diffed against the epic branch.
    local base = M.task_base(task, cfg)
    -- A subtask whose base is not the project base merges into the epic branch
    -- and stops at `merged`: it never deploys, the epic does.
    local epic_subtask = is_non_empty(task.base_ref) and task.base_ref ~= cfg.project.base_ref

    -- One implementation turn plus everything that must hold before a review:
    -- the rebase onto the fresh base, the declared checks and the convergence
    -- diff. A fix round runs exactly the same sequence, with the reviewer's
    -- findings as the prompt's work list, so a review never ends the task
    -- while rounds remain.
    -- Repairs are counted in the chain as well as in the journal: the base can
    -- move more than once while the task is redone, and `task` is the table
    -- loaded at the start of the run, so its counter never moves on its own.
    local repairs = conflict_repairs(task)
    local repair_bound = conflict_retry_bound(cfg)

    -- `conflict` is the facts of the conflict the previous turn left, if any:
    -- the implementer receives the files and hunks it must resolve, as data.
    local function implement_and_verify(feedback, conflict)
      local impl = deps.implement.run({
        task = task,
        repo = paths.repo,
        state = state,
        root = paths.root,
        git = deps.git,
        worktree_root = paths.worktrees,
        tasks_dir = paths.tasks,
        remote = "origin",
        base_ref = base,
        runner = runner,
        session_opts = session.implementer,
        state_root = paths.runs,
        ctx = opts.ctx,
        max_attempts = 1,
        deadline_secs = opts.deadline_secs,
        feedback = feedback,
        conflict = conflict,
        -- The same short bounded replay as the runtime's own git calls, so a
        -- ref lock in prepare/commit/push is retried inside the turn too.
        sleep = git_lock_sleep(opts),
        git_lock_attempts = opts.git_lock_attempts,
        git_lock_delay_ms = opts.git_lock_delay_ms,
      })
      if not impl.ok then
        return nil, impl
      end
      local worktree = impl.ctx.worktree

      -- The base can move while the implementer works (another task merges).
      -- Rebase onto the fresh origin/base before the checks and the converge
      -- diff, so the diff is measured against the base the PR will merge into.
      -- The rebase fetches, so a fix merged into master or into the epic branch
      -- is seen by a task already in flight. A conflict sends the task back to
      -- implementation on the new base.
      local diff_base = "origin/" .. base
      if deps.merge and type(deps.merge.rebase) == "function" then
        local rebased, rebase_err, rebase_diag = retry_git_lock(opts, function()
          local value, err, diag = deps.merge.rebase({
            repo = paths.repo,
            worktree = worktree,
            remote = "origin",
            base = base,
            git = deps.git,
          })
          -- `merge.rebase` folds the git diagnostic into the error string and
          -- reports `{ conflict = ... }` as its third value for every rebase
          -- failure -- a ref lock arrives as `{ conflict = nil }` -- so recover
          -- the cause from the text whenever the table carries none: otherwise
          -- a lock during the rebase would neither be replayed nor named.
          if not value then
            local recovered = git_error_diag(diag, err)
            if recovered then
              -- Keep the conflict marker merge.rebase reports alongside the
              -- cause, so a real conflict still sends the task back to work.
              recovered.conflict = type(diag) == "table" and diag.conflict or nil
              diag = recovered
            end
          end
          return value, err, diag
        end)
        if not rebased then
          -- A rebase diagnostic flags a conflict three ways: `conflict = true`,
          -- `conflict` as the file list, or `conflict_files` alone. They are
          -- the same repairable situation, so none of them may be missed.
          local rebase_conflict = type(rebase_diag) == "table"
            and (rebase_diag.conflict or rebase_diag.conflict_files) or nil
          if rebase_conflict then
            -- The base moved under the branch and the same lines changed.
            -- That is repairable without a human: move the branch back to the
            -- fresh base and redo the work there, with the conflict facts in
            -- the prompt. The bound is the project's; beyond it the conflict is
            -- a real failure and goes to the user.
            local details = conflict_details(rebase_diag, base)
            if repairs < repair_bound
              and type(deps.git.reset_hard) == "function" then
              -- `reset_hard` takes a sha, never a ref: resolve the fresh base
              -- first, or the reset is refused and the repair silently does
              -- nothing.
              local base_sha = type(deps.git.rev_parse) == "function"
                and deps.git.rev_parse(worktree, "origin/" .. base) or nil
              local reset = base_sha and deps.git.reset_hard(worktree, base_sha) or nil
              if reset then
                if base_sha then
                  details.base_sha = details.base_sha or base_sha
                end
                log(paths, "task " .. task_id .. " conflicted with the fresh base on "
                  .. (#details.files > 0 and table.concat(details.files, ", ") or "unknown")
                  .. "; redoing it on the fresh base")
                repairs = repairs + 1
                -- The task is already running: the repair continues the turn,
                -- it is not a failure. Persist the counter and the phase so a
                -- reload keeps both.
                pcall(state.set_fields, paths.root, task_id, {
                  conflict_retried = true,
                  conflict_retries = repairs,
                  phase = "implement",
                })
                journal_conflict(state, paths.root, task_id, details,
                  "rebase conflict (repairable): " .. conflict_note(details))
                -- The reset rewrote the branch: lease the push so the PR shows
                -- the commit the next turn will build on.
                if type(deps.git.push) == "function" then
                  -- A ref lock here is the same transient race as anywhere
                  -- else: replay it instead of leaving the PR on the
                  -- pre-rebase commit.
                  retry_git_lock(opts, function()
                    return deps.git.push(worktree, impl.ctx.branch, { remote = "origin", force = true })
                  end)
                end
                return implement_and_verify(feedback, details)
              end
            end
            local message = conflict_escalation(details)
            return nil, {
              ok = false,
              conflict = true,
              phase = "implement",
              error = message,
              diagnosis = conflict_diagnosis(message),
            }
          end
          -- The rebase never started: it is the fetch that failed. A remote or
          -- credential problem is transient whatever git printed, so the task
          -- is retried instead of being condemned by a generic string.
          return nil, {
            ok = false,
            phase = "verify",
            error = "cannot refresh the base before the checks: " .. tostring(rebase_err),
            -- An exhausted ref lock is contention, not a fetch problem: name
            -- it so the failure policy reports git_lock and its remedy.
            diagnosis = git_lock_diagnosis(rebase_diag) or fetch_diagnosis(rebase_err),
          }
        end
        -- The rebase just fetched the remote and reports the exact ref it
        -- rebased onto: that fresh base is what the convergence diff must be
        -- read against, not the ref resolved before the fetch.
        if type(rebased) == "table" and is_non_empty(rebased.base) then
          diff_base = rebased.base
        end
        -- A rebase rewrites the branch, so the remote still holds the old
        -- commits: push the rewritten branch now, or the PR and the SHA the
        -- reviewer reads would point at two different commits. The push leases
        -- the branch, so a concurrent push is still refused rather than lost.
        if type(deps.git.push) == "function" then
          local pushed, push_err, push_diag = retry_git_lock(opts, function()
            return deps.git.push(worktree, impl.ctx.branch, {
              remote = "origin",
              force = true,
            })
          end)
          if not pushed then
            return nil, {
              ok = false,
              phase = "verify",
              error = "push after rebase failed: " .. tostring(push_err),
              diagnosis = git_lock_diagnosis(push_diag) or fetch_diagnosis(push_err),
            }
          end
        end
      end

      local checks = task.checks or cfg.checks.default
      local timeout_ms = (cfg.checks.timeout_secs or 600) * 1000
      local verified, verify_err = deps.checks.verify({
        checks = checks,
        worktree = worktree,
        timeout_ms = timeout_ms,
        rollback = false,
        -- Scope the checks' XDG_STATE_HOME to this task: parallel tasks must
        -- not share the state their checks write to.
        root = paths.root,
        task_id = task_id,
      })
      -- A red gate is repaired the way the operator described it: the checks are
      -- re-run exactly once in a separate, freshly scoped environment against
      -- the SAME edited tree. A red that was flaky or caused by a concurrent
      -- run goes green on that state, and no model turn is spent on a false
      -- red. The worktree is rolled back to the last checkpoint only once the
      -- red is confirmed, immediately before the implementer is relaunched with
      -- the checks report as feedback: rolling back first would re-run the
      -- checks on the pre-turn tree, silently discard the turn's commit and
      -- mask the real diagnosis. Never a re-run loop, never a model turn on a
      -- transient false red.
      local function rollback_to_checkpoint()
        if type(deps.checks.rollback) ~= "function" then
          return nil
        end
        local ok, rolled = pcall(deps.checks.rollback, {
          git = deps.git,
          state = deps.state,
          root = paths.root,
          task_id = task_id,
          worktree = worktree,
        })
        if not ok or type(rolled) ~= "table" or rolled.ok ~= true then
          return nil
        end
        return rolled
      end
      local function rerun_checks_once()
        if type(deps.checks.verify) ~= "function" or type(verified) ~= "table" then
          return nil
        end
        local isolated = {
          checks = checks,
          worktree = worktree,
          timeout_ms = timeout_ms,
          rollback = false,
          -- The whole point of the alternate root is to scope the checks'
          -- XDG_STATE_HOME away from the other tasks: it must be per task, or
          -- two concurrent re-runs share the very state home they isolate.
          root = fs.joinpath(paths.runs, "checks-rerun", tostring(task_id)),
          task_id = task_id,
        }
        local ok, again = pcall(deps.checks.verify, isolated)
        if not ok or type(again) ~= "table" then
          return nil
        end
        return again
      end
      if not verified or not verified.ok then
        -- The isolated re-run runs against the same (edited) tree that just
        -- failed: only that can tell a genuine flake from a real red.
        local rerun = rerun_checks_once()
        local rerun_ran = type(rerun) == "table"
        local rerun_green = rerun_ran and rerun.ok == true
        -- A red is *confirmed* only when the re-run really ran and stayed red.
        -- A nil re-run (checks.verify raised, or the first verify never
        -- returned a result: a mkdir failure, an invalid check entry, a job
        -- start error) proves nothing about the code, so it must never take
        -- the destructive path: rolling back on it would hard-reset the
        -- branch and discard the implementer's already-committed turn on a
        -- non-check incident. The worktree is left untouched then.
        local rerun_red = rerun_ran and rerun.ok == false
        -- A confirmed red is rolled back to the checkpoint right before the
        -- implementer is relaunched, so the task stays relaunchable from a
        -- clean state. A green re-run keeps the turn's commit: nothing to undo.
        local rolled = nil
        if rerun_red then
          rolled = rollback_to_checkpoint()
        end
        if type(deps.state.append) == "function" then
          local where = type(rolled) == "table" and is_non_empty(rolled.checkpoint)
            and ("rolled back to the checkpoint " .. tostring(rolled.checkpoint))
            or "the checkpoint rollback was not available"
          local text
          if rerun_green then
            text = "checks re-run once in a separate environment against the edited tree: green, the red was a false one (flaky or concurrency), continuing"
          elseif rerun_red then
            text = "checks re-run once in a separate environment against the edited tree: still red, "
              .. where .. ", the implementer is relaunched with the report"
          else
            -- The incident left no red behind and undid nothing: say so, so an
            -- external verifier never reads a silent gap as a clean rollback.
            text = "checks infrastructure error: the isolated re-run returned no verdict, "
              .. "the red is unconfirmed and the worktree was left as committed (no rollback), "
              .. "the task is retried"
          end
          -- `state.append` refuses a note by returning `nil, err` without
          -- raising: the pcall status alone would hide a refused trace.
          local appended_ok, appended, append_err = pcall(deps.state.append, paths.root, {
            kind = "note",
            task_id = task_id,
            text = text,
          })
          if not appended_ok or appended == nil then
            log(paths, "task " .. tostring(task_id)
              .. ": cannot journal the checks re-run verdict: "
              .. tostring(appended_ok and append_err or appended))
          end
        end
        if rerun_green then
          -- The declarative half of the verdict is the report the deploy guard
          -- and the reviewer read: paths.root/checks/<task>.json. The isolated
          -- re-run wrote its own report under its alternate root, so that file
          -- still holds the earlier red payload. Rewrite the canonical one
          -- green here, or the deploy of a task that is in fact green is
          -- refused and the reviewer's evidence contradicts the verdict.
          verified = rerun
          verified.report_path = nil
          if type(deps.checks.write_report) == "function" then
            local canonical = deps.checks.write_report(paths.root, task_id, rerun, {})
            if is_non_empty(canonical) then
              verified.report_path = canonical
            end
          end
          log(paths, "task " .. tostring(task_id)
            .. ": checks were red once, green on an isolated re-run: continuing")
        else
          -- checks.verify writes the report itself and builds an error that
          -- names the written path, the failing command and its output: relay
          -- it verbatim, so the journal and the retry carry the diagnosis
          -- instead of a generic "checks failed". An older checks module (or a
          -- verify that raised before producing a result) has no relayable
          -- error: the runtime writes the report here and builds the
          -- "checks failed" wording the deploy guard and recover.classify know.
          local result = type(verified) == "table" and verified or { ok = false }
          local relayed = is_non_empty(result.error) and result.error or nil
          if not relayed and is_non_empty(verify_err) then
            relayed = verify_err
          end
          if not rerun_ran then
            -- The verdict itself is unavailable: name that, so the retry's
            -- message never claims a red the code was blamed for and the
            -- operator can see the worktree was preserved.
            local note = " (the checks re-run returned no verdict: the red is"
              .. " unconfirmed and the worktree was left as committed, no rollback)"
            relayed = (relayed or "checks failed") .. note
          end
          local report_path, report_err = write_checks_report(paths.root, task_id, result)
          local fields = red_checks_failure("checks failed", result, report_path, report_err, {
            journal = fs.joinpath(paths.root, "state.jsonl"),
            runs = paths.runs and fs.joinpath(paths.runs, task_id) or nil,
          })
          local error_text = relayed
          if is_non_empty(report_path) then
            if error_text then
              error_text = error_text .. "\nread the checks report at " .. report_path
            else
              error_text = fields.error
            end
          elseif not error_text then
            error_text = fields.error
          end
          return nil, {
            ok = false,
            phase = "verify",
            error = error_text,
            checks_report = is_non_empty(report_path) and report_path or nil,
            -- A relayed verdict already carries the command's diagnosis in its
            -- own message; only the generic fallback needs the typed fields.
            diagnosis = (not relayed) and fields.diagnosis or nil,
            impl = impl,
            report_path = is_non_empty(report_path) and report_path or nil,
          }
        end
      end
      -- A checks module from an older caller may not write the report itself:
      -- keep the green write so the deploy guard always finds the file. The real
      -- checks.verify returns report_path, so its own write is not duplicated.
      if type(deps.checks.write_report) == "function"
        and not (type(verified) == "table" and is_non_empty(verified.report_path)) then
        deps.checks.write_report(paths.root, task_id, verified, {})
      end

      -- The worktree is cut from origin/<base>, so the diff must be read
      -- against the same ref, refreshed by the rebase above. The local base
      -- branch is not advanced by a GitHub merge.
      local sheet = deps.implement.read_sheet(paths.root, task, { tasks_dir = paths.tasks })
      local converged = deps.converge.run({
        task = task,
        worktree = worktree,
        base = diff_base,
        git = deps.git,
        root = paths.root,
        tasks_dir = paths.tasks,
        sheet = sheet,
        runner = runner,
        session_opts = session.implementer,
        state_root = paths.runs,
        ctx = opts.ctx,
      })
      if not converged.ok then
        return nil, converged
      end
      -- The review and the merge read their diff against the same fresh base.
      impl.diff_base = diff_base
      return impl
    end

    -- A retry after a review failure already has the findings on the task:
    -- hand them to the implementer instead of asking it to guess again.
    local initial_feedback = nil
    if type(task.review) == "table" and type(task.review.findings) == "table"
      and #task.review.findings > 0 then
      initial_feedback = task.review.findings
    end
    -- A retry after a red check is the same idea: the implementer must fix the
    -- code, not re-run the same red gate blind. The persisted message names the
    -- failing command, its output and the report actually written, so it is a
    -- complete work list. Never a loop of bare re-runs: one implementer turn per
    -- bounded attempt, and only after the isolated re-run confirmed the red.
    if initial_feedback == nil and type(task.failure) == "table"
      and task.failure.cause == "checks_failed" then
      initial_feedback = { {
        severity = "blocking",
        message = tostring(task.failure.message or "the checks are red"),
      } }
    end

    -- A merge conflict is repaired here, not by relaunching the merge: a
    -- relaunch replays the same commit on the same base and hits the same
    -- conflict, which is exactly the loop this replaces. The repair is a real
    -- implementation cycle: the task goes back to `running`/`implement` with
    -- the conflict facts, the implementer resolves and pushes, and the
    -- pipeline (implement -> verify -> review -> merge) runs again. It is
    -- bounded by `merge.max_conflict_retries` and counted in the persisted
    -- `conflict_retries`, so a reload cannot restart the budget.
    local pr
    local approved_sha
    local merged
    local conflict = nil

    while true do
      local impl, impl_err = implement_and_verify(initial_feedback, conflict)
      if not impl then
        return impl_err
      end
      -- The findings belonged to the first attempt; a repair pass carries the
      -- conflict facts instead.
      initial_feedback = nil

      local worktree = impl.ctx.worktree
      local checks = task.checks or cfg.checks.default
      local diff_base = impl.diff_base or ("origin/" .. base)

      state.transition(paths.root, task_id, "verifying", { phase = "verify" })
      state.transition(paths.root, task_id, "reviewing", { phase = "review" })

      -- Two review engines. `model` opens the PR first and runs the bounded
      -- reviewer loop. `no-mistakes` lets the local gate clean, push and open
      -- the PR itself, then merges it: no review/implement loop at all.
      local engine = (cfg.review and cfg.review.engine) or "model"
      local reviewed
      approved_sha = impl.sha

      if engine == "no-mistakes" then
        local nm = deps.no_mistakes
        if type(nm) ~= "table" or type(nm.run) ~= "function" then
          return { ok = false, error = "review.engine is no-mistakes but the module is not loaded" }
        end
        local timeout = (cfg.limits and cfg.limits.timeout_minutes and cfg.limits.timeout_minutes * 60000)
          or 1800000
        -- A cancelled gate run leaves its fix commits in the private
        -- `no-mistakes` mirror while the live branch is reset to the pre-run
        -- head. The next run refuses to reconcile that gap ("at-risk commits
        -- absent from live head"), so bring the live branch up to the mirror
        -- head first: the gate's work is never dropped. Only a fast-forward is
        -- allowed, so a local commit the mirror does not have is never lost.
        if type(deps.git.fetch) == "function" and type(deps.git.rev_parse) == "function"
          and type(deps.git.reset_hard) == "function" then
          pcall(deps.git.fetch, paths.repo, "no-mistakes")
          local mirror = deps.git.rev_parse(worktree, "no-mistakes/" .. impl.ctx.branch)
          local live = type(deps.git.head_sha) == "function" and deps.git.head_sha(worktree) or nil
          if mirror and live and mirror ~= live and type(deps.git.is_ancestor) == "function" then
            local ancestor = deps.git.is_ancestor(worktree, live, mirror)
            if ancestor then
              pcall(deps.git.reset_hard, worktree, mirror)
            end
          end
        end

        local gate, gerr = nm.run({
          worktree = worktree,
          intent = task.intent or task.title,
          base = base,
          bin = cfg.review and cfg.review.no_mistakes_bin,
          timeout_ms = timeout,
          -- Match the CLI's hold to the task timeout, so a gate that is still
          -- fixing is not mistaken for a failed gate.
          wait = string.format("%dm", math.max(10, math.floor(timeout / 60000))),
        })
        if not gate then
          return { ok = false, error = gerr or "no-mistakes could not run" }
        end
        if not gate.ok then
          -- The gate reports; the task fails. It never bounces back to the
          -- implementer, which is the loop this engine exists to remove.
          return { ok = false, error = gate.error, no_mistakes = gate }
        end
        reviewed = { ok = true, approved = true, no_mistakes = gate }
        approved_sha = (deps.git.head_sha and deps.git.head_sha(worktree)) or impl.sha
        -- no-mistakes pushed the branch and opened the PR itself; read it back
        -- and attach it to the task before the merge step.
        local pr_err
        pr, pr_err = deps.git.pr_view(impl.ctx.branch, {
          repo = paths.repo,
          worktree = worktree,
          gh = "gh",
          timeout_ms = 60000,
        })
        if not pr then
          return {
            ok = false,
            error = "no-mistakes passed but its pull request cannot be found: "
              .. tostring(pr_err or "unknown gh error"),
            no_mistakes = gate,
          }
        end
        deps.git.pr_attach(state, paths.root, task_id, pr)
      else
        -- Open the pull request before the review: the reviewer reads the exact
        -- SHA on a real PR, and a human can follow it while the review runs. The
        -- task stays in `reviewing` until the review approves it.
        --
        -- A repair re-enters this path with the PR already open: it is reused,
        -- never recreated. `git.pr_open` attaches to an existing PR (contract),
        -- so the runtime does not even call it a second time — a second PR would
        -- split the review from the merge.
        if not pr then
          local pr_err
          pr, pr_err = deps.git.pr_open(state, paths.root, task_id, {
            repo = paths.repo,
            worktree = worktree,
            base = base,
            head = impl.ctx.branch,
            title = task.title,
            body = "Metronome task " .. task_id,
            gh = "gh",
            attach_only = true,
          })
          if not pr then
            -- `pr_open` already refused to reuse a recorded PR that gh did not
            -- confirm, so this error carries gh's own reason (cause, command,
            -- detail). Keep it: a generic sentence is a blank diagnosis.
            return {
              ok = false,
              error = "cannot open the pull request: "
                .. tostring(pr_err or "unknown gh error"),
            }
          end
        end

        -- A review that asks for changes is not a failure: it is the next round's
        -- work. The loop re-implements with the findings, re-runs the checks and
        -- the convergence diff, then reviews again, up to `review.max_rounds`.
        -- Only an exhausted bound escalates, and only a real error (a dead
        -- reviewer, an invalid answer) ends the task before that.
        -- The review loop forwards only `error` from a failed fix round,
        -- dropping the fix's diagnosis. Keep it here so that a git_lock
        -- exhausted during a fix round still reaches `handle_failure` as
        -- `git_lock` with its remedy, instead of being classified as an
        -- unknown cause.
        local fix_diagnosis
        local function fix(result)
          local findings = type(result) == "table" and result.findings or nil
          -- The round was opened on a task in `reviewing`; by the time its
          -- verdict lands another pilot may have moved the task on. Re-read the
          -- journal before re-implementing: a fix turn on a task that is no
          -- longer ours would be a second pilot.
          local current_state = state.load(paths.root)
          local current = current_state and current_state.tasks
            and current_state.tasks[task_id] or nil
          local status = type(current) == "table" and tostring(current.status or "")
            or "unknown"
          if REVIEW_ROUND_LOST[status] then
            local text = "review fix turn discarded: task no longer reviewing (status="
              .. status .. ")"
            log(paths, "task " .. tostring(task_id) .. ": " .. text)
            if type(state.append) == "function" then
              pcall(state.append, paths.root, { kind = "note", task_id = task_id, text = text })
            end
            return { ok = true, stale = true, discarded = true, status = status }
          end
          local moved, merr = state.transition(paths.root, task_id, "running", { phase = "implement" })
          if not moved then
            if is_illegal_transition(merr) then
              local text = "review fix turn discarded: " .. tostring(merr)
              log(paths, "task " .. tostring(task_id) .. ": " .. text)
              if type(state.append) == "function" then
                pcall(state.append, paths.root, { kind = "note", task_id = task_id, text = text })
              end
              return { ok = true, stale = true, discarded = true, status = status }
            end
            return { ok = false, error = merr or "cannot resume after review" }
          end
          log(paths, string.format("task %s: review round %s requested changes, re-implementing",
            task_id, tostring(result and result.round or "?")))
          local again, err = implement_and_verify(findings)
          if not again then
            fix_diagnosis = type(err) == "table" and err.diagnosis or nil
            return {
              ok = false,
              error = (err and err.error) or "fix failed",
              diagnosis = fix_diagnosis,
              phase = "implement",
            }
          end
          state.transition(paths.root, task_id, "verifying", { phase = "verify" })
          state.transition(paths.root, task_id, "reviewing", { phase = "review" })
          return true
        end

        local review_opts = {
          task = task_id,
          worktree = worktree,
          base = diff_base,
          git = deps.git,
          state = state,
          root = paths.root,
          runner = runner,
          tasks_dir = paths.tasks,
          repo = paths.repo,
          state_root = paths.runs,
          ctx = opts.ctx,
          session_opts = session.reviewer,
          fence = deps.fence,
          max_rounds = (cfg.review and cfg.review.max_rounds) or 3,
          max_diff_lines = (cfg.review and cfg.review.max_diff_lines) or 0,
          -- The severity threshold travels with every round: the code default
          -- (blocking+major) applies when the config does not name one.
          gating_severities = (cfg.review and cfg.review.gating_severities)
            or { "blocking", "major" },
          fix = fix,
        }
        if type(deps.review.loop) == "function" then
          reviewed = deps.review.loop(review_opts)
        else
          reviewed = deps.review.review(review_opts)
        end
        if type(reviewed) == "table" and (reviewed.discarded or reviewed.stale) then
          -- The verdict belonged to a round this task already left. The review
          -- module journaled it as a stale note and dropped it; the run must
          -- not turn that into a task failure. The task itself was already moved
          -- back to `running` by the round's own fix turn (or another pilot), so
          -- this return does not end the story: it goes back through the
          -- wrapper's exit guard, which parks the task for a full re-dispatch
          -- and writes the line that says what happens next.
          local text = "task " .. tostring(task_id)
            .. ": stale review verdict discarded; this round ships nothing"
          log(paths, text)
          return {
            ok = true,
            skipped = true,
            stale = true,
            task_id = task_id,
            pr = pr,
            reason = text,
          }
        end
        if not reviewed.ok or not reviewed.approved then
          local reason = (reviewed and reviewed.error) or "review not approved"
          local typed_cause = nil
          if type(reviewed) == "table" then
            -- review.lua's typed cause is authoritative: `review_invalid` /
            -- transient keeps its contract, and `review_stuck` names the
            -- reviewer/implementer disagreement. A budget escalation has no
            -- cause field; it is typed `review_escalated`, the cause recover
            -- already keys the review budget on.
            typed_cause = reviewed.cause or reviewed.escalation_cause or nil
          end
          if type(reviewed) == "table" and reviewed.escalated then
            -- The escalation carries its evidence: the findings of the last
            -- round (severity, path:line, message) and the reviewed SHA. A
            -- bare "review escalated after N round(s)" is an empty diagnosis
            -- for the human who receives the task.
            if typed_cause == nil then
              typed_cause = "review_escalated"
            end
            reason = string.format("review escalated after %s round(s)",
              tostring(reviewed.round or "?"))
            local details = describe_review_findings(reviewed.findings)
            if details ~= "" then
              reason = reason .. ": " .. details
            end
            if is_non_empty(reviewed.sha) then
              reason = reason .. " at sha " .. tostring(reviewed.sha)
            end
          end
          local failed = { ok = false, error = reason, review = reviewed, pr = pr,
            -- A malformed rebase during the fix turn is named for the failure policy.
            diagnosis = fix_diagnosis }
          -- Propagate the typed contract review.lua hands back: an answer that
          -- stayed malformed after its replay is `review_invalid`/transient, and
          -- the failure handlers must hold the task in `reviewing` rather than
          -- condemn work whose code is committed and whose checks are green.
          -- The same channel carries the typed escalation cause, which the
          -- failure policy persists without letting the text classifier
          -- overwrite it.
          if typed_cause ~= nil then
            failed.cause = typed_cause
            failed.transient = type(reviewed) == "table" and reviewed.transient == true or false
          end
          return failed
        end

        -- The SHA the reviewer approved is the one that ships, not the first
        -- round's: a fix round moved the branch.
        approved_sha = (reviewed and reviewed.sha) or impl.sha
      end

      -- The review passed on the exact SHA: move the task to `pr_open` now.
      state.transition(paths.root, task_id, "pr_open", { phase = "review" })

      -- `auto_merge` is the project's switch. Off means the task stops at
      -- `pr_open` with a PR a human can review and merge; on means the merger
      -- takes it the rest of the way (and redeploys when `auto_deploy` is set).
      if engine ~= "no-mistakes" and not (cfg.merge and cfg.merge.auto_merge) then
        return { ok = true, task_id = task_id, sha = approved_sha, pr = pr, pr_open = true }
      end

      local merge_err, merge_diag
      merged, merge_err, merge_diag = replay_merge(opts, state, task_id, function(merge_state)
        return deps.merge.run({
          task = task_id,
          -- The PR read back by `pr_open` in this run (reused, recreated or
          -- attached after no-mistakes), persisted before it was returned. The
          -- merge never reconstructs a PR supposed from the state loaded at the
          -- beginning of the run.
          pr = type(pr) == "table" and (pr.number or pr.url) or pr,
          worktree = worktree,
          repo = paths.repo,
          git = deps.git,
          state = merge_state,
          root = paths.root,
          remote = "origin",
          base = base,
          checks = deps.checks,
          gh = "gh",
          method = cfg.merge.method,
          verify = cfg.checks.re_run_after_merge ~= false,
          commands = checks,
          -- A subtask merges into an epic branch, which no project suite
          -- describes: only a merge onto the project base is gated by it.
          suite = epic_subtask and {} or (cfg.checks.suite or {}),
          -- A subtask merges into the epic branch, which is not a deployable
          -- base: recording it as deploy-pending would ship work that never
          -- reached the project base.
          deploy_pending = not epic_subtask,
        })
      end)
      if not merged then
        return {
          ok = false,
          error = tostring(merge_err or "merge failed"),
          -- An exhausted ref lock is contention, not a broken task: name it so
          -- the failure policy reports git_lock and its remedy.
          diagnosis = git_lock_diagnosis(merge_diag),
        }
      end
      if merged.ok then
        break
      end

      -- A conflict with the base is repairable without a human: the task goes
      -- back to the implementer on the fresh base with the conflict facts, and
      -- the next turn resolves and pushes. This loop is the repair — the
      -- caller no longer relaunches the merge, which would replay the same
      -- commit on the same base. The bound counts real repairs, comes from the
      -- project's config, and is persisted with the counter.
      --
      -- A conflict may be flagged by `conflict = true`, by `conflict` as the
      -- file list, or by `conflict_files` alone. The detection must not depend
      -- on a single field: any of the three is the same repairable conflict.
      local details = (merged.conflict or merged.conflict_files) and conflict_details(merged, base) or nil
      local repaired = false
      if details and repairs < repair_bound then
        local base_sha = type(deps.git.rev_parse) == "function"
          and deps.git.rev_parse(worktree, "origin/" .. base) or nil
        local reset = base_sha and type(deps.git.reset_hard) == "function"
          and deps.git.reset_hard(worktree, base_sha) or nil
        if reset then
          if base_sha then
            details.base_sha = details.base_sha or base_sha
          end
          log(paths, "task " .. task_id .. " hit a merge conflict on "
            .. (#details.files > 0 and table.concat(details.files, ", ") or "unknown")
            .. "; redoing it on the fresh base")
          repairs = repairs + 1
          -- `merging` has no edge back to `running`: the repair is a
          -- continuation of the turn, not a failure, so status, phase and
          -- counter are written together. A reload then resumes in implement
          -- with the conflict already journalled. The note is written here, not
          -- by `merge.run`: the runtime only announces a repair it has
          -- committed to (the branch is back on the fresh base), so a
          -- "will be redone" note can never coexist with a failure on the same
          -- turn — one conflict, one note, and only when it is true.
          pcall(state.set_fields, paths.root, task_id, {
            status = "running",
            phase = "implement",
            conflict_retried = true,
            conflict_retries = repairs,
          })
          journal_conflict(state, paths.root, task_id, details,
            "merge conflict (repairable): " .. (merged.repair_note or conflict_note(details)))
          -- The branch is back on the fresh base: the PR is the same PR, so the
          -- push leases it and no second PR is opened.
          if type(deps.git.push) == "function" then
            pcall(deps.git.push, worktree, impl.ctx.branch, { remote = "origin", force = true })
          end
          conflict = details
          repaired = true
        end
      end
      if not repaired then
        if details then
          -- Beyond the bound the human gets the means to act — the files, the
          -- base and the exact command — not git's raw "rebase failed".
          local message = conflict_escalation(details)
          journal_conflict(state, paths.root, task_id, details, message)
          return {
            ok = false,
            error = message,
            diagnosis = conflict_diagnosis(message),
            phase = "merge",
            task_id = task_id,
            conflict = true,
            -- The escalation is a conflict failure: carry its files so a caller
            -- reading the result does not have to parse the message.
            conflict_files = (#details.files > 0) and details.files or nil,
          }
        end
        -- A failure must always say why: `recover` turns a blank error into
        -- "no error details", the exact escalation this task removes. If the
        -- step failed without a message, one is synthesised from the base and
        -- the command, and journalled like any other failure.
        if not is_non_empty(merged.error) and not is_non_empty(merged.reason) then
          local facts = conflict_details(merged, base)
          local message = string.format(
            "merge failed without details on %s; command: `%s`",
            tostring(facts.upstream), tostring(facts.command))
          journal_conflict(state, paths.root, task_id, facts, message)
          return {
            ok = false,
            error = message,
            diagnosis = {
              cause = "unknown",
              message = message,
              remedy = "inspect the transcript and the worktree, then retry.",
              transient = false,
              retryable = false,
              remediable = true,
            },
            phase = "merge",
            task_id = task_id,
            merged = merged,
          }
        end
        return merged
      end
    end

    -- A subtask of an epic stops at `merged`: its work is on the epic branch,
    -- not on the project base, so there is nothing to deploy yet. The epic
    -- task owns the single PR to the project base and the deploy that follows.
    if epic_subtask then
      log(paths, "task " .. task_id .. " merged into " .. tostring(base)
        .. "; the epic deploys, not this subtask")
      return {
        ok = true,
        task_id = task_id,
        sha = approved_sha,
        pr = pr,
        merged = merged,
        epic_subtask = true,
      }
    end

    -- The merger redeploys: once the PR is merged and the checks are green on
    -- the merged base, run the deploy plan — unattended only when the project
    -- set `auto_deploy` and `[deploy] confirm = false`. With confirmation on,
    -- the task stays `merged` and the wait is journaled instead.
    if cfg.deploy and cfg.deploy.auto_deploy then
      local silent = deploy_without_prompt(cfg)
      local deployed = deps.deploy.run({
        task = task_id,
        root = paths.root,
        state = state,
        repo = paths.repo,
        plan_path = fs.joinpath(paths.repo, cfg.deploy.plan_file or "deploy.md"),
        runner = runner,
        script = true,
        -- deploy.run asks unless `confirm` is false, so the human gate is
        -- `confirm = true`: passing `confirmed = false` keeps it waiting.
        confirm = not silent,
        confirmed = false,
        session_opts = session.deployer,
        state_root = paths.runs,
        ctx = opts.ctx,
        checks = deps.checks,
      })
      if deploy_awaiting_confirmation(deployed) then
        -- The human gate held: the task stays `merged` and deploy.run has
        -- journaled the wait. That is a successful merge, not a failure.
        return { ok = true, task_id = task_id, sha = approved_sha, pr = pr, merged = merged,
          deploy_awaiting_confirmation = true, deployed = deployed }
      end
      if not deployed.ok then
        return {
          ok = false,
          error = "deploy failed: " .. tostring(deployed.error),
          task_id = task_id,
          pr = pr,
          merged = merged,
          deployed = deployed,
        }
      end
      return { ok = true, task_id = task_id, sha = approved_sha, pr = pr, merged = merged, deployed = deployed }
    end

    return { ok = true, task_id = task_id, sha = approved_sha, pr = pr, merged = merged }
  end

  -- One dispatch of one non-epic task, with the exit guard wrapped around every
  -- exit of the body (normal hand-back, stale verdict, ownership skip, recovered
  -- error): no path can return while the task it drove is still in an active
  -- status. A task another driver already owned when this turn started was not
  -- piloted here, so the guard must not park it on that pilot's behalf.
  local function run_task(opts, task_id, paths, cfg, runner, session)
    local drove = false
    local called, loaded = pcall(deps.state.load, paths.root)
    if called and type(loaded) == "table" and type(loaded.tasks) == "table" then
      local entry = loaded.tasks[task_id]
      if type(entry) == "table" then
        drove = entry.kind == "epic"
          or not OWNED_STATUSES[tostring(entry.status or "unknown")]
      end
    end
    local result = run_task_body(opts, task_id, paths, cfg, runner, session)
    return exit_guard(opts, paths, cfg, runner, session, task_id, result, drove,
      release_cause(result))
  end

  -- Drive every ready task --------------------------------------------------

  -- Build the runner and the per-role session options. The scripted runner is
  -- used by the e2e driver; the real one opens maki subagent sessions with the
  -- ctx that came from the tool call.
  local function prepare(opts, cfg, paths)
    local script, serr = load_script(paths)
    if serr then
      return nil, nil, nil, serr
    end
    local runner
    local session
    if script then
      runner = scripted_runner(script, paths)
      session = {
        qualifier = { system = "", model_spec = "e2e/model", thinking = "low", tools = {} },
        analyst = { system = "", model_spec = "e2e/model", thinking = "low", tools = {} },
        implementer = { system = "", model_spec = "e2e/model", thinking = "low", tools = {} },
        reviewer = { system = "", model_spec = "e2e/model", thinking = "low", tools = {} },
        deployer = { system = "", model_spec = "e2e/model", thinking = "low", tools = {} },
      }
    else
      runner = real_runner(opts)
      session = {}
      for _, role in ipairs({ "qualifier", "analyst", "implementer", "reviewer", "deployer" }) do
        local sopts, oerr = session_opts(cfg, role, paths)
        if not sopts then
          return nil, nil, nil, oerr
        end
        session[role] = sopts
      end
    end
    return runner, session, script
  end

  -- Run `fn` off the caller's turn. `deps.spawn` is the test seam; in maki a
  -- background task is what lets submit return before qualification ends.
  local function spawn(fn)
    if type(deps.spawn) == "function" then
      return deps.spawn(fn)
    end
    -- `maki.async.spawn` lives as long as the plugin; `maki.async.run` is tied
    -- to the caller's task and is cancelled when the tool handler returns, so
    -- the role session it opened dies at once. Use spawn.
    if maki.async and type(maki.async.spawn) == "function" then
      return maki.async.spawn(fn)
    end
    if maki.async and type(maki.async.run) == "function" then
      return maki.async.run(fn)
    end
    return fn()
  end

  -- Epoch milliseconds for the drain watchdog. The host clock is the default,
  -- `deps.now` is the injectable seam: a test can move time forward instead of
  -- sleeping, and every age the watchdog compares comes from this one clock.
  local function now_ms()
    if type(deps.now) == "function" then
      local called, value = pcall(deps.now)
      value = called and tonumber(value) or nil
      if value then
        return value
      end
    end
    return os.time() * 1000
  end

  -- Run `fn` after `ms` milliseconds, off the caller's turn. The host seam is
  -- `deps.defer` (tests), then `maki.defer_fn`; nil means no timer is available
  -- and the caller falls back to an immediate, still bounded, action.
  later = function(fn, ms)
    local defer = type(deps.defer) == "function" and deps.defer
      or (type(maki.defer_fn) == "function" and maki.defer_fn)
      or nil
    if not defer then
      return nil
    end
    local ok, handle = pcall(defer, fn, ms)
    if not ok then
      return nil
    end
    return handle or true
  end

  -- The watchdog timer path. `deps.defer_watchdog` is the dedicated seam: a
  -- test that counts retry backoffs in `deps.defer` must not see the watchdog's
  -- timer entries, and a test that owns the watchdog timer fires it by hand.
  -- Without it the host timer (`maki.defer_fn`) is used, so the watchdog is one
  -- one-shot host timer in production either way. It deliberately does not fall
  -- through to `deps.defer`: that queue belongs to retry backoffs, and a drain
  -- pass must never be mistaken for one of them.
  local function watchdog_defer(fn, ms)
    if type(deps.defer_watchdog) == "function" then
      local called, handle = pcall(deps.defer_watchdog, fn, ms)
      if not called then
        return nil
      end
      return handle or true
    end
    if type(maki.defer_fn) ~= "function" then
      return nil
    end
    local ok, handle = pcall(maki.defer_fn, fn, ms)
    if not ok then
      return nil
    end
    return handle or true
  end

  -- The typed failure policy: classify, record and decide. `deps.recover` is
  -- the seam; the module is loaded once when the wiring leaves it out, so a
  -- caller that only injects the pipeline modules still gets typed failures.
  local cached_recover
  recover_module = function()
    if type(deps.recover) == "table" then
      return deps.recover
    end
    if cached_recover ~= nil then
      return cached_recover or nil
    end
    local ok, mod = pcall(require, "metronome.recover")
    if ok and type(mod) == "table" then
      cached_recover = mod
      return mod
    end
    cached_recover = false
    return nil
  end

  -- The retry bounds for this project: the optional `[recover]` section first,
  -- recover's defaults otherwise. `auto_retry = false` keeps the escalation to
  -- a human even for an automatic cause, for a project that does not want the
  -- scheduler spending a budget on a durably broken environment.
  --
  -- The one recovery policy the scheduler runs: every cause but the terminal
  -- ones is retried with a backoff while its budget is not spent (a red check, a
  -- conflict and an unknown included — their retry re-runs the step that repairs
  -- them), and only a spent budget escalates, with the cause, the remedy and the
  -- attempts/max count. There is no other variant, so the options carry no
  -- "unified" flag: `recover.decide` and `recover.policy` are the same decision.
  recover_opts = function(cfg)
    local section = type(cfg) == "table" and type(cfg.recover) == "table" and cfg.recover or nil
    local out = {}
    if section then
      out.max_attempts = tonumber(section.max_attempts)
      out.backoff_base_secs = tonumber(section.backoff_base_secs)
      out.backoff_max_secs = tonumber(section.backoff_max_secs)
      out.factor = tonumber(section.factor)
      out.auto_retry = section.auto_retry ~= false
    else
      out.auto_retry = true
    end
    return out
  end

  -- A single bounded line, so a git message with newlines or a runaway
  -- transcript excerpt never bloats the persisted reason, the journal or the
  -- status projection. Mirrors `recover.one_line` for the fallback path below.
  local function one_line(value, max)
    local text = tostring(value or ""):gsub("%s+", " ")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    max = tonumber(max) or 160
    if #text > max then
      text = text:sub(1, max) .. "…"
    end
    return text
  end

  -- `recover.describe` caps its message and remedy at 160 chars each, and a
  -- deep state root can push a report path past that bound. The journaled
  -- reason is what a human opens later, so when the rendered line lost the
  -- path, append it whole: a reason that cites a clipped path is a dead end,
  -- the very defect this report exists to remove.
  --
  -- The path travels beside the failure, never inside it: the persisted
  -- `failure` object is pinned to the schema's eight keys (see FAILURE_KEYS in
  -- state.lua and schemas/task.schema.json), and `set_fields` writes it
  -- verbatim, so a `checks_report` key stored there would poison the state the
  -- project's own validator replays.
  local function reason_with_report(line, failure, report)
    report = is_non_empty(report) and report
      or (type(failure) == "table" and failure.checks_report or nil)
    if is_non_empty(report) and not line:find(report, 1, true) then
      line = line .. " — report: " .. report
    end
    return line
  end

  -- One line that names the cause, the remedy and what happens next, so a log
  -- line or a notification is actionable without reading the transcript.
  -- `recover.describe` is the authority: it normalises the message and bounds
  -- it. The local formatting only runs when that module is not wired.
  --
  -- `report` is the checks report the failure cites, when it wrote one. It is
  -- passed beside the record rather than stored on it: the record is persisted
  -- into a schema that knows no such key.
  describe_failure = function(failure, decision, report)
    failure = type(failure) == "table" and failure or {}
    decision = type(decision) == "table" and decision or {}
    local recover = recover_module()
    if recover and type(recover.describe) == "function" then
      local ok, line = pcall(recover.describe, failure)
      if ok and type(line) == "string" and line ~= "" then
        -- `describe` recomputes the decision with the module's defaults; the
        -- runtime's decision may differ (project bounds, `auto_retry = false`),
        -- so name what will really happen when the two disagree.
        if type(decision.action) == "string" then
          local eff_ok, eff = pcall(function()
            return recover.policy(failure)
          end)
          if eff_ok and type(eff) == "table" and eff.action ~= decision.action then
            local effective = decision.action == "auto_retry"
              and "automatic retry" or decision.action
            line = line .. " — effective: " .. effective
          end
        end
        return reason_with_report(line, failure, report)
      end
    end
    local action
    if decision.action == "auto_retry" then
      action = string.format("automatic retry in %ds", tonumber(decision.delay_secs) or 0)
    elseif decision.action == "none" then
      action = "redo the step, nothing was lost"
    else
      action = "human intervention required"
    end
    local message = one_line(failure.message, 160)
    if message == "" then
      message = "(no message)"
    end
    local remedy = one_line(failure.remedy, 160)
    if remedy == "" then
      remedy = "inspect the transcript"
    end
    return reason_with_report(string.format("%s: %s — remedy: %s — %s (attempt %s/%s)",
      tostring(failure.cause or "unknown"),
      message,
      remedy,
      action,
      tostring(failure.attempts or 0),
      tostring(decision.max_attempts or "?")), failure, report)
  end

  -- A step may hand back its own diagnosis: a fetch failure is a network or
  -- credentials problem whatever git printed, and a red gate is a code problem.
  -- That diagnosis wins over the textual classification, while the record keeps
  -- the attempt accounting and the backoff deadline the policy computed.
  typed_failure = function(failure, diagnosis, opts)
    if type(failure) ~= "table" or type(diagnosis) ~= "table" then
      return failure
    end
    failure.cause = diagnosis.cause or failure.cause
    failure.message = diagnosis.message or failure.message
    failure.remedy = diagnosis.remedy or failure.remedy
    -- A diagnosis may cite an artefact the failure wrote (the checks report),
    -- but the record must stay inside the schema's closed failure key set: it
    -- is persisted verbatim by `set_fields` in the `already_failed` branch, and
    -- a `checks_report` key there is rejected by the project's state validator.
    -- The path already travels in `message` and `remedy`, and `handle_failure`
    -- reads it off the diagnosis to append it to the journaled reason.
    failure.transient = diagnosis.transient == true
    failure.retryable = diagnosis.retryable == true
    failure.remediable = diagnosis.remediable ~= false
    local recover = recover_module()
    local at = tonumber(failure.at) or os.time()
    -- A cause the unified policy retries gets its backoff deadline: a transient
    -- one, and a repairable one (a red check, a conflict, an unknown) whose
    -- retry re-runs the step that repairs it. A terminal cause schedules
    -- nothing — only a human can unblock it.
    local automatic = failure.transient
      or (recover and type(recover.automatic) == "function"
        and recover.automatic(failure.cause))
    if automatic then
      local backoff = recover and type(recover.backoff_secs) == "function"
        and recover.backoff_secs(failure.attempts, opts) or 0
      failure.next_retry_at = at + backoff
    else
      failure.next_retry_at = at
    end
    return failure
  end

  -- A rebase that fails before it starts is a fetch failure. Whatever git
  -- printed, the cause is the remote or the credentials, which a retry or a
  -- login can fix: classify it, and fall back to `network`/transient rather
  -- than a generic permanent string.
  fetch_diagnosis = function(err)
    local recover = recover_module()
    local diagnosis = recover and type(recover.classify) == "function"
      and recover.classify(err) or nil
    if type(diagnosis) == "table" then
      local cause = diagnosis.cause
      if cause == "network" or cause == "auth" or cause == "timeout"
        or cause == "killed" or cause == "quota" or cause == "session_dead"
        or cause == "binary_missing" then
        return diagnosis
      end
    end
    return {
      cause = "network",
      message = "cannot fetch the base from origin: " .. tostring(err or "no output"),
      remedy = "check the network, the remote and the credentials (gh auth status), then retry.",
      transient = true,
      retryable = true,
      remediable = true,
    }
  end

  -- Git ref-lock contention. Fetch is single-flight inside this process, but two
  -- maki processes on the same clone can still lose the same `<ref>.lock` race.
  -- A `git_lock` is a transient loss, not a broken task: replay the failed git
  -- operation (never the model session) with a short bounded backoff before the
  -- task is marked failed. The sleep seam keeps tests from waiting.
  local GIT_LOCK_ATTEMPTS = 3
  local GIT_LOCK_DELAY_MS = 200

  function git_lock_sleep(opts)
    if type(opts) == "table" and type(opts.sleep) == "function" then
      return opts.sleep
    end
    if type(deps.sleep) == "function" then
      return deps.sleep
    end
    local async = maki.async
    if type(async) == "table" and type(async.sleep) == "function" then
      return async.sleep
    end
    return function() end
  end

  -- Seed the PRNG once per process so two maki instances that collide do not
  -- start from the same state and replay their backoff in lockstep. `os.time`
  -- has one-second resolution and `os.clock` starts near zero, so mix in the
  -- address of a fresh table -- a per-process source (ASLR) -- for desync.
  local function seed_git_lock_random()
    if maki.__git_lock_random_seeded then
      return
    end
    maki.__git_lock_random_seeded = true
    local seed = os.time() + math.floor((os.clock and os.clock() or 0) * 1000)
    local addr = tostring({}):match("0x(%x+)")
    if addr then
      seed = seed + tonumber(addr, 16)
    end
    math.randomseed(seed % 2147483647)
  end

  local function git_lock_backoff_ms(opts)
    local base = tonumber(type(opts) == "table" and opts.git_lock_delay_ms)
      or GIT_LOCK_DELAY_MS
    if base < 0 then
      base = 0
    end
    seed_git_lock_random()
    local jitter = base > 0 and (math.random() * base) or 0
    return math.floor(base + jitter)
  end

  -- Replay `fn` while it fails with `git_lock`. `fn` returns `(value, err,
  -- diag)`; anything else is reported at once, so a permanent cause is never
  -- repeated.
  function retry_git_lock(opts, fn)
    local attempts = math.floor(
      tonumber(type(opts) == "table" and opts.git_lock_attempts) or GIT_LOCK_ATTEMPTS)
    if attempts < 1 then
      attempts = 1
    end
    local sleep = git_lock_sleep(opts)
    local value, err, diag
    for attempt = 1, attempts do
      value, err, diag = fn()
      if value then
        return value, err, diag
      end
      if type(diag) ~= "table" or diag.cause ~= "git_lock" then
        return value, err, diag
      end
      if attempt < attempts then
        sleep(git_lock_backoff_ms(opts))
      end
    end
    return value, err, diag
  end

  -- A git diagnostic uses `hint` where the failure policy reads `remedy`.
  function git_lock_diagnosis(diag)
    if type(diag) ~= "table" or diag.cause ~= "git_lock" then
      return nil
    end
    return {
      cause = "git_lock",
      message = diag.message or "another git process holds the ref lock",
      remedy = diag.remedy or diag.hint
        or "retry in a moment: the ref lock is transient",
      transient = true,
      retryable = true,
      remediable = true,
    }
  end

  -- Ref-lock contention named in a raw git error string. `merge.rebase` returns
  -- only `(nil, err)` when its internal fetch fails -- it drops the diagnostic
  -- third value -- so the caller cannot branch on `diag.cause`. The lock
  -- patterns live in `git.classify`; reuse it on a synthetic result so the two
  -- can never disagree: a new lock message added there is recognized here too.
  function git_lock_error_diag(err)
    if type(err) ~= "string" then
      return nil
    end
    local classify = deps.git and deps.git.classify
    if type(classify) ~= "function" then
      return nil
    end
    -- `what` is irrelevant to the lock branch: classify checks the ref-lock
    -- messages before any per-command branch.
    local diag = classify("fetch", { stderr = err })
    if type(diag) ~= "table" or diag.cause ~= "git_lock" then
      return nil
    end
    return {
      cause = "git_lock",
      message = diag.message or "another git process holds the ref lock (cannot lock ref)",
      remedy = diag.hint or diag.remedy
        or "retry in a moment: the ref lock is transient and the same command succeeds once it clears",
      transient = true,
      retryable = true,
      remediable = true,
    }
  end

  -- The typed diagnosis of a failed git step. Its own diagnostic is
  -- authoritative when it carries a `cause`; when it does not -- `merge.rebase`
  -- reports `{ conflict = ... }` for every rebase failure and drops the cause
  -- -- recover a ref lock from the error text, which is where `git.describe`
  -- puts it. Returns nil for a failure nobody named, so the textual policy
  -- still classifies it.
  function git_error_diag(diag, err)
    if type(diag) == "table" and diag.cause ~= nil then
      local lock = git_lock_diagnosis(diag)
      if lock then
        return lock
      end
      return {
        cause = diag.cause,
        message = diag.message or tostring(err or "the git step failed"),
        remedy = diag.remedy or diag.hint or "inspect the git error and retry.",
        transient = diag.transient == true,
        retryable = diag.retryable == true,
        remediable = diag.remediable ~= false,
      }
    end
    return git_lock_error_diag(err)
  end

  -- `merge.run` moves the task to `failed` itself when one of its git steps
  -- fails. During the bounded replay that would end the task on the first ref
  -- lock -- the next attempt would be refused with "cannot merge from failed"
  -- -- so the replay hands it a view of the state that reports the `failed`
  -- transition as done without moving the task: the caller decides once, after
  -- the attempts, and `handle_failure` records the typed reason.
  local function replayed_state(state, task_id)
    if type(state) ~= "table" or type(state.transition) ~= "function" then
      return state
    end
    local view = setmetatable({}, { __index = state })
    view.transition = function(root, id, status, extra)
      if status == "failed" and tostring(id) == tostring(task_id) then
        local loaded = type(state.load) == "function" and state.load(root) or nil
        local current = type(loaded) == "table" and type(loaded.tasks) == "table"
          and loaded.tasks[id] or nil
        return { id = id, status = current and current.status or "merging" }
      end
      return state.transition(root, id, status, extra)
    end
    return view
  end

  -- Run one merge (`deps.merge.run`), replaying a ref lock and naming it when
  -- the attempts are spent. `merge.run` reports a git failure as
  -- `{ ok = false, error = <string> }` with no diagnosis and folds the cause
  -- into the text, so a lock is recognized there and replayed as such. Returns
  -- `(merged)`, `(nil, err, diag)` when the caller must fail the task.
  function replay_merge(opts, state, task_id, run)
    local view = replayed_state(state, task_id)
    local merged, merge_err, merge_diag = retry_git_lock(opts, function()
      local value, err = with_merge_gate(function()
        return run(view)
      end)
      if not value then
        return nil, err, git_error_diag(nil, err)
      end
      if value.ok == false then
        local lock = git_error_diag(nil, value.error)
        if lock then
          return nil, value.error, lock
        end
      end
      return value
    end)
    if not merged then
      return nil, merge_err, merge_diag
    end
    return merged
  end

  -- Only an explicit stop or abandon closes a task's PR: both transition the
  -- task to `abandoned`, which is the sole status whose PR and branch cleanup
  -- belongs to the pipeline. A failure never reaches this — a failed task is
  -- retryable, so it keeps its open PR and branch for `metronome_retry`.
  local function close_open_pr(paths, task_id)
    local loaded = deps.state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[task_id]
    local pr = task and task.pr
    if type(pr) ~= "table" or pr.state ~= "open" then
      return false
    end
    if type(deps.git.pr_close) ~= "function" then
      return false
    end
    local ok = pcall(deps.git.pr_close, pr.number or pr.url, { gh = "gh" })
    if ok then
      pcall(deps.state.set_fields, paths.root, task_id, { pr = { number = pr.number, url = pr.url, state = "closed" } })
    end
    return ok
  end

  -- Scheduler state. Declared here, before `after_questions`, so the drain and
  -- a task finishing in its own spawn share the same upvalues.
  --
  -- `scheduler_running` is the exclusion flag, but it is never a bare boolean:
  -- `scheduler_pass_since` carries the epoch-ms start of the pass that owns it,
  -- so an abandoned pass has a computable age and the watchdog can reclaim it.
  -- `scheduler_claim` is the token of the current claim: a pass that was
  -- reclaimed while it was suspended sees a different token and stands down
  -- instead of running beside its replacement.
  local scheduler_running = false
  local scheduler_pass_since = nil
  local scheduler_claim = nil
  local scheduler_executing = false
  local scheduler_last_pass_at = now_ms()
  local scheduler_dirty = false
  local scheduler_job = nil
  local scheduler_extra = {}

  -- Drain watchdog bounds. The guard delay itself is `quality.drain_guard_minutes`
  -- (config); these are the internal, bounded fallbacks and backoff caps, so a
  -- missing or invalid config never makes the watchdog fail.
  local DRAIN_GUARD_FALLBACK_MINUTES = 5
  local DRAIN_GUARD_BACKOFF_CAP = 8
  local DRAIN_RECOVERY_MAX = 3
  local watchdog_armed = false
  local watchdog_handle = nil
  local watchdog_fires = 0
  local drain_recoveries = {}

  -- One handle per task in flight. Stopping a task means cancelling its spawn,
  -- not only moving its status: the session it opened has to die too.
  local task_handles = {}

  -- Filled in with the drain helpers below. A task dispatched by the scheduler
  -- runs through exactly the same failure policy as a retry or a resume, so the
  -- scheduler only needs the runner here, not a second copy of the policy.
  local run_and_handle
  local schedule_retry

  -- A task finished, a retry or a resume job completed: a slot may have freed
  -- a dependent or moved a task on, so trigger another drain. Only in the async
  -- path, where the current drain returned long ago; setting the flag in the
  -- synchronous path would make its drain loop forever. Shared by
  -- `dispatch_one` and `run_pending`'s extra jobs so a successful retry never
  -- leaves the workflow stopped.
  local function redrain()
    if deps.async then
      scheduler_dirty = true
      spawn(function()
        pcall(runtime.run_pending)
      end)
    end
  end

  -- A quarantined task must leave quarantine without a new submit: the gate
  -- re-analyses every `qualifying` sheet (cheaply, through its fingerprint
  -- cache) but `after_questions` only runs when the scheduler is dirty, and
  -- once the rest of the queue has drained nothing dirties it any more. So a
  -- pass that leaves quarantine behind arms one more pass later, with a bounded
  -- backoff so a permanently blocked sheet costs a gate pass every few minutes
  -- instead of a spin. The timer is a one-shot host callback, not a coroutine
  -- suspended for the life of the plugin.
  local QUARANTINE_REPOLL_MS = 30000
  local QUARANTINE_REPOLL_MAX_MS = 300000
  local quarantine_passes = 0
  local quarantine_repoll_armed = false

  -- Does any task still carry a non-empty quarantine? Read errors are treated
  -- as "nothing to re-poll": a state that cannot be loaded must not arm a timer
  -- that would fail the same way forever.
  local function has_quarantined_tasks(paths)
    local called, loaded = pcall(deps.state.load, paths.root)
    if not called or type(loaded) ~= "table" or type(loaded.tasks) ~= "table" then
      return false
    end
    for _, task in pairs(loaded.tasks) do
      if type(task) == "table" and type(task.quarantine) == "table"
        and next(task.quarantine) ~= nil then
        return true
      end
    end
    return false
  end

  -- Arm the next re-analysis pass. Only the async path needs it: the scripted
  -- e2e path is synchronous and driven by its own drain.
  local function arm_quarantine_pass()
    if not deps.async or quarantine_repoll_armed then
      return
    end
    local delay = math.min(QUARANTINE_REPOLL_MS * (2 ^ quarantine_passes), QUARANTINE_REPOLL_MAX_MS)
    if quarantine_passes < 8 then
      quarantine_passes = quarantine_passes + 1
    end
    local armed = later(function()
      quarantine_repoll_armed = false
      scheduler_dirty = true
      pcall(runtime.run_pending)
    end, delay)
    if armed ~= nil then
      quarantine_repoll_armed = true
    end
  end

  -- Quarantine the tasks an analysis-gate failure names, or the whole analysed
  -- batch when it names none. The gate is not the only way a task is set aside:
  -- a gate that raises, or reports an error/blocked verdict, must still isolate
  -- the offending sheets and leave the rest of the queue free to drain. The
  -- returned ids are the ones actually marked, so the caller can log and report
  -- them without a second read of the journal.
  local function isolate_gate_failure(paths, gate, message)
    -- This branch exists to survive a broken analysis. A state that cannot be
    -- read must not raise out of it either: the caller still has to drain.
    local called, loaded = pcall(deps.state.load, paths.root)
    if not called then
      return {}
    end
    local all = type(loaded) == "table" and type(loaded.tasks) == "table" and loaded.tasks or {}
    local batch, in_batch = {}, {}
    for id, task in pairs(all) do
      if type(task) == "table" and task.status == "qualifying" then
        id = tostring(id)
        batch[#batch + 1] = id
        in_batch[id] = true
      end
    end
    table.sort(batch)
    if #batch == 0 then
      return {}
    end

    local named, seen = {}, {}
    local function name(id)
      id = tostring(id)
      if in_batch[id] and not seen[id] then
        seen[id] = true
        named[#named + 1] = id
      end
    end
    if type(gate) == "table" then
      if type(gate.quarantined) == "table" then
        for _, id in ipairs(gate.quarantined) do
          name(id)
        end
      end
      for _, finding in ipairs(type(gate.findings) == "table" and gate.findings or {}) do
        if type(finding) == "table" and type(finding.tasks) == "table" then
          for _, id in ipairs(finding.tasks) do
            name(id)
          end
        end
      end
    end
    if #named == 0 and message ~= "" then
      -- An unattributable failure: the raw message may still name a task.
      for _, id in ipairs(batch) do
        if message:find(id, 1, true) then
          name(id)
        end
      end
    end
    local targets = #named > 0 and named or batch

    local rule = "analysis_gate_error"
    local quarantined = {}
    for _, id in ipairs(targets) do
      local payload = {
        reason = "analysis_gate_error",
        rules = { rule },
        findings = {
          { severity = "blocking", rule = rule,
            message = message ~= "" and message or "analysis gate failed" },
        },
        since = os.time(),
      }
      local ok, wrote = pcall(deps.state.set_fields, paths.root, id, { quarantine = payload })
      if ok and wrote then
        quarantined[#quarantined + 1] = id
      end
    end
    return quarantined
  end

  -- Slots ------------------------------------------------------------------

  -- The statuses that hold a slot. Mirrors `pipeline.ACTIVE`; it is only a
  -- fallback for a caller that injected a pipeline module without `slots()`.
  local ACTIVE_STATUSES = {
    running = true,
    verifying = true,
    reviewing = true,
    merging = true,
    deploying = true,
  }

  -- The statuses `pipeline.resume` can walk back to `running`. Mirrors its
  -- local `RESUME_PHASE`; only a fallback for the compare-and-set the resume
  -- does before parking a task, so a task that reached a status the resume
  -- cannot revive (`merged`, `queued`, ...) is never parked from it.
  local RESUME_STATUSES = {
    running = true,
    stalled = true,
    verifying = true,
    reviewing = true,
    merging = true,
    deploying = true,
    failed = true,
  }

  -- The requeue reason written when no slot is missing: the task is handed
  -- back to the queue because a retry or a resume must not start it on its own
  -- authority, not because the pipeline is full.
  local REQUEUE_FOR_DISPATCH = "requeued for dispatch"

  -- The project's cap, read exactly like the drain reads it, so a retry, a
  -- resume, the status view and `pipeline.tick` all charge the same budget.
  local function max_parallel_of(cfg)
    local value = tonumber(type(cfg) == "table" and cfg.project and cfg.project.max_parallel)
      or tonumber(type(cfg) == "table" and cfg.max_parallel) or 1
    if value < 1 then
      value = 1
    end
    return value
  end

  -- One wording for "no free slot", shared with `pipeline` so a tick skip, a
  -- retry requeue and a resume requeue all say the same thing.
  local function wait_slot_reason()
    local text = type(deps.pipeline) == "table" and deps.pipeline.WAIT_SLOT or nil
    if is_non_empty(text) then
      return text
    end
    return "waiting for a free slot"
  end

  -- Normalise a projection to a list, for the fallback accounting below.
  local function task_list(tasks)
    local list = {}
    if type(tasks) ~= "table" then
      return list
    end
    if tasks[1] ~= nil then
      for _, task in ipairs(tasks) do
        if type(task) == "table" and type(task.id) == "string" then
          list[#list + 1] = task
        end
      end
      return list
    end
    local ids = {}
    for id, task in pairs(tasks) do
      if type(task) == "table" and type(task.id) == "string" then
        ids[#ids + 1] = id
      end
    end
    table.sort(ids)
    for _, id in ipairs(ids) do
      list[#list + 1] = tasks[id]
    end
    return list
  end

  -- The slot accounting a retry, a resume and the status view all use, so none
  -- of them can read a different budget from the one `tick` enforces.
  -- `exclude` names one task left out of the count: a task whose pilot has not
  -- noticed yet must not be charged twice against the same budget.
  local function slot_counts(tasks, max_parallel, exclude)
    local pipeline = type(deps.pipeline) == "table" and deps.pipeline or nil
    if pipeline and type(pipeline.slots) == "function" then
      local called, in_flight, cap, free = pcall(pipeline.slots, tasks, {
        max_parallel = max_parallel,
        exclude = exclude,
      })
      if called and tonumber(cap) then
        return tonumber(in_flight) or 0, tonumber(cap), tonumber(free) or 0
      end
    end
    local cap = tonumber(max_parallel) or 1
    if cap < 1 then
      cap = 1
    end
    local in_flight = 0
    for _, task in ipairs(task_list(tasks)) do
      -- Mirror `pipeline.slots`: a parked `slot_wait` task holds no slot, even
      -- when its original status is an active one.
      if ACTIVE_STATUSES[task.status] and not task.slot_wait
        and (exclude == nil or task.id ~= exclude) then
        in_flight = in_flight + 1
      end
    end
    local free = cap - in_flight
    if free < 0 then
      free = 0
    end
    return in_flight, cap, free
  end

  -- Persist a slot wait: `slot_wait = true`, its timestamp, and the named
  -- reason in the journal. The task keeps its status and phase — a slot wait is
  -- not a failure and never touches `failure_reason`. The field and the note
  -- land in one append, so a reader never sees the flag without its reason.
  --
  -- A caller-injected state without `append` (tests, a scripted driver) still
  -- gets the field through `set_fields`; the reason then lives in the returned
  -- result and the status view rather than the journal.
  local function mark_slot_wait(paths, task_id, reason, now)
    now = now or os.date("!%Y-%m-%dT%H:%M:%SZ")
    if type(deps.state.append) == "function" then
      local ok, err = deps.state.append(paths.root, {
        {
          kind = "field",
          task_id = task_id,
          fields = { slot_wait = true, slot_wait_since = now },
        },
        { kind = "note", task_id = task_id, text = reason },
      })
      if not ok then
        return nil, err
      end
      return true
    end
    if type(deps.state.set_fields) == "function" then
      local ok, err = deps.state.set_fields(paths.root, task_id, {
        slot_wait = true,
        slot_wait_since = now,
      })
      if not ok then
        return nil, err
      end
      return true
    end
    return nil, "the state module cannot persist a slot wait"
  end

  -- Drain watchdog ------------------------------------------------------------
  --
  -- A drain pass is a coroutine spawned by the host. If the host kills it
  -- (turn end, agent reload, a kill) while it holds `scheduler_running`, the
  -- queue freezes for good: `run_pending` returns at the flag forever and no
  -- line explains it. The watchdog makes that state recoverable with a single
  -- one-shot deferred timer. It never loops and never suspends a coroutine: it
  -- is re-armed only by a fire that had work to examine, and it stops arming
  -- entirely once the queue is empty.

  -- The guard delay in milliseconds. `quality.drain_guard_minutes` is the
  -- setting; a missing or invalid value falls back to the bounded constant, so
  -- the watchdog can never fail because of the config.
  local function drain_guard_ms(cfg)
    local quality = type(cfg) == "table" and type(cfg.quality) == "table" and cfg.quality or nil
    local minutes = quality and tonumber(quality.drain_guard_minutes) or nil
    if not minutes or minutes < 1 then
      minutes = DRAIN_GUARD_FALLBACK_MINUTES
    end
    return minutes * 60 * 1000
  end

  -- Is there work the drain owes a pass for? `scheduler_dirty` and a non-empty
  -- extra queue are direct; otherwise an active task idle past `stall_minutes`
  -- is work too, because a dead drain leaves it `running` with no pilot.
  local function drain_has_work(job)
    if scheduler_dirty or #scheduler_extra > 0 then
      return true
    end
    if type(job) ~= "table" or type(job.paths) ~= "table" then
      return false
    end
    local cfg = type(job.cfg) == "table" and job.cfg or {}
    local quality = type(cfg.quality) == "table" and cfg.quality or {}
    local stall_minutes = tonumber(quality.stall_minutes) or 20
    if type(deps.pipeline) ~= "table" or type(deps.pipeline.stall) ~= "function" then
      return false
    end
    local called, loaded = pcall(deps.state.load, job.paths.root)
    if not called or type(loaded) ~= "table" or type(loaded.tasks) ~= "table" then
      return false
    end
    local stalled_ok, stale = pcall(deps.pipeline.stall, loaded.tasks, {
      stall_minutes = stall_minutes,
      now = math.floor(now_ms() / 1000),
    })
    return stalled_ok and type(stale) == "table" and #stale > 0
  end

  local function disarm_watchdog()
    if watchdog_handle ~= nil and type(watchdog_handle) == "table"
      and type(watchdog_handle.cancel) == "function" then
      pcall(watchdog_handle.cancel, watchdog_handle)
    end
    watchdog_handle = nil
    watchdog_armed = false
  end

  local on_watchdog

  -- Arm one one-shot watchdog. `force` arms it even though a pass is in flight,
  -- which is what a pass does when it takes the flag: its own timer is the only
  -- thing that can recover it if the host kills the coroutine before it clears
  -- the flag. Without `force`, a fresh pass in flight already owns recovery and
  -- no second timer is armed.
  local function arm_watchdog(force)
    local job = scheduler_job
    if type(job) ~= "table" or watchdog_armed then
      return
    end
    if not drain_has_work(job) then
      return
    end
    if scheduler_running and scheduler_pass_since ~= nil and not force then
      return
    end
    local guard = drain_guard_ms(job.cfg)
    -- Minimum interval plus bounded backoff: never a hot loop, never an
    -- unbounded delay.
    local factor = 2 ^ math.min(watchdog_fires, 3)
    local delay = math.min(guard * factor, guard * DRAIN_GUARD_BACKOFF_CAP)
    local handle = watchdog_defer(function()
      on_watchdog(job)
    end, delay)
    if handle ~= nil then
      watchdog_armed = true
      watchdog_handle = handle
    end
  end

  -- The state `mark_stalled` sees, with every task that still has a live spawn
  -- handle filtered out. A stale verdict is never decided on a bare liveness
  -- timer: a model turn legitimately outlives `stall_minutes`, and marking a
  -- task whose pilot is still working would create a second pilot for one
  -- worktree.
  local function pilotless_state()
    return {
      load = function(root)
        local loaded = deps.state.load(root)
        if type(loaded) ~= "table" then
          return loaded
        end
        local tasks = {}
        for id, task in pairs(loaded.tasks or {}) do
          if task_handles[id] == nil then
            tasks[id] = task
          end
        end
        return { tasks = tasks }
      end,
      transition = deps.state.transition,
      set_fields = deps.state.set_fields,
    }
  end

  -- The checkpoint head a task carries, or nil. Compared across recovery
  -- attempts to prove the pipeline made progress between two freezes: only the
  -- pipeline appends a checkpoint, so a new head is a signal it produced.
  local function checkpoint_head(task)
    local checkpoints = type(task) == "table" and task.checkpoints or nil
    if type(checkpoints) ~= "table" then
      return nil
    end
    local head = checkpoints[#checkpoints]
    if type(head) == "table" then
      head = head.sha
    end
    return head
  end

  -- Did the task progress since its last recovery? Only signals the pipeline
  -- itself produces count: a new checkpoint head, or a status that left the
  -- parked state the recovery put it in. `updated_at` alone is NOT proof —
  -- `mark_stalled` and `mark_slot_wait` write the journal and bump it, so the
  -- first pass after a recovery would otherwise reset the budget for free.
  local function recovery_progressed(record, task)
    if type(record) ~= "table" then
      return true
    end
    if type(task) ~= "table" then
      return false
    end
    if checkpoint_head(task) ~= record.checkpoint then
      return true
    end
    -- The record keeps the status the previous recovery parked the task in
    -- (`stalled` for a `running` task, its own status otherwise). A pre-mark
    -- status that differs means the pipeline moved the task on: real progress.
    if record.status ~= nil and task.status ~= record.status then
      return true
    end
    return false
  end

  -- The statuses at which a failed recovery is not worth a new episode: the
  -- record is purged rather than kept for the whole session.
  local TERMINAL_FOR_RECOVERY = {
    merged = true, deployed = true, failed = true, abandoned = true,
  }

  -- A recovery that cannot requeue a task must never be silent: write a line in
  -- `runtime.log` AND a journal note that names the task and the reason. The
  -- note goes through `deps.state.append`; a caller-injected state without it
  -- (tests, a scripted driver) still gets a field through `set_fields`.
  local function report_recovery_failure(job, id, message)
    log(job.paths, message)
    if type(deps.state.append) == "function" then
      local ok = deps.state.append(job.paths.root, {
        { kind = "note", task_id = id, text = message },
      })
      if ok then
        return true
      end
    end
    if type(deps.state.set_fields) == "function" then
      local called = pcall(deps.state.set_fields, job.paths.root, id,
        { watchdog_note = message })
      if called then
        return true
      end
    end
    return false
  end

  -- Tasks left `running` with no pilot (a reclaimed drain, or a drain that
  -- stopped passing) must be repaired, not only logged. Mark them `stalled`
  -- through the existing detector over the projection minus every live handle,
  -- then hand them back to the drain exactly like `metronome_retry` does (a
  -- persisted slot wait), with a bounded per-episode retry budget so a durably
  -- broken environment does not loop. Both watchdog branches call this one
  -- function: there is no second copy of the recovery.
  local function recover_stalled(job)
    local cfg = type(job.cfg) == "table" and job.cfg or {}
    local quality = type(cfg.quality) == "table" and cfg.quality or {}
    local stall_minutes = tonumber(quality.stall_minutes) or 20

    -- Read the projection before `mark_stalled` rewrites it: progress between
    -- two freezes is decided on the status the pipeline last left, not on the
    -- status the recovery is about to write.
    local loaded_ok, loaded = pcall(deps.state.load, job.paths.root)
    local current = loaded_ok and type(loaded) == "table"
      and type(loaded.tasks) == "table" and loaded.tasks or {}
    for id in pairs(drain_recoveries) do
      local task = current[id]
      if type(task) == "table" and TERMINAL_FOR_RECOVERY[task.status] then
        drain_recoveries[id] = nil
      end
    end

    local called, applied = pcall(deps.pipeline.mark_stalled, pilotless_state(), job.paths.root, {
      stall_minutes = stall_minutes,
      now = math.floor(now_ms() / 1000),
      apply = true,
    })
    if not called or type(applied) ~= "table" then
      log(job.paths, "reclaimed drain could not run stall detection: " .. tostring(applied))
      return
    end
    for _, item in ipairs(applied) do
      local id = type(item) == "table" and item.id or nil
      if id and task_handles[id] == nil then
        if item.error ~= nil then
          report_recovery_failure(job, id, string.format(
            "task %s: could not be marked stalled by the watchdog: %s",
            tostring(id), tostring(item.error)))
        else
          local task = type(current[id]) == "table" and current[id] or nil
          -- The status the recovery parks the task in: `running` moves to
          -- `stalled`; the other active statuses keep theirs and are only
          -- flagged suspect.
          local parked_status = nil
          if task then
            parked_status = task.status == "running" and "stalled" or task.status
          end
          local record = type(drain_recoveries[id]) == "table" and drain_recoveries[id] or nil
          local count
          if record and not recovery_progressed(record, task) then
            count = (record.count or 0) + 1
          else
            count = 1
          end
          drain_recoveries[id] = {
            count = count,
            at = os.time(),
            checkpoint = checkpoint_head(task),
            status = parked_status,
          }
          if count > DRAIN_RECOVERY_MAX then
            -- Budget spent: never requeue again, but never stay silent either.
            report_recovery_failure(job, id, string.format(
              "task %s: stalled by a reclaimed drain, retry budget spent (%d)",
              tostring(id), DRAIN_RECOVERY_MAX))
          else
            local message = string.format(
              "task %s: stalled by a reclaimed drain (idle %ss), requeued for dispatch",
              tostring(id), tostring(item.idle_secs or "?"))
            local marked, merr = mark_slot_wait(job.paths, id, message)
            if marked then
              log(job.paths, message)
            else
              report_recovery_failure(job, id, string.format(
                "task %s: stalled by a reclaimed drain, but the slot wait could not be persisted: %s",
                tostring(id), tostring(merr)))
            end
          end
        end
      end
    end
  end

  -- One watchdog fire. It never dispatches: it either reclaims a stale flag and
  -- re-launches exactly one drain, logs that work waits with no pass, or stands
  -- down on a fresh pass or an empty queue.
  on_watchdog = function(job)
    watchdog_armed = false
    watchdog_handle = nil
    if watchdog_fires < 8 then
      watchdog_fires = watchdog_fires + 1
    end
    local now = now_ms()
    local guard = drain_guard_ms(job.cfg)
    if scheduler_running and scheduler_pass_since ~= nil then
      local age = now - scheduler_pass_since
      if age >= guard and drain_has_work(job) then
        log(job.paths, string.format("stale drain reclaimed after %ds",
          math.floor(age / 1000)))
        -- Release the flag before anything else, so the pass below can claim it.
        scheduler_running = false
        scheduler_pass_since = nil
        scheduler_claim = nil
        scheduler_executing = false
        recover_stalled(job)
        -- The drain stays the single dispatch authority: the watchdog only
        -- restarts it, it never starts a task itself.
        runtime.run_pending()
        return
      end
      -- A fresh pass in flight: its own timer still guards it.
      arm_watchdog(true)
      return
    end
    if drain_has_work(job) then
      local since = scheduler_last_pass_at or now
      local idle = now - since
      if idle >= guard then
        log(job.paths, string.format("work pending, no drain pass for %ds",
          math.floor(idle / 1000)))
        -- The work may be `running` tasks that lost their pilot: a normal tick
        -- never selects a `running` task, so a pass alone would dispatch
        -- nothing and leave them orphans for ever. Apply the same bounded
        -- recovery as the stale-flag branch, then relaunch the single drain.
        recover_stalled(job)
        -- `run_pending` only runs `after_questions` for a dirty queue: the
        -- recovered slot waits are fresh work the relaunched drain must pick
        -- up now, not on a later submit.
        scheduler_dirty = true
        runtime.run_pending()
        return
      end
      arm_watchdog(true)
    end
    -- Empty queue, or a pass ran within the guard: arm nothing, do not spin.
  end

  -- Why a task is not running, in words a human can act on. Computed from the
  -- live projection, never persisted: the journal keeps the reason in a note
  -- and this view recomputes it, so the status stays truthful after a reload.
  -- An unmet dependency is named first — it would hold the task even with an
  -- empty pipeline — then the slot wait. A task carrying the persisted
  -- `slot_wait` flag is waiting by construction, whatever its status; a plain
  -- `ready` task waits only when the cap leaves it no slot. Returns the reason
  -- and, for a slot wait, its structure.
  local function wait_reason_of(task, projection, max_parallel)
    if type(task) ~= "table" or (not task.slot_wait and task.status ~= "ready") then
      return nil, nil
    end
    local pipeline = type(deps.pipeline) == "table" and deps.pipeline or nil
    if pipeline and type(pipeline.dependencies_met) == "function" then
      local called, met, why = pcall(pipeline.dependencies_met, task, projection, {
        max_parallel = max_parallel,
        recover = recover_module(),
      })
      if called and met == false and is_non_empty(why) then
        return why, nil
      end
    end
    local in_flight, cap, free = slot_counts(projection, max_parallel, task.id)
    -- A free slot means the drain can dispatch the task right away. A
    -- `slot_wait` flag set while a slot is available is a hand-off to that
    -- drain, not a wait — reporting it as `0 in flight, max_parallel 1` would
    -- contradict itself. The journal still keeps the exact reason ("requeued
    -- for dispatch"); the status only names a wait when the cap is actually
    -- full, which is when a human wonders why nothing started.
    if free > 0 then
      return nil, nil
    end
    local reason = wait_slot_reason()
    return string.format("%s (%d in flight, max_parallel %d)", reason, in_flight, cap), {
      reason = reason,
      in_flight = in_flight,
      max_parallel = cap,
    }
  end

  -- The part of a run that follows qualification: the analysis gate, the
  -- scheduler loop and the optional deploy. `submit` reaches it after applying
  -- the qualified tasks; `answer` reaches it after the pending questions are
  -- answered, so answering resumes the pipeline instead of leaving the tasks
  -- stuck in `qualifying` forever.
  --
  -- A blocking finding never stops this function. The gate quarantines its
  -- tasks and every pass still drains whatever is ready; a gate that raises or
  -- reports an error/blocked verdict is caught, its tasks are quarantined and
  -- the drain runs anyway. Every quarantine is logged with its named rules, so
  -- a freeze is never silent.
  local function after_questions(opts, paths, cfg, runner, session)
    local gate_called, gate, gerr = pcall(deps.analyze.gate, deps.state, paths.root, {
      tasks_dir = paths.tasks,
      repo = paths.repo,
      ref = "origin/" .. tostring(cfg.project.base_ref),
      git = deps.git,
    })
    if not gate_called then
      gerr = gate
      gate = nil
    end

    local quarantined = {}
    local findings = type(gate) == "table" and type(gate.findings) == "table"
      and gate.findings or {}
    if not gate_called or type(gate) ~= "table" or gate.ok ~= true then
      local message = tostring(gerr
        or (type(gate) == "table" and (gate.error or gate.verdict))
        or "analysis gate failed")
      -- The isolation work itself must never raise out of the recovery branch:
      -- a state or journal that fails here would escape `after_questions` and
      -- skip the drain, which is the opposite of the contract.
      local isolated, marked = pcall(isolate_gate_failure, paths, gate, message)
      if not isolated then
        log(paths, "analysis gate failure could not be isolated: " .. tostring(marked))
        marked = {}
      end
      quarantined = marked or {}
      -- Log the ids *and* the rule actually stored in their quarantine, so the
      -- error path is as readable as the blocked one.
      local parts = {}
      for _, id in ipairs(quarantined) do
        parts[#parts + 1] = tostring(id) .. " (analysis_gate_error)"
      end
      log(paths, "analysis gate failed (" .. message .. "); quarantined "
        .. (#parts > 0 and table.concat(parts, "; ") or "none")
        .. "; draining ready tasks anyway")
    elseif type(gate.quarantined) == "table" and #gate.quarantined > 0 then
      local blocked = type(gate.blocked) == "table" and gate.blocked or {}
      local parts = {}
      for _, raw_id in ipairs(gate.quarantined) do
        local id = tostring(raw_id)
        quarantined[#quarantined + 1] = id
        local info = blocked[id]
        local rules = type(info) == "table" and type(info.rules) == "table" and info.rules or {}
        local label
        if #rules > 0 then
          label = table.concat(rules, ", ")
        elseif type(info) == "table" and info.reason ~= nil then
          label = tostring(info.reason)
        else
          label = "analysis_blocked"
        end
        parts[#parts + 1] = id .. " (" .. label .. ")"
      end
      log(paths, "analysis quarantined " .. table.concat(parts, "; "))
    end

    local results = {}
    local deployed = false
    local awaiting_confirmation = false

    -- `max_parallel` is the project's cap, not a hardcoded one: a queue of
    -- independent asks must not take one full pipeline each, end to end. Read
    -- through the shared helper so a retry or a resume counts the same budget.
    local max_parallel = max_parallel_of(cfg)

    -- Each selected task runs in its own plugin-lifetime spawn. A batch held
    -- by `async.join` lives in the drain's scope, and maki kills the live jobs
    -- of a scope when it ends: the sessions died mid-review. A spawn outlives
    -- the drain, and a finished task re-triggers the drain to refill the slots.
    --
    -- No task ever runs on the scheduler's turn: `dispatch_one` only spawns.
    -- That is what makes the drain unblockable — a slow, stuck or crashing task
    -- leaves the loop free to start the next one.
    local function dispatch_one(task)
      local handle = spawn(function()
        -- `run_and_handle` already guards the failure policy; this guard also
        -- covers anything it returns or raises outside it, so `results` and
        -- `task_handles` are always settled and the re-drain always fires.
        local called, result = pcall(
          run_and_handle, opts, paths, cfg, runner, session, task.id)
        if not called then
          result = { ok = false, error = tostring(result) }
          log(paths, "task " .. tostring(task.id)
            .. " crashed the drain: " .. tostring(result.error))
        end
        results[#results + 1] = result
        task_handles[task.id] = nil
        redrain()
      end)
      if handle ~= nil then
        task_handles[task.id] = handle
      end
    end

    -- `schedule_retry` is the single authority for automatic retries: it owns
    -- the attempt streak and the `auto_retry` opt-out, neither of which the
    -- tick's `retry_ready` can see. If the tick also picked a failed task, the
    -- backoff timer and this drain could dispatch the same worktree twice, and
    -- the tick would use its own default bound instead of the project's. A zero
    -- bound makes `retry_ready` select nothing; the drain only starts `ready`
    -- tasks here, and a failed task is resumed by its own scheduled job.
    for _ = 1, 32 do
      local tick = deps.pipeline.tick({
        state = deps.state,
        root = paths.root,
        max_parallel = max_parallel,
        stall = false,
        apply = true,
        dispatch = dispatch_one,
        max_attempts = 0,
        recover = recover_module(),
      })
      if not tick.ok then
        return { ok = false, error = tick.error, results = results,
          quarantined = quarantined, findings = findings }
      end
      if #tick.started == 0 then
        break
      end
    end

    -- An async drain returns while its tasks are still running: the pending
    -- check and the final deploy belong to the synchronous path (the scripted
    -- e2e driver), where every task has already finished by now.
    if deps.async then
      return { ok = true, results = results, background = true,
        quarantined = quarantined, findings = findings }
    end

    local loaded = deps.state.load(paths.root)
    local last = nil
    local pending = {}
    for _, task in pairs(loaded and loaded.tasks or {}) do
      if task.status == "merged" then
        -- Only a task that merged into the project base is deployable here. A
        -- subtask merged into an epic branch waits for the epic.
        if M.task_base(task, cfg) == cfg.project.base_ref then
          last = task
        end
      elseif task.status ~= "deployed" and task.status ~= "abandoned"
        and not (type(task.quarantine) == "table" and next(task.quarantine) ~= nil) then
        -- A quarantined task stays `qualifying` on purpose: a blocking finding
        -- parks it without stopping the workflow, so it is not an unfinished
        -- task for the scripted drain.
        pending[#pending + 1] = task.id
      end
    end
    if #pending > 0 then
      return {
        ok = false,
        error = "tasks did not finish: " .. table.concat(pending, ", "),
        results = results,
        quarantined = quarantined,
        findings = findings,
      }
    end
    if last then
      local silent = deploy_without_prompt(cfg)
      local deployed_result = deps.deploy.run({
        task = last.id,
        root = paths.root,
        state = deps.state,
        repo = paths.repo,
        plan_path = fs.joinpath(paths.repo, cfg.deploy.plan_file or "deploy.md"),
        runner = runner,
        script = true,
        -- deploy.run asks unless `confirm` is false, so the human gate is
        -- `confirm = true`: passing `confirmed = false` keeps it waiting.
        confirm = not silent,
        confirmed = false,
        session_opts = session.deployer,
        state_root = paths.runs,
        ctx = opts.ctx,
        checks = deps.checks,
      })
      deployed = deployed_result.ok or false
      if deploy_awaiting_confirmation(deployed_result) then
        -- `[deploy] confirm = true`: nothing failed, the deploy is simply
        -- waiting for a human and the task is left `merged` by deploy.run.
        awaiting_confirmation = true
      end
      results[#results + 1] = deployed_result
    end

    return { ok = true, results = results, deployed = deployed,
      awaiting_confirmation = awaiting_confirmation,
      quarantined = quarantined, findings = findings }
  end

  -- Background scheduler -----------------------------------------------------
  --
  -- The pipeline must not block the chat: a submit returns as soon as the
  -- tasks are qualified. A top-level spawn loop (started by init.lua) polls
  -- `has_pending` and calls `run_pending`, so role sessions are opened from a
  -- true background task, not from a tool handler or an autocmd callback.
  local function ctx_session_id(ctx)
    if ctx == nil then
      return nil
    end
    -- A LuaCtx is userdata: index it through the method, never as a field.
    local ok, sid = pcall(function()
      return ctx:session_id()
    end)
    pcall(function()
      maki.log.info("metronome ctx_session_id ok=" .. tostring(ok)
        .. " sid=" .. tostring(sid))
    end)
    if ok and type(sid) == "string" and sid ~= "" then
      return sid
    end
    ok, sid = pcall(function()
      return ctx.session_id
    end)
    if ok and type(sid) == "string" and sid ~= "" then
      return sid
    end
    return nil
  end

  local function background_ctx(ctx)
    if type(ctx) == "table" then
      -- Already a background context (`{ session = sid }`) or a caller-built
      -- table (tests): keep it, never swap in whatever session is focused when
      -- the scheduler drains the queue.
      return ctx
    end
    local sid = ctx_session_id(ctx)
    if not sid and maki.session and type(maki.session.current) == "function" then
      local ok, current = pcall(maki.session.current)
      if ok then
        sid = current
      end
    end
    if type(sid) == "string" and sid ~= "" then
      return { session = sid }
    end
    pcall(function()
      maki.log.info("metronome background_ctx in=" .. type(ctx) .. " sid=nil")
    end)
    return ctx
  end

  -- A background qualification cannot block on a tool result, so it pushes the
  -- questions back into the chat: the agent relays them with the native
  -- `question` tool and answers through `metronome_answer`.
  -- The instruction the agent receives when a round is waiting: ask it with
  -- the native `question` tool, then hand the answers back. The panel and the
  -- background qualifier use the same text, so a question looks the same
  -- wherever it comes from.
  local function questions_prompt(questions)
    local lines = {
      "Metronome a qualifié une intention et a besoin de réponses.",
      "Utilise l'outil `question` pour poser ces questions à l'utilisateur, puis appelle `metronome_answer` avec les réponses (la clé est entre parenthèses).",
    }
    for _, question in ipairs(questions) do
      lines[#lines + 1] = string.format("- (%s) %s", tostring(question.id), tostring(question.text))
    end
    return table.concat(lines, "\n")
  end

  local function ask_in_chat(ctx, questions)
    if not (maki.session and type(maki.session.prompt) == "function") then
      return false
    end
    local sid = type(ctx) == "table" and ctx.session or ctx_session_id(ctx)
    local ok, sent = pcall(maki.session.prompt, questions_prompt(questions), { session = sid })
    return ok and sent ~= nil
  end

  -- A failure must reach the user, not only runtime.log: a task that fails
  -- while the user is away would otherwise sit in `failed` forever with nobody
  -- told. `notify` with `wake = true` starts a turn when the chat is idle; the
  -- prompt is the fallback when notify is unavailable.
  local function notify_failure(ctx, task_id, reason)
    local sid = type(ctx) == "table" and ctx.session or ctx_session_id(ctx)
    if not sid then
      return false
    end
    local text = string.format(
      "Metronome: task %s failed: %s. The worktree, branch, checkpoints and transcript are intact. Call metronome_status for the detail, then metronome_retry (or /reload) to resume it.",
      tostring(task_id), tostring(reason or "unknown error"))
    if maki.session and type(maki.session.notify) == "function" then
      local ok, sent = pcall(maki.session.notify, text, { session = sid, wake = true })
      if ok and sent then
        return true
      end
    end
    if maki.session and type(maki.session.prompt) == "function" then
      local ok, sent = pcall(maki.session.prompt, text, { session = sid })
      return ok and sent ~= nil
    end
    return false
  end

  local function schedule_job(opts, paths, cfg, runner, session)
    scheduler_job = {
      opts = opts,
      paths = paths,
      cfg = cfg,
      runner = runner,
      session = session,
    }
    scheduler_dirty = true
    -- Spawn a drain task only when there is work, and let it end when the
    -- queue is empty. A perpetual `sleep` loop keeps a coroutine suspended for
    -- the whole life of the plugin, and maki/GC can panic on that state
    -- ("Luau VM is suspended while GC is running"). A one-shot task per burst
    -- of work has no idle suspended coroutine.
    if not scheduler_running then
      -- Claim the pass here, with its start timestamp, *before* spawning the
      -- drain: if the host kills the spawned coroutine before `run_pending`
      -- even starts, the flag still carries the claim and the watchdog can
      -- reclaim it. The token lets a reclaimed pass stand down if it ever
      -- resumes.
      local token = {}
      scheduler_claim = token
      scheduler_running = true
      scheduler_pass_since = now_ms()
      arm_watchdog(true)
      spawn(function()
        pcall(runtime.run_pending, token)
      end)
    else
      -- A pass is already claimed. Leave it alone while it is fresh; if it is
      -- already past the guard, make sure a watchdog is armed so this new work
      -- cannot wait forever behind a dead flag.
      local stale = scheduler_pass_since ~= nil
        and (now_ms() - scheduler_pass_since) >= drain_guard_ms(cfg)
      arm_watchdog(stale)
    end
  end

  -- The exit guard's release arms the drain through this. Assigned here, after
  -- the drain exists, so `run_task` (defined above) can reach it without calling
  -- `run_task` again from inside a returning turn.
  arm_drain = schedule_job

  -- Failure policy -----------------------------------------------------------

  -- Attempts already spent on each task's current failure streak. The journal
  -- zeroes `failure.attempts` when a task moves back to `running` (a human
  -- retry must get a fresh budget), so an automatic retry has to remember its
  -- own count across that move: without it the bound would never be reached and
  -- a transient failure would loop forever.
  retry_attempts = {}

  -- The failure text the result itself carries. A result with no `error` is not
  -- a task without a cause: a conflict names its files, base and command, an
  -- escalated review names its rounds, and the last journaled note names what
  -- the step was doing. Build the message from that, in that order, so a failure
  -- is never journaled as a mute "no error details".
  --
  -- Returns nil when the result really carries nothing: that is a defect of the
  -- runtime (see `handle_failure`), not a failure of the task.
  local function synthesize_failure(result, task, phase)
    result = type(result) == "table" and result or {}
    phase = is_non_empty(phase) and phase or "unknown phase"

    local function text(value)
      if type(value) ~= "string" then
        return nil
      end
      local line = one_line(value, 300)
      return line ~= "" and line or nil
    end

    local failure = type(result.failure) == "table" and result.failure or nil
    local direct = text(result.error) or text(result.reason)
      or text(failure and failure.message)
    if direct then
      return direct
    end

    -- The conflict facts, in the shape the journal note already uses: the files
    -- the branch could not replay, the base it was replayed on and the command.
    local files = result.conflict_files or result.conflict
    if type(files) == "table" then
      local names = {}
      for _, name in ipairs(files) do
        names[#names + 1] = tostring(name)
      end
      files = table.concat(names, ", ")
    end
    if is_non_empty(files) then
      local base = is_non_empty(result.conflict_base) and result.conflict_base
        or (is_non_empty(result.base) and result.base
        or ("origin/" .. tostring(is_non_empty(result.base_ref) and result.base_ref or "main")))
      local command = is_non_empty(result.rebase_command) and result.rebase_command
        or (is_non_empty(result.command) and result.command or ("git rebase " .. base))
      return string.format("conflict in phase %s: files %s, base %s, command %s",
        phase, files, base, command)
    end

    if result.escalated then
      local review = type(result.review) == "table" and result.review or nil
      local round = tonumber(review and review.round) or tonumber(result.round)
      return string.format("review escalated after %s round(s)",
        round and tostring(round) or "?")
    end

    -- Nothing typed: the last journaled note is what the step was doing when it
    -- gave up, and it is more informative than any generic string.
    local notes = type(task) == "table" and task.notes or nil
    if type(notes) == "table" then
      for i = #notes, 1, -1 do
        local note = text(notes[i])
        if note then
          return note
        end
      end
    end
    return nil
  end

  -- A malformed review is a format defect, not a verdict. `review.lua` already
  -- replayed the turn once with the exact defect; when the answer is still
  -- invalid it hands back `cause = "review_invalid", transient = true`. Marking
  -- the task failed there would destroy work whose code is committed and whose
  -- checks are green, so every failure handler (`dispatch_one`, `retry`,
  -- `resume`) holds the task in its active status instead: no `failed`
  -- transition, no PR closed, and the branch, worktree, transcript and
  -- checkpoints stay exactly where the review found them. The task is resumed
  -- from its checkpoint, not replayed from scratch.
  local function held_review_invalid(result)
    return type(result) == "table"
      and result.cause == "review_invalid"
      and result.transient == true
  end

  -- Persist a typed failure and decide what happens next. Nothing is
  -- destroyed: the worktree, the branch, the checkpoints and the run directory
  -- stay exactly where the failure found them, and the pull request is left
  -- open so a retry resumes the same work instead of redoing it from scratch.
  --
  -- A transient cause is retried without waking a human: `schedule_retry`
  -- enqueues a spawn after the policy's backoff, bounded by `max_attempts`.
  -- Only a cause a retry cannot fix (auth, an unknown cause, a conflict, red
  -- checks, an exhausted budget) escalates, with a text that names both the
  -- cause and the remedy.
  local function handle_failure(opts, paths, cfg, runner, session, task_id, err, result)
    local recover = recover_module()
    local loaded = deps.state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[task_id]
    local prior = task and task.failure
    local phase = (type(result) == "table" and result.phase)
      or (type(prior) == "table" and prior.phase)
      or (task and task.phase)
      or "implement"
    local diagnosis = type(result) == "table" and result.diagnosis or nil

    -- `err` is only usable when it is text: `run_and_handle` falls back to the
    -- result table itself, and `tostring` on it yields "table: 0x…", which would
    -- be journaled as the reason. Synthesize from the result instead.
    local raw = type(err) == "string" and one_line(err, 300) or ""
    local message = raw ~= "" and raw or synthesize_failure(result, task, phase)
    local empty_failure = message == nil
    if empty_failure then
      -- A result nothing can be said about is a runtime defect, and the journal
      -- must say so: a silent task failure hides the bug that produced it.
      message = "runtime returned an empty failure in phase " .. tostring(phase)
      local defect = "runtime defect: " .. message
      log(paths, "task " .. tostring(task_id) .. ": " .. defect)
      if type(deps.state.append) == "function" then
        pcall(deps.state.append, paths.root, {
          kind = "note",
          task_id = task_id,
          text = defect,
        })
      end
    end

    -- A transition the journal refused inside the runtime is a defect in the
    -- runtime's sequencing, not a fault of the task: another pilot already moved
    -- the task on. Failing the task for it would condemn work that is very
    -- likely in progress elsewhere. Journal it as a note, leave the status and
    -- the failure fields alone, and hand the caller a non-failing result.
    if is_illegal_transition(raw) then
      local text = "illegal transition reconciled: " .. raw
      log(paths, "task " .. tostring(task_id) .. ": " .. text)
      if type(deps.state.append) == "function" then
        pcall(deps.state.append, paths.root, {
          kind = "note",
          task_id = task_id,
          text = text,
        })
      end
      return {
        ok = true,
        reconciled = true,
        reason = message,
        phase = phase,
        decision = { action = "none", delay_secs = 0, max_attempts = 1, phase = phase },
      }
    end

    -- The context the classifier needs to describe an empty error: the phase,
    -- the task and the status it was in, the reason the result already carries
    -- (the synthesized message otherwise) and the last journaled note. Without
    -- it, a typed classifier can only answer "no error details".
    local result_reason = type(result) == "table" and result.reason or nil
    local notes = type(task) == "table" and type(task.notes) == "table" and task.notes or nil
    local last_note = notes and notes[#notes] or nil

    -- An invalid review never transitions the task to failed: the record is
    -- persisted for the journal, the status is left untouched and nothing is
    -- cleaned up, so the task resumes from its checkpoint.
    if held_review_invalid(result) then
      -- The persisted record stays inside the schema's closed failure key set
      -- (schemas/task.schema.json): `set_fields` writes a raw `field` event that
      -- the journal replays verbatim, so an extra key would poison the state.
      local held = {
        cause = "review_invalid",
        message = message:gsub("%s+", " "):sub(1, 300),
        remedy = "the review answer stayed malformed after its replay; the task is kept in reviewing, resume it from its checkpoint.",
        transient = true,
        attempts = (tonumber(type(prior) == "table" and prior.attempts) or 0) + 1,
        at = os.time(),
        phase = phase,
      }
      pcall(deps.state.set_fields, paths.root, task_id, { failure = held })
      log(paths, "task " .. tostring(task_id) .. " kept in "
        .. tostring(task and task.status or "reviewing")
        .. " after an invalid review: " .. held.message)
      return {
        ok = false,
        failure = held,
        decision = { action = "hold", delay_secs = 0, max_attempts = 0, phase = phase },
        retrying = false,
        held = true,
        reason = held.message,
      }
    end

    local ropts = recover_opts(cfg)
    ropts.phase = phase
    ropts.task_id = task_id
    ropts.status = type(task) == "table" and task.status or nil
    ropts.reason = is_non_empty(result_reason) and result_reason or message
    ropts.note = is_non_empty(last_note) and last_note or nil
    ropts.now = type(opts) == "table" and tonumber(opts.now) or nil

    -- Count the attempt from the streak, not from the task: the `running`
    -- transition on the way in has just zeroed the persisted counter.
    local streak = retry_attempts[task_id]
    if streak == nil then
      streak = tonumber(type(prior) == "table" and prior.attempts) or 0
    end
    local attempt_prior = { attempts = streak, phase = phase }

    local failure
    if recover and type(recover.record) == "function" then
      failure = recover.record(message, attempt_prior, ropts)
    end
    if type(failure) ~= "table" then
      -- Without the policy module the task still gets a readable record, so the
      -- journal and the panel never lose the reason it stopped.
      failure = {
        cause = "unknown",
        message = message:gsub("%s+", " "):sub(1, 300),
        remedy = "inspect the transcript and the worktree, then retry.",
        transient = false,
        attempts = streak + 1,
        at = os.time(),
        phase = phase,
      }
    end
    -- A step that diagnosed its own failure (`result.diagnosis`) keeps that
    -- typing and message verbatim: a conflict with files must never reach the
    -- journal as "no error details", whatever the generic classifier makes of
    -- the string. Applied before the decision so the decision reads the record
    -- that will actually be persisted.
    -- The checks report the failure cites travels beside the record, never in
    -- it: the diagnosis already names the path in its message and remedy, and
    -- the journaled reason appends it whole when `describe` clipped it.
    local report = type(diagnosis) == "table" and is_non_empty(diagnosis.checks_report)
      and diagnosis.checks_report or nil
    failure = typed_failure(failure, diagnosis, ropts)
    -- A step's own typed cause (review.lua's `review_invalid`/transient and the
    -- `review_stuck` escalation) is authoritative over the text classifier: the
    -- step knows what happened, and the journal must carry that cause instead
    -- of a guess from the message. The transient/retry contract follows the
    -- step's own verdict, so a typed `review_invalid` still retries and a
    -- `review_stuck` still wakes a human.
    if type(result) == "table" and is_non_empty(result.cause)
        and REVIEW_TYPED_CAUSES[result.cause] then
      failure.cause = result.cause
      -- Only an explicit transient verdict from the review step overrides the
      -- flags the classifier and the typed diagnosis established. A review
      -- cause with no transient field (a budget escalation) keeps whatever the
      -- diagnosis computed instead of being forced non-retryable; a cause from
      -- another step (convergence) never reaches this block at all.
      if result.transient ~= nil then
        failure.transient = result.transient == true
        failure.retryable = result.transient == true
        if not failure.transient then
          failure.next_retry_at = tonumber(failure.at) or os.time()
        end
      elseif result.retryable ~= nil then
        failure.retryable = result.retryable == true
      end
    end
    local decision
    if recover and type(recover.policy) == "function" then
      decision = recover.policy(failure, ropts)
    elseif recover and type(recover.decide) == "function" then
      decision = recover.decide(failure, ropts)
    end
    if type(decision) ~= "table" then
      decision = { action = "human", delay_secs = 0, max_attempts = 1, phase = phase }
    end
    -- One `failed` transition per turn. A module may already have written it —
    -- `review.escalate`, a merge that gave up — and that module is the
    -- authority: a second transition would add a reasonless event and split the
    -- diagnosis between two journal lines. Re-read the projection and, when the
    -- task is already failed, adopt the reason it persisted so the journal, the
    -- log and `failure_reason` carry exactly the same string.
    local current = deps.state.load(paths.root)
    local now = current and current.tasks and current.tasks[task_id]
    local already_failed = type(now) == "table" and now.status == "failed"
    local reason
    if already_failed then
      -- The typed diagnosis is persisted in both branches: it does not move the
      -- task, and a module-initiated failure that writes neither a reason nor a
      -- failure record would otherwise leave `task.failure` missing, which is
      -- what the panel and a resume (`state.failure_of`) read.
      --
      -- A failure that cites a checks report re-derives its reason instead of
      -- adopting `now.failure_reason`: a resumed task carries the reason of an
      -- earlier failure verbatim (it survives a resume), and adopting it would
      -- journal a line that names no report while the operator is told to read
      -- one.
      if is_non_empty(now.failure_reason) and not report then
        reason = now.failure_reason
        pcall(deps.state.set_fields, paths.root, task_id, { failure = failure })
      else
        -- The module wrote the transition without a reason (`review.escalate`
        -- and `merge` both do). The journal event stays as the module wrote it,
        -- but persist the synthesized reason beside it so the projection, the
        -- log and the panel agree instead of showing a mute `failed`.
        reason = describe_failure(failure, decision, report)
        pcall(deps.state.set_fields, paths.root, task_id, {
          failure = failure,
          failure_reason = reason,
        })
      end
    else
      reason = describe_failure(failure, decision, report)
      pcall(deps.state.set_fields, paths.root, task_id, { failure = failure })
      if type(deps.state.transition) == "function" then
        local moved, merr = deps.state.transition(paths.root, task_id, "failed", {
          reason = reason,
          failure = failure,
          phase = phase,
        })
        if not moved then
          log(paths, "cannot mark task " .. tostring(task_id) .. " failed: " .. tostring(merr))
        end
      end
    end
    log(paths, "task " .. tostring(task_id) .. " failed: " .. reason)

    -- `none` is a benign cause ("nothing to commit"): redo the step, bounded
    -- like any other, instead of waking a human for a tree that is already at
    -- the requested state.
    local retry = decision.action == "auto_retry"
    if decision.action == "none" then
      local attempts = tonumber(failure.attempts) or 0
      local cap = tonumber(decision.max_attempts) or 1
      retry = attempts < cap
      if retry then
        decision.delay_secs = 0
      end
    end

    if retry and ropts.auto_retry ~= false and type(schedule_retry) == "function" then
      schedule_retry(opts, paths, cfg, runner, session, task_id, failure, decision)
      return { ok = false, failure = failure, decision = decision, retrying = true, reason = reason }
    end
    notify_failure(type(opts) == "table" and opts.ctx or nil, task_id, reason)
    return { ok = false, failure = failure, decision = decision, retrying = false, reason = reason }
  end

  -- The failure policy itself must never take a spawn down. A crash inside
  -- classification or persistence would feed no result, skip the re-drain and
  -- leave the task unhandled — the exact "drain stops" case this runtime is
  -- built to rule out. So every call goes through this guard.
  local function apply_failure(opts, paths, cfg, runner, session, task_id, err, result)
    local ok, handled = pcall(
      handle_failure, opts, paths, cfg, runner, session, task_id, err, result)
    if ok and type(handled) == "table" then
      return handled
    end
    local message = tostring(handled)
    log(paths, "task " .. tostring(task_id) .. ": failure policy crashed: " .. message)
    return {
      ok = false,
      error = message,
      reason = message,
      retrying = false,
      failure = {
        cause = "unknown",
        message = message,
        remedy = "inspect the transcript and the task state, then retry.",
        transient = false,
        attempts = 1,
        at = os.time(),
      },
      decision = { action = "human", delay_secs = 0, max_attempts = 1 },
    }
  end

  -- Enqueue one bounded re-dispatch of a task that failed transiently. The
  -- backoff comes from the policy; the retry itself is a plain scheduler job,
  -- so `run_pending` spawns it like any other dispatch and never blocks on it.
  --
  -- Every automatic retry is journaled before it is scheduled, in one machine
  -- readable note naming the task, the typed cause, the attempt number and the
  -- delay: the runtime.log line alone would not survive a reload, and an
  -- external verifier has to be able to prove a failed task was really retried
  -- instead of inferring it from a silent gap.
  schedule_retry = function(opts, paths, cfg, runner, session, task_id, failure, decision)
    local delay = tonumber(decision.delay_secs) or 0
    local phase = (type(failure) == "table" and failure.phase)
      or (type(decision) == "table" and decision.phase)
      or "implement"
    -- Remember the attempt across the `running` move that settles the journal.
    local attempt = tonumber(type(failure) == "table" and failure.attempts) or 1
    retry_attempts[task_id] = attempt
    local cause = tostring(type(failure) == "table" and failure.cause or "transient")
    if type(deps.state.append) == "function" then
      -- `state.append` signals a refused note by returning `nil, err` without
      -- raising: the pcall status alone would report a refused note as
      -- journaled and leave the retry trace missing. Inspect the returned
      -- state, exactly like the pipeline's `journal_note`, so an external
      -- verifier's "the retry was attempted" trace is trustworthy.
      local appended_ok, appended, append_err = pcall(deps.state.append, paths.root, {
        kind = "note",
        task_id = task_id,
        text = string.format(
          "automatic retry: cause=%s attempt=%d/%d delay=%ds phase=%s",
          cause, attempt, tonumber(type(decision) == "table" and decision.max_attempts) or 0,
          math.floor(delay), tostring(phase)),
      })
      if not appended_ok or appended == nil then
        log(paths, "automatic retry of " .. tostring(task_id)
          .. " could not be journaled: "
          .. tostring(appended_ok and append_err or appended))
      end
    end
    local function job()
      -- One dispatch per failure: if a human retry, a `/reload` resume or an
      -- earlier scheduled job already moved the task back to `running`, this
      -- job has nothing to do. Without this guard, `running -> running` is a
      -- legal no-op and the same worktree would get two concurrent run_tasks.
      local loaded = deps.state.load(paths.root)
      local current = loaded and loaded.tasks and loaded.tasks[task_id]
      if current and current.status ~= "failed" then
        log(paths, "automatic retry of " .. tostring(task_id)
          .. " skipped: the task is no longer failed")
        return nil
      end
      -- A human retry parks a task as `failed` + `slot_wait` while the drain
      -- waits for a slot, so the status guard alone would let this delayed job
      -- through: it would move the task to `running` and spawn it directly,
      -- past `max_parallel`, while another task still holds the slot. The
      -- persisted wait means the drain owns the dispatch: this job must stand
      -- down, not race it.
      if current and current.slot_wait then
        log(paths, "automatic retry of " .. tostring(task_id)
          .. " skipped: the task is parked waiting for a free slot")
        return nil
      end
      -- `max_parallel` is the only bound, and this job is a second dispatch
      -- authority beside the drain's `tick`. Nothing above consults the cap, so
      -- without this check a deferred retry fires while another task holds the
      -- only slot and spawns beside it — the exact parallel-checks collision
      -- this change removes. When no slot is free the task is parked like a
      -- human retry (`slot_wait`, its reason, its timestamp; status and phase
      -- untouched) and the drain — which sees `slot_wait` as a candidate and
      -- moves the task to `running` through a legal path — dispatches it once a
      -- slot frees. The count is read and the `failed -> running` move made in
      -- one uninterrupted job step, so two jobs cannot both take the last slot.
      local tasks_now = loaded and loaded.tasks or {}
      local in_flight, cap, free = slot_counts(tasks_now, max_parallel_of(cfg), task_id)
      if free <= 0 then
        local reason = wait_slot_reason()
        local marked, werr = mark_slot_wait(paths, task_id, reason)
        if not marked then
          log(paths, "automatic retry of " .. tostring(task_id)
            .. " cannot be queued: " .. tostring(werr))
          return nil
        end
        log(paths, string.format(
          "task %s: automatic retry parked (%s: %d in flight, max_parallel %d)",
          tostring(task_id), reason, in_flight, cap))
        -- The persisted wait is the dispatch ticket: arm the drain, the single
        -- authority that starts a parked task.
        schedule_job(opts, paths, cfg, runner, session)
        return nil
      end
      -- An automatic retry calls `run_and_handle` from this scheduler job, not
      -- through `dispatch_one`, so it owns no spawn handle. Register one anyway:
      -- a mid-session resume reads `task_handles` to tell a live task from an
      -- interrupted one, and a live retry mistaken for interrupted would be
      -- parked `slot_wait`, dropped out of the in-flight count and re-dispatched
      -- on the same worktree — the duplicate-run/collision class this fixes.
      -- The marker carries no `cancel`: it only proves the task is live.
      local marker = { automatic_retry = true }
      task_handles[task_id] = marker
      -- A review escalation's remedy is a fresh review round budget, exactly
      -- like a human relaunch: retrying the same attempt with the counter
      -- already spent would escalate again on its very first round, spending
      -- every attempt of the budget on an empty loop. `recover` owns the reset,
      -- so the automatic and the human retry grant it in the same words, and
      -- the reset lands before the task crosses to `running` (the next review
      -- must compute round 1, not round 4).
      if cause == "review_escalated" then
        local rec = recover_module()
        if rec and type(rec.review_budget_reset) == "function" then
          local loaded_now = deps.state.load(paths.root)
          local review_task = loaded_now and loaded_now.tasks and loaded_now.tasks[task_id]
          local reset_ok, reset = pcall(rec.review_budget_reset, review_task)
          if reset_ok and type(reset) == "table" then
            pcall(deps.state.set_fields, paths.root, task_id, { review = reset.review })
            if type(deps.state.append) == "function" then
              pcall(deps.state.append, paths.root, {
                kind = "note",
                task_id = task_id,
                text = reset.note,
              })
            end
            log(paths, "task " .. tostring(task_id) .. ": " .. tostring(reset.note))
          end
        end
      end
      -- The legal `failed -> running` edge is the resume: it also settles the
      -- attempt deadline so the next failure counts from this attempt. The
      -- dispatch also clears any residual wait atomically with the move.
      local moved, merr = deps.state.transition(paths.root, task_id, "running", {
        phase = phase,
        fields = { slot_wait = false },
      })
      if not moved then
        if task_handles[task_id] == marker then
          task_handles[task_id] = nil
        end
        log(paths, "automatic retry of " .. tostring(task_id) .. " refused: " .. tostring(merr))
        return nil
      end
      log(paths, string.format("task %s: automatic retry (attempt %s/%s) after a %s failure",
        tostring(task_id), tostring(attempt),
        tostring(type(decision) == "table" and decision.max_attempts or "?"), cause))
      local ran, result = pcall(run_and_handle, opts, paths, cfg, runner, session, task_id)
      if task_handles[task_id] == marker then
        task_handles[task_id] = nil
      end
      if not ran then
        -- `run_and_handle` guards its own failures; re-raise anything it let
        -- through so `run_pending` logs it instead of losing it.
        error(result, 0)
      end
      return result
    end

    local function enqueue()
      scheduler_extra[#scheduler_extra + 1] = job
      schedule_job(opts, paths, cfg, runner, session)
      return true
    end

    if delay > 0 then
      local armed = later(enqueue, delay * 1000)
      if armed then
        log(paths, string.format("task %s: retry scheduled in %ds", tostring(task_id), delay))
        return true
      end
    end
    return enqueue()
  end

  -- The typed failure record returned by `handle_failure` is what the
  -- background record (and `results`) must expose: consumers there need the
  -- diagnosis and the resume action, not only the raw step error. The step's
  -- own fields (`ok`, `error`, `phase`, ...) are kept so existing callers that
  -- read them keep working.
  local function with_failure(result, handled)
    if type(handled) ~= "table" then
      return result
    end
    local out = type(result) == "table" and result or { ok = false }
    if handled.reconciled then
      -- The runtime reconciled its own defect: the dispatch is not a task
      -- failure, so the step's error must not survive on the result.
      out.ok = true
      out.reconciled = true
      out.error = nil
      out.failure = nil
      out.reason = handled.reason or out.reason
      return out
    end
    out.ok = false
    out.failure = handled.failure or out.failure
    out.decision = handled.decision or out.decision
    out.retrying = handled.retrying
    out.reason = handled.reason or out.reason
    if out.error == nil then
      out.error = handled.reason or handled.error
    end
    return out
  end

  -- One dispatch of one task with the failure policy attached. Every entry
  -- point — the scheduler, a human retry, a resume after reload, an automatic
  -- retry — goes through here, so a failure is always typed, always persisted
  -- and always either retried or escalated.
  run_and_handle = function(opts, paths, cfg, runner, session, task_id)
    local ok, result = pcall(run_task, opts, task_id, paths, cfg, runner, session)
    if not ok then
      -- A crash is a failure like any other: nothing raised here reaches the
      -- drain, and the task keeps the artefacts a retry resumes from.
      local failed = { ok = false, error = tostring(result) }
      failed = with_failure(failed,
        apply_failure(opts, paths, cfg, runner, session, task_id, failed.error, failed))
      runtime.last_background = failed
      return failed
    end
    -- A conflict is no longer relaunched here: replaying `run_task` would call
    -- the merge again on the same base and hit the same conflict, which is the
    -- loop this replaces. The repair is `run_task`'s own bounded cycle (back to
    -- implement with the conflict facts), so whatever it returns is final.
    if type(result) ~= "table" then
      result = { ok = false, error = tostring(result) }
    end
    if result.ok then
      -- The streak is over: the next failure, if any, starts from attempt one.
      retry_attempts[task_id] = nil
      runtime.last_background = result
      return result
    end
    local err = result.error or result.reason or result
    result = with_failure(result,
      apply_failure(opts, paths, cfg, runner, session, task_id, err, result))
    runtime.last_background = result
    return result
  end

  -- Read-only snapshot of the drain contract. The two notions it separates are
  -- distinct and must never be conflated by a name or a doc:
  --   * `pending` — work is waiting to be drained (`scheduler_dirty or
  --     #scheduler_extra > 0`). It says nothing about whether a pass already
  --     exists to pick that work up;
  --   * `claimed` — a drain pass owns the flag (`scheduler_running`), and
  --     `since` is that claim's epoch ms (`scheduler_pass_since`, `nil` when no
  --     pass is claimed). `schedule_job` claims *before* spawning, so a claimed
  --     pass is already queued even though `has_pending()` below returns
  --     `false`.
  function runtime.drain_state()
    return {
      pending = scheduler_dirty == true or #scheduler_extra > 0,
      claimed = scheduler_running == true,
      since = scheduler_pass_since,
    }
  end

  -- Work is waiting *and* no pass has claimed it yet. This is a narrower
  -- question than "is the drain busy": right after `schedule_job` the pass is
  -- claimed (and spawned), so this returns `false` while the drain is armed.
  -- Use `drain_state()` to tell "pending, unclaimed" from "pass claimed".
  function runtime.has_pending()
    return (scheduler_dirty or #scheduler_extra > 0) and not scheduler_running
  end

  function runtime.run_pending(claim)
    if not scheduler_job then
      return
    end
    if claim ~= nil then
      -- A spawn claimed before it was started. If a watchdog reclaimed that
      -- claim while the spawn was suspended, it is no longer ours: stand down
      -- instead of running a second pass beside the new one.
      if scheduler_claim ~= claim then
        return
      end
    elseif scheduler_running and scheduler_executing then
      -- A pass is actually running the loop; the caller must not start a
      -- second one.
      return
    else
      -- A direct call (`start_pending`, a redrain, the quarantine repoll) or a
      -- caller draining right after `schedule_job` claimed but before its spawn
      -- ran. Adopt the claim, give it a fresh token, and arm the watchdog that
      -- can recover it if the host kills it.
      claim = {}
      scheduler_claim = claim
      scheduler_running = true
      if scheduler_pass_since == nil then
        scheduler_pass_since = now_ms()
      end
      arm_watchdog(true)
    end
    if scheduler_pass_since == nil then
      scheduler_pass_since = now_ms()
    end
    scheduler_executing = true
    local job = scheduler_job
    -- Set when the last pass left a task quarantined: a clean pass must be
    -- reached without a new submit, so one more pass is armed once the drain has
    -- released `scheduler_running` (arming from inside it would be a no-op).
    local requeue_quarantine = false
    local ok, err = pcall(function()
      while #scheduler_extra > 0 or scheduler_dirty do
        while #scheduler_extra > 0 do
          local extra = table.remove(scheduler_extra, 1)
          -- A retry or a resume is a run_task like any other: it runs in its
          -- own spawn, so a queue of them can never hold the drain. The loop
          -- keeps draining while the tasks are still in flight. The job's
          -- completion re-drains like a dispatched task does: in production the
          -- spawn is asynchronous, so `run_pending` has long returned and
          -- nothing else would notice that the task moved and freed a slot.
          spawn(function()
            local called, result = pcall(extra)
            if not called then
              log(job.paths, "retry job error: " .. tostring(result))
            end
            redrain()
            return result
          end)
        end
        if scheduler_dirty then
          scheduler_dirty = false
          runtime.last_background = after_questions(
            job.opts, job.paths, job.cfg, job.runner, job.session)
          if has_quarantined_tasks(job.paths) then
            requeue_quarantine = true
          else
            -- The queue is clean again: the next quarantine starts its backoff
            -- from the short delay.
            quarantine_passes = 0
          end
        end
      end
    end)
    -- Release the flag and its timestamp on *every* exit path, including the
    -- pcall failure below. Only the pass that still owns the claim does so: a
    -- reclaimed pass must not clear the flag its replacement now holds.
    if scheduler_claim == claim then
      scheduler_executing = false
      scheduler_running = false
      scheduler_pass_since = nil
      scheduler_claim = nil
      scheduler_last_pass_at = now_ms()
      watchdog_fires = 0
      disarm_watchdog()
      -- Work left behind by an early exit gets a fresh timer, so a freeze is
      -- never silent and is retried within the bounded guard.
      if drain_has_work(job) then
        arm_watchdog(true)
      end
    end
    if not ok then
      log(job.paths, "background scheduler error: " .. tostring(err))
    end
    -- Re-analyse a still-quarantined batch until a pass finds it clean, with no
    -- new submit needed: the fingerprint cache makes an unchanged pass free.
    if requeue_quarantine then
      arm_quarantine_pass()
    end
  end

  local function drive(opts)
    local cfg, cerr, paths = load_config(opts)
    if not cfg then
      return { ok = false, error = cerr }
    end

    local runner, session, script, perr = prepare(opts, cfg, paths)
    if not runner then
      return { ok = false, error = perr }
    end

    -- Fast lane. A short, unambiguous intention does not need a qualifier
    -- session: the qualifier's only jobs here would be to restate the ask and
    -- invent files/checks, and both are guesses the implementer can make
    -- better once it has the worktree. Create one task with no declared files
    -- (the implementer picks the minimal set) and the project's default checks,
    -- then let the normal scheduler run implement -> checks -> converge ->
    -- review -> PR -> merge. `analyze` is skipped for free: its gate only
    -- selects `qualifying` tasks, and this task goes straight to `ready`.
    local function short_intention(text)
      if type(text) ~= "string" then
        return false
      end
      local trimmed = text:gsub("^%s+", ""):gsub("%s+$", "")
      if trimmed == "" or trimmed:find("?", 1, true) then
        return false
      end
      -- More than one sentence is a sign the ask needs decomposing.
      if trimmed:find("%.%s+%S") then
        return false
      end
      local words = 0
      for _ in trimmed:gmatch("%S+") do
        words = words + 1
      end
      return words <= 25
    end

    -- Both lanes read `origin/<base>`, never the local checkout: the fast lane
    -- to infer the files the intention names, the qualifier to describe the
    -- tree the worktree will be cut from. Fetch once, here.
    if deps.git and type(deps.git.fetch) == "function" then
      deps.git.fetch(paths.repo, "origin")
    end
    local base_ref_name = "origin/" .. tostring(cfg.project.base_ref)

    -- One intention that qualifies into several tasks must not merge them
    -- straight into the project base. They land on an epic branch instead, and
    -- a single epic task owns the PR from that branch to the base. The branch
    -- is created from the fresh base and pushed before the tasks exist, so
    -- every subtask worktree can be cut from it. `branch_create` reuses an
    -- existing branch rather than resetting it: a resumed submit must not lose
    -- the subtasks already merged into the epic.
    local function ensure_epic_branch(first_id, intention)
      local git = deps.git
      if type(git) ~= "table" or type(git.branch_create) ~= "function"
        or type(git.push_branch) ~= "function" then
        return nil, "the git module cannot create the epic branch"
      end
      -- Name the branch after the request, not after the checkout directory:
      -- `metronome/epic/refonte-du-login-002c` reads like the work it holds.
      local slug = type(deps.implement.slug) == "function"
        and deps.implement.slug(intention, 40) or ""
      if slug == "" then
        slug = "epic"
      end
      local suffix = tostring(first_id):match("([0-9a-f]+)$") or tostring(first_id)
      local name = string.format("metronome/epic/%s-%s", slug, suffix)
      local created, cerr = git.branch_create(paths.repo, name, base_ref_name)
      if not created then
        return nil, "cannot create the epic branch: " .. tostring(cerr)
      end
      local pushed, perr = git.push_branch(paths.repo, name)
      if not pushed then
        return nil, "cannot push the epic branch: " .. tostring(perr)
      end
      return { branch = name, base = cfg.project.base_ref }
    end

    -- `fast = false` explicitly forces the qualifier, which is what the
    -- contract tests use; `fast = true` forces the fast lane; nil lets the
    -- short-intention heuristic decide.
    if opts.fast == true or (opts.fast ~= false and short_intention(opts.intention)) then
      local date = os.date("!%Y%m%d")
      local default_checks = (cfg.checks and cfg.checks.default) or {}
      -- The fast lane has no sheet, but the intention may name a file. Reading
      -- that name back is deterministic, and a declared file is what lets the
      -- scheduler prove two tasks disjoint: without it the task runs alone.
      local declared = {}
      if type(deps.qualify.infer_files) == "function"
        and deps.git and type(deps.git.ls_tree) == "function" then
        local listed = deps.git.ls_tree(paths.repo, base_ref_name)
        if type(listed) == "table" then
          declared = deps.qualify.infer_files(opts.intention, listed)
        end
      end
      local applied, apply_err = with_id_gate(function()
        local first_id = deps.qualify.next_id(deps.state.load(paths.root), date)
        local first_hex = tonumber(first_id:match("([0-9a-f]+)$") or "", 16) or 1
        return deps.qualify.apply(deps.state, paths.root, {
          ok = true,
          tasks = { {
            title = opts.intention,
            intent = opts.intention,
            origin = opts.intention,
            files = declared,
            checks = default_checks,
          } },
        }, {
          tasks_dir = paths.tasks,
          id_factory = function(index)
            return string.format("T-%s-%04x", date, first_hex + index - 1)
          end,
        })
      end)
      if not applied then
        return { ok = false, error = apply_err }
      end
      schedule_job({ ctx = background_ctx(opts.ctx) }, paths, cfg, runner, session)
      return { ok = true, background = true, fast = true, tasks = applied.tasks }
    end

    local gate = qualifier_gate(cfg.project and cfg.project.max_parallel_qualifiers)
    local permit = gate and gate:acquire() or nil
    local run_ok, qualified = pcall(deps.qualify.run, {
      intention = opts.intention,
      runner = runner,
      session_opts = session.qualifier,
      repo = paths.repo,
      ref = base_ref_name,
      git = deps.git,
      task_id = next_qualify_key(),
      validate = false,
      state_root = paths.runs,
      ctx = opts.ctx,
    })
    if permit then
      permit:release()
    end
    if not run_ok then
      return { ok = false, error = tostring(qualified) }
    end
    if not qualified.ok then
      return qualified
    end

    local date = os.date("!%Y%m%d")
    local applied, apply_err = with_id_gate(function()
      local first_id = deps.qualify.next_id(deps.state.load(paths.root), date)
      local first_hex = tonumber(first_id:match("([0-9a-f]+)$"), 16) or 1
      -- Several tasks from one intention: they go through an epic branch. A
      -- single task keeps the old behaviour and merges into the project base.
      local epic = nil
      if #(qualified.tasks or {}) > 1 then
        local eerr
        epic, eerr = ensure_epic_branch(first_id, opts.intention)
        if not epic then
          return nil, eerr
        end
      end
      return deps.qualify.apply(deps.state, paths.root, qualified, {
        tasks_dir = paths.tasks,
        id_factory = function(index)
          return string.format("T-%s-%04x", date, first_hex + index - 1)
        end,
        epic = epic,
      })
    end)
    if not applied then
      return { ok = false, error = apply_err }
    end

    -- The qualifier names dependencies by id, « T<n> » batch position, bare
    -- batch position or task title; the state stores ids. Remap every applied
    -- task, scripted or real, so the analysis gate does not see a position or
    -- a title where it expects an id. Resolution precedence is: exact id of an
    -- applied task, then « T<n> », then a bare index, then the title. Unknown
    -- references stay verbatim so the gate blocks them.
    local applied_list = applied.tasks or {}
    local ids_by_title = {}
    local ids_by_index = {}
    local ids_by_t = {}
    for index, task in ipairs(applied_list) do
      ids_by_title[task.title] = task.id
      ids_by_index[tostring(index)] = task.id
      ids_by_t["T" .. index] = task.id
    end
    local applied_id = {}
    for _, task in ipairs(applied_list) do
      applied_id[task.id] = true
    end
    for _, task in ipairs(applied_list) do
      local depends = task.depends_on
      if type(depends) == "table" and #depends > 0 then
        local ids = {}
        for _, dep in ipairs(depends) do
          if applied_id[dep] then
            ids[#ids + 1] = dep
          else
            ids[#ids + 1] = ids_by_t[dep] or ids_by_index[dep] or ids_by_title[dep] or dep
          end
        end
        local changed = #ids ~= #depends
        if not changed then
          for i, dep in ipairs(depends) do
            if ids[i] ~= dep then
              changed = true
              break
            end
          end
        end
        if changed then
          deps.state.set_fields(paths.root, task.id, { depends_on = ids })
        end
      end
    end

    local round = deps.questions.round(deps.state, paths.root)
    -- Only the questions raised by the tasks this submit just qualified block
    -- it. A question still open on an older task must not stop a new, clean
    -- intention from starting: the user asked to enqueue demands at any time.
    local applied_ids = {}
    for _, task in ipairs(applied.tasks or {}) do
      applied_ids[task.id] = true
    end
    local own = {}
    for _, question in ipairs((round and round.questions) or {}) do
      for _, source in ipairs(question.sources or {}) do
        if applied_ids[source.task_id] then
          own[#own + 1] = question
          break
        end
      end
    end
    if #own > 0 then
      local answers = (script and script.answers) or opts.answers or {}
      if next(answers) ~= nil then
        deps.questions.answer(deps.state, paths.root, answers, {
          tasks_dir = paths.tasks,
          qualify = deps.qualify,
        })
      else
        return { ok = true, waiting_questions = own, tasks = applied.tasks }
      end
    end

    if script then
      -- The scripted e2e driver expects the whole run to finish before submit
      -- returns; only a real run goes to the background.
      return after_questions(opts, paths, cfg, runner, session)
    end
    schedule_job({ ctx = background_ctx(opts.ctx) }, paths, cfg, runner, session)
    return { ok = true, background = true, tasks = applied.tasks }
  end

  -- Public runtime methods --------------------------------------------------

  -- Bind a project. Without answers the call only returns the questions and
  -- writes nothing: the user must answer (`key=value`) or accept every default
  -- (`--defaults`). This is what stops `/metronome on` from guessing the
  -- models, the checks or the merge/deploy policy.
  function runtime.init(input)
    local paths = p()
    local current, current_err = current_answers(paths)
    if current_err then
      return { ok = false, error = "existing config is invalid: " .. current_err }
    end
    local asking = type(input) ~= "table"
      or input.ask
      or (not input.defaults and input.answers == nil and next(input) == nil)
    if asking then
      return {
        ok = false,
        error = "init needs answers: run /metronome init --defaults, or answer with /metronome init key=value ...",
        questions = init_questions(paths.repo, current),
        root = paths.root,
      }
    end

    local answers = normalize_init(input, paths, current)
    local refusal = preflight_refusal(answers)
    if refusal then
      return refusal
    end
    fs.mkdir(paths.root, { parents = true })
    fs.mkdir(paths.tasks, { parents = true })
    fs.mkdir(paths.worktrees, { parents = true })
    fs.mkdir(paths.runs, { parents = true })
    write_prompts(paths.prompts)
    fs.write(paths.config, render_config(answers))
    local cfg, errors = deps.config.load(paths.config)
    if not cfg then
      return { ok = false, error = table.concat(errors or { "invalid config" }, "; ") }
    end
    return {
      ok = true,
      root = paths.root,
      repo = paths.repo,
      config = paths.config,
      answers = answers,
      message = "Metronome bound to " .. paths.repo,
    }
  end

  function runtime.submit(input, ctx)
    local paths = p()
    if not fs.read(paths.config) then
      return { ok = false, error = "project is not bound; run /metronome init first" }
    end
    -- `complexity` is the caller's judgement, not a guess: `fast` skips the
    -- qualifier, `full` always qualifies, `auto` (or absent) lets the wording
    -- decide. `fast` stays accepted for the older callers and tests.
    local complexity = input.complexity
    local fast = input.fast
    if complexity == "fast" then
      fast = true
    elseif complexity == "full" then
      fast = false
    elseif complexity ~= nil and complexity ~= "auto" then
      return { ok = false, error = "unknown complexity: " .. tostring(complexity) }
    end
    local opts = {
      intention = input.intention,
      answers = input.answers,
      fast = fast,
      -- Qualify through a background ctx too: the qualifier is a role session,
      -- and a role session opened with the tool's LuaCtx is cancelled with the
      -- turn. `{ session = sid }` opens it as a background session instead.
      ctx = background_ctx(M.resolve_ctx(input, ctx)),
    }
    -- Default: wait for qualification and answer with the created tasks, so
    -- the agent never has to sleep-poll. The pipeline after qualification still
    -- runs in the background. `wait = false` returns at once with queued=true.
    if input.wait == false then
      local function job()
        local result
        local ok, err = pcall(function()
          result = drive(opts)
        end)
        if not ok then
          log(paths, "submit error: " .. tostring(err))
          result = { ok = false, error = tostring(err) }
        end
        runtime.last_submit = result
        if type(result) == "table" and type(result.waiting_questions) == "table"
          and #result.waiting_questions > 0 then
          ask_in_chat(opts.ctx, result.waiting_questions)
        end
        return result
      end
      spawn(job)
      return { ok = true, background = true, queued = true, intention = opts.intention }
    end

    local result
    local ok, err = pcall(function()
      result = drive(opts)
    end)
    if not ok then
      log(paths, "submit error: " .. tostring(err))
      return { ok = false, error = tostring(err) }
    end
    runtime.last_submit = result
    return result
  end

  -- The last stable sha a retry resumes from. The state module is the
  -- authority; the local copy only keeps `metronome_status` readable for a
  -- caller that injects a minimal state seam.
  local function status_checkpoint(task)
    if type(deps.state) == "table" and type(deps.state.checkpoint_of) == "function" then
      local ok, sha = pcall(deps.state.checkpoint_of, task)
      if ok and type(sha) == "string" and sha ~= "" then
        return sha
      end
    end
    local checkpoints = type(task) == "table" and task.checkpoints or nil
    local last = type(checkpoints) == "table" and checkpoints[#checkpoints] or nil
    if type(last) == "table" then
      last = last.sha
    end
    if type(last) == "string" and last ~= "" then
      return last
    end
    return nil
  end

  -- The transcript is the evidence a human reads after a failure: the run
  -- directory the runner wrote, or the newest `runs/<id>/<phase>/<attempt>`.
  -- Neither is guaranteed to exist (a task failed before its first turn), so a
  -- missing tree is nil, never an error.
  local function status_transcript(paths, task)
    local run_dir = type(task) == "table" and task.run_dir or nil
    if type(run_dir) == "string" and run_dir ~= "" then
      return run_dir
    end
    local base = fs.joinpath(paths.runs, tostring(task.id or ""))
    local phases = fs.dir(base)
    if not phases then
      return nil
    end
    local best, best_attempt, best_phase
    for _, phase in ipairs(phases) do
      local name = phase.name or phase[1]
      local kind = phase.kind or phase[2]
      if type(name) == "string" and kind == "directory" and name:sub(1, 1) ~= "." then
        local attempts = fs.dir(fs.joinpath(base, name))
        for _, attempt in ipairs(attempts or {}) do
          local aname = attempt.name or attempt[1]
          local akind = attempt.kind or attempt[2]
          local n = tonumber(aname)
          if akind == "directory" and n ~= nil then
            if best_attempt == nil or n > best_attempt
              or (n == best_attempt and name > (best_phase or "")) then
              best = fs.joinpath(base, name, aname)
              best_attempt = n
              best_phase = name
            end
          end
        end
      end
    end
    return best
  end

  -- The typed last error: the structured `failure` when the task carries one,
  -- otherwise the legacy `failure_reason` string that older journals wrote.
  -- Mapping the string through the classifier keeps the cause and the remedy
  -- readable, but the action stays `manual`: a legacy journal has no attempt
  -- accounting, so only a human can decide to resume it.
  local function status_last_error(task)
    local failure = type(task) == "table" and task.failure or nil
    if type(failure) == "table" and (failure.cause ~= nil or failure.message ~= nil) then
      return {
        cause = failure.cause or "unknown",
        message = failure.message,
        remedy = failure.remedy,
        transient = failure.transient == true,
        at = failure.at,
      }, failure
    end
    local reason = type(task) == "table" and task.failure_reason or nil
    if is_non_empty(reason) then
      local recover = recover_module()
      local diagnosis
      if recover and type(recover.classify) == "function" then
        local ok, classified = pcall(recover.classify, reason)
        if ok and type(classified) == "table" then
          diagnosis = classified
        end
      end
      return {
        cause = (diagnosis and diagnosis.cause) or "unknown",
        message = one_line(reason, 300),
        remedy = (diagnosis and diagnosis.remedy)
          or "inspect the transcript and the worktree, then retry with metronome_retry.",
        transient = diagnosis and diagnosis.transient == true or false,
        at = type(task) == "table" and task.failed_at or nil,
      }, nil
    end
    return nil, nil
  end

  -- The retry bounds the project configured, without loading the whole config
  -- path: `status` must stay a read-only projection and never rewrite prompts.
  local function status_recover_opts(paths)
    if type(deps.config) == "table" and type(deps.config.load) == "function" then
      local ok, cfg = pcall(deps.config.load, paths.config)
      if ok and type(cfg) == "table" then
        return recover_opts(cfg)
      end
    end
    return recover_opts(nil)
  end

  -- The project config, read the same way, for the numbers the status view
  -- reports (the slot cap). A project without a readable config falls back to
  -- the scheduler's own default.
  local function status_config(paths)
    if type(deps.config) == "table" and type(deps.config.load) == "function" then
      local ok, cfg = pcall(deps.config.load, paths.config)
      if ok and type(cfg) == "table" then
        return cfg
      end
    end
    return nil
  end

  local RETRY_TOOL = "metronome_retry"

  -- The bound the status reports when the project config left it at the
  -- policy's default. Step sheets are read by a human, so the number must be
  -- the one the scheduler would really use.
  local function retry_bound(opts)
    local configured = tonumber(type(opts) == "table" and opts.max_attempts)
    if configured then
      return configured
    end
    local recover = recover_module()
    return tonumber(recover and recover.DEFAULTS and recover.DEFAULTS.max_attempts) or 3
  end

  -- What a user can do next, in the vocabulary the panel and the agent share.
  -- `action` is the policy's own (`auto_retry`, `human`, `none`); a legacy
  -- journal without a structured failure yields `manual`.
  local function status_retry_action(task, opts)
    local last, failure = status_last_error(task)
    if not last then
      return { action = "none", attempts = 0, max_attempts = retry_bound(opts), tool = RETRY_TOOL }
    end
    if not failure then
      return {
        action = "manual",
        attempts = 0,
        max_attempts = retry_bound(opts),
        next_retry_at = nil,
        tool = RETRY_TOOL,
      }
    end
    local recover = recover_module()
    local decision
    if recover and type(recover.policy) == "function" then
      local ok, decided = pcall(recover.policy, failure, opts)
      if ok and type(decided) == "table" then
        decision = decided
      end
    elseif recover and type(recover.decide) == "function" then
      local ok, decided = pcall(recover.decide, failure, opts)
      if ok and type(decided) == "table" then
        decision = decided
      end
    end
    local action = decision and decision.action
      or (failure.transient and "auto_retry" or "human")
    -- `auto_retry = false` is the project saying an automatic cause still needs
    -- a human; report that, not a retry the scheduler will not perform.
    if action == "auto_retry" and opts.auto_retry == false then
      action = "human"
    end
    return {
      action = action,
      attempts = tonumber(failure.attempts) or 0,
      max_attempts = (decision and tonumber(decision.max_attempts))
        or retry_bound(opts),
      next_retry_at = failure.next_retry_at,
      cause = failure.cause,
      tool = RETRY_TOOL,
    }
  end

  -- A normalised view of one task for the status tools. The raw fields are
  -- copied untouched, so an existing caller keeps reading them; the enriched
  -- fields are what the panel and the agent need to resume the task.
  --
  -- The two wait fields are a documented pair, not two spellings of one value:
  --   * `slot_wait_flag` — the persisted task flag (`true` while the task is
  --     parked, `nil` otherwise). This is the stable name for the boolean; the
  --     raw task data is copied into the view, but `view.slot_wait` is *not* it.
  --   * `slot_wait` — the live structured wait, `{ reason, in_flight,
  --     max_parallel }`, or `nil` when the cap leaves the task no reason to
  --     wait. A parked task whose slot is already free is a hand-off to the
  --     drain: `slot_wait_flag` is still `true` but `slot_wait` is `nil`, since
  --     reporting "0 in flight, max_parallel N" as a wait would contradict
  --     itself. A consumer that only needs "is it parked?" must read
  --     `slot_wait_flag`; one that wants to explain a wait reads `wait_reason`
  --     (dependency first, then the slot) or `slot_wait.reason`.
  local function status_view(paths, task, opts, projection, max_parallel)
    local view = {}
    for key, value in pairs(task) do
      view[key] = value
    end
    view.checkpoint = status_checkpoint(task)
    view.branch = type(task.branch) == "string" and task.branch ~= "" and task.branch or nil
    view.worktree = (type(task.worktree) == "string" and task.worktree ~= "" and task.worktree)
      or fs.joinpath(paths.worktrees, tostring(task.id or ""))
    view.transcript = status_transcript(paths, task)
    -- Why a queued task is not running, named for a human: an unmet dependency
    -- first, then the slot wait. Computed from the live projection, so no task
    -- field is persisted and the journal schema is untouched.
    local wait_reason, slot_wait = wait_reason_of(task, projection, max_parallel)
    -- The persisted boolean is raw task data: the structured wait below only
    -- reports a wait when the cap is actually full, so keep the raw flag
    -- readable under its own key. A parked task whose drain is still pending has
    -- `slot_wait = true` but no unmet cap — a caller must still be able to tell
    -- it apart from a task that is not waiting at all.
    view.slot_wait_flag = task.slot_wait and true or nil
    view.wait_reason = wait_reason
    view.slot_wait = slot_wait
    local last_error = status_last_error(task)
    view.last_error = last_error
    local retry = status_retry_action(task, opts)
    view.retry_action = retry
    -- Both spellings are exposed: the documented projection reads
    -- `retry_action`, older notes called the block `retry_actions`.
    local retry_alias = {}
    for key, value in pairs(retry) do
      retry_alias[key] = value
    end
    view.retry_actions = retry_alias
    -- The review budget is part of what a human needs to see: a task escalated
    -- at its last round shows 0 remaining, and the same task after a relaunch
    -- shows the full budget again. The raw `review` object is left untouched.
    local review = type(task.review) == "table" and task.review or nil
    if review then
      local round = tonumber(review.round)
      local max_rounds = tonumber(review.max_rounds)
      view.review_round = round
      view.review_max_rounds = max_rounds
      if round and max_rounds then
        view.review_rounds_remaining = math.max(0, math.floor(max_rounds) - math.floor(round))
      else
        view.review_rounds_remaining = nil
      end
    end
    return view
  end

  function runtime.status(input)
    local paths = p()
    local loaded, err = deps.state.load(paths.root)
    if not loaded then
      return { ok = false, error = err or "cannot load state" }
    end
    local opts = status_recover_opts(paths)
    -- The cap a queued task is waiting on: read from the config the way the
    -- drain reads it, so the status never contradicts the scheduler.
    local max_parallel = max_parallel_of(status_config(paths))
    local projection = loaded.tasks or {}
    if is_non_empty(input and input.id) then
      local task = loaded.tasks and loaded.tasks[input.id]
      if not task then
        return { ok = false, error = "unknown task: " .. input.id }
      end
      return { ok = true, task = status_view(paths, task, opts, projection, max_parallel) }
    end
    local tasks = {}
    local quarantined = {}
    for id, task in pairs(loaded.tasks or {}) do
      if type(task) == "table" then
        tasks[id] = status_view(paths, task, opts, projection, max_parallel)
        -- A top-level, sorted summary of what the analyzer set aside, so a
        -- freeze reads at a glance: the task id and its named rules. The raw
        -- quarantine object stays in the per-task view above.
        local q = task.quarantine
        if type(q) == "table" and next(q) ~= nil then
          local reasons = {}
          if type(q.rules) == "table" then
            for _, rule in ipairs(q.rules) do
              if is_non_empty(rule) then
                reasons[#reasons + 1] = trim(rule)
              end
            end
          end
          if #reasons == 0 and is_non_empty(q.reason) then
            reasons[1] = trim(q.reason)
          end
          table.sort(reasons)
          quarantined[#quarantined + 1] = { id = tostring(id), reasons = reasons }
        end
      else
        tasks[id] = task
      end
    end
    table.sort(quarantined, function(a, b)
      return tostring(a.id) < tostring(b.id)
    end)
    -- A ready task the scheduler would not start is otherwise invisible in the
    -- panel: name why it waits, next to the quarantine summary.
    local waiting = {}
    if deps.pipeline and type(deps.pipeline.ready_reasons) == "function" then
      local called, reasons = pcall(deps.pipeline.ready_reasons, loaded.tasks, {
        max_parallel = max_parallel,
      })
      if called and type(reasons) == "table" then
        waiting = reasons
        for _, entry in ipairs(waiting) do
          local view = tasks[entry.id]
          if type(view) == "table" then
            view.waiting_reason = entry.reason
          end
        end
      end
    end
    return { ok = true, tasks = tasks, events = loaded.events, quarantined = quarantined,
      waiting = waiting }
  end

  function runtime.answer(input, ctx)
    input = type(input) == "table" and input or {}
    local paths = p()
    local applied, err = deps.questions.answer(deps.state, paths.root, input.answers or {}, {
      tasks_dir = paths.tasks,
      qualify = deps.qualify,
    })
    if not applied then
      return { ok = false, error = err }
    end

    -- Answering is what unblocks the tasks: resume the pipeline here instead
    -- of leaving them in `qualifying` until the next submit.
    local cfg, cerr = load_config(nil)
    if not cfg then
      return { ok = false, error = cerr, applied = applied }
    end
    local opts = { ctx = M.resolve_ctx(input, ctx) }
    local runner, session, _, perr = prepare(opts, cfg, paths)
    if not runner then
      return { ok = false, error = perr, applied = applied }
    end
    schedule_job({ ctx = background_ctx(opts.ctx) }, paths, cfg, runner, session)
    return { ok = true, background = true, applied = applied }
  end

  -- Grant a relaunched review-escalated task a fresh review budget. The reset
  -- happens before the task crosses back to `running`, keeps the last round's
  -- findings as the implementer's feedback, and is journaled — the field patch
  -- plus a note naming the old round and the granted budget — so the relaunch
  -- stays auditable. Any other failure cause leaves the counter alone.
  local function reset_review_budget(paths, task)
    local recover = recover_module()
    if not recover or type(recover.review_budget_reset) ~= "function" then
      return nil
    end
    local ok, reset = pcall(recover.review_budget_reset, task)
    if not ok or type(reset) ~= "table" then
      return nil
    end
    -- Re-read immediately before the write: the budget belongs only to a task
    -- this pilot still owns, failed at the moment it is granted. Another actor
    -- may have moved it since the projection was read, and resetting the round
    -- of a task being reviewed elsewhere would be a phantom budget grant.
    local loaded = type(deps.state.load) == "function" and deps.state.load(paths.root) or nil
    local current = type(loaded) == "table" and loaded.tasks and loaded.tasks[task.id] or nil
    if not current or current.status ~= task.status then
      return nil, "task moved before its review budget could be reset"
    end
    local stored, serr = deps.state.set_fields(paths.root, task.id, { review = reset.review })
    if not stored then
      return nil, serr or "cannot reset the review round budget"
    end
    if type(deps.state.append) == "function" then
      local appended, aerr = pcall(deps.state.append, paths.root, {
        kind = "note",
        task_id = task.id,
        text = reset.note,
      })
      if not appended then
        return nil, aerr or "cannot journal the review round reset"
      end
    end
    return reset
  end

  function runtime.retry(input, ctx)
    input = type(input) == "table" and input or {}
    local paths = project_paths()
    local loaded = deps.state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[input.id]
    if not task then
      return { ok = false, error = "unknown task: " .. tostring(input.id) }
    end
    if task.status ~= "failed" and task.status ~= "stalled" and task.status ~= "abandoned" then
      return { ok = false, error = "task is not failed, stalled or abandoned" }
    end
    -- A task escalated by its review keeps `review.round` at the budget, so a
    -- relaunch would escalate on its first round with no review run at all
    -- (T-20261122-0043). The budget is granted in the same gesture as the move
    -- back to `running`, before the task crosses over.
    local prior_review = type(task.review) == "table" and task.review or nil
    local review_reset, reset_err = reset_review_budget(paths, task)
    if reset_err then
      return { ok = false, error = reset_err }
    end
    -- The transition to `running` belongs to the drain, which is the single
    -- dispatch authority: a retry only parks the task with `slot_wait` and keeps
    -- its original status and phase. The review budget is still granted here,
    -- in the same gesture, so the first review of the relaunch gets a full
    -- budget; if parking fails it is rolled back below.
    -- A human retry is a fresh start: the attempt budget starts again from
    -- zero, so the automatic policy can act on the next failure instead of
    -- seeing a budget the user just reset as already spent.
    retry_attempts[input.id] = nil
    local prior = type(task.failure) == "table" and task.failure or nil
    if prior and type(deps.state.set_fields) == "function" then
      local reset = {}
      for key, value in pairs(prior) do
        reset[key] = value
      end
      reset.attempts = 0
      reset.next_retry_at = nil
      pcall(deps.state.set_fields, paths.root, input.id, { failure = reset })
    end

    local cfg, cerr = load_config(nil)
    if not cfg then
      return { ok = false, error = cerr }
    end
    local opts = { ctx = M.resolve_ctx(input, ctx) }
    local runner, session, _, perr = prepare(opts, cfg, paths)
    if not runner then
      return { ok = false, error = perr }
    end
    local bg = { ctx = background_ctx(opts.ctx) }
    pcall(function()
      maki.log.info("metronome retry bg in=" .. type(opts.ctx) .. " out=" .. type(bg.ctx))
    end)

    -- A retry is a restart, not just a status move — but it never starts the
    -- task on its own authority. `max_parallel` is the only bound, and only
    -- the drain enforces it: the task is parked with the persisted `slot_wait`
    -- flag (keeping its original status and phase, so a task interrupted in
    -- `reviewing` stays `reviewing`) and `pipeline.tick` dispatches it when a
    -- slot is free. The tick moves a task to `running` before spawning it, so
    -- admission is atomic by construction: two simultaneous retries cannot both
    -- take the last slot, because the second one sees the first already in
    -- flight.
    local max_parallel = max_parallel_of(cfg)
    local current = deps.state.load(paths.root)
    local in_flight, cap, free = slot_counts(current and current.tasks or {},
      max_parallel, input.id)
    local waiting = free <= 0
    local reason = waiting and wait_slot_reason() or REQUEUE_FOR_DISPATCH
    local marked, merr = mark_slot_wait(paths, input.id, reason)
    if not marked then
      -- The task was never parked, so it will not be relaunched: undo the
      -- review budget grant rather than leave a grant that never corresponded
      -- to a relaunch, and journal the rollback.
      if review_reset and prior_review then
        pcall(deps.state.set_fields, paths.root, input.id, { review = prior_review })
        if type(deps.state.append) == "function" then
          pcall(deps.state.append, paths.root, {
            kind = "note",
            task_id = input.id,
            text = "review budget reset rolled back: the task was never parked for dispatch",
          })
        end
      end
      return { ok = false, error = merr }
    end
    log(paths, string.format("task %s: queued for dispatch (%s)", tostring(input.id), reason))
    -- Arm the drain: `pipeline.tick` is the single dispatch authority, so even
    -- a retry that hangs cannot hold it, and no worktree is run twice.
    schedule_job(bg, paths, cfg, runner, session)
    local after = deps.state.load(paths.root)
    local queued = after and after.tasks and after.tasks[input.id] or nil
    return {
      ok = true,
      background = true,
      requeued = true,
      waiting = waiting or nil,
      wait_reason = waiting and reason or nil,
      slot_wait = waiting and {
        reason = reason,
        in_flight = in_flight,
        max_parallel = cap,
      } or nil,
      task = queued,
    }
  end

  -- Statuses a task can be stopped from: it is doing something, and stopping it
  -- is a decision, not a cleanup.
  local STOPPABLE = {
    running = true,
    verifying = true,
    reviewing = true,
    merging = true,
    deploying = true,
  }

  -- An abandoned task leaves two kinds of GitHub debris: the PR the pipeline
  -- attached to the task, which `close_open_pr` closes, and a PR the gate
  -- opened without ever attaching it, which is only visible by branch name.
  -- Prune is the reconciler that closes the second kind and deletes both
  -- branches. It only cleans what the user explicitly abandoned (or what is
  -- gone from the journal): a failed or stalled task keeps its branch and its
  -- open PR because `metronome_retry` resumes from them. It runs after every
  -- abandon/stop, best effort: the decision to abandon already stands, and a
  -- GitHub failure must not turn it into an error.
  local function prune_after_abandon()
    local called, result = pcall(runtime.prune, {})
    if not called then
      return { ok = false, error = tostring(result) }
    end
    return result
  end

  -- Stop an in-flight task: cancel its spawn (which ends the role session it
  -- opened) and park it as `abandoned` with a reason the journal keeps. A
  -- stopped task is restartable with `retry`.
  function runtime.stop(input)
    input = type(input) == "table" and input or {}
    local paths = project_paths()
    local loaded = deps.state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[input.id]
    if not task then
      return { ok = false, error = "unknown task: " .. tostring(input.id) }
    end
    if not STOPPABLE[task.status] then
      return { ok = false, error = "task is not running: " .. tostring(task.status) }
    end
    local handle = task_handles[input.id]
    if handle and type(handle.cancel) == "function" then
      pcall(handle.cancel, handle)
    end
    task_handles[input.id] = nil
    close_open_pr(paths, input.id)
    local moved, err = deps.state.transition(paths.root, input.id, "abandoned", {
      reason = "stopped by the user",
    })
    if not moved then
      return { ok = false, error = err }
    end
    return { ok = true, task = moved, stopped = true, prune = prune_after_abandon() }
  end

  function runtime.abandon(input)
    local paths = project_paths()
    close_open_pr(paths, input.id)
    local moved, err = deps.state.transition(paths.root, input.id, "abandoned", { reason = "abandoned by the user" })
    if not moved then
      return { ok = false, error = err }
    end
    return { ok = true, task = moved, prune = prune_after_abandon() }
  end

  function runtime.delete(input)
    local paths = project_paths()
    if type(deps.state.delete) ~= "function" then
      return { ok = false, error = "state.delete is not wired" }
    end
    local loaded = deps.state.load(paths.root)
    local task = loaded and loaded.tasks and loaded.tasks[input.id]
    if not task then
      return { ok = false, error = "unknown task: " .. tostring(input.id) }
    end
    -- Archive first: the snapshot must exist even if the journal is pruned
    -- later, and it must not depend on the slow network cleanup below.
    local archived = nil
    if type(deps.state.archive) == "function" then
      local sheet = nil
      if is_non_empty(paths.tasks) then
        sheet = fs.read(fs.joinpath(paths.tasks, task.id .. ".md"))
      end
      local path = deps.state.archive(paths.root, task, { sheet = sheet })
      archived = path
    end
    -- Hide the task now. The panel reads the projection, so it updates as
    -- soon as this returns, without waiting for GitHub.
    local ok, err = deps.state.delete(paths.root, input.id)
    if not ok then
      return { ok = false, error = err }
    end
    -- The slow part is the network: closing the PR and deleting the remote
    -- branch. It runs off the caller's turn; if it fails, the journal already
    -- says the task is gone and `prune` repairs the leftover.
    local branch = type(task.branch) == "string" and task.branch or nil
    local pr = type(task.pr) == "table" and task.pr or nil
    spawn(function()
      if pr and pr.state == "open" and type(deps.git.pr_close) == "function" then
        pcall(deps.git.pr_close, pr.number or pr.url, { gh = "gh" })
      end
      if is_non_empty(branch) and type(deps.git.delete_branch) == "function" then
        pcall(deps.git.delete_branch, paths.repo, branch, { remote = "origin" })
      end
    end)
    return { ok = true, deleted = input.id, archived = archived }
  end

  -- The archive a delete leaves behind: a self-contained snapshot per task,
  -- readable without replaying the journal.
  function runtime.archive(input)
    local paths = project_paths()
    if type(deps.state.archived) ~= "function" then
      return { ok = false, error = "state.archived is not wired" }
    end
    local list = deps.state.archived(paths.root)
    return { ok = true, archived = list, count = #list }
  end

  -- Reconcile GitHub with the journal: an open PR or a remote branch whose
  -- task is explicitly abandoned, or gone from the journal, is an orphan.
  -- Prevention (closing on stop/abandon/delete) only covers what happens after
  -- it ships; this repairs what is already there.
  --
  -- A task that can still produce work is preserved whole: its remote branch,
  -- its open PR and its checkpoints are what a retry or a resume needs. That
  -- includes the failed and stalled statuses — they are retryable by
  -- construction, not dead. A terminal task (merged, deployed) is left to the
  -- merge cleanup, which is the only step that owns deleting its branch. Only
  -- an explicitly abandoned task is cleaned, plus a branch or PR whose task is
  -- absent from the journal (`task_deleted`).
  local PRESERVED = {
    ready = true,
    qualifying = true,
    awaiting_answers = true,
    running = true,
    verifying = true,
    reviewing = true,
    changes_requested = true,
    pr_open = true,
    merging = true,
    deploying = true,
    failed = true,
    stalled = true,
    merged = true,
    deployed = true,
  }

  -- Why a preserved task is preserved. The reason is part of the contract: a
  -- human reading `metronome_prune` must see that a failed task was kept on
  -- purpose, not that prune forgot about it.
  local KEEP_REASON = {
    failed = "failed (retryable)",
    stalled = "stalled (retryable)",
    merged = "terminal, merge owns cleanup",
    deployed = "terminal, merge owns cleanup",
  }

  local function keep_reason(status)
    return KEEP_REASON[status] or "in progress"
  end

  -- `git.delete_branch` returns `nil, err` on bad arguments and otherwise a
  -- table that reports the remote and local sides separately (see git.lua).
  -- The remote delete is what prune promises, so a raise, a nil result or a
  -- `remote_error` all mean the remote branch is still there. A fake that only
  -- returns `{ ok = true }` counts as success.
  local function remote_branch_gone(res)
    if type(res) ~= "table" then return false end
    if res.remote_error then return false end
    return (res.remote_deleted or res.remote_missing or res.ok) and true or false
  end

  -- `git.pr_close` returns `nil, err` on failure and `{ closed = true }` on
  -- success. A raised error or a nil result is a close that did not happen.
  local function pr_closed_ok(res)
    return type(res) == "table" and res.closed == true
  end

  function runtime.prune(_input)
    local paths = project_paths()
    local cfg, cerr = load_config(nil)
    if not cfg then
      return { ok = false, error = cerr }
    end
    if type(deps.git.list_open_prs) ~= "function"
      or type(deps.git.list_branches) ~= "function" then
      return { ok = false, error = "git module cannot list PRs or branches" }
    end

    local loaded = deps.state.load(paths.root) or { tasks = {} }
    local preserved_branches = {}
    local preserved_by_number, preserved_by_url = {}, {}
    local abandoned_branches = {}
    local abandoned_by_number, abandoned_by_url = {}, {}
    local function index_pr(by_number, by_url, pr, value)
      if type(pr) ~= "table" then return end
      if pr.number ~= nil then by_number[tostring(pr.number)] = value end
      if type(pr.url) == "string" then by_url[pr.url] = value end
    end
    for _, task in pairs(loaded.tasks or {}) do
      if task.status == "abandoned" then
        if type(task.branch) == "string" then
          abandoned_branches[task.branch] = task.id
        end
        -- A task that lost its `branch` string but still owns an open PR must
        -- be reported as abandoned, not as gone: key the cleanup on the PR
        -- identity too, so the reason and the task id stay accurate.
        index_pr(abandoned_by_number, abandoned_by_url, task.pr, task.id)
      else
        -- Anything not explicitly abandoned is preserved: an unknown status
        -- is not proof the task is dead, and deleting its branch is
        -- irreversible. The known preserved statuses drive the reported
        -- reason; a status this table does not know yet is still kept.
        local entry = {
          task = task.id,
          reason = PRESERVED[task.status] and keep_reason(task.status) or "in progress",
        }
        if type(task.branch) == "string" then
          preserved_branches[task.branch] = entry
        end
        index_pr(preserved_by_number, preserved_by_url, task.pr, entry)
      end
    end

    local prefix = (cfg.git and cfg.git.branch_prefix) or "metronome/"
    local closed, deleted, kept, errors, summary = {}, {}, {}, {}, {}
    local kept_branches = {}

    local function keep_reason_text(reason)
      -- "failed (retryable)" reads as "failed, retryable" inside the summary's
      -- own parentheses: `kept (failed, retryable): ...`.
      local head, inner = reason:match("^(.-) %((.-)%)$")
      if head then return head .. ", " .. inner end
      return reason
    end

    local function keep(branch, task, reason, number)
      if kept_branches[branch] then
        return
      end
      kept_branches[branch] = true
      kept[#kept + 1] = { task = task, branch = branch, number = number, reason = reason }
      summary[#summary + 1] = string.format("kept (%s): %s branch %s",
        keep_reason_text(reason), task or "?", branch)
    end

    local function forget(branch, task, reason)
      deleted[#deleted + 1] = { branch = branch, task = task, reason = reason }
      if task then
        summary[#summary + 1] = string.format("deleted (%s): %s branch %s", reason, task, branch)
      else
        summary[#summary + 1] = string.format("deleted (%s): branch %s", reason, branch)
      end
    end

    local prs, perr = deps.git.list_open_prs({ repo = paths.repo, gh = "gh" })
    if not prs then
      return { ok = false, error = perr }
    end
    local pr_branches = {}
    for _, pr in ipairs(prs) do
      local head = tostring(pr.head or "")
      if head:sub(1, #prefix) == prefix then
        pr_branches[head] = true
        local function by_pr(by_number, by_url)
          local found = by_number[tostring(pr.number)]
          if not found and type(pr.url) == "string" then
            found = by_url[pr.url]
          end
          return found
        end
        local owner = preserved_branches[head] or by_pr(preserved_by_number, preserved_by_url)
        if owner then
          keep(head, owner.task, owner.reason, pr.number)
        else
          local task = abandoned_branches[head] or by_pr(abandoned_by_number, abandoned_by_url)
          local reason = task and "abandoned" or "gone"
          local called, closed_res = pcall(deps.git.pr_close, pr.number, { gh = "gh", worktree = paths.repo })
          local ok = called and pr_closed_ok(closed_res)
          if ok then
            closed[#closed + 1] = { number = pr.number, branch = head, task = task, reason = reason }
            -- Name the close decision in the summary too: a human reading the
            -- output must see which PR was closed and why, not just which
            -- branch went away.
            if task then
              summary[#summary + 1] = string.format("closed (%s): %s #%s branch %s",
                reason, task, tostring(pr.number), head)
            else
              summary[#summary + 1] = string.format("closed (%s): #%s branch %s",
                reason, tostring(pr.number), head)
            end
            -- A closed PR leaves a branch nobody will read: drop it too, but
            -- only report it deleted if the delete actually succeeded.
            if type(deps.git.delete_branch) == "function" then
              local called_del, delete_res = pcall(deps.git.delete_branch, paths.repo, head, { remote = "origin" })
              if called_del and remote_branch_gone(delete_res) then
                forget(head, task, reason)
              else
                errors[#errors + 1] = {
                  branch = head,
                  error = (type(delete_res) == "table" and delete_res.remote_error) or "delete failed",
                }
              end
            end
          else
            errors[#errors + 1] = { number = pr.number, error = "close failed" }
          end
        end
      end
    end

    local branches, berr = deps.git.list_branches(paths.repo, "origin", { pattern = prefix .. "*" })
    if not branches then
      return { ok = false, error = berr, closed = closed, kept = kept, summary = summary }
    end
    for _, branch in ipairs(branches) do
      local owner = preserved_branches[branch]
      if owner then
        keep(branch, owner.task, owner.reason)
      elseif not pr_branches[branch] then
        local task = abandoned_branches[branch]
        local reason = task and "abandoned" or "gone"
        local called, delete_res = pcall(deps.git.delete_branch, paths.repo, branch, { remote = "origin" })
        if called and remote_branch_gone(delete_res) then
          forget(branch, task, reason)
        else
          errors[#errors + 1] = {
            branch = branch,
            error = (type(delete_res) == "table" and delete_res.remote_error) or "delete failed",
          }
        end
      end
    end

    return {
      ok = #errors == 0,
      closed = closed,
      deleted = deleted,
      kept = kept,
      summary = summary,
      errors = errors,
    }
  end

  function runtime.calibrate(input)
    local paths = project_paths()
    local result, err = deps.calibrate.run({
      repo = paths.repo,
      root = paths.root,
      dry_run = input and input.dry_run,
    })
    if not result then
      return { ok = false, error = err }
    end
    return { ok = true, result = result }
  end

  -- Read the config, or update it. `input.answers` (or a flat key=value table)
  -- is merged with the config on disk, so changing one model does not reset
  -- the checks or the merge/deploy policy. The agent uses this to configure
  -- Metronome itself while the mode guard blocks write/edit/bash.
  function runtime.config(input)
    local paths = project_paths()
    local current, current_err = current_answers(paths)
    if current_err then
      return { ok = false, error = "existing config is invalid: " .. current_err }
    end
    local answers = type(input) == "table" and (input.answers or input) or nil
    local updating = type(answers) == "table" and next(answers) ~= nil
    if updating then
      local normalized = normalize_init(input, paths, current)
      -- The base branch is where every task branch starts and what every PR
      -- merges into: a typo must fail here, not on the first task.
      if type(deps.git.list_branches) == "function" and normalized.base_ref then
        local branches = deps.git.list_branches(paths.repo, "origin", { pattern = normalized.base_ref })
        if branches and #branches == 0 then
          return {
            ok = false,
            error = "base branch not found on origin: " .. tostring(normalized.base_ref),
          }
        end
      end
      local refusal = preflight_refusal(normalized)
      if refusal then
        return refusal
      end
      fs.mkdir(paths.root, { parents = true })
      fs.write(paths.config, render_config(normalized))
      local cfg, errors = deps.config.load(paths.config)
      if not cfg then
        return { ok = false, error = table.concat(errors or { "invalid config" }, "; ") }
      end
      return {
        ok = true,
        path = paths.config,
        root = paths.root,
        repo = paths.repo,
        answers = normalized,
        updated = true,
      }
    end
    return {
      ok = true,
      path = paths.config,
      root = paths.root,
      repo = paths.repo,
      answers = current,
      llm_output = fs.read(paths.config),
    }
  end

  -- The panel's `a`: push the pending round into the chat exactly as a
  -- background qualification would, so the agent comes back to the user with
  -- the native question prompt instead of the panel printing text nobody can
  -- answer.
  function runtime.ask_questions(_input, ctx)
    local paths = p()
    local round = deps.questions.round(deps.state, paths.root)
    local questions = (round and round.questions) or {}
    if #questions == 0 then
      return { ok = false, error = "no pending questions" }
    end
    local sid = type(ctx) == "table" and ctx.session or ctx_session_id(ctx)
    if not sid and maki.session and type(maki.session.current) == "function" then
      local ok, current = pcall(maki.session.current)
      if ok then
        sid = current
      end
    end
    if not sid then
      return { ok = false, error = "no session to ask in" }
    end
    if not ask_in_chat({ session = sid }, questions) then
      return { ok = false, error = "cannot reach the chat session" }
    end
    return { ok = true, asked = #questions, session = sid }
  end

  function runtime.panel(input)
    local paths = p()
    local render = deps.ui_render
    local panel_mod = deps.ui_panel
    if not render or not panel_mod then
      return { ok = false, error = "panel modules are not loaded" }
    end
    if not runtime.panel_handle then
      local made, err = panel_mod.new({
        render = render,
        state = deps.state,
        root = paths.root,
        runtime = runtime,
        ask = function()
          return runtime.ask_questions({}, nil)
        end,
      })
      if not made then
        return { ok = false, error = err }
      end
      runtime.panel_handle = made
    end
    local action = (input and input.action) or "toggle"
    if action == "open" then
      local ok, err = panel_mod.open(runtime.panel_handle)
      if not ok then
        return { ok = false, error = err }
      end
    elseif action == "close" then
      panel_mod.close(runtime.panel_handle)
    else
      local ok, err = panel_mod.toggle(runtime.panel_handle)
      if ok == nil then
        return { ok = false, error = err }
      end
    end
    return { ok = true, open = runtime.panel_handle.open }
  end

  function runtime.resume(_input)
    local paths = project_paths()
    if not fs.read(paths.config) then
      return { ok = true, resumed = {}, errors = {} }
    end
    local cfg, cerr = load_config(nil)
    if not cfg then
      return { ok = false, error = cerr }
    end
    local opts = { ctx = background_ctx(nil) }
    local runner, session, _, perr = prepare(opts, cfg, paths)
    if not runner then
      return { ok = false, error = perr }
    end

    -- Select the interrupted tasks, then park each one for the drain. A resume
    -- never walks a task to `running` on its own authority and never spawns it:
    -- a reload that started every interrupted task at once is exactly the
    -- `max_parallel` bypass this fixes. `pipeline.tick` is the single dispatch
    -- authority; it sees the persisted `slot_wait` flag as a candidate once a
    -- slot is free and clears the flag in the same transition. The task keeps
    -- its original status and phase, so a task interrupted in `reviewing` stays
    -- `reviewing` while it waits and a `/reload` replays the wait.
    local max_parallel = max_parallel_of(cfg)
    local selected, err = deps.pipeline.resume(deps.state, paths.root, {
      apply = false,
      -- The same policy and bounds the drain uses, so a resume never retries
      -- past the budget the project set.
      recover = recover_module(),
      max_attempts = recover_opts(cfg).max_attempts,
    })
    if not selected then
      return { ok = false, error = err }
    end
    local requeued, refused, live, skipped = {}, {}, {}, {}
    for _, entry in ipairs(selected.resumed or {}) do
      local id = type(entry) == "table" and entry.id or nil
      -- The status the entry was selected from. Every entry `pipeline.resume`
      -- returns carries it; it is what the compare-and-set below re-checks.
      local expected = type(entry) == "table" and entry.from or nil
      if id and task_handles[id] ~= nil then
        -- A resume can run mid-session, while tasks are still live. A task that
        -- still holds a spawn handle is not interrupted: parking it as
        -- `slot_wait` would drop it out of the in-flight count, let the drain
        -- re-dispatch the same worktree a second time and admit another task
        -- into its slot — the `max_parallel` bypass this change removes.
        entry.live = true
        live[#live + 1] = id
        log(paths, string.format("task %s: still live, resume leaves it alone", tostring(id)))
      elseif id then
        local current = deps.state.load(paths.root)
        local task = current and current.tasks and current.tasks[id] or nil
        -- Compare-and-set, the guard the `apply = true` path always had: the
        -- selection was read once, before this loop, and a resume can run
        -- mid-session while a late verdict, a scheduler tick or a second resume
        -- moves the task. Parking it from a status it no longer holds would
        -- dispatch a `failed` task the retryability filter excluded (a run that
        -- just failed non-retryably and lost its handle) or leave a `merged`
        -- task parked forever, which `tick` never dispatches. Skip such an
        -- entry instead of marking it.
        local lost = not task
          or (expected ~= nil and task.status ~= expected)
          or not RESUME_STATUSES[task.status]
        if lost then
          entry.skipped = true
          if not task then
            entry.reason = "status unreadable while resuming"
          elseif expected ~= nil and task.status ~= expected then
            entry.reason = string.format("status already moved to %s", tostring(task.status))
          else
            entry.reason = string.format("status %s is not resumable", tostring(task.status))
          end
          skipped[#skipped + 1] = { id = id, skipped = true, reason = entry.reason }
          log(paths, string.format("task %s: resume skips it (%s)",
            tostring(id), entry.reason))
        else
          local in_flight, cap, free = slot_counts(
            current and current.tasks or {}, max_parallel, id)
          local waiting = free <= 0
          local reason = waiting and wait_slot_reason() or REQUEUE_FOR_DISPATCH
          local marked, merr = mark_slot_wait(paths, id, reason)
          if marked then
            entry.requeued = true
            entry.waiting = waiting or nil
            entry.wait_reason = reason
            entry.slot_wait = waiting and {
              reason = reason,
              in_flight = in_flight,
              max_parallel = cap,
            } or nil
            requeued[#requeued + 1] = entry
            if waiting then
              refused[#refused + 1] = id
            end
            log(paths, string.format("task %s: queued on resume (%s)", tostring(id), reason))
          else
            log(paths, string.format("task %s: cannot queue on resume: %s",
              tostring(id), tostring(merr)))
          end
        end
      end
    end
    -- A resume is the repair path: `/metronome resume` and the auto-resume
    -- after `/reload` must not leave a drain flag a dead host left behind. Reset
    -- the flag and its timestamp, drop any stale watchdog, and arm exactly one
    -- pass below so the queue starts moving again with no second /reload.
    scheduler_running = false
    scheduler_pass_since = nil
    scheduler_claim = nil
    scheduler_executing = false
    scheduler_last_pass_at = now_ms()
    watchdog_fires = 0
    disarm_watchdog()
    -- Always drain after a resume, even when no task was active: a task that
    -- was queued (`ready`) when the host died has no session to revive, and
    -- without a drain it would wait for the next submit to be noticed.
    schedule_job(opts, paths, cfg, runner, session)
    return {
      ok = true,
      resumed = selected.resumed,
      errors = selected.errors,
      requeued = requeued,
      waiting = refused,
      live = live,
      skipped = skipped,
    }
  end

  function runtime.feedback(input)
    local paths = project_paths()
    local result, err = deps.calibrate.feedback(paths.root, input)
    if not result then
      return { ok = false, error = err }
    end
    -- The feedback is ingested: drive the tasks it concerns now, instead of
    -- waiting for a new submission. A workflow must never stay stopped after a
    -- human did something. Ingestion already happened, so a drain that cannot
    -- start is reported as `ok = true, background = false, error = ...`: the
    -- human's intervention is not lost, only the immediate drain is missing.
    local cfg, cerr = load_config(nil)
    if not cfg then
      return { ok = true, background = false, error = cerr, result = result }
    end
    local opts = { ctx = background_ctx(nil) }
    local runner, session, _, perr = prepare(opts, cfg, paths)
    if not runner then
      return { ok = true, background = false, error = perr, result = result }
    end
    schedule_job(opts, paths, cfg, runner, session)
    return { ok = true, result = result, background = true }
  end

  -- Natural-language routing mode. `input.value` is "on" or "off"; without a
  -- value the call only reports the current flag. Turning the mode on refuses
  -- an unbound project: the user must run `/metronome init` first, so the
  -- models, checks and merge/deploy policy are chosen, not guessed.
  local function current_session_id()
    if maki.session and type(maki.session.current) == "function" then
      local ok, sid = pcall(maki.session.current)
      if ok and type(sid) == "string" and sid ~= "" then
        return sid
      end
    end
    return nil
  end

  function runtime.mode(input)
    local paths = p()
    local value = type(input) == "table" and input.value or nil
    if value == "on" or value == "off" then
      if value == "on" and not fs.read(paths.config) then
        return { ok = false, error = "project is not bound; run /metronome init first" }
      end
      fs.mkdir(paths.root, { parents = true })
      local written, err = deps.mode.set(paths.root, value, current_session_id())
      if written == nil then
        return { ok = false, error = err }
      end
    end
    return {
      ok = true,
      mode = deps.mode.enabled(paths.root) and "on" or "off",
      root = paths.root,
    }
  end

  function runtime.mode_enabled(opts)
    local paths = p(opts)
    return deps.mode.enabled(paths.root)
  end

  function runtime.main_session()
    local paths = p()
    return deps.mode.main_session(paths.root)
  end

  -- The `/metronome on` and `/metronome off` subcommands dispatch by name, so
  -- the runtime exposes one method per subcommand.
  function runtime.on(_input)
    return runtime.mode({ value = "on" })
  end

  function runtime.off(_input)
    return runtime.mode({ value = "off" })
  end

  function runtime.start_pending()
    runtime.run_pending()
  end

  return runtime
end

return M
