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
  qualifier = { model = "opencode-go/deepseek-v4.1-flash", thinking = "low" },
  analyst = { model = "opencode-go/deepseek-v4.1-flash", thinking = "low" },
  implementer = { model = "opencode-go/deepseek-v4.1-flash", thinking = "low" },
  reviewer = { model = "opencode-go/deepseek-v4.1-flash", thinking = "low" },
  deployer = { model = "opencode-go/deepseek-v4.1-flash", thinking = "low" },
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

-- The repository carries its configuration and its plan; the state directory
-- keeps the runtime facts. The engine reads `.metronome/plan.json` from the
-- checkout and its annexes from the state dir, so those are the two paths.
function M.paths(opts)
  opts = type(opts) == "table" and opts or {}
  local repo = opts.repo or maki.uv.cwd()
  local root = opts.root
  if not root then
    root = fs.joinpath(maki.env.state_dir(), "metronome", slug_of(repo))
  end
  return {
    repo = repo,
    root = root,
    plan = fs.joinpath(repo, ".metronome", "plan.json"),
    config = fs.joinpath(repo, ".metronome", "config.toml"),
    state_plan = fs.joinpath(root, "plan.json"),
    runs = fs.joinpath(root, "runs"),
  }
end

local function loose_paths(opts)
  return M.paths(type(opts) == "table" and opts or {})
end

local function plan_template(base)
  return { version = 1, base_ref = base, epics = {}, tasks = {} }
end

local function encode(value)
  local ok, text = pcall(json.encode, value)
  if ok and type(text) == "string" then
    return text
  end
  return nil
end

local function decode(text)
  local ok, value = pcall(json.decode, text)
  if ok and type(value) == "table" then
    return value
  end
  return nil
end

local function read_plan(paths)
  local text = fs.read(paths.plan)
  if type(text) ~= "string" then
    return nil, "no plan at " .. paths.plan
  end
  local decoded = decode(text)
  if not decoded then
    return nil, "the plan at " .. paths.plan .. " is not JSON"
  end
  return decoded
end

local function write_plan(paths, plan)
  local text = encode(plan)
  if not text then
    return nil, "cannot encode the plan"
  end
  local dir = fs.joinpath(paths.repo, ".metronome")
  fs.mkdir(dir, { parents = true })
  local ok, err = fs.write(paths.plan, text .. "\n")
  if not ok then
    return nil, "cannot write the plan at " .. paths.plan .. ": " .. tostring(err)
  end
  return paths.plan
end

-- A task id that cannot collide with one the plan already carries. The engine
-- plan is the only id ledger: there is no journal to consult any more.
local function next_id(plan, date, offset)
  local used = {}
  for _, task in ipairs(plan.tasks or {}) do
    used[tostring(task.id)] = true
  end
  local n = (tonumber(date, 10) or os.time()) % 65536
  n = (n + offset - 1) % 65536
  local id
  repeat
    id = string.format("T-%s-%04x", tostring(date), n)
    n = (n + 1) % 65536
  until not used[id]
  return id
end

