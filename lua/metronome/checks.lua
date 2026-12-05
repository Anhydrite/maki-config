-- Declared checks.
--
-- A task is done when its declared checks exit 0, not when the model says so.
-- This module runs them in the task worktree, keeps a bounded report, and when
-- a check is red it sends the branch back to the last checkpoint so the next
-- turn starts from a known-good commit instead of from a broken tree.
--
-- Every function returns `(value, err)` and never raises. git and state are
-- injected, so the module is pure Lua and the whole verdict is testable without
-- spending a token.

local M = {}

M.MAX_OUTPUT_DEFAULT = 8000
M.TIMEOUT_DEFAULT = 300000
-- An error message is read by a human and replayed by a model: it names the
-- command, its exit code and the report path, then a bounded excerpt of the
-- output. A noisy check must not turn the failure reason into a log dump.
M.MESSAGE_EXCERPT_DEFAULT = 600

local fs = maki.fs

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- A noisy check must not flood the report: both streams are cut to the same
-- bound, so the shape of a result is the same whatever the command printed.
local function truncate(text, limit)
  if type(text) ~= "string" then
    text = tostring(text or "")
  end
  limit = tonumber(limit) or M.MAX_OUTPUT_DEFAULT
  if limit < 0 then
    limit = 0
  end
  if #text > limit then
    return text:sub(1, limit)
  end
  return text
end

-- The failure message quotes the report path: an operator (or the next turn)
-- must be able to open the file without resolving a relative path against the
-- state root they happen to remember.
local function absolute(path)
  if type(path) ~= "string" or path == "" then
    return path
  end
  if path:sub(1, 1) == "/" then
    return path
  end
  local ok, cwd = pcall(function()
    return maki.uv.cwd()
  end)
  if ok and is_non_empty(cwd) then
    return fs.joinpath(cwd, path)
  end
  return path
end

