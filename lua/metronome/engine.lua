-- The portable engine, as the plugin sees it.
--
-- Which task starts, whether a turn converged, what its checks said: those are
-- the `metronome` binary's decisions (engine/, Rust). The plugin asks and draws;
-- it never re-derives them. This module is the one place that runs the binary,
-- so every command shape lives in one file, and every function returns
-- `(value, err)` and never raises: a viewer that dies on a missing binary cannot
-- say what is missing.

local M = {}

M.NAME = "metronome"

-- Where the binary comes from: what the caller named, then the engine's own debug
-- build in the checkout -- which is what a contributor has before installing
-- anything -- and finally `metronome` on PATH, which is where the installer puts
-- it. No environment variable: reading one costs the `env` permission, and a
-- module that can run without a permission should not ask for it.
function M.binary(opts)
  opts = opts or {}
  if opts.binary and opts.binary ~= "" then
    return opts.binary
  end
  if opts.cwd then
    local local_build = maki.fs.joinpath(opts.cwd, "engine", "target", "debug", "metronome")
    if maki.fs.metadata(local_build) then
      return local_build
    end
  end
  return M.NAME
end

local function first_line(text)
  for line in (text or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("%s+$", "")
    if trimmed:match("%S") then
      return trimmed
    end
  end
  return nil
end

-- Run the binary. `tail` is the harness's maximum: `board --json` is a document a
-- caller parses, not a diagnostic, and maki caps what it hands back at 1024
-- lines. A plan larger than that answers "nothing a reader can parse" below,
-- which names the read instead of pretending the board was empty.
local function run(argv, opts)
  opts = opts or {}
  local job_opts = {
    cwd = opts.cwd,
    tail = opts.tail or 1024,
  }
  local ok_start, job, err = pcall(maki.fn.jobstart, argv, job_opts)
  if not ok_start then
    err = job
    job = nil
  end
  if not job and tostring(err):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local ok_retry, retry_job, retry_err = pcall(maki.fn.jobstart, argv, job_opts)
    if ok_retry then
      job, err = retry_job, retry_err
    else
      job, err = nil, retry_job
    end
  end
  if not job then
    return nil, "cannot start " .. table.concat(argv, " ") .. ": " .. tostring(err)
  end
  local result, werr = maki.fn.jobwait(job, opts.timeout_ms or 30000)
  if not result then
    return nil, "the engine did not finish: " .. tostring(werr)
  end
  return {
    code = result.exit_code,
    stdout = result.stdout or "",
    stderr = result.stderr or "",
    ok = result.exit_code == 0,
    command = table.concat(argv, " "),
  }
end

M.run = run

-- A refusal is reported with the command and the line the engine printed: the
-- engine names its own finding, and inventing a second message here would hide
-- it behind a paraphrase.
local function refusal(what, result)
  return what .. " refused: " .. (first_line(result.stdout) or first_line(result.stderr) or "no output")
end

local function append_flags(argv, opts)
  if opts.plan then
    argv[#argv + 1] = "--plan"
    argv[#argv + 1] = opts.plan
  end
  if opts.state_dir then
    argv[#argv + 1] = "--state-dir"
    argv[#argv + 1] = opts.state_dir
  end
  return argv
end

-- A sibling module (`actions.lua`) calls the same subcommands with the same
-- quoting and refusal rules: exporting the three pieces is cheaper than a second
-- copy of them.
M.run = run
M.append_flags = append_flags
M.refusal = refusal

-- The board: every task of the plan, with the phase its annex reports. Read, not
-- decided -- `metronome board --json` is the whole contract.
function M.board(opts)
  opts = opts or {}
  local argv = append_flags({ M.binary(opts), "board", "--json" }, opts)
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if not result.ok then
    return nil, refusal("board", result)
  end
  local decoded, decode_err = maki.json.decode(result.stdout)
  if type(decoded) ~= "table" then
    return nil, "board printed nothing a reader can parse: " .. tostring(decode_err)
  end
  return decoded
end

-- One row by task id, or nil and a reason: a viewer asking for a task the plan
-- does not have deserves a name, not an empty table.
function M.row(board, task)
  for _, row in ipairs((board or {}).rows or {}) do
    if row.task == task then
      return row
    end
  end
  return nil, "no task " .. tostring(task) .. " on the board"
end

local function is_non_empty(value)
  return type(value) == "string" and value:match("%S") ~= nil
end

-- One task's annex: the durable record the engine's turn wrapper writes, with
-- the typed failure it left behind when the turn failed. Read, not derived --
-- the engine classified the failure, parsed any announced window and planned
-- `next_attempt_at`; the plugin only reads what the file says.
function M.annex(task, opts)
  opts = opts or {}
  if not is_non_empty(opts.state_dir) then
    return nil, "annex needs a state dir to read"
  end
  local path = maki.fs.joinpath(opts.state_dir, "agents", tostring(task) .. ".json")
  local text = maki.fs.read(path)
  if type(text) ~= "string" then
    return nil, "no annex at " .. path
  end
  local decoded, decode_err = maki.json.decode(text)
  if type(decoded) ~= "table" then
    return nil, "annex is not JSON: " .. tostring(decode_err)
  end
  return decoded
end

-- The typed failure the annex carries, shaped for display. `failure` is the
-- closed cause the engine wrote; `progress` is the message it recorded; and
-- `next_attempt_at` is the engine's own retry deadline, in unix seconds. The
-- plugin never classifies the message and never computes the wait: it shows
-- what the engine decided.
function M.failure(task, opts)
  local annex, err = M.annex(task, opts)
  if not annex then
    return nil, err
  end
  if not is_non_empty(annex.failure) then
    return nil, "the annex for " .. tostring(task) .. " carries no typed failure"
  end
  return {
    cause = annex.failure,
    message = is_non_empty(annex.progress) and annex.progress or nil,
    attempts = tonumber(annex.attempts),
    next_attempt_at = tonumber(annex.next_attempt_at),
    phase = annex.phase,
    at = tonumber(annex.updated_at),
  }, annex
end

-- The plan contract, judged by the engine: named refusals instead of a boolean,
-- so a sheet that lost its acceptance says so.
function M.plan_check(opts)
  opts = opts or {}
  local argv = { M.binary(opts), "plan", "check" }
  if opts.plan then
    argv[#argv + 1] = opts.plan
  end
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if not result.ok then
    return nil, refusal("plan check", result)
  end
  return result.stdout
end

-- The convergence: did the task's own branch stay inside the three lists? The
-- engine answers in one line and a reason, so the plugin reads that line instead
-- of computing a diff of its own -- two engines disagree eventually.
--
-- The answer is a table even when the task diverged: a divergence is a verdict,
-- not a failure to read. `ok` is the verdict; `reason` names the files.
function M.converge(task, opts)
  opts = opts or {}
  local argv = { M.binary(opts), "converge", "check", "--task", task }
  if opts.repo then
    argv[#argv + 1] = "--repo"
    argv[#argv + 1] = opts.repo
  end
  if opts.base_ref then
    argv[#argv + 1] = "--base-ref"
    argv[#argv + 1] = opts.base_ref
  end
  append_flags(argv, opts)
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if result.code ~= 0 and result.code ~= 1 then
    return nil, refusal("converge check", result)
  end
  local verdict = { ok = result.code == 0, reason = nil }
  for line in result.stdout:gmatch("[^\n]+") do
    local word = line:match("^(%a+) changed=")
    if word then
      verdict.ok = word == "converged"
      for key, value in line:gmatch(" (%a+)=(%d+)") do
        verdict[key] = tonumber(value)
      end
    else
      local trimmed = line:gsub("%s+$", "")
      if trimmed:match("%S") and not verdict.reason then
        verdict.reason = trimmed
      end
    end
  end
  return verdict
end

-- The task's own checks: the engine runs the declared commands in the working
-- tree, bounds both ends of their output and writes `<state>/checks/<task>.json`.
-- The report read back is that same file -- the one the board and the delivery
-- gate read -- so a red verdict is a report, not a failure to read. A non-zero
-- exit is the engine's verdict (`ok = false`), never a refused command.
function M.checks_run(task, opts)
  opts = opts or {}
  local argv = { M.binary(opts), "checks", "run", "--task", tostring(task) }
  if opts.cwd then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = opts.cwd
  end
  if opts.state_dir then
    argv[#argv + 1] = "--state-dir"
    argv[#argv + 1] = opts.state_dir
  end
  if opts.plan then
    argv[#argv + 1] = "--plan"
    argv[#argv + 1] = opts.plan
  end
  if opts.timeout_secs then
    argv[#argv + 1] = "--timeout-secs"
    argv[#argv + 1] = tostring(math.floor(tonumber(opts.timeout_secs) or 600))
  end
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  -- 0 is green, 1 is red: both carry a report. Anything else is a refusal.
  if result.code ~= 0 and result.code ~= 1 then
    return nil, refusal("checks run", result)
  end
  local path = opts.report_path
  if not is_non_empty(path) and is_non_empty(opts.state_dir) then
    path = maki.fs.joinpath(opts.state_dir, "checks", tostring(task) .. ".json")
  end
  if not is_non_empty(path) then
    return nil, "checks run has no state dir to read the report from"
  end
  local text = maki.fs.read(path)
  if type(text) ~= "string" then
    return nil, "checks run wrote no report at " .. path
  end
  local decoded, decode_err = maki.json.decode(text)
  if type(decoded) ~= "table" then
    return nil, "checks report is not JSON: " .. tostring(decode_err)
  end
  decoded.report_path = path
  return decoded
end

-- Names and paths -----------------------------------------------------------

-- The worktree is the engine's convention, not a second one: `<state>/worktrees
-- /<task>` on `metronome/<task>`. This only names the path; the engine binary
-- is what creates, reuses and commits it.
function M.worktree_path(root, task_id, opts)
  opts = opts or {}
  local base = opts.worktree_root or maki.fs.joinpath(root, "worktrees")
  return maki.fs.joinpath(base, tostring(task_id))
end

local ACCENTS = {
  ["à"] = "a", ["â"] = "a", ["ä"] = "a", ["á"] = "a", ["ã"] = "a", ["å"] = "a",
  ["ç"] = "c",
  ["é"] = "e", ["è"] = "e", ["ê"] = "e", ["ë"] = "e",
  ["î"] = "i", ["ï"] = "i", ["í"] = "i",
  ["ô"] = "o", ["ö"] = "o", ["ó"] = "o", ["õ"] = "o",
  ["ù"] = "u", ["û"] = "u", ["ü"] = "u", ["ú"] = "u",
  ["ÿ"] = "y", ["ñ"] = "n", ["œ"] = "oe", ["æ"] = "ae",
}

-- A readable slug for an epic branch name. The feature, not the ticket number.
function M.slug(text, max_len)
  local s = tostring(text or ""):lower()
  for from, to in pairs(ACCENTS) do
    s = s:gsub(from, to)
  end
  s = s:gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
  local limit = tonumber(max_len) or 48
  if #s > limit then
    s = s:sub(1, limit):gsub("%-+$", "")
  end
  return s
end

function M.branch_for(task_id, opts)
  opts = opts or {}
  local prefix = opts.branch_prefix or "metronome/"
  local slug = M.slug(opts.title)
  if slug == "" then
    return prefix .. tostring(task_id)
  end
  local short = tostring(task_id):match("([0-9a-fA-F]+)$")
  if short then
    slug = slug .. "-" .. short
  end
  return prefix .. slug
end

-- Implementation turn -------------------------------------------------------

-- The engine cuts or reuses the task's worktree, runs the configured backend,
-- commits what changed, and records the annex. The plugin forwards the task,
-- the repo and the base; it never touches the worktree itself.
--
-- The prompt is the engine's, rendered from a one-task plan built here from the
-- sheet. Feedback and conflict facts are folded into that plan's acceptance so
-- the model still reads the work list it must satisfy.
local function is_string_list(value)
  return type(value) == "table" and #value > 0
end

local function plan_task(task, base, opts)
  local acceptance = {}
  for _, line in ipairs(is_string_list(task.acceptance) and task.acceptance or {}) do
    if type(line) == "string" and line:match("%S") then
      acceptance[#acceptance + 1] = line
    end
  end
  for _, finding in ipairs(type(opts.feedback) == "table" and opts.feedback or {}) do
    if type(finding) == "table" then
      local where = tostring(finding.path or "")
      if type(finding.line) == "number" then
        where = where .. ":" .. tostring(finding.line)
      end
      acceptance[#acceptance + 1] = string.format(
        "review feedback [%s] %s%s",
        tostring(finding.severity or "finding"),
        where ~= "" and (where .. " — ") or "",
        tostring(finding.message or ""))
    end
  end
  local conflict = type(opts.conflict) == "table" and opts.conflict or nil
  if conflict and next(conflict) ~= nil then
    local files = type(conflict.files) == "table" and conflict.files or {}
    acceptance[#acceptance + 1] = "resolve the rebase conflict, keep the intent of both sides, in: "
      .. (#files > 0 and table.concat(files, ", ") or "the conflicted files")
    if type(conflict.base_sha) == "string" and conflict.base_sha ~= "" then
      acceptance[#acceptance + 1] = "the fresh base is " .. conflict.base_sha
    end
    if type(conflict.command) == "string" and conflict.command ~= "" then
      acceptance[#acceptance + 1] = "the conflicting command was `" .. conflict.command .. "`"
    end
  end
  if #acceptance == 0 then
    acceptance[1] = "the turn commits the work the sheet declares"
  end
  local out = {
    id = tostring(task.id),
    title = tostring(task.title or task.id),
    files = is_string_list(task.files) and task.files or {},
    may_change = is_string_list(task.may_change) and task.may_change or {},
    unchanged_files = is_string_list(task.unchanged_files) and task.unchanged_files or {},
    acceptance = acceptance,
    checks = is_string_list(task.checks) and task.checks or {},
    base_ref = base,
    role = "implementer",
  }
  return out
end

local function write_plan(root, task, base, opts)
  local dir = maki.fs.joinpath(root, "plans")
  maki.fs.mkdir(dir, { parents = true })
  local path = maki.fs.joinpath(dir, tostring(task.id) .. ".json")
  local text, err = maki.json.encode({
    version = 1,
    base_ref = base,
    epics = {},
    tasks = { plan_task(task, base, opts) },
  })
  if type(text) ~= "string" then
    return nil, "cannot encode the run plan: " .. tostring(err)
  end
  local written, werr = maki.fs.write(path, text)
  if not written then
    return nil, "cannot write the run plan at " .. path .. ": " .. tostring(werr)
  end
  return path
end

local function checkpoint(root, task_id, sha, state)
  if type(state) ~= "table" or type(state.load) ~= "function"
    or type(state.set_fields) ~= "function" or not is_non_empty(sha) then
    return
  end
  local loaded = state.load(root)
  local task = loaded and loaded.tasks and loaded.tasks[task_id]
  local list = type(task) == "table" and type(task.checkpoints) == "table" and task.checkpoints or {}
  if list[#list] == sha then
    return
  end
  local copy = {}
  for i, value in ipairs(list) do
    copy[i] = value
  end
  copy[#copy + 1] = sha
  pcall(state.set_fields, root, task_id, { checkpoints = copy })
end

local function parse_outcome(stdout)
  local commit, worktree
  for line in tostring(stdout or ""):gmatch("[^\n]+") do
    local value = line:match(" commit=(%S+)")
    if value then
      commit = value
    end
    value = line:match(" worktree=(%S+)")
    if value then
      worktree = value
    end
  end
  return commit, worktree
end

-- `M.run` keeps the shape the runtime already speaks: `{ ok, ctx, sha, ... }`.
-- A failure is a table, never an exception, so a dead binary is reported by
-- name instead of crashing the pipeline.
local function run_impl(opts)
  opts = type(opts) == "table" and opts or {}
  local task = opts.task
  local root = opts.root or opts.state_dir
  if type(task) ~= "table" or not is_non_empty(task.id) then
    return { ok = false, error = "run needs a task with an id" }
  end
  if not is_non_empty(opts.repo) then
    return { ok = false, error = "run needs a repo" }
  end
  if not is_non_empty(root) then
    return { ok = false, error = "run needs a state root" }
  end
  local task_id = tostring(task.id)
  local base = opts.base_ref
  if not is_non_empty(base) then
    base = task.base_ref
  end
  if not is_non_empty(base) then
    base = opts.default_base or "main"
  end
  local worktree = M.worktree_path(root, task_id, opts)
  local existed = maki.fs.metadata(worktree) ~= nil
  local branch = existed and is_non_empty(task.branch) and task.branch or ("metronome/" .. task_id)

  -- Record the starting point before the model writes anything: a red check
  -- rolls back to it. Resolving the fresh base is a read; the engine keeps the
  -- tree.
  local checkpoint_sha
  if type(opts.git) == "table" and type(opts.git.rev_parse) == "function" then
    checkpoint_sha = opts.git.rev_parse(opts.repo, "origin/" .. base)
  end
  if not is_non_empty(checkpoint_sha) and existed
    and type(opts.git) == "table" and type(opts.git.head_sha) == "function" then
    checkpoint_sha = opts.git.head_sha(worktree)
  end

  local state = opts.state
  if type(state) == "table" and type(state.load) == "function"
    and type(state.transition) == "function" then
    local loaded = state.load(root)
    local current = loaded and loaded.tasks and loaded.tasks[task_id]
    if type(current) ~= "table" then
      return { ok = false, error = "unknown task: " .. task_id }
    end
    if type(state.can_transition) == "function"
      and not state.can_transition(current.status, "running") then
      return { ok = false, error = string.format(
        "cannot start %s: %s cannot move to running", task_id, tostring(current.status)) }
    end
    local moved, terr = state.transition(root, task_id, "running", { phase = "implement" })
    if not moved then
      return { ok = false, error = terr }
    end
    if type(state.set_fields) == "function" then
      pcall(state.set_fields, root, task_id, {
        branch = branch,
        worktree = worktree,
        base_ref = base,
      })
    end
    checkpoint(root, task_id, checkpoint_sha, state)
  end

  local plan, plan_err = write_plan(root, task, base, opts)
  if not plan then
    return { ok = false, error = plan_err }
  end

  local argv = {
    M.binary(opts), "run",
    "--task", task_id,
    "--plan", plan,
    "--state-dir", root,
    "--repo", opts.repo,
    "--base-ref", base,
  }
  if is_non_empty(opts.config) then
    argv[#argv + 1] = "--config"
    argv[#argv + 1] = opts.config
  end
  if is_non_empty(opts.command) then
    argv[#argv + 1] = "--command"
    argv[#argv + 1] = opts.command
  end
  local session_opts = type(opts.session_opts) == "table" and opts.session_opts or {}
  if is_non_empty(session_opts.model_spec) then
    argv[#argv + 1] = "--model"
    argv[#argv + 1] = session_opts.model_spec
  end
  if tonumber(opts.deadline_secs) then
    argv[#argv + 1] = "--timeout-secs"
    argv[#argv + 1] = tostring(math.floor(tonumber(opts.deadline_secs)))
  end

  local timeout_ms = tonumber(opts.timeout_ms)
    or ((tonumber(opts.deadline_secs) or 600) * 1000)
  local result, err = run(argv, { cwd = opts.repo, timeout_ms = timeout_ms })
  if not result then
    return { ok = false, error = err }
  end
  if not result.ok then
    return { ok = false, error = refusal("run", result) }
  end

  local commit, reported_worktree = parse_outcome(result.stdout)
  local actual_worktree = is_non_empty(reported_worktree) and reported_worktree ~= "-"
    and reported_worktree or worktree
  local sha = is_non_empty(commit) and commit ~= "-" and commit or nil
  local no_changes = not is_non_empty(commit) or commit == "-"
  if not sha and type(opts.git) == "table" and type(opts.git.head_sha) == "function" then
    sha = opts.git.head_sha(actual_worktree)
  end

  local annex = M.annex(task_id, { state_dir = root })
  if type(annex) == "table" and annex.phase == "blocked" and is_non_empty(annex.failure) then
    return {
      ok = false,
      error = is_non_empty(annex.progress) and annex.progress or "the turn failed",
      annex = annex,
      ctx = { task_id = task_id, worktree = actual_worktree, branch = branch, base_ref = base },
    }
  end

  return {
    ok = true,
    ctx = { task_id = task_id, worktree = actual_worktree, branch = branch, base_ref = base },
    sha = sha,
    no_changes = no_changes,
    annex = annex,
    stdout = result.stdout,
  }
end

-- A turn is a long chain of calls; the contract is a result table, so an
-- unexpected raise becomes a named failure instead of a crash.
function M.run(opts)
  local called, result = pcall(run_impl, opts)
  if not called then
    return { ok = false, error = tostring(result) }
  end
  return result
end

-- Where every setting comes from, as the engine prints it: one `key = value
-- (source)` per line, decoded so the plugin can show the file it read.
function M.config(opts)
  opts = opts or {}
  local argv = { M.binary(opts), "config", "show" }
  if opts.cwd then
    argv[#argv + 1] = "--cwd"
    argv[#argv + 1] = opts.cwd
  end
  local result, err = run(argv, opts)
  if not result then
    return nil, err
  end
  if not result.ok then
    return nil, refusal("config show", result)
  end
  local settings = {}
  for line in result.stdout:gmatch("[^\n]+") do
    local key, value, source = line:match("^(%S+) = (.-)%s+%((.*)%)$")
    if key then
      settings[key] = { value = value, source = source }
    end
  end
  return settings
end

-- The verifier table the runtime drives: the engine owns running the checks and
-- writing the report, so `run` forwards to `checks_run` and `write_report` only
-- names the file already on disk. Rollback is a git reset to the last
-- checkpoint, passed in by the caller -- it is not a second checks run.
function M.verifier()
  local verifier = {}

  local function non_empty(value)
    return type(value) == "string" and value:match("%S") ~= nil
  end

  function verifier.last_checkpoint(opts)
    opts = type(opts) == "table" and opts or {}
    if non_empty(opts.checkpoint) then
      return opts.checkpoint
    end
    if type(opts.state) ~= "table" or type(opts.state.load) ~= "function"
      or not non_empty(opts.root) or not non_empty(opts.task_id) then
      return nil, "last_checkpoint needs a state module, a root and a task id"
    end
    local loaded = opts.state.load(opts.root)
    local task = loaded and loaded.tasks and loaded.tasks[opts.task_id]
    local checkpoints = type(task) == "table" and type(task.checkpoints) == "table"
      and task.checkpoints or {}
    local last = checkpoints[#checkpoints]
    if not non_empty(last) then
      return nil, "no checkpoint to return to"
    end
    return last
  end

  function verifier.rollback(opts)
    opts = type(opts) == "table" and opts or {}
    local sha, serr = verifier.last_checkpoint(opts)
    if not sha then
      return nil, serr
    end
    if type(opts.git) ~= "table" or type(opts.git.reset_hard) ~= "function"
      or not non_empty(opts.worktree) then
      return nil, "rollback needs a git module with reset_hard and a worktree"
    end
    local head, herr = opts.git.reset_hard(opts.worktree, sha)
    if not head then
      return nil, herr
    end
    return { ok = true, checkpoint = sha, sha = head }
  end

  function verifier.run(_, opts)
    opts = type(opts) == "table" and opts or {}
    local timeout_secs = opts.timeout_secs
    if not timeout_secs and opts.timeout_ms then
      timeout_secs = math.floor(opts.timeout_ms / 1000)
    end
    local report, err = M.checks_run(opts.task_id, {
      cwd = opts.worktree or opts.cwd,
      state_dir = opts.root or opts.state_dir,
      plan = opts.plan,
      timeout_secs = timeout_secs,
    })
    if not report then
      return nil, err
    end
    -- The merge reads the failing entries, not only their command names: shape
    -- them from the results the engine recorded, without touching the file.
    local failed = {}
    for _, entry in ipairs(type(report.results) == "table" and report.results or {}) do
      if type(entry) == "table" and entry.ok == false then
        failed[#failed + 1] = entry
      end
    end
    if type(report.failed) ~= "table" or #report.failed ~= #failed then
      report.failed = failed
    end
    return report
  end

  function verifier.verify(opts)
    opts = type(opts) == "table" and opts or {}
    local verdict, err = verifier.run(opts.checks, opts)
    if not verdict then
      return nil, err
    end
    verdict.rolled_back = false
    if verdict.ok ~= true and opts.rollback ~= false then
      local rolled, rerr = verifier.rollback(opts)
      if not rolled then
        return nil, rerr
      end
      verdict.rolled_back = true
      verdict.checkpoint = rolled.checkpoint
      verdict.sha = rolled.sha
    end
    return verdict
  end

  function verifier.write_report(root, task_id)
    if not non_empty(root) or not non_empty(task_id) then
      return nil, "no checks report path"
    end
    local path = maki.fs.joinpath(root, "checks", tostring(task_id) .. ".json")
    if not maki.fs.metadata(path) then
      return nil, "no checks report at " .. path
    end
    return path
  end

  return verifier
end

-- The loop -------------------------------------------------------------------

-- One drain pass: the only thing that decides what starts, waits, retries or is
-- dead. `--deliver` and `--deliver-merge` stay opt-in.
local function add_flag(argv, name, value)
  if value ~= nil and value ~= "" and value ~= false then
    argv[#argv + 1] = "--" .. name
    argv[#argv + 1] = tostring(value)
  end
  return argv
end

function M.tick(opts)
  opts = opts or {}
  local argv = append_flags({ M.binary(opts), "tick" }, opts)
  local values = {
    cwd = opts.cwd, repo = opts.repo, config = opts.config,
    ["base-ref"] = opts.base_ref, ["max-parallel"] = opts.max_parallel,
    command = opts.command, gh = opts.gh,
  }
  for _, name in ipairs({ "cwd", "repo", "config", "base-ref", "max-parallel", "command", "gh" }) do
    add_flag(argv, name, values[name])
  end
  if opts.deliver then argv[#argv + 1] = "--deliver" end
  if opts.deliver_merge then argv[#argv + 1] = "--deliver-merge" end
  if opts.dry_run then argv[#argv + 1] = "--dry-run" end
  local result, err = run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms or 120000 })
  if not result then return nil, err end
  if not result.ok then return nil, refusal("tick", result) end
  return { ok = true, stdout = result.stdout, stderr = result.stderr,
    command = result.command, dry_run = opts.dry_run == true }
end

-- Wake a parked session: the message is queued before it is announced.
function M.send(task, message, opts)
  opts = opts or {}
  local argv = append_flags({ M.binary(opts), "send", "--task", tostring(task),
    "--message", tostring(message) }, opts)
  local result, err = run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms or 15000 })
  if not result then return nil, err end
  if not result.ok then return nil, refusal("send", result) end
  return { ok = true, stdout = result.stdout, stderr = result.stderr, command = result.command }
end

return M