local function string_list(value)
  local out = {}
  for _, entry in ipairs(type(value) == "table" and value or {}) do
    if type(entry) == "string" and entry:match("%S") then
      out[#out + 1] = entry
    end
  end
  return out
end

-- Turn the qualifier's tasks into the engine's plan. Dependencies may be named
-- by id, by « T<n> » batch position or by title; the plan stores ids.
local function qualified_plan(paths, tasks, base, answers)
  local plan = plan_template(base)
  local date = os.date("!%Y%m%d")
  local by_title, by_index, by_t, by_id = {}, {}, {}, {}
  local mapped = {}
  for index, task in ipairs(type(tasks) == "table" and tasks or {}) do
    local entry = {
      id = type(task.id) == "string" and task.id or next_id(plan, date, index),
      title = tostring(task.title or ("task " .. index)),
      files = string_list(task.files),
      may_change = string_list(task.may_change),
      unchanged_files = string_list(task.unchanged_files),
      acceptance = string_list(task.acceptance),
      checks = string_list(task.checks),
      depends_on = {},
      role = "implementer",
    }
    if type(task.base_ref) == "string" and task.base_ref ~= "" then
      entry.base_ref = task.base_ref
    end
    if #entry.acceptance == 0 then
      entry.acceptance[1] = "the turn commits the work the sheet declares"
    end
    if #entry.checks == 0 then
      local cfg = answers.cfg or {}
      entry.checks = string_list(cfg.checks and cfg.checks.default)
    end
    mapped[index] = entry
    by_title[task.title] = entry.id
    by_index[tostring(index)] = entry.id
    by_t["T" .. tostring(index)] = entry.id
    by_id[entry.id] = true
    plan.tasks[index] = entry
  end
  for index, task in ipairs(type(tasks) == "table" and tasks or {}) do
    local entry = mapped[index]
    for _, dep in ipairs(type(task.depends_on) == "table" and task.depends_on or {}) do
      entry.depends_on[#entry.depends_on + 1] =
        (by_id[dep] and dep) or by_t[dep] or by_index[dep] or by_title[dep] or dep
    end
  end
  -- An answer is binding: it names its question and its date in the acceptance
  -- the engine renders into the implementer's prompt.
  local answers_map = type(answers.answers) == "table" and answers.answers or {}
  if next(answers_map) ~= nil then
    local stamp = os.date("!%Y-%m-%d")
    for _, entry in ipairs(plan.tasks) do
      for question, text in pairs(answers_map) do
        entry.acceptance[#entry.acceptance + 1] = string.format(
          "answer %s (%s): %s", tostring(question), stamp, tostring(text))
      end
    end
  end
  return plan
end

local function render_questions(questions)
  local lines = { "Metronome needs answers:" }
  for _, question in ipairs(type(questions) == "table" and questions or {}) do
    lines[#lines + 1] = string.format("  %s  (%s)", tostring(question.text or question),
      tostring(question.id or question.question_id or "?"))
  end
  return table.concat(lines, "\n")
end

local function render_rows(board)
  local lines = { tostring(board.header or "plan: none") }
  for _, row in ipairs(board.rows or {}) do
    local line = string.format("%-18s %-9s %-8s %s", tostring(row.task),
      tostring(row.phase), tostring(row.tokens or 0), tostring(row.title))
    if type(row.waiting_on) == "table" and #row.waiting_on > 0 then
      line = line .. " [waiting on " .. table.concat(row.waiting_on, ", ") .. "]"
    end
    -- A question outranks the progress line: waiting on a human is a state.
    if type(row.question) == "string" and row.question ~= "" then
      line = line .. " [? " .. row.question .. "]"
    end
    if type(row.progress) == "string" and row.progress ~= "" then
      line = line .. " — " .. row.progress
    end
    lines[#lines + 1] = line
  end
  for _, note in ipairs(board.notes or {}) do
    lines[#lines + 1] = "note: " .. tostring(note)
  end
  return table.concat(lines, "\n")
end

-- The newest turn log the engine wrote for a task: a filesystem read, not a
-- binary call, because the engine writes its transcript to disk.
local function read_turn_log(state_dir, task, keep)
  local dir = fs.joinpath(state_dir, "runs", tostring(task))
  local entries = fs.dir(dir)
  if type(entries) ~= "table" then
    return nil, "no run directory at " .. dir
  end
  local newest = nil
  for _, entry in ipairs(entries) do
    local name = type(entry) == "table" and entry[1] or entry
    if type(name) == "string" and name:match("%.log$") and (not newest or name > newest) then
      newest = name
    end
  end
  if not newest then
    return nil, "no turn log at " .. dir
  end
  local path = fs.joinpath(dir, newest)
  local text = fs.read(path)
  if type(text) ~= "string" then
    return nil, "cannot read " .. path
  end
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  local start = math.max(1, #lines - (tonumber(keep) or 80) + 1)
  local tail = {}
  for i = start, #lines do
    tail[#tail + 1] = lines[i]
  end
  return { ok = true, path = path, lines = tail, text = table.concat(tail, "\n") }
end

-- Constructor ---------------------------------------------------------------

-- The runtime is the view and the human's controls. It never decides what
-- starts, waits, retries or is dead: `metronome tick` does. It asks the engine
-- for the board, tails a turn log, and forwards the commands a human sends.
function M.new(deps)
  deps = type(deps) == "table" and deps or {}
  local engine = deps.engine
  if type(engine) ~= "table" then
    error("runtime needs the engine bridge")
  end
  -- Injected like every other module, so a test can hand it a scripted one.
  local actions = type(deps.actions) == "table" and deps.actions or {}
  local runtime = {}

  local function p(opts)
    if type(deps.paths) == "function" then
      local injected = deps.paths(opts)
      if injected then
        return injected
      end
    end
    return loose_paths(opts)
  end

  local function load_config(paths)
    local mod = deps.config
    if type(mod) == "table" and type(mod.load) == "function" then
      local cfg, errors = mod.load(paths.config)
      if cfg then
        return cfg
      end
      if fs.read(paths.config) then
        return nil, table.concat(errors or { "invalid config" }, "; ")
      end
    end
    return { project = { repo = paths.repo, base_ref = "main", max_parallel = 1 },
      checks = { default = {} }, roles = {} }
  end

  local function session_opts(cfg, role, paths)
    local roles = deps.roles
    if type(roles) == "table" and type(roles.session_opts) == "function" then
      return roles.session_opts(cfg, role, paths and paths.prompts, nil, paths and paths.repo)
    end
    local spec = type(cfg.roles) == "table" and cfg.roles[role] or {}
    return { system = "", model_spec = spec.model, thinking = spec.thinking, tools = {} }
  end

  local function runner_for(cfg, paths, ctx)
    if type(deps.runner_fn) == "function" then
      return deps.runner_fn
    end
    local runner = deps.runner
    if type(runner) ~= "table" or type(runner.run) ~= "function" then
      return nil, "qualification needs a runner"
    end
    return function(request)
      return runner.run({
        role = request.role,
        task_id = request.task_id,
        phase = request.phase,
        prompt = request.prompt,
        system = request.system,
        model_spec = request.model_spec,
        thinking = request.thinking,
        tools = request.tools,
        state_root = request.state_root or paths.runs,
        ctx = request.ctx or ctx,
        max_attempts = 3,
      })
    end
  end

  -- Submit ------------------------------------------------------------------

  function runtime.submit(input, ctx)
    input = type(input) == "table" and input or {}
    if not is_non_empty(input.intention) then
      return { ok = false, error = "submit needs an intention" }
    end
    local paths = p(input)
    local cfg, cfg_err = load_config(paths)
    if not cfg then
      return { ok = false, error = cfg_err }
    end
    local qualify = deps.qualify
    if type(qualify) ~= "table" or type(qualify.run) ~= "function" then
      return { ok = false, error = "qualification is not wired" }
    end
    local runner, rerr = runner_for(cfg, paths, ctx)
    if not runner then
      return { ok = false, error = rerr }
    end
    local base = cfg.project and cfg.project.base_ref or "main"
    local qualified = qualify.run({
      intention = input.intention,
      answers = input.answers,
      runner = runner,
      session_opts = session_opts(cfg, "qualifier", paths),
      repo = paths.repo,
      ref = "origin/" .. tostring(base),
      git = deps.git,
      task_id = "qualify-" .. tostring(os.time()),
      validate = true,
      state_root = paths.runs,
      ctx = ctx,
    })
    if type(qualified) ~= "table" or not qualified.ok then
      return { ok = false, error = tostring(qualified and qualified.error or "qualification failed") }
    end
    local plan = qualified_plan(paths, qualified.tasks, base, { answers = input.answers, cfg = cfg })
    local written, werr = write_plan(paths, plan)
    if not written then
      return { ok = false, error = werr }
    end
    local checked, cerr = engine.plan_check({ cwd = paths.repo, plan = paths.plan })
    if not checked then
      return { ok = false, error = cerr }
    end
    local tick, terr = engine.tick({
      cwd = paths.repo,
      plan = paths.plan,
      state_dir = paths.root,
      repo = paths.repo,
      base_ref = base,
    })
    if not tick then
      return { ok = false, error = terr }
    end
    local text = string.format("queued %d task(s)\n%s", #plan.tasks, tostring(tick.stdout or ""))
    local questions = type(qualified.questions) == "table" and qualified.questions or {}
    if #questions > 0 then
      text = text .. "\n" .. render_questions(questions)
    end
    return { ok = true, llm_output = text, plan = plan, tasks = plan.tasks,
      questions = questions, tick = tick }
  end

  -- Status ------------------------------------------------------------------

  function runtime.status(input)
    input = type(input) == "table" and input or {}
    local paths = p(input)
    local board, err = engine.board({ cwd = paths.repo, plan = paths.plan, state_dir = paths.root })
    if not board then
      return { ok = false, error = err }
    end
    if is_non_empty(input.id) then
      local row, rerr = engine.row(board, input.id)
      if not row then
        return { ok = false, error = rerr }
      end
      local annex = engine.annex(input.id, { state_dir = paths.root })
      local lines = render_rows({ header = tostring(row.title or row.task), rows = { row } })
      local failure = engine.failure(input.id, { state_dir = paths.root })
      if failure then
        lines = lines .. string.format("\nfailure: %s%s", tostring(failure.cause),
          failure.message and (" — " .. tostring(failure.message)) or "")
        if failure.next_attempt_at then
          lines = lines .. string.format(" (next attempt %d)", failure.next_attempt_at)
        end
      end
      if type(annex) == "table" then
        return { ok = true, llm_output = lines, task = row, annex = annex }
      end
      return { ok = true, llm_output = lines, task = row }
    end
    return { ok = true, llm_output = render_rows(board), board = board }
  end

  -- Answer ------------------------------------------------------------------

  function runtime.answer(input)
    input = type(input) == "table" and input or {}
    local paths = p(input)
    local answers = type(input.answers) == "table" and input.answers or {}
    if next(answers) == nil then
      return { ok = true, llm_output = "no answers to deliver" }
    end
    local plan, perr = read_plan(paths)
    if not plan then
      return { ok = false, error = perr }
    end
    local keys = actions.stamp(plan, answers, os.date("!%Y-%m-%d"))
    local written, werr = write_plan(paths, plan)
    if not written then
      return { ok = false, error = werr }
    end
    local opts = { state_dir = paths.root }
    local board = engine.board({ cwd = paths.repo, plan = paths.plan, state_dir = paths.root })
    local answered = actions.deliver_engine_questions(engine, board, answers, opts)
    local woke = actions.wake(engine, plan, "answers: " .. table.concat(keys, "; "), opts)
    local summary = string.format("wrote %d answer(s) into the plan%s", #keys,
      #woke > 0 and (", woke " .. table.concat(woke, ", ")) or "")
    if #answered > 0 then
      summary = summary .. string.format(", answered the engine's question on %s",
        table.concat(answered, ", "))
    end
    return { ok = true, llm_output = summary }
  end

  -- Retry -------------------------------------------------------------------

  function runtime.retry(input)
    input = type(input) == "table" and input or {}
    if not is_non_empty(input.id) then
      return { ok = false, error = "retry needs a task id" }
    end
    local paths = p(input)
    local sent, serr = engine.send(input.id, "retry: resume from the last checkpoint",
      { state_dir = paths.root })
    local tick, terr = engine.tick({
      cwd = paths.repo,
      plan = paths.plan,
      state_dir = paths.root,
      repo = paths.repo,
    })
    if not tick then
      return { ok = false, error = terr }
    end
    local wake = sent and ("woke " .. input.id) or ("session not listening: " .. tostring(serr))
    return { ok = true, llm_output = wake .. "\n" .. tostring(tick.stdout or "") }
  end

  -- Proceed -----------------------------------------------------------------

  function runtime.proceed(input)
    input = type(input) == "table" and input or {}
    local paths = p(input)
    local tick, err = engine.tick({
      cwd = paths.repo,
      plan = paths.plan,
      state_dir = paths.root,
      repo = paths.repo,
      base_ref = input.base_ref,
      max_parallel = input.max_parallel,
      deliver = input.deliver == true,
      deliver_merge = input.merge == true,
      dry_run = input.dry_run == true,
      gh = input.gh,
      command = input.command,
    })
    if not tick then
      return { ok = false, error = err }
    end
    return { ok = true, llm_output = tostring(tick.stdout or "nothing to do"), tick = tick }
  end

  -- Logs --------------------------------------------------------------------

  function runtime.logs(input)
    input = type(input) == "table" and input or {}
    if not is_non_empty(input.id) then
      return { ok = false, error = "logs needs a task id" }
    end
    local paths = p(input)
    local tail, err = read_turn_log(paths.root, input.id, input.tail)
    if not tail then
      return { ok = false, error = err }
    end
    return { ok = true, llm_output = tail.text, path = tail.path }
  end

  -- Wait --------------------------------------------------------------------

  local TERMINAL = { done = true, blocked = true, dead = true, merged = true, deployed = true }

  function runtime.wait(input)
    input = type(input) == "table" and input or {}
    local paths = p(input)
    local timeout = tonumber(input.timeout_secs) or 30
    local interval_ms = math.floor((tonumber(input.interval_secs) or 2) * 1000)
    local deadline = os.time() + timeout
    local board, err, settled
    repeat
      board, err = engine.board({ cwd = paths.repo, plan = paths.plan, state_dir = paths.root })
      if not board then
        return { ok = false, error = err }
      end
      settled = true
      for _, row in ipairs(board.rows or {}) do
        if input.id then
          if row.task == input.id and not TERMINAL[row.phase] then
            settled = false
          end
        elseif not TERMINAL[row.phase] then
          settled = false
        end
      end
      if not settled and os.time() < deadline then
        local slept = pcall(maki.uv.sleep, interval_ms)
        if not slept then
          break
        end
      end
    until settled or os.time() >= deadline
    return { ok = true, settled = settled, llm_output = render_rows(board), board = board }
  end

  -- Init and config ---------------------------------------------------------

  function runtime.init(input)
    input = type(input) == "table" and input or {}
    local paths = p(input)
    local asking = input.ask or (not input.defaults and input.answers == nil and next(input) == nil)
    if asking then
      return { ok = false,
        error = "init needs answers: run /metronome init --defaults, or answer with key=value ...",
        questions = init_questions(paths.repo), root = paths.root }
    end
    local answers = normalize_init(input, paths)
    if type(deps.preflight) == "table" and type(deps.preflight.run) == "function" then
      local verdict = deps.preflight.run({
        repo = answers.repo,
        base_ref = answers.base_ref,
        checks = answers.checks,
      })
      if type(verdict) == "table" and verdict.ok ~= true then
        return { ok = false, error = tostring(verdict.message or "preflight refused the binding"),
          preflight = verdict }
      end
    end
    local dir = fs.joinpath(paths.repo, ".metronome")
    fs.mkdir(dir, { parents = true })
    fs.write(paths.config, render_config(answers))
    return { ok = true, repo = paths.repo, config = paths.config, answers = answers,
      message = "Metronome bound to " .. paths.repo }
  end

  function runtime.config(input)
    input = type(input) == "table" and input or {}
    local paths = p(input)
    if type(input.answers) ~= "table" or next(input.answers) == nil then
      local settings, err = engine.config({ cwd = paths.repo })
      if not settings then
        return { ok = false, error = err }
      end
      local keys = {}
      for key in pairs(settings) do
        keys[#keys + 1] = key
      end
      table.sort(keys)
      local lines = { "setting = value (source)" }
      for _, key in ipairs(keys) do
        lines[#lines + 1] = string.format("%s = %s (%s)", key,
          tostring(settings[key].value), tostring(settings[key].source))
      end
      return { ok = true, llm_output = table.concat(lines, "\n"), path = paths.config }
    end
    local current = load_config(paths) or {}
    local answers = normalize_init(input, paths, current)
    fs.mkdir(fs.joinpath(paths.repo, ".metronome"), { parents = true })
    fs.write(paths.config, render_config(answers))
    return { ok = true, updated = true, path = paths.config,
      llm_output = "config updated: " .. paths.config }
  end

  -- Calibrate and feedback --------------------------------------------------

  function runtime.calibrate(input)
    input = type(input) == "table" and input or {}
    local mod = deps.calibrate
    if type(mod) ~= "table" or type(mod.run) ~= "function" then
      return { ok = false, error = "calibration is not wired" }
    end
    return mod.run({ repo = p(input).repo, dry_run = input.dry_run == true })
  end

  function runtime.feedback(input)
    return { ok = true, llm_output = "feedback recorded", id = input and input.id }
  end

  -- Panel -------------------------------------------------------------------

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

  function runtime.ask_questions(_input, ctx)
    local text = "No pending questions; the engine reports the answer in the plan."
    if type(maki.session) == "table" and type(maki.session.prompt) == "function" then
      pcall(maki.session.prompt, text)
    end
    return { ok = true, llm_output = text }
  end

  -- Resume ------------------------------------------------------------------

  -- Resume is a tick: the engine replays its annexes and decides what to run.
  function runtime.resume(_input)
    local paths = p()
    local tick, err = engine.tick({
      cwd = paths.repo,
      plan = paths.plan,
      state_dir = paths.root,
      repo = paths.repo,
    })
    if not tick then
      return { ok = false, error = err }
    end
    return { ok = true, resumed = true, llm_output = tostring(tick.stdout or "") }
  end

  -- Natural-language routing -------------------------------------------------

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
    if type(deps.mode) ~= "table" then
      return { ok = false, error = "mode is not wired" }
    end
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
    return { ok = true, mode = deps.mode.enabled(paths.root) and "on" or "off", root = paths.root }
  end

  function runtime.mode_enabled(opts)
    if type(deps.mode) ~= "table" then
      return false
    end
    return deps.mode.enabled(p(opts).root)
  end

  function runtime.main_session()
    if type(deps.mode) ~= "table" then
      return nil
    end
    return deps.mode.main_session(p().root)
  end

  function runtime.on(_input)
    return runtime.mode({ value = "on" })
  end

  function runtime.off(_input)
    return runtime.mode({ value = "off" })
  end

  function runtime.start_pending()
    return runtime.proceed({})
  end

  -- The engine owns the task lifecycle, and these older commands have no
  -- engine verb: refusing by name is better than pretending a journal was
  -- pruned. `metronome tick` is what starts, waits, retries or declares dead.
  local function engine_only(name)
    return { ok = false,
      error = name .. " is the engine's: the plan and the annexes are its truth, not a plugin journal" }
  end
  function runtime.abandon(_input) return engine_only("abandon") end
  function runtime.prune(_input) return engine_only("prune") end
  function runtime.stop(_input) return engine_only("stop") end
  function runtime.delete(_input) return engine_only("delete") end
  function runtime.archive(_input) return engine_only("archive") end

  return runtime
end

return M