-- A bounded excerpt of what the failing command printed, marked as truncated
-- when it was, so a reader never mistakes a cut report for the whole story.
local function excerpt(entry, limit)
  limit = tonumber(limit) or M.MESSAGE_EXCERPT_DEFAULT
  local parts = {}
  if is_non_empty(entry.stderr) then
    parts[#parts + 1] = "stderr: " .. trim(entry.stderr)
  end
  if is_non_empty(entry.stdout) then
    parts[#parts + 1] = "stdout: " .. trim(entry.stdout)
  end
  local text = trim(table.concat(parts, "\n"))
  if text == "" then
    return "(no output)"
  end
  if #text > limit then
    return text:sub(1, limit) .. "... (truncated)"
  end
  return text
end

-- The single error string a red run reports. It names where the durable report
-- was written, the first failing command, how it failed, and what it printed:
-- the runtime relays it verbatim, so the diagnosis reaches the journal instead
-- of a generic "checks failed".
local function failure_message(result, report_path)
  local failed = type(result) == "table" and result.failed or {}
  local first = failed[1] or {}
  local status
  if first.timed_out then
    status = "timed out"
  elseif first.code ~= nil then
    status = "exited " .. tostring(first.code)
  else
    status = "failed without an exit code"
  end

  local parts = {
    string.format("check failed: %s (%s)", tostring(first.command or "unknown command"), status),
  }
  if is_non_empty(report_path) then
    parts[#parts + 1] = "report: " .. absolute(report_path)
  else
    parts[#parts + 1] = "report: not written"
  end
  parts[#parts + 1] = excerpt(first)
  return table.concat(parts, "\n")
end

-- A declared check must answer the same way whatever the user's locale is: a
-- check that greps a tool's message would otherwise go green on one machine
-- and red on another. maki.fn.jobstart has no option to merge extra variables
-- into the inherited environment, so the argv is prefixed with
-- `env LC_ALL=C LANG=C`: the locale is pinned for the child while every
-- inherited variable (HOME, PATH, GIT_*) survives untouched.
local LOCALE_PREFIX = { "env", "LC_ALL=C", "LANG=C" }

-- Two tasks running at once must not share the state their checks write to
-- (journals, caches, scratch files under XDG_STATE_HOME). The prefix gains a
-- per-task directory, derived from the state root and the task id, so the same
-- task always gets the same home and two tasks never do.
--
-- The decision is read from the command TEXT, never from the inherited
-- environment: a check that already sets XDG_STATE_HOME= itself (either as a
-- `VAR=... cmd` assignment or through `env VAR=... cmd`) is left alone, while
-- a merely inherited value changes nothing -- otherwise the shell's value
-- would silently disable the isolation.
local STATE_HOME_VAR = "XDG_STATE_HOME="
local STATE_HOME_DIR = "checks-state"

-- The directory a check sees as XDG_STATE_HOME: <root>/checks-state/<task_id>.
-- Without a root the state dir is the base; without a task id there is no way
-- to keep tasks apart, so nothing is injected (callers that want isolation,
-- runtime.lua and merge.lua, always pass both).
function M.state_home(root, task_id)
  if not is_non_empty(task_id) then
    return nil
  end

  local base = is_non_empty(root) and root or nil
  if not base then
    local ok_dir, dir = pcall(function()
      return maki.env.state_dir()
    end)
    if not ok_dir or not is_non_empty(dir) then
      return nil
    end
    base = dir
  end

  local slug = tostring(task_id):gsub("[^%w._-]", "_")
  return fs.joinpath(base, STATE_HOME_DIR, slug)
end

-- The command already pins XDG_STATE_HOME: rewriting it would fight the author.
local function fixes_state_home(check)
  return type(check) == "string" and check:find(STATE_HOME_VAR, 1, true) ~= nil
end

local function env_prefix(check, state_home)
  local prefix = {}
  for i = 1, #LOCALE_PREFIX do
    prefix[i] = LOCALE_PREFIX[i]
  end
  if state_home and not fixes_state_home(check) then
    prefix[#prefix + 1] = STATE_HOME_VAR .. state_home
  end
  return prefix
end

-- How many lines of a helper's streams maki may keep. `jobstart` defaults to
-- DEFAULT_TAIL (20) lines per stream and caps `tail` at 1024; `jobwait` and
-- `jobinfo` hand back only that tail plus a `truncated` flag. A `ps -e` table is
-- easily longer than 20 rows on a host running sixteen tasks, so a helper
-- started without an explicit tail would give the reaper the LAST rows of the
-- table. That is a blind reader silently vouching for a drain it never verified
-- (see `process_table`), so every helper asks for the largest tail the host
-- allows, and a table the host still had to truncate is refused.
local MAX_TAIL_LINES = 1024

-- jobstart raises (rather than returning nil) when there is no active task to
-- own the job, which happens at plugin top level. Retrying with a plugin scope
-- keeps the same code usable from a tool handler and from a test.
local function spawn(argv, cwd)
  local job_opts = { cwd = cwd, tail = MAX_TAIL_LINES }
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
    return nil, tostring(err)
  end
  return job
end

-- Run a helper command (ps, kill, sleep) and keep its bounded result. A
-- helper that cannot be started or does not answer is reported as nil: the
-- reaper degrades, it never raises inside a verdict.
--
-- A helper past its timeout is stopped, not trusted: `maki.fn.jobwait` returns
-- `(nil, "jobwait: timed out")` on timeout -- a nil first value, not a table
-- with a nil `exit_code` -- so the guarded pcall yields a non-table result and a
-- hung `ps` or `kill` is recognised by that. A result maki itself flagged as
-- `truncated` is refused for the same reason: a partially kept stream cannot
-- prove anything, and handing it back as a valid result would make the survivor
-- scan loop on a partial process table while the rest of it lingers.
local function capture(argv, cwd, timeout_ms)
  local job, err = spawn(argv, cwd)
  if not job then
    return nil, err
  end
  local ok_wait, result = pcall(maki.fn.jobwait, job, timeout_ms or 10000)
  local timed_out = not ok_wait
    or type(result) ~= "table"
    or result.exit_code == nil
  if timed_out then
    pcall(maki.fn.jobstop, job)
    if not ok_wait then
      return nil, tostring(result)
    end
    return nil, "helper timed out: " .. table.concat(argv, " ")
  end
  if result.truncated then
    return nil, "helper output was truncated: " .. table.concat(argv, " ")
  end
  return result
end

-- Process hygiene -----------------------------------------------------------
--
-- A check is a shell: `sh -c 'sleep 30 & sleep 30'` forks a descendant that
-- outlives a kill of the direct pid. A timeout that stops only the job pid
-- therefore leaks an orphan per check, and sixteen parallel tasks turn that
-- into an avalanche.
--
-- Two mechanisms, both proven against the real process table:
--
--   * the check runs under a wrapper that is the leader of its own process
--     group (`setsid --wait`), and that does NOT exit when the check ends: it
--     writes the exit code to a file and blocks as `tail -f`, so the parent of
--     everything the check started is still alive when the reaper walks it.
--     Without that, a child that put itself in a session of its own
--     (`setsid sleep 30 &` inside the check) would be reparented to init the
--     instant the shell exited, and survive a green or ordinary red check as
--     well as a timeout;
--   * the reaper walks that wrapper's descendants BEFORE signalling the group,
--     and only while the wrapper is provably still the process that was
--     started (its command line carries the check's unique scratch stem). A
--     walk anchored on a pid the system has already recycled would kill an
--     unrelated tree, so an unverified root is never walked.
--
-- Every exit path -- success, failure, timeout, cancellation -- drains, and a
-- process table that cannot be read (`ps` missing, broken or hung) is reported
-- as `unreapable` rather than as a clean drain: a blind reaper never vouches
-- for an empty one.
--
-- `setsid` makes the invoked process the session and group leader, so the pid
-- it records with `$$` is also the pgid to signal. The reaper is testable on
-- its own (reap_group, reap_tree) and reports what it killed and what survived.
--
-- A job pid is not a process-group id, so feeding it to `kill -- -<pid>` would
-- either miss every descendant (the job is not a group leader) or signal an
-- unrelated group that happens to use that number. Where no group can be
-- established -- no util-linux `setsid --wait` (macOS has no `setsid`, busybox
-- has no `--wait`) -- the same wrapper still runs, in `direct` mode, and the
-- ppid walk is the whole drain, rooted on the verified wrapper pid instead of
-- a group. The mode is reported on each result (`isolation`) so a weaker drain
-- is never mistaken for a complete one.

local PID_DIR = "checks-pids"

local function sh_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local setsid_supported = false

-- Old util-linux releases have no `--wait`: without it the wrapper would exit
-- immediately and the check's exit code would be lost. Only a positive answer
-- is remembered: a probe that fails (no `setsid`, no `--wait`, a transient
-- spawn error) is retried on the next check, so a host is never permanently
-- branded by one unlucky probe -- `start` simply degrades to direct mode.
local function supports_setsid(cwd)
  if setsid_supported then
    return true
  end
  local result = capture({ "setsid", "--wait", "true" }, cwd, 5000)
  if result ~= nil and result.exit_code == 0 then
    setsid_supported = true
  end
  return setsid_supported
end

local job_seq = 0

-- One scratch stem per check, under the task's private state home when there is
-- one: two tasks never race for the same files. Every file the wrapper needs is
-- derived from the stem, and the stem is what identifies the wrapper in the
-- process table (`M.reap_tree`'s `expect`), so it must be unique per check and
-- appear early in the wrapper's command line. Returns `(files, err)`: a check
-- whose process state cannot be recorded cannot be drained, and must not be
-- started.
--
-- The worktree is never used as a base: a `checks-pids` directory there would
-- be visible to a check that walks the tree and to a later commit, and a crash
-- before removal would leave git residue.
--
-- Whatever the base -- the task state home, the host state dir, the OS temp
-- directory -- every check gets its OWN directory under it
-- (`checks-pids-<unique>`), reported as `files.dir` and removed with its files
-- by `remove_scratch`. So no check ever leaves residue, on the crash path
-- included, and two checks never share a directory.
local function scratch_base(state_home)
  if is_non_empty(state_home) then
    return state_home
  end
  local ok_dir, dir = pcall(function()
    return maki.env.state_dir()
  end)
  if ok_dir and is_non_empty(dir) then
    return dir
  end
  local ok_tmp, tmp = pcall(function()
    return os.getenv("TMPDIR")
  end)
  if not ok_tmp or not is_non_empty(tmp) then
    tmp = "/tmp"
  end
  if not is_non_empty(tmp) then
    return nil
  end
  return tmp
end

local function scratch_files(state_home)
  local base = scratch_base(state_home)
  if not is_non_empty(base) then
    return nil, "no state directory to record the check's process state in"
  end

  job_seq = job_seq + 1
  -- Three independent components (wall clock, in-process sequence, table
  -- address) so two maki processes sharing a state dir never collide.
  local unique = tostring({}):gsub("[^%w]", "")
  -- One directory per check outside the worktree, so removing the files can
  -- remove the directory with them and nothing is left even on a crash path.
  local dir = fs.joinpath(base, PID_DIR .. "-" .. unique)
  local made, mkerr = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create " .. tostring(dir) .. ": " .. tostring(mkerr)
  end

  local stem = fs.joinpath(dir, string.format(
    "%d-%d-%d-%s",
    os.time(),
    job_seq,
    math.floor(os.clock() * 1000000),
    unique
  ))
  return {
    dir = dir,
    stem = stem,
    leader = stem .. ".pid",
    status = stem .. ".status",
    stdout = stem .. ".out",
    stderr = stem .. ".err",
    guard = stem .. ".guard",
  }
end

local function remove_scratch(files)
  if type(files) ~= "table" then
    return
  end
  for _, key in ipairs({ "guard", "leader", "status", "stdout", "stderr" }) do
    if is_non_empty(files[key]) then
      pcall(fs.rm, files[key])
    end
  end
  -- A private directory goes away with its files: no residue for a later
  -- commit or a tree-walking check to pick up.
  if is_non_empty(files.dir) then
    pcall(fs.rm, files.dir, { recursive = true })
  end
end

-- The wrapper a check runs under.
--
-- It records its own pid, runs the check in ITS OWN shell (`eval "$0"`, so the
-- check's children are its children), and then -- instead of exiting, which
-- would reparent every background child to init and put them out of reach --
-- writes the check's exit code to the status file and turns itself into a
-- blocking `tail -f`. The wrapper therefore stays alive, identifiable and
-- childless until the reaper has walked and killed its descendants; `tail -f`
-- forks nothing, so the walk never chases the wrapper's own housekeeping.
--
-- The EXIT trap covers a check that calls `exit` itself: the code is written
-- and the wrapper blocks exactly the same way. A check that installs its own
-- EXIT trap overwrites ours; the wrapper then exits and the drain falls back to
-- the process group (see `drain`).
local function wrapper_script(files)
  return table.concat({
    "LEADER=" .. sh_quote(files.leader),
    "STATUS=" .. sh_quote(files.status),
    "OUT=" .. sh_quote(files.stdout),
    "ERR=" .. sh_quote(files.stderr),
    "GUARD=" .. sh_quote(files.guard),
    'printf "%s" "$$" > "$LEADER"',
    'trap \'printf "%s" "$?" > "$STATUS"; exec tail -f "$GUARD"\' EXIT',
    'eval "$0" > "$OUT" 2> "$ERR"',
    "exit $?",
  }, "\n")
end

-- Start a check, isolated in its own process group when the host can do it.
--
-- Returns `(job, spec)`, `spec = { mode = "group", leader_path, files }` or
-- `{ mode = "direct", leader_path, files }`, and `(nil, error)` when nothing
-- could be started. `opts.setsid` forces the decision (`true` = require a
-- group, `false` = never use one); it exists so the direct path is testable,
-- and so an operator can turn the wrapper off on a host where it misbehaves.
local function start(check, cwd, state_home, opts)
  opts = type(opts) == "table" and opts or {}
  local prefix = env_prefix(check, state_home)

  local files, ferr = scratch_files(state_home)
  if not files then
    return nil, "cannot record the check's process state: " .. tostring(ferr)
  end
  local made, merr = fs.write(files.guard, "")
  if not made then
    remove_scratch(files)
    return nil, "cannot create the check's guard file: " .. tostring(merr)
  end

  local isolated = opts.setsid == true
    or (opts.setsid ~= false and supports_setsid(cwd))

  local argv = {}
  for i = 1, #prefix do
    argv[i] = prefix[i]
  end
  if isolated then
    argv[#argv + 1] = "setsid"
    argv[#argv + 1] = "--wait"
  end
  argv[#argv + 1] = "sh"
  argv[#argv + 1] = "-c"
  argv[#argv + 1] = wrapper_script(files)
  argv[#argv + 1] = check

  local job, err = spawn(argv, cwd)
  if not job then
    remove_scratch(files)
    return nil, "cannot start check: " .. tostring(err)
  end
  return job, {
    mode = isolated and "group" or "direct",
    leader_path = files.leader,
    files = files,
  }
end

local function read_leader(path)
  if not is_non_empty(path) then
    return nil
  end
  local text = fs.read(path)
  local pid = tonumber(trim(text))
  if pid and pid > 1 then
    return pid
  end
  return nil
end

local function is_live(proc)
  -- A zombie holds no resource and is about to disappear: counting it would
  -- make every drained group look like a leak.
  local state = tostring(proc.state or "")
  if state == "" then
    return false
  end
  local head = state:sub(1, 1)
  return head ~= "Z" and head ~= "X"
end

-- Read the process table, `(list, err)`.
--
-- An empty list and "everything is drained" are two very different claims: a
-- `ps` that is missing, broken or hung cannot prove that nothing survived, and
-- returning an empty list for it would turn the reaper green on a host where it
-- is blind. The error is returned instead, and every caller turns it into an
-- `unreapable` report rather than a clean one. The same holds for a table maki
-- truncated (`capture` already refuses those) and for an output that parsed
-- into no row at all: `ps -e` always describes at least one process, so an
-- empty parse is a broken reader, never an empty system.
local function process_table(cwd)
  local result, perr = capture({ "ps", "-e", "-o", "pid=,ppid=,pgid=,stat=,args=" }, cwd, 10000)
  if not result then
    return nil, "ps could not be read: " .. tostring(perr)
  end
  if result.exit_code ~= 0 then
    return nil, "ps exited " .. tostring(result.exit_code) .. ": " .. trim(result.stderr)
  end

  local list = {}
  local lines, parsed = 0, 0
  local text = tostring(result.stdout or "")
  for line in text:gmatch("[^\n]+") do
    lines = lines + 1
    local pid, ppid, pgid, state, command =
      line:match("^%s*(%d+)%s+(%d+)%s+(%d+)%s+(%S+)%s*(.*)$")
    if pid then
      parsed = parsed + 1
      list[#list + 1] = {
        pid = tonumber(pid),
        ppid = tonumber(ppid),
        pgid = tonumber(pgid),
        state = state,
        command = command,
      }
    end
  end
  if parsed == 0 then
    return nil, "ps returned no process row (" .. tostring(lines) .. " line(s) read)"
  end
  return list
end

-- The process table the reapers read: the real one, or an injected source (a
-- test proving the degraded path, or a host whose `ps` is not the system one).
-- A source returns `(list)` or `(nil, err)`; it is never trusted to raise.
local function table_source(opts, cwd)
  local injected = type(opts) == "table" and opts.process_table or nil
  if type(injected) == "function" then
    return function()
      local ok, list, err = pcall(injected, cwd)
      if not ok then
        return nil, tostring(list)
      end
      if type(list) ~= "table" then
        return nil, tostring(err or "the process table source returned no list")
      end
      return list
    end
  end
  return function()
    return process_table(cwd)
  end
end

-- A set of pids that are invisible to a report: the check's own root is
-- signalled when it has to be stopped, but it is not a leaked child.
local function skip_set(pids)
  local set = {}
  if type(pids) ~= "table" then
    return set
  end
  for i = 1, #pids do
    set[tonumber(pids[i])] = true
  end
  return set
end

local function find_pid(list, pid)
  for _, proc in ipairs(list or {}) do
    if proc.pid == pid then
      return proc
    end
  end
  return nil
end

local function live_members(pgid, list, skip)
  local members = {}
  if not pgid then
    return members
  end
  for _, proc in ipairs(list or {}) do
    if proc.pgid == pgid and is_live(proc) and not (skip and skip[proc.pid]) then
      members[#members + 1] = proc
    end
  end
  return members
end

local function signal_group(pgid, signal, cwd)
  if not pgid or pgid < 2 then
    return
  end
  capture({
    "sh",
    "-c",
    "kill -" .. signal .. " -" .. tostring(pgid) .. " 2>/dev/null; true",
  }, cwd, 5000)
end

-- Signal individual pids. Used by the ppid-walk drain, which cannot rely on a
-- group: it names every descendant before killing any of them.
local function signal_pids(pids, signal, cwd)
  if type(pids) ~= "table" or #pids == 0 then
    return
  end
  local argv = { "kill", "-" .. signal }
  for i = 1, #pids do
    argv[#argv + 1] = tostring(pids[i])
  end
  capture(argv, cwd, 5000)
end

-- The pid of the process maki started for `job`. It is the group leader in
-- group mode (modulo `setsid` forking), and the only handle direct mode has.
local function job_pid(job)
  if job == nil then
    return nil
  end
  local ok, info = pcall(maki.fn.jobinfo, job)
  if not ok or type(info) ~= "table" then
    return nil
  end
  local pid = tonumber(info.pid)
  if pid and pid > 1 then
    return pid
  end
  return nil
end

local function pause(cwd)
  capture({ "sleep", "0.05" }, cwd, 5000)
end

local function named(list, opts)
  local out = {}
  for _, proc in ipairs(list or {}) do
    out[#out + 1] = {
      pid = proc.pid,
      command = proc.command,
      task = opts.task_id,
    }
  end
  return out
end

-- Stop every live process in `pgid` and report the outcome:
--   { pgid, reaped = { {pid, command, task} }, survivors = { {pid, command, task} } }
-- `reaped` is what had to be killed (evidence of a leaked child), `survivors`
-- is what even SIGKILL could not remove (a real hygiene failure).
--
-- A process table that cannot be read is reported as `unreapable`: the reaper
-- cannot prove the group is empty, and claiming it is would silently leak every
-- child the check left behind. It still puts the group down blind -- a ring of
-- unidentifiable processes is better killed than kept -- but it never claims
-- the drain was verified. `opts.skip_pids` names pids that may be signalled but
-- never reported (the check's own root).
function M.reap_group(pgid, opts)
  opts = type(opts) == "table" and opts or {}
  local cwd = opts.cwd or opts.worktree
  local report = { pgid = pgid, reaped = {}, survivors = {} }
  if not pgid or pgid < 2 then
    return report
  end

  local read_table = table_source(opts, cwd)
  local skip = skip_set(opts.skip_pids)
  local terminate_blind = false

  -- The decision to signal is taken on *every* live member of the group, the
  -- skipped root included. A skipped root is still signalled -- it is the
  -- check's own wrapper, i.e. this group's leader, and leaving it alive leaks
  -- one orphan per check -- it is only kept out of `reaped`/`survivors`. Were
  -- the decision made on the reportable members alone, a group whose only
  -- survivor is the skipped wrapper would look empty and never be signalled.
  local function live_group()
    local list, err = read_table()
    if not list then
      return nil, err
    end
    return live_members(pgid, list, nil)
  end

  local function waited(budget_ms)
    local elapsed = 0
    local members, err = live_group()
    while members and #members > 0 and elapsed < budget_ms do
      pause(cwd)
      elapsed = elapsed + 50
      members, err = live_group()
    end
    return members, err
  end

  local members, terr = waited(0)
  if not members then
    report.unreapable = "cannot read the process table: " .. tostring(terr)
    terminate_blind = true
    members = {}
  end
  -- What had to be killed, minus the skipped root: evidence of a leaked child.
  report.reaped = named(live_members(pgid, members, skip), opts)

  local term_grace = tonumber(opts.term_grace_ms) or 200
  local kill_grace = tonumber(opts.kill_grace_ms) or 500

  if #members == 0 and not terminate_blind then
    return report
  end

  signal_group(pgid, "TERM", cwd)
  if terminate_blind then
    -- No table to wait on: give the group one grace, then kill it blind.
    pause(cwd)
    signal_group(pgid, "KILL", cwd)
    return report
  end
  members, terr = waited(term_grace)
  if members and #members > 0 then
    signal_group(pgid, "KILL", cwd)
    members, terr = waited(kill_grace)
  end
  if not members then
    report.unreapable = "cannot read the process table: " .. tostring(terr)
    return report
  end

  report.survivors = named(live_members(pgid, members, skip), opts)
  return report
end

-- Descendants of `root` by ppid walk, `root` included while it is alive.
-- Needed as a second pass: a check may put a child in a session of its own
-- (`setsid` inside the check), which leaves the group below but keeps the
-- parentage, so only the tree still reaches it.
local function tree_members(root, list)
  local by_ppid, by_pid = {}, {}
  for _, proc in ipairs(list or {}) do
    by_pid[proc.pid] = proc
    local children = by_ppid[proc.ppid]
    if not children then
      children = {}
      by_ppid[proc.ppid] = children
    end
    children[#children + 1] = proc
  end

  local members = {}
  local queue, seen = { root }, { [root] = true }
  local i = 1
  while i <= #queue do
    local pid = queue[i]
    i = i + 1
    local proc = by_pid[pid]
    if proc and is_live(proc) then
      members[#members + 1] = proc
    end
    for _, child in ipairs(by_ppid[pid] or {}) do
      if not seen[child.pid] then
        seen[child.pid] = true
        queue[#queue + 1] = child.pid
      end
    end
  end
  return members
end

-- Escapee drain: kill the live descendants of `root` by pid. Every pid is
-- named before the first signal, so a child that is reparented when its parent
-- dies is still killed; the walk is re-run after each signal to catch children
-- forked in between.
--
-- The walk is only safe while `root` is *provably* the process we started:
-- anchored on a dead pid, `ps` would describe whatever now owns that number and
-- the walk would kill an unrelated tree. `opts.expect` is the identity token
-- the reaper requires in the root's command line (the unique scratch stem the
-- wrapper carries); a root that cannot be found, is not live, or no longer
-- carries the token yields `root_missing` and no signal at all.
--
-- Returns the same shape as reap_group, with `root` in place of `pgid`. The
-- root itself (the process maki owns) is never reported: what matters here is
-- the descendant that outlived the check.
function M.reap_tree(root, opts)
  opts = type(opts) == "table" and opts or {}
  local cwd = opts.cwd or opts.worktree
  local report = { root = root, mode = "tree", reaped = {}, survivors = {} }
  if type(root) ~= "number" or root < 2 then
    return report
  end

  local read_table = table_source(opts, cwd)
  local expect = type(opts.expect) == "string" and opts.expect or nil
  local skip = skip_set(opts.skip_pids)
  skip[root] = true

  local function identify()
    local list, err = read_table()
    if not list then
      return nil, err
    end
    local proc = find_pid(list, root)
    if not proc or not is_live(proc) then
      return false
    end
    if expect and not tostring(proc.command):find(expect, 1, true) then
      -- The pid is alive but is not ours any more: never walk from it.
      return false
    end
    return true
  end

  local known = {}
  local function collect()
    local list, err = read_table()
    if not list then
      return nil, err
    end
    for _, proc in ipairs(tree_members(root, list)) do
      if not skip[proc.pid] then
        known[proc.pid] = proc
      end
    end
    return true
  end

  local function alive()
    local list, err = read_table()
    if not list then
      return nil, err
    end
    local list_by_pid = {}
    for _, proc in ipairs(list) do
      list_by_pid[proc.pid] = proc
    end
    local frozen = {}
    for pid, seen_as in pairs(known) do
      local proc = list_by_pid[pid]
      -- A pid seen here must still be the process first walked: the reaper
      -- names pids once and may signal them after their parent died, so a pid
      -- recycled by the system in between must never be mistaken for ours.
      if proc and is_live(proc) and proc.command == seen_as.command then
        frozen[#frozen + 1] = proc
      end
    end
    table.sort(frozen, function(a, b)
      return a.pid < b.pid
    end)
    return frozen
  end

  local identified, ierr = identify()
  if identified == nil then
    report.unreapable = "cannot read the process table: " .. tostring(ierr)
    return report
  end
  if identified == false then
    report.root_missing = true
    return report
  end

  local collected, cerr = collect()
  if not collected then
    report.unreapable = "cannot read the process table: " .. tostring(cerr)
    return report
  end
  local found, ferr = alive()
  if not found then
    report.unreapable = "cannot read the process table: " .. tostring(ferr)
    return report
  end
  if #found == 0 then
    return report
  end
  report.reaped = named(found, opts)

  local term_grace = tonumber(opts.term_grace_ms) or 200
  local kill_grace = tonumber(opts.kill_grace_ms) or 500

  local function kill_pass(signal, budget_ms)
    local waited = 0
    local left, lerr2 = alive()
    while left and #left > 0 and waited < budget_ms do
      local pids = {}
      for _, proc in ipairs(left) do
        pids[#pids + 1] = proc.pid
      end
      signal_pids(pids, signal, cwd)
      pause(cwd)
      waited = waited + 50
      collect()
      left, lerr2 = alive()
    end
    return left, lerr2
  end

  local left, kerr = kill_pass("TERM", term_grace)
  if left and #left > 0 then
    left, kerr = kill_pass("KILL", kill_grace)
  end
  if not left then
    report.unreapable = "cannot read the process table: " .. tostring(kerr)
    return report
  end

  report.survivors = named(left, opts)
  return report
end

-- Drain everything a check started, in the only order that can name an
-- escapee: the ppid walk runs BEFORE the group is signalled.
--
-- The group leader is the job itself, so killing the group first reparents to
-- init every child that left it (a check doing `setsid sleep 30 &`); a walk
-- started afterwards would find nothing and the escapee would be leaked while
-- the verdict claimed nothing had survived. The walk therefore names -- and
-- kills -- the descendants while the parentage still exists, then the group
-- pass sweeps whatever stayed in the group.
--
-- The walk only ever anchors on a live, identified root (`M.reap_tree` with
-- the scratch stem as `expect`): on a dead pid the process table describes
-- whatever now owns that number, and walking it would kill an unrelated tree.
--
-- Returns `{ mode, pgid, reaped, survivors }`, each entry `{ pid, command, task }`.
local function drain(started, job, opts)
  opts = type(opts) == "table" and opts or {}
  local files = started.files or {}
  local graces = {
    cwd = opts.worktree,
    task_id = opts.task_id,
    term_grace_ms = opts.term_grace_ms,
    kill_grace_ms = opts.kill_grace_ms,
    process_table = opts.process_table,
    expect = files.stem,
  }
  local report = { mode = started.mode, pgid = nil, reaped = {}, survivors = {} }

  if started.mode == "group" then
    report.pgid = read_leader(started.leader_path)
  end

  local function absorb(other)
    for _, item in ipairs((other and other.reaped) or {}) do
      report.reaped[#report.reaped + 1] = item
    end
    for _, item in ipairs((other and other.survivors) or {}) do
      report.survivors[#report.survivors + 1] = item
    end
    if other and other.unreapable then
      report.unreapable = other.unreapable
    end
  end

  -- The root the walk anchors on: the wrapper that recorded its own pid in
  -- group mode, the job pid otherwise. `reap_tree` verifies it is still alive
  -- and still carries the check's identity token before naming anything, so a
  -- pid recycled by the system is never walked.
  local root = report.pgid or job_pid(job)

  -- First pass: parentage. Runs on every outcome path -- success, ordinary
  -- failure and timeout -- because the wrapper keeps the check's own process
  -- alive (`tail -f`) until this drain releases it, so the tree is still
  -- rooted when the walk happens.
  if root then
    absorb(M.reap_tree(root, graces))
  end

  -- Second pass: the process group, which still holds the children that kept
  -- it (a plain `sleep 30 &`) even after their parent was reparented, and the
  -- check's own wrapper/root -- alive as a blocking `tail -f` until released.
  -- The group is signalled on every live member, so the skipped root is stopped
  -- too (see `reap_group`); it is only excluded from the report: a wrapper we
  -- deliberately keep alive until the drain is not a leaked child.
  if started.mode == "group" then
    if report.pgid then
      local group_opts = {}
      for key, value in pairs(graces) do
        group_opts[key] = value
      end
      group_opts.skip_pids = { report.pgid }
      absorb(M.reap_group(report.pgid, group_opts))
    else
      report.unreapable = "the check's process group could not be read back from "
        .. tostring(started.leader_path)
      report.survivors[#report.survivors + 1] = {
        pid = nil,
        command = opts.command,
        task = opts.task_id,
      }
    end
  elseif root then
    -- No group to sweep (direct mode, or a group id that could not be read):
    -- stop the root by pid, and only while it is still the process we started.
    local read_table = table_source(graces, graces.cwd)
    local list = read_table()
    local proc = list and find_pid(list, root) or nil
    local ours = proc and is_live(proc)
      and (not graces.expect or tostring(proc.command):find(graces.expect, 1, true) ~= nil)
    if ours then
      signal_pids({ root }, "KILL", graces.cwd)
    end
  end

  return report
end

-- Run every declared check, in order, and stop early when asked.
--
-- `opts.root` and `opts.task_id` scope the checks' XDG_STATE_HOME: passed both,
-- each check runs with a state home private to the task (created first), so two
-- tasks can run their checks at the same time without colliding.
--
-- A check that never returns is a failure, not a hang: jobwait is bounded by
-- timeout_ms, the whole process group is drained, and the result names the
-- cause (`timeout`) with the exact command. Whatever the outcome, nothing the
-- check started survives it: the drain runs on success and on failure too.
--
-- `opts.is_cancelled`, when injected, is consulted before each check AND while
-- a check runs, so a cancelled task starts no new child and interrupts the one
-- already running: an interrupted check is drained on the spot (see `await`)
-- instead of holding its children for up to timeout_ms. The checks not run are
-- returned in `skipped` and the verdict says `cancelled` instead of blaming a
-- check. The verdict is then never `ok`, so a cancelled task cannot be read as
-- green.
--
-- The three outcome paths -- success, failure, timeout -- all go through the
-- same drain: the check's own process group when the host has one, and its
-- descendants by parentage (rooted on the wrapper, which stays alive until the
-- drain releases it) on every path (see the process hygiene notes above and
-- `drain`).

-- The exit code the wrapper wrote once the check was over, or nil while the
-- check is still running.
local function read_status(files)
  if type(files) ~= "table" or not is_non_empty(files.status) then
    return nil
  end
  local text = fs.read(files.status)
  if text == nil then
    return nil
  end
  local code = tonumber(trim(text))
  return code
end

-- How much of a check's captured stream is read back.
--
-- The wrapper redirects the check's streams to files, so the file on disk is
-- whatever the check wrote -- unbounded. Before the redirect the job tail
-- bounded the read (20 lines by default); reading the whole file instead would
-- hand a noisy or hung check (a CI step that logs for its full timeout window)
-- an OOM and a disk blow-up, which is exactly what the 16-way harness must not
-- have. Only a prefix is ever read: the report keeps `truncate(stdout,
-- max_output)` characters of it, so `max_output` characters are all that can
-- survive. UTF-8 uses at most 4 bytes per character, and the slack covers a
-- stream whose bytes are all multi-byte without a cut.
local CAPTURE_BYTES_PER_CHAR = 4
local CAPTURE_SLACK_BYTES = 1024
-- The line-window fallback for a host without `maki.fs.read_bytes`.
local CAPTURE_LINES = 512

-- The bounded read of one captured stream, as a string.
--
-- `maki.fs.read_bytes` takes a byte range and hands back a Luau buffer, so the
-- whole file never enters the VM. A host without it (or a read that fails)
-- falls back to a bounded line window, which is the same guarantee for a stream
-- of lines and still far from the whole file.
local function read_output(path, max_output)
  if not is_non_empty(path) then
    return ""
  end
  local budget = tonumber(max_output) or M.MAX_OUTPUT_DEFAULT
  if budget < 0 then
    budget = 0
  end
  local limit = budget * CAPTURE_BYTES_PER_CHAR + CAPTURE_SLACK_BYTES
  local read_bytes = fs.read_bytes
  if type(read_bytes) == "function" then
    local ok, bytes = pcall(read_bytes, path, { offset = 0, len = limit })
    if ok and type(bytes) == "buffer" and type(buffer) == "table" then
      return buffer.readstring(bytes, 0, buffer.len(bytes))
    end
  end
  local ok, text = pcall(fs.read, path, { offset = 1, limit = CAPTURE_LINES })
  if not ok or type(text) ~= "string" then
    return ""
  end
  return text
end

-- Wait for the check to finish, `(code, timed_out, wait_error, cancelled)`.
--
-- The wrapper stays alive after the check so its descendants keep a live
-- parent (see `wrapper_script`), which means the job itself does not exit on a
-- normal completion: the exit code is read from the status file, and the wait
-- is bounded by `timeout_ms`, measured in bounded jobwait slices so a hung
-- check is still cut off exactly as before. A wrapper that exited on its own
-- (a check that replaced the EXIT trap, or exec'd over the shell) is detected
-- as a job exit; its code is used, and the drain falls back to the group.
--
-- `is_cancelled`, when given, is polled once per slice: a task cancelled while
-- a check runs must not wait for it to finish (or for timeout_ms) before its
-- children are drained. The fourth return value says the wait was interrupted
-- by a cancellation; the caller drains exactly as on any other outcome.
local function await(job, files, timeout_ms, is_cancelled)
  local remaining = timeout_ms
  local function cancelled()
    if type(is_cancelled) ~= "function" then
      return false
    end
    local ok, value = pcall(is_cancelled)
    return ok and value == true
  end
  while true do
    local code = read_status(files)
    if code ~= nil then
      return code, false, nil, false
    end
    if cancelled() then
      return nil, false, nil, true
    end
    if remaining <= 0 then
      -- The wrapper may have written its status between the last read and the
      -- budget running out: re-read once before declaring a timeout, so a
      -- check that completed on the boundary is never reported as timed out.
      code = read_status(files)
      if code ~= nil then
        return code, false, nil, false
      end
      return nil, true, nil, false
    end
    local slice = remaining < 50 and remaining or 50
    local ok_wait, result = pcall(maki.fn.jobwait, job, slice)
    if not ok_wait then
      return nil, true, tostring(result), false
    end
    remaining = remaining - slice
    if type(result) == "table" and result.exit_code ~= nil then
      return read_status(files) or result.exit_code, false, nil, false
    end
  end
end

function M.run(checks, opts)
  opts = type(opts) == "table" and opts or {}
  if not is_non_empty(opts.worktree) then
    return nil, "run needs a worktree"
  end
  if type(checks) ~= "table" then
    return nil, "checks must be a list"
  end

  local timeout_ms = tonumber(opts.timeout_ms) or M.TIMEOUT_DEFAULT
  local max_output = tonumber(opts.max_output) or M.MAX_OUTPUT_DEFAULT
  local fail_fast = opts.fail_fast == true

  local results = {}
  local failed = {}
  local skipped = {}
  local cancelled = false

  local function is_cancelled()
    if type(opts.is_cancelled) ~= "function" then
      return false
    end
    local ok, value = pcall(opts.is_cancelled)
    return ok and value == true
  end

  local state_home = M.state_home(opts.root, opts.task_id)
  if state_home then
    local made, mkerr = fs.mkdir(state_home, { parents = true })
    if not made then
      return nil, "cannot create the check state home: " .. tostring(mkerr)
    end
  end

  for i = 1, #checks do
    local check = checks[i]
    if not is_non_empty(check) then
      return nil, string.format("check %d is not a non-empty string", i)
    end

    if is_cancelled() then
      -- A cancelled task starts no new child: the remaining checks are named as
      -- skipped, so the verdict says what was not run and why.
      cancelled = true
      for j = i, #checks do
        skipped[#skipped + 1] = checks[j]
      end
      break
    end

    local started = os.time()
    local job, spec = start(check, opts.worktree, state_home, opts)
    if not job then
      return nil, spec
    end

    -- A cancellation is polled while the check runs too: the check is cut off
    -- and drained now, so a cancelled task never holds a child for up to
    -- timeout_ms.
    local code, timed_out, wait_error, interrupted = await(
      job, spec.files, timeout_ms, opts.is_cancelled)

    -- Drain everything the check started, whatever the outcome: the
    -- descendants by parentage first (an escapee is only reachable while its
    -- parent lives), then the process group, so neither a forked nor a
    -- backgrounded child outlives its verdict.
    local drained = drain(spec, job, {
      worktree = opts.worktree,
      task_id = opts.task_id,
      command = check,
      term_grace_ms = opts.term_grace_ms,
      kill_grace_ms = opts.kill_grace_ms,
      process_table = opts.process_table,
    })
    local pgid = drained.pgid
    local reaped = drained.reaped
    local survivors = drained.survivors
    local unreapable = drained.unreapable

    pcall(maki.fn.jobstop, job)

    -- The check's streams were redirected to files by the wrapper, so a bounded
    -- prefix of each is read back before the scratch files are removed.
    local stdout = read_output(spec.files.stdout, max_output)
    local stderr = read_output(spec.files.stderr, max_output)
    remove_scratch(spec.files)

    local cause = nil
    if interrupted then
      -- A cancelled run is not a red check: the cause names the interruption,
      -- and the verdict is already not ok through `cancelled`.
      cause = "cancelled"
    elseif timed_out then
      cause = "timeout"
    elseif code ~= nil and code ~= 0 then
      -- A failing check names its own failure: a blind process table must not
      -- relabel a genuine red as `unreapable`.
      cause = nil
    elseif unreapable then
      cause = "unreapable"
    elseif #survivors > 0 then
      cause = "survivors"
    end

    local entry = {
      command = check,
      code = code,
      ok = (cause == nil and code == 0),
      stdout = truncate(stdout, max_output),
      stderr = truncate(stderr, max_output),
      timed_out = timed_out,
      cause = cause,
      cancelled = interrupted or nil,
      pgid = pgid,
      isolation = spec.mode,
      reaped = reaped,
      survivors = survivors,
      duration_ms = (os.time() - started) * 1000,
    }
    if wait_error then
      entry.error = wait_error
    end
    if unreapable then
      entry.error = unreapable
    end
    results[#results + 1] = entry
    if interrupted then
      -- An interrupted check is not a failed check: the run says cancelled,
      -- names what was not run, and stops starting children.
      cancelled = true
      for j = i + 1, #checks do
        skipped[#skipped + 1] = checks[j]
      end
      break
    end
    if not entry.ok then
      failed[#failed + 1] = entry
      if fail_fast then
        break
      end
    end
  end

  return {
    ok = (#failed == 0 and not cancelled),
    results = results,
    failed = failed,
    ran = #results,
    cancelled = cancelled or nil,
    skipped = skipped,
  }
end

-- The commit a red check returns to. An explicit checkpoint wins; otherwise the
-- task's history is the authority, and its last element is the newest starting
-- point.
function M.last_checkpoint(opts)
  opts = type(opts) == "table" and opts or {}

  if is_non_empty(opts.checkpoint) then
    return opts.checkpoint
  end
  if type(opts.state) ~= "table" or type(opts.state.load) ~= "function" then
    return nil, "last_checkpoint needs a state module"
  end
  if not is_non_empty(opts.root) then
    return nil, "last_checkpoint needs a state root"
  end
  if not is_non_empty(opts.task_id) then
    return nil, "last_checkpoint needs a task id"
  end

  local loaded = opts.state.load(opts.root)
  local task = loaded and loaded.tasks and loaded.tasks[opts.task_id]
  if type(task) ~= "table" then
    return nil, "unknown task: " .. tostring(opts.task_id)
  end

  local checkpoints = type(task.checkpoints) == "table" and task.checkpoints or {}
  local last = checkpoints[#checkpoints]
  if not is_non_empty(last) then
    return nil, "no checkpoint to return to"
  end
  return last
end

-- Roll the worktree back to the last checkpoint, hard: the commit and the files
-- both go back, so the next turn cannot inherit a failed edit.
function M.rollback(opts)
  opts = type(opts) == "table" and opts or {}
  if type(opts.git) ~= "table" or type(opts.git.reset_hard) ~= "function" then
    return nil, "rollback needs a git module with reset_hard"
  end
  if not is_non_empty(opts.worktree) then
    return nil, "rollback needs a worktree"
  end

  local sha, serr = M.last_checkpoint(opts)
  if not sha then
    return nil, serr
  end

  local head, herr = opts.git.reset_hard(opts.worktree, sha)
  if not head then
    return nil, herr
  end

  return { ok = true, checkpoint = sha, sha = head }
end

-- The verdict: run the checks, and when they are red, go back to the last
-- checkpoint unless the caller asked to keep the tree for inspection.
--
-- The report is written on EVERY run that names a root and a task: a green run
-- is the proof the deploy guard reads, and a red run must leave a file the
-- failure message can point at. The result carries `report_path` (the path
-- actually written) and, when red, an `error` string that names that path, the
-- first failing command, its exit code (or timeout) and a bounded excerpt.
--
-- A cancellation is not a red check: it keeps `cancelled`/`skipped` so the
-- caller can tell "a check failed" from "we stopped before the checks were
-- done", and it never rolls the tree back -- there is no failed edit to undo,
-- and resetting on a stop would throw away the work in progress.
function M.verify(opts)
  opts = type(opts) == "table" and opts or {}
  if type(opts.checks) ~= "table" then
    return nil, "verify needs checks"
  end

  local run, rerr = M.run(opts.checks, opts)
  if not run then
    return nil, rerr
  end

  local verdict = {
    ok = run.ok,
    results = run.results,
    failed = run.failed,
    rolled_back = false,
    ran = run.ran,
    cancelled = run.cancelled or nil,
    skipped = run.skipped or {},
  }

  if run.ok then
    verdict.failed = {}
  elseif run.cancelled or opts.rollback == false then
    -- A cancelled run keeps its verdict: no failed edit to undo.
  else
    local rb, berr = M.rollback(opts)
    if not rb then
      return nil, berr
    end
    verdict.rolled_back = true
    verdict.checkpoint = rb.checkpoint
    verdict.sha = rb.sha
  end

  if is_non_empty(opts.root) and is_non_empty(opts.task_id) then
    local path, werr = M.write_report(opts.root, opts.task_id, verdict, opts)
    if not path then
      return nil, werr
    end
    verdict.report_path = path
  end

  if verdict.ok ~= true then
    verdict.error = failure_message(verdict, verdict.report_path)
  end

  return verdict
end

-- A cause is a single line: a failure message is read on one line, so any
-- newline or run of spaces inside the carried error is folded away.
local function one_line(text)
  if type(text) ~= "string" then
    return nil
  end
  local folded = trim(text:gsub("%s+", " "))
  if folded == "" then
    return nil
  end
  return folded
end

-- The entries a red report lists: the caller's failed list when it has one,
-- otherwise every result that did not come out ok.
local function failing_entries(result)
  local out = {}
  local failed = type(result.failed) == "table" and result.failed or nil
  if failed and #failed > 0 then
    for i = 1, #failed do
      out[#out + 1] = failed[i]
    end
    return out
  end
  local results = type(result.results) == "table" and result.results or {}
  for i = 1, #results do
    local entry = results[i]
    if type(entry) == "table" and entry.ok ~= true then
      out[#out + 1] = entry
    end
  end
  return out
end

-- The report is the durable half of the verdict: a red check that nobody can
-- read afterwards is just a log line. It lands next to the state root, under
-- checks/<task>.json, so a human or a later turn can find it by task id.
--
-- Both verdicts go through here, so the failure message that says "read the
-- checks report" always points at a file that exists. A red report keeps the
-- same fields as a green one plus `failed`, `cause` and `path`; a result that
-- carries no `ok` is red, and its `error` becomes the cause.
function M.write_report(root, task_id, result, opts)
  opts = type(opts) == "table" and opts or {}
  result = type(result) == "table" and result or {}
  if not is_non_empty(root) then
    return nil, "write_report needs a root"
  end

  local abs_root, abs_err = absolute(root)
  if not abs_root then
    return nil, abs_err
  end
  local dir = fs.joinpath(abs_root, "checks")
  local made, mkerr = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create checks directory: " .. tostring(mkerr)
  end

  local path = absolute(fs.joinpath(dir, tostring(task_id) .. ".json"))
  local payload = {
    at = opts.now or os.date("!%Y-%m-%dT%H:%M:%SZ"),
    task_id = task_id,
    ok = result.ok,
    rolled_back = result.rolled_back,
    checkpoint = result.checkpoint,
    ran = result.ran,
    results = result.results,
  }

  if result.ok ~= true then
    local failed = failing_entries(result)
    local cause = one_line(result.error)
    if not cause then
      for i = 1, #failed do
        local entry = failed[i]
        if type(entry) == "table" and is_non_empty(entry.command) then
          cause = one_line(entry.command)
          break
        end
      end
    end

    payload.ok = false
    payload.failed = failed
    payload.cause = cause or "checks failed"
    payload.path = path
  end

  local ok_enc, encoded = pcall(maki.json.encode, payload)
  if not ok_enc or type(encoded) ~= "string" then
    return nil, "cannot encode checks report: " .. tostring(encoded)
  end

  local wrote, werr = fs.write(path, encoded)
  if not wrote then
    return nil, "cannot write checks report: " .. tostring(werr)
  end

  return path
end

return M
