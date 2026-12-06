-- Git operations for Metronome.
--
-- Every task works in its own worktree, cut from a freshly fetched base, so
-- two tasks never touch the same working tree. This module is the only place
-- that shells out to git, which keeps the command shapes in one file and makes
-- them testable against a throwaway repository.
--
-- All functions return `(value, err)` and never raise: a pipeline that dies on
-- a git error cannot report what went wrong.

local M = {}

local fs = maki.fs

-- The stable, locale-independent sentinel a caller branches on when a commit
-- found nothing left to record. It is a value this module owns, never a
-- substring of git's output: git answers in the user's language ("rien à
-- valider, la copie de travail est propre") as readily as in English.
local NOTHING_TO_COMMIT = "nothing to commit"

-- git's messages are parsed, not just shown: classify() matches English
-- strings ("nothing to commit", "a branch named", "already registered",
-- "non-fast-forward", ...). A child that inherits the user's locale would
-- answer those questions in fr_FR and the classification would silently miss.
-- maki.fn.jobstart has no option to merge extra variables into the inherited
-- environment, so the argv is prefixed with `env LC_ALL=C LANG=C`: the locale
-- is pinned for the child while every inherited variable (HOME, PATH, GIT_*)
-- survives untouched.
--
-- Pinning is a belt, not the answer: a benign outcome that a pipeline must act
-- on (an empty commit) is decided from the repository state, never from the
-- message -- see commit().
local LOCALE_PREFIX = { "env", "LC_ALL=C", "LANG=C" }

local function with_c_locale(args)
  local argv = {}
  for i = 1, #LOCALE_PREFIX do
    argv[i] = LOCALE_PREFIX[i]
  end
  for i = 1, #args do
    argv[#argv + 1] = args[i]
  end
  return argv
end

local function run(args, opts)
  opts = opts or {}
  local argv = with_c_locale(args)
  local job_opts = {
    cwd = opts.cwd,
    tail = opts.tail or 200,
  }
  -- jobstart raises (rather than returning nil) when there is no active task
  -- to own the job, which happens at plugin top level. Retrying with a plugin
  -- scope keeps the same code usable from a tool handler, where the task scope
  -- is right, and from a test or a startup hook.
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
    return nil, "cannot start git: " .. tostring(err)
  end
  local result, werr = maki.fn.jobwait(job, opts.timeout_ms or 60000)
  if not result then
    return nil, "git did not finish: " .. tostring(werr)
  end
  return {
    code = result.exit_code,
    stdout = result.stdout or "",
    stderr = result.stderr or "",
    -- The locale prefix is an implementation detail of the child; the command
    -- a diagnostic names stays the git command the caller asked for.
    command = table.concat(args, " "),
    ok = result.exit_code == 0,
  }
end

M.run = run

-- A git failure is reported with the command, the exit code and stderr: the
-- caller needs to know which step failed, not just that something did.

local function first_line(text)
  for line in (text or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("%s+$", "")
    if trimmed:match("%S") then
      return trimmed
    end
  end
  return nil
end

-- `git push` writes "To <url>" first and the reason after it, so the first
-- line alone hides why the push was refused. For a push, report the first few
-- meaningful lines instead.
local function detail_of(what, stderr)
  if what ~= "push" then
    return first_line(stderr)
  end
  local parts = {}
  for line in (stderr or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("%s+$", "")
    if trimmed:match("%S") and not trimmed:match("^To ") then
      parts[#parts + 1] = trimmed
    end
    if #parts >= 3 then
      break
    end
  end
  return #parts > 0 and table.concat(parts, " / ") or nil
end

-- Turn a failed command into a cause a caller can branch on. The causes are
-- the four situations a task pipeline actually hits -- a stale worktree, a
-- stale branch, a refused push, an unreachable remote -- plus auth, ref-lock
-- contention and a catch-all, so a failure is never just "git failed".
function M.classify(what, result)
  result = result or {}
  local stderr = result.stderr or ""
  local stdout = result.stdout or ""
  local haystack = stderr .. "\n" .. stdout
  local function has(needle)
    return haystack:find(needle, 1, true) ~= nil
  end

  local cause, message, hint, transient, retryable
  -- Ref-lock contention comes first because any command can hit it: fetch,
  -- push and rebase all update refs, and two git processes on the same
  -- repository race for `<ref>.lock`. It is not a failure of the command but
  -- a transient loss of a race, so a caller replays it instead of failing the
  -- task. Concurrency inside one maki process is handled by the fetch
  -- registry below; two maki processes on the same clone are only covered by
  -- this retryable cause -- there is no inter-process lock, by design.
  if has("cannot lock ref") or has("unable to update local ref")
    or has("failed to update ref") then
    cause = "git_lock"
    message = "another git process holds the ref lock (cannot lock ref)"
    hint = "retry in a moment: the lock is transient and the same command succeeds once it clears"
    transient = true
    retryable = true
  elseif what == "worktree add" then
    if has("a branch named") then
      cause = "branch_exists"
      message = "the task branch already exists"
      hint = "delete the stale branch or use a fresh task id"
    elseif has("already registered") or has("already exists") then
      cause = "worktree_exists"
      message = "the worktree path is already present"
      hint = "remove it with `git worktree remove --force <path>`"
    end
  elseif what == "push" or what == "fetch" then
    -- A missing remote also makes git complain that it cannot read from it, so
    -- this check must come before the push-rejection one.
    if has("does not appear to be a git repository")
      or has("Could not read from remote repository")
      or has("No such remote") then
      cause = "remote_missing"
      message = "the remote is not reachable"
      hint = "check the remote name/URL with `git remote -v`"
    elseif what == "push" and (has("non-fast-forward") or has("[rejected]")
      or has("failed to push some refs") or has("fetch first")) then
      cause = "push_rejected"
      message = "the remote rejected the push"
      hint = "fetch and rebase the task branch, then push again"
    elseif has("Permission denied") or has("Authentication failed") or has("could not read Username") then
      cause = "auth_failed"
      message = "git could not authenticate with the remote"
      hint = "check the credentials or SSH key for this remote"
    end
  elseif what == "git commit" then
    -- A commit that found nothing to record is benign, not a failure: the
    -- pipeline's turn already committed. commit() decides that from the repo
    -- state, so this branch only runs when a caller classifies a commit
    -- failure directly; it recognises both wordings, plus an explicit
    -- sentinel/state marker, rather than mistaking them for an auth or a
    -- catch-all failure.
    if result.sentinel == NOTHING_TO_COMMIT
      or result.state == "clean"
      or has("nothing to commit")
      or has("nothing added to commit")
      or has("rien à valider")
      or has("rien a valider") then
      cause = "nothing_to_commit"
      message = "le commit est déjà en place"
      hint = "aucun correctif : continuer les checks"
    end
  elseif what == "gh pr merge" then
    -- `gh pr merge` fails in four ways the pipeline can act on: the PR was
    -- already merged (nothing to do), it cannot be merged (conflicts or a
    -- protected branch), its required checks are not green, or `gh` is not
    -- authenticated. Anything else falls through to the catch-all.
    if has("already merged") then
      cause = "already_merged"
      message = "the pull request is already merged"
      hint = "nothing to do"
    elseif has("not mergeable") or has("conflicts") or has("cannot be merged") then
      cause = "not_mergeable"
      message = "the pull request cannot be merged"
      hint = "rebase the branch and resolve conflicts"
    elseif has("required status check") or has("checks") then
      cause = "checks_failed"
      message = "required checks are not green"
      hint = "wait for or fix the required checks"
    elseif has("not logged in") or has("authentication") or has("gh auth login") or has("HTTP 401") then
      cause = "auth_failed"
      message = "gh is not authenticated"
      hint = "run `gh auth login`"
    end
  elseif what == "gh pr create" or what == "gh pr view" then
    -- `gh` speaks its own dialect: a duplicate PR, a missing token and an
    -- unreachable repository are the three the pipeline can actually act on.
    if has("already exists") then
      cause = "pr_exists"
      message = "a pull request already exists for this branch"
      hint = "reuse the existing PR or push to a new branch"
    elseif has("not logged in") or has("authentication") or has("gh auth login") or has("HTTP 401") then
      cause = "auth_failed"
      message = "gh is not authenticated"
      hint = "run `gh auth login`"
    elseif has("Could not resolve to a Repository")
      or has("not a git repository")
      or has("no git remotes") then
      cause = "remote_missing"
      message = "the GitHub repository is not reachable"
      hint = "check the git remote and that the repository exists"
    end
  end

  if not cause then
    cause = "git_error"
    message = tostring(what) .. " failed"
    hint = "inspect the command output and retry"
  end

  return {
    cause = cause,
    what = what,
    code = result.code,
    command = result.command,
    message = message,
    hint = hint,
    -- Only causes a caller may replay are flagged; the other failures keep the
    -- fields nil so a caller cannot mistake them for a transient outage.
    transient = transient,
    retryable = retryable,
    detail = detail_of(what, stderr) or first_line(stdout) or "no output",
  }
end

-- One line a human can read in a log or a panel: what failed, why, and what to
-- do about it.
function M.describe(diag)
  diag = diag or {}
  return string.format("%s failed [%s]: %s — %s (exit %s: %s)",
    tostring(diag.what), tostring(diag.cause), tostring(diag.message),
    tostring(diag.hint), tostring(diag.code), tostring(diag.detail))
end

local function fail(what, result)
  local diag = M.classify(what, result)
  return nil, M.describe(diag), diag
end

-- Record a git failure on a task: the note first, so the reason survives even
-- if the transition itself is refused, then the move to failed.
function M.fail_task(state, root, task_id, diag, opts)
  opts = opts or {}
  diag = diag or {}
  local text = string.format("git failure [%s]: %s — %s (%s)",
    tostring(diag.cause), tostring(diag.message), tostring(diag.hint),
    tostring(diag.detail))
  local note_ok, note_err = state.append(root, {
    kind = "note",
    task_id = task_id,
    text = text,
  })
  local task, terr = state.transition(root, task_id, "failed", { phase = opts.phase })
  if task then
    return task
  end
  if not note_ok then
    return nil, string.format("note append failed: %s; transition failed: %s",
      tostring(note_err), tostring(terr))
  end
  return nil, terr
end

-- Branch and message shapes -------------------------------------------------

function M.branch_name(prefix, task_id)
  return (prefix or "metronome/") .. tostring(task_id)
end

-- Conventional commits keep the history readable and let tooling group
-- changes. The subject is trimmed to one line; the body keeps the rest.
function M.conventional(kind, scope, subject, body)
  local head = tostring(subject or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if head == "" then
    return nil, "commit subject is empty"
  end
  local line
  if scope and scope ~= "" then
    line = string.format("%s(%s): %s", kind, scope, head)
  else
    line = string.format("%s: %s", kind, head)
  end
  if body and body ~= "" then
    return line .. "\n\n" .. body
  end
  return line
end

-- Repository checks ---------------------------------------------------------

function M.is_repo(path)
  local result, err = run({ "git", "-C", path, "rev-parse", "--is-inside-work-tree" })
  if not result then
    return false, err
  end
  if not result.ok then
    return false, "not a git repository: " .. tostring(path)
  end
  return true
end

function M.current_branch(path)
  local result, err = run({ "git", "-C", path, "rev-parse", "--abbrev-ref", "HEAD" })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("rev-parse HEAD", result)
  end
  return (result.stdout:gsub("%s+$", ""))
end

-- Fetch the base so a new task starts from what the remote has now, not from
-- whatever this checkout happened to hold.
--
-- Two tasks can start at the same time and both ask for the base of the same
-- clone. Two `git fetch` children then race for the same ref locks and one of
-- them loses with "cannot lock ref". The sandbox offers neither io nor flock,
-- so there is no lock file: this process owns a registry of fetches in flight
-- and is the only coordination point it needs.
--
-- A caller that asks for a fetch already running for the same key (repository
-- path + remote + arguments) does not start a second git child: it waits for
-- the one in flight and reuses its outcome -- success or failure. The entry is
-- released on every path (success, error, exception) through pcall, so a
-- failed fetch never poisons the next one. Two maki processes on the same
-- clone are not covered by this registry; classify() reports their contention
-- as `git_lock`, which a caller retries.
local INFLIGHT = {}

local function fetch_key(repo, remote, extra)
  local parts = { tostring(repo), tostring(remote), table.concat(extra or {}, " ") }
  return table.concat(parts, "\0")
end

-- Wait for an in-flight fetch to publish its outcome. In a maki task the
-- caller is a coroutine and `maki.async.await` parks it until the owner
-- signals, with no polling. A host without that primitive (or a synchronous
-- caller, where nothing else can be in flight anyway) falls back to short
-- bounded sleeps so the entry is never waited on forever.
local WAIT_SLICE_MS = 10
local WAIT_SLICES = 6000

local function wait_for_fetch(entry)
  if entry.done then
    return
  end
  local await = maki.async and maki.async.await
  if type(await) == "function" then
    -- Not wrapped in pcall: `await` suspends the coroutine, and yielding
    -- across a protected call is what breaks in this Lua host.
    await(1, function(cb)
      -- No yield between the check above and this registration, so a fetch
      -- that finished in between is already visible as done.
      if entry.done then
        cb()
        return
      end
      entry.waiters[#entry.waiters + 1] = cb
    end)
    return
  end
  local sleep = maki.async and maki.async.sleep
  if type(sleep) ~= "function" then
    return
  end
  for _ = 1, WAIT_SLICES do
    if entry.done then
      return
    end
    sleep(WAIT_SLICE_MS)
  end
end

local function fetch_once(repo, remote, extra)
  local args = { "git", "-C", repo, "fetch", remote or "origin", "--prune" }
  for i = 1, #(extra or {}) do
    args[#args + 1] = extra[i]
  end
  local result, err = run(args)
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("fetch", result)
  end
  return true
end

local function publish_fetch(entry, value, err, diag)
  entry.value, entry.err, entry.diag, entry.done = value, err, diag, true
  local waiters = entry.waiters or {}
  entry.waiters = nil
  for i = 1, #waiters do
    -- A waiter that died must not keep the owner (or the next waiter) stuck.
    pcall(waiters[i], value, err, diag)
  end
end

function M.fetch(repo, remote, opts)
  opts = opts or {}
  local extra = opts.args
  local key = fetch_key(repo, remote or "origin", extra)

  local entry = INFLIGHT[key]
  if entry then
    wait_for_fetch(entry)
    if not entry.done then
      -- Only reachable when the host cannot park a caller: say so instead of
      -- returning a silent nil that reads like a successful fetch.
      return nil, "the fetch for this clone did not finish in time"
    end
    return entry.value, entry.err, entry.diag
  end

  entry = { done = false, waiters = {} }
  INFLIGHT[key] = entry
  -- pcall covers every path: run() can raise, and a fetch that raised must not
  -- leave its key occupied, or every later fetch for this clone would wait
  -- forever on an entry nobody will ever complete.
  local ok, value, err, diag = pcall(fetch_once, repo, remote, extra)
  INFLIGHT[key] = nil
  if not ok then
    value, err, diag = nil, "fetch failed: " .. tostring(value), nil
  end
  publish_fetch(entry, value, err, diag)
  return value, err, diag
end

-- Create an isolated worktree on a new branch, cut from the freshest base.
--
-- `opts.existing = true` checks out a branch that already exists instead of
-- creating it. That is how a task re-attaches its worktree after one was
-- removed: the branch survived the worktree, so there is no `-b` and no
-- remote prefix.
function M.worktree_add(repo, worktree, branch, base_ref, opts)
  opts = opts or {}
  local args
  local base = base_ref or "HEAD"
  if opts.remote and opts.remote ~= "" then
    base = opts.remote .. "/" .. base
  end
  if opts.detach then
    -- No branch and no `-b`: the post-merge checks run on a throwaway checkout
    -- of the fresh base, which must never claim a branch name.
    args = { "git", "-C", repo, "worktree", "add", "--detach", worktree, base }
  elseif opts.existing then
    args = { "git", "-C", repo, "worktree", "add", worktree, branch }
  else
    args = { "git", "-C", repo, "worktree", "add", "-b", branch, worktree, base }
  end
  local result, err = run(args)
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("worktree add", result)
  end
  return worktree
end

-- Drop registrations whose directory no longer exists. A reset state root or a
-- crashed run leaves `.git/worktrees/<id>` behind without the checkout, and
-- `git worktree add` then refuses the path as "already registered" while
-- `rev-parse` fails on the missing directory. Pruning is what lets a task
-- re-attach after its worktree was removed.
local function worktree_prune(repo, opts)
  opts = opts or {}
  local args = { "git", "-C", repo, "worktree", "prune" }
  if opts.dry_run then
    args[#args + 1] = "--dry-run"
  end
  local result, err = run(args)
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("worktree prune", result)
  end
  return true
end

function M.worktree_remove(repo, worktree, opts)
  opts = opts or {}
  local args = { "git", "-C", repo, "worktree", "remove" }
  if opts.force then
    args[#args + 1] = "--force"
  end
  args[#args + 1] = worktree
  local result, err = run(args)
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("worktree remove", result)
  end
  return true
end

-- Delete a merged task branch locally and on the remote.
--
-- A branch that is already gone is not an error: the merge is the fact, the
-- cleanup is housekeeping. The result reports each side separately so the
-- caller can surface a real failure (auth, protected branch) without turning a
-- successful merge into a failed task.
function M.delete_branch(repo, branch, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "delete_branch needs a repo"
  end
  if type(branch) ~= "string" or branch == "" then
    return nil, "delete_branch needs a branch"
  end
  local remote = type(opts.remote) == "string" and opts.remote ~= "" and opts.remote or "origin"
  local out = { ok = true, branch = branch, remote = remote }

  local rres, rerr = run({ "git", "-C", repo, "push", remote, "--delete", branch },
    { timeout_ms = opts.timeout_ms })
  if not rres then
    out.remote_error = rerr
  elseif rres.ok then
    out.remote_deleted = true
  else
    local text = tostring(rres.stdout or "") .. tostring(rres.stderr or "")
    if text:find("remote ref does not exist", 1, true) then
      out.remote_missing = true
    else
      out.remote_error = first_line(rres.stderr) or first_line(rres.stdout) or "cannot delete remote branch"
    end
  end

  local lres, lerr = run({ "git", "-C", repo, "branch", "-D", branch },
    { timeout_ms = opts.timeout_ms })
  if not lres then
    out.local_error = lerr
  elseif lres.ok then
    out.local_deleted = true
  else
    local text = tostring(lres.stdout or "") .. tostring(lres.stderr or "")
    if text:find("not found", 1, true) then
      out.local_missing = true
    else
      out.local_error = first_line(lres.stderr) or first_line(lres.stdout) or "cannot delete local branch"
    end
  end

  return out
end

function M.worktree_list(repo)
  local result, err = run({ "git", "-C", repo, "worktree", "list", "--porcelain" })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("worktree list", result)
  end
  local paths = {}
  for line in result.stdout:gmatch("[^\n]+") do
    local path = line:match("^worktree%s+(.+)$")
    if path then
      paths[#paths + 1] = path
    end
  end
  return paths
end

-- Residue --------------------------------------------------------------------
--
-- A run killed mid-rebase, mid-merge or mid-cherry-pick leaves a marker behind
-- (REBASE_HEAD, MERGE_HEAD, CHERRY_PICK_HEAD), a crashed git leaves an
-- orphan .git/index.lock, and a vanished task leaves a registered worktree. None
-- of them blocks a fresh task by itself, but together they make `git worktree
-- add` refuse a path and `git rebase` refuse to start, so a parallel run that
-- hits them appears wedged.
--
-- The rule this section never breaks: a worktree, a branch or a checkpoint that
-- belongs to a task still resumable is *reported*, never deleted. Only the
-- residue of a task that finished (merged/deployed) or of no task at all is
-- cleaned. Branches and checkpoints are never touched here at all -- deleting
-- them is the merger's call, not cleanup's.

local RESIDUE_MARKERS = {
  { file = "REBASE_HEAD", kind = "rebase_head" },
  { file = "MERGE_HEAD", kind = "merge_head" },
  { file = "CHERRY_PICK_HEAD", kind = "cherry_pick_head" },
}

-- A marker file is only the visible half of an interrupted operation: the state
-- directory next to it is what git actually consults. `git rebase` refuses to
-- start because `.git/rebase-merge` (or `.git/rebase-apply`) exists, not because
-- `REBASE_HEAD` does, so deleting the marker alone leaves the checkout reporting
-- "rebase in progress" and just as wedged as before.
local RESIDUE_STATES = {
  { dir = "rebase-merge", kind = "rebase_state" },
  { dir = "rebase-apply", kind = "rebase_state" },
}

-- How to end each interrupted operation the way its owner would by hand. An
-- abort restores the pre-operation HEAD, which removing the state directory
-- alone does not do; cleanup therefore always tries the abort first.
local RESIDUE_ABORT = {
  rebase_head = { "rebase", "--abort" },
  rebase_state = { "rebase", "--abort" },
  merge_head = { "merge", "--abort" },
  cherry_pick_head = { "cherry-pick", "--abort" },
}

-- State directories left behind by a kind when the abort could not run (no
-- checkout left to point at, a half-written state, git too old to know the
-- command). They are swept after the abort attempt so the checkout is usable.
local RESIDUE_STATE_DIRS = {
  rebase_head = { "rebase-merge", "rebase-apply" },
  cherry_pick_head = { "sequencer" },
}

-- A task in one of these statuses has nothing left to protect. Every other
-- status -- running, verifying, failed, stalled, abandoned, ... -- is either
-- active or resumable, so its worktree is off limits.
local RESIDUE_DONE = { merged = true, deployed = true }

local RESIDUE_KINDS = {
  rebase_head = true,
  rebase_state = true,
  merge_head = true,
  cherry_pick_head = true,
  index_lock = true,
}

-- The state directories that belong to a given residue entry. A
-- `rebase_state` entry *is* the directory; the marker kinds name the siblings a
-- cleanup has to sweep once the abort attempt is over.
local function residue_state_dirs(git_dir, kind, path)
  local out = {}
  if kind == "rebase_state" then
    out[1] = path
    return out
  end
  for _, name in ipairs(RESIDUE_STATE_DIRS[kind] or {}) do
    out[#out + 1] = maki.fs.joinpath(git_dir, name)
  end
  return out
end

local function residue_exists(path)
  return path ~= nil and maki.fs.metadata(path) ~= nil
end

local function residue_absolute(repo, path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  if path:sub(1, 1) == "/" then
    return path
  end
  return maki.fs.joinpath(repo, path)
end

-- One canonical form per path, so two spellings of the same directory compare
-- equal. `git rev-parse` prints some paths relative to the `-C` directory and
-- others absolute, a caller may pass `"."`, a trailing slash, a `..`, or a
-- symlinked checkout: comparing those as raw strings makes a plain repository
-- look like it has two distinct git dirs.
local function residue_canonical(path)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local ok, resolved = pcall(maki.uv.fs_realpath, path)
  if ok and type(resolved) == "string" and resolved ~= "" then
    return (resolved:gsub("(.)/+$", "%1"))
  end
  -- `pwd -P` is the portable spelling of the same answer: it resolves `..` and
  -- symlinks, and stays silent when the path does not exist -- a checkout whose
  -- directory is gone is compared by name, which is the best there is.
  local result = run({ "sh", "-c", 'cd -- "$1" 2>/dev/null && pwd -P', "metronome-path", path },
    { timeout_ms = 10000 })
  local shell = result and result.ok and result.stdout:match("^%s*(.-)%s*$") or nil
  if shell and shell ~= "" then
    return (shell:gsub("(.)/+$", "%1"))
  end
  return (path:gsub("(.)/+$", "%1"))
end

local function residue_read_line(path)
  local text = maki.fs.read(path)
  if type(text) ~= "string" then
    return nil
  end
  return text:match("^%s*(.-)%s*$")
end

-- Task ids are the one stable token a worktree path, a branch and a journal all
-- share; recovering it from either name is enough to associate residue with its
-- task even when the caller passes no task list at all.
--
-- The shape is `T-<8 digits>-<hex suffix>` (qualify.next_id formats the suffix
-- with `%04x`), so the suffix is not always numeric: `T-20261128-001a` and
-- `T-20261114-a3f2` are real ids. The match is anchored on both sides because a
-- truncated id -- `T-20261128-001` out of `T-20261128-001a` -- looks perfectly
-- plausible, silently misses its task record, and would make cleanup believe a
-- resumable task is unknown residue and force-remove its worktree.
local TASK_ID_PATTERN = "T%-%d%d%d%d%d%d%d%d%-[0-9a-f]+"

local function residue_task_id(text)
  if type(text) ~= "string" then
    return nil
  end
  return text:match("%f[%w]" .. TASK_ID_PATTERN .. "%f[%W]")
end

local function residue_short_branch(ref)
  if type(ref) ~= "string" or ref == "" then
    return nil
  end
  return (ref:gsub("^refs/heads/", ""))
end

-- Index tasks by every name a worktree or marker uses to point at them. A map
-- keyed by id and an array are both accepted, because the journal holds one and
-- a caller building a small list reaches for the other.
local function residue_tasks(opts)
  local lookup = { by_id = {}, by_worktree = {}, by_branch = {} }
  local tasks = opts.tasks
  if type(tasks) ~= "table" then
    return lookup
  end
  for key, task in pairs(tasks) do
    if type(task) == "table" then
      -- The journal keys the map by id and a task always carries it; a caller
      -- may also hand us `{ [id] = { status = ... } }` without repeating it.
      local id = type(task.id) == "string" and task.id or nil
      if not id and type(key) == "string" then
        id = key
      end
      if id and id ~= "" then
        lookup.by_id[id] = task
      end
      if type(task.worktree) == "string" and task.worktree ~= "" then
        lookup.by_worktree[task.worktree:gsub("/+$", "")] = task
      end
      if type(task.branch) == "string" and task.branch ~= "" then
        lookup.by_branch[task.branch] = task
        lookup.by_branch[residue_short_branch(task.branch)] = task
      end
    end
  end
  return lookup
end

local function residue_associate(lookup, worktree, branch)
  if type(worktree) == "string" and worktree ~= "" then
    local task = lookup.by_worktree[worktree:gsub("/+$", "")]
    if task then
      return task
    end
    local id = residue_task_id((worktree:gsub("/+$", ""):match("([^/]+)$")))
    if id and lookup.by_id[id] then
      return lookup.by_id[id]
    end
  end
  if type(branch) == "string" and branch ~= "" then
    local task = lookup.by_branch[branch] or lookup.by_branch[residue_short_branch(branch)]
    if task then
      return task
    end
    local id = residue_task_id(branch)
    if id and lookup.by_id[id] then
      return lookup.by_id[id]
    end
  end
  return nil
end

-- The facts a residue entry carries about its owner: the id, the status and
-- whether the work must be preserved.
--
-- Protection is the safe default. It is dropped only when the caller loaded a
-- task record that positively says the task is finished (merged/deployed), or
-- when not even a task id can be recovered -- a checkout named after nothing is
-- residue nobody can resume. A checkout named after a task whose record the
-- caller did not load is *kept*: that task may be failed, stalled or abandoned,
-- and deleting its worktree would destroy resumable work. Callers that know a
-- particular task-identified checkout is dead say so in `opts.remove`.
local function residue_owner(lookup, worktree, branch)
  local task = residue_associate(lookup, worktree, branch)
  local id = task and task.id
    or residue_task_id(type(worktree) == "string" and (worktree:gsub("/+$", ""):match("([^/]+)$")))
    or residue_task_id(branch)
  local status = task and task.status or nil
  if task then
    return id, status, RESIDUE_DONE[tostring(status)] ~= true
  end
  return id, status, id ~= nil
end

-- Membership test shared by the keep list (`opts.expected`) and the removal list
-- (`opts.remove`): both are plain arrays of worktree paths.
local function residue_has_path(paths, path)
  if type(paths) ~= "table" or type(path) ~= "string" then
    return false
  end
  local wanted = path:gsub("/+$", "")
  for _, candidate in ipairs(paths) do
    if type(candidate) == "string" and candidate:gsub("/+$", "") == wanted then
      return true
    end
  end
  return false
end

-- The git dirs of every checkout a repository knows: the main one plus each
-- worktree still registered under <common>/worktrees/<name>. Enumerating the
-- registrations rather than `worktree list` (which drops a checkout whose
-- directory is gone) is what lets cleanup see the dead ones too.
local function residue_git_dirs(repo)
  local main_res = run({ "git", "-C", repo, "rev-parse", "--absolute-git-dir" })
  if not main_res or not main_res.ok then
    return nil, "not a git repository"
  end
  local main_dir = main_res.stdout:match("^%s*(.-)%s*$")
  if not main_dir or main_dir == "" then
    return nil, "not a git repository"
  end

  -- `--git-common-dir` is printed *relative to the -C directory* (".git" at
  -- the toplevel, "../.git" from a subdirectory) while `--absolute-git-dir` is
  -- absolute, and either may travel through a symlinked checkout. Joining alone
  -- is not enough: both sides go through residue_canonical() before they are
  -- compared, otherwise a plain repository whose `repo` argument is not the
  -- exact canonical toplevel looks like it has two git dirs, and the second one
  -- is reported as a removable duplicate of the main checkout.
  local common_res = run({ "git", "-C", repo, "rev-parse", "--path-format=absolute", "--git-common-dir" })
  local common = common_res and common_res.ok and common_res.stdout:match("^%s*(.-)%s*$") or nil
  if not common or common == "" then
    local relative = run({ "git", "-C", repo, "rev-parse", "--git-common-dir" })
    common = relative and relative.ok and relative.stdout:match("^%s*(.-)%s*$") or nil
    common = residue_absolute(repo, common or main_dir) or main_dir
  end

  local top_res = run({ "git", "-C", repo, "rev-parse", "--show-toplevel" })
  local toplevel = top_res and top_res.ok and top_res.stdout:match("^%s*(.-)%s*$") or nil
  if not toplevel or toplevel == "" then
    toplevel = repo
  end

  local main_key = residue_canonical(main_dir) or main_dir
  local common_key = residue_canonical(common) or common
  -- `main` is true when this git dir is the shared one, i.e. the main checkout.
  local common_is_main = common_key == main_key

  local dirs, seen = {}, {}
  local function add(dir, worktree, main)
    if type(dir) ~= "string" or dir == "" then
      return
    end
    local key = residue_canonical(dir) or dir
    if seen[key] then
      return
    end
    seen[key] = true
    dirs[#dirs + 1] = { dir = dir, worktree = worktree, main = main == true }
  end

  -- When the caller points at a linked worktree, `main_dir` is that worktree's
  -- admin dir (<common>/worktrees/<name>) and the actual main checkout's git dir
  -- is `common` itself -- which the worktrees loop below never enumerates.
  -- `worktree list` prints the main checkout first even when run from a linked
  -- one, so its checkout path comes from there. Without this, residue left in
  -- the main checkout would be silently hidden from a caller working in a
  -- worktree, despite the "every checkout the repository knows" contract.
  if not common_is_main then
    local list_res = run({ "git", "-C", repo, "worktree", "list", "--porcelain" })
    local main_worktree = list_res and list_res.ok and list_res.stdout:match("worktree%s+([^\n]+)")
    add(common, main_worktree or common, true)
  end
  add(main_dir, toplevel, common_is_main)
  local wt_root = maki.fs.joinpath(common, "worktrees")
  local entries = maki.fs.dir(wt_root)
  if type(entries) == "table" then
    table.sort(entries, function(a, b) return tostring(a[1]) < tostring(b[1]) end)
    for _, entry in ipairs(entries) do
      local name, kind = entry[1], entry[2]
      if type(name) == "string" and kind == "directory" then
        local dir = maki.fs.joinpath(wt_root, name)
        -- The registration names the checkout it belongs to in its `gitdir`
        -- file; stripping the trailing `/.git` gives the worktree path.
        local target = residue_read_line(maki.fs.joinpath(dir, "gitdir"))
        local worktree = target and (target:gsub("/%.git$", "")) or nil
        add(dir, worktree or dir, false)
      end
    end
  end
  return dirs
end

-- Is a lock held by a live process? git records no pid in index.lock, so the
-- only reliable answer is to look for a process whose open files include it.
-- When the probe itself cannot run, the answer is "unknown" and the caller must
-- keep the lock: breaking a lock a live git holds corrupts the index.
--
-- "No holder" and "cannot tell" must never be the same answer, so the script
-- fails loudly instead of printing nothing: an absent or unreadable /proc (a
-- macOS host, a container without /proc, hidepid) would otherwise look exactly
-- like a free lock and hand the caller permission to delete a live one.
--
-- A readable /proc is not enough either: with hidepid=1 the pid directories are
-- visible but every `/proc/<pid>/fd` entry refuses to be read, so every readlink
-- fails, nothing matches, and a naive scan exits 0 -- indistinguishable from "no
-- holder". The scan therefore counts how many open files it actually managed to
-- inspect and reports "unknown" (exit 2) when it inspected none: a probe that
-- looked at nothing may not claim the lock is free.
local LOCK_HOLDER_SCRIPT = [[
lock=$1
if [ ! -d /proc ] || [ ! -r /proc ]; then
  echo "no readable /proc" >&2
  exit 2
fi
scanned=0
inspected=0
for d in /proc/[0-9]*; do
  [ -d "$d" ] || continue
  scanned=1
  for f in "$d"/fd/*; do
    # An unexpanded glob (unreadable fd table) and a vanished fd both land
    # here; neither is something we can inspect.
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then
      continue
    fi
    target=$(readlink "$f" 2>/dev/null)
    if [ -z "$target" ]; then
      continue
    fi
    inspected=$((inspected + 1))
    if [ "$target" = "$lock" ]; then
      echo "${d#/proc/}"
      exit 0
    fi
  done
done
if [ "$scanned" -eq 0 ]; then
  echo "no /proc entry to scan" >&2
  exit 2
fi
if [ "$inspected" -eq 0 ]; then
  echo "no open file could be inspected under /proc" >&2
  exit 2
fi
exit 0
]]

local function residue_lock_holder(path)
  -- fuser and lsof read /proc in one process; the shell fallback forks a
  -- readlink per open file, which takes seconds on a busy host. Try the fast
  -- tools first and fall back rather than depend on either being installed.
  --
  -- Both tools answer exit 1 when nothing holds the file -- but also when they
  -- are denied access to another user's process, so exit 1 only means "no
  -- holder" when the tool said nothing else. Anything else falls through to the
  -- next probe, and when no probe can answer the result is "unknown", never
  -- "free".
  local fast = {
    { "fuser", path },
    { "lsof", "-t", "--", path },
  }
  for _, args in ipairs(fast) do
    local result = run(args, { timeout_ms = 10000 })
    if result and result.code == 0 then
      return result.stdout:match("(%d+)"), true
    end
    if result and result.code == 1 and not result.stdout:match("%d")
      and result.stderr:match("^%s*$") then
      return nil, true
    end
  end
  local result = run({ "sh", "-c", LOCK_HOLDER_SCRIPT, "metronome-lock", path }, { timeout_ms = 30000 })
  if not result or not result.ok then
    return nil, false
  end
  return result.stdout:match("^%s*(%d+)"), true
end

-- End an interrupted operation in its own checkout, the way `git rebase
-- --abort` and its merge/cherry-pick siblings do by hand. Returns whether the
-- abort succeeded; a failure is not an error of its own -- a fake or truncated
-- marker has no operation to abort -- and the caller sweeps the state directory
-- afterwards regardless.
local function residue_abort(worktree, kind)
  local args = RESIDUE_ABORT[kind]
  if not args or not residue_exists(worktree) then
    return false
  end
  local argv = { "git", "-C", worktree }
  for i = 1, #args do
    argv[#argv + 1] = args[i]
  end
  local result = run(argv, { timeout_ms = 30000 })
  return result ~= nil and result.ok
end

-- Remove a file or a directory tree, reporting whether something went away.
local function residue_rm(path)
  if not residue_exists(path) then
    return false
  end
  maki.fs.rm(path, { recursive = true })
  return not residue_exists(path)
end

-- Detect the residue of a killed or crashed run, without ever raising: a caller
-- that cannot ask "is the tree clean?" has no way to proceed, so a broken probe
-- is reported as an error while still returning every entry found so far.
--
-- `opts.tasks` (an array or a map keyed by id) supplies the status of each task;
-- `opts.expected` lists worktree paths that must never be removed; `opts.remove`
-- lists worktree paths the caller has positively identified as removable, which
-- is the only way to clean a task-identified checkout whose task record is not
-- available. Task ids are recovered from the path or branch even without the
-- task list, and such an unowned-but-named checkout stays protected.
function M.residue(repo, opts)
  local out = {}
  if type(repo) ~= "string" or repo == "" then
    return out, "residue needs a repo"
  end
  opts = type(opts) == "table" and opts or {}

  local ok, err = pcall(function()
    local lookup = residue_tasks(opts)
    local dirs, derr = residue_git_dirs(repo)
    if not dirs then
      error(derr or "not a git repository", 0)
    end

    local function push(entry)
      out[#out + 1] = entry
    end

    for _, gd in ipairs(dirs) do
      local head = residue_read_line(maki.fs.joinpath(gd.dir, "HEAD"))
      local branch = head and residue_short_branch(head:match("^ref:%s*(.+)$") or nil) or nil
      local id, status, protected = residue_owner(lookup, gd.worktree, branch)
      -- A caller that positively identified the checkout as removable lifts the
      -- conservative protection of a task-named worktree whose record is absent.
      if residue_has_path(opts.remove, gd.worktree) then
        protected = false
      end

      for _, marker in ipairs(RESIDUE_MARKERS) do
        local path = maki.fs.joinpath(gd.dir, marker.file)
        if residue_exists(path) then
          -- A marker is not the task's work, but an interrupted rebase or
          -- cherry-pick that a retry resumes cannot be told apart from a stale
          -- one, so a marker in the git dir of an active or resumable task is
          -- reported as protected and cleanup leaves it alone. The main
          -- checkout is never owned by a task, so its markers stay removable:
          -- they are exactly the residue that blocks the next rebase.
          push({
            type = marker.kind,
            path = path,
            git_dir = gd.dir,
            worktree = gd.worktree,
            branch = branch,
            task_id = id,
            status = status,
            protected = protected,
            removable = not protected,
            -- A detected entry is never a caller's pin: `pinned` is the
            -- hand-written instruction that a refresh must not lift, and the
            -- detector knowingly leaves it false so a fresh task list can still
            -- turn this entry removable.
            pinned = false,
          })
        end
      end

      -- The state directory of an interrupted operation is residue in its own
      -- right: it is what git consults to decide an operation is in progress,
      -- and it outlives the marker file. Reporting it lets a caller prove the
      -- checkout is really back to normal after cleanup.
      for _, state in ipairs(RESIDUE_STATES) do
        local path = maki.fs.joinpath(gd.dir, state.dir)
        if residue_exists(path) then
          push({
            type = state.kind,
            path = path,
            git_dir = gd.dir,
            worktree = gd.worktree,
            branch = branch,
            task_id = id,
            status = status,
            protected = protected,
            removable = not protected,
            pinned = false,
          })
        end
      end

      local lock = maki.fs.joinpath(gd.dir, "index.lock")
      if residue_exists(lock) then
        local pid, checked = residue_lock_holder(lock)
        push({
          type = "index_lock",
          path = lock,
          git_dir = gd.dir,
          worktree = gd.worktree,
          task_id = id,
          status = status,
          -- A lock is never kept because of its owner: an orphan lock blocks
          -- the index until it is removed, in the main checkout as much as in
          -- a task worktree, so there is no `protected` flag on a lock entry.
          live = pid ~= nil,
          checked = checked,
          pid = pid,
          -- A live lock is never broken; an uncheckable one is kept too.
          removable = checked == true and pid == nil,
          pinned = false,
        })
      end

      local expected = residue_has_path(opts.expected, gd.worktree)
      -- The main checkout is the repository itself: its registration is never
      -- removed, and a keep list always wins over a removal list.
      local keep_worktree = protected or gd.main == true or expected
      push({
        type = "worktree",
        path = gd.worktree,
        git_dir = gd.dir,
        worktree = gd.worktree,
        branch = branch,
        main = gd.main == true,
        task_id = id,
        status = status,
        protected = keep_worktree,
        missing = not residue_exists(gd.worktree),
        removable = not keep_worktree,
        pinned = false,
      })
    end
  end)

  if not ok then
    return out, tostring(err)
  end
  return out
end

-- Is a global `git worktree prune` safe? Prune drops every dead registration at
-- once, so it is only safe when no protected registration in the repository is
-- missing its checkout -- that is, when nothing cleanup is told to keep would go
-- with the sweep. Asking the whole repository rather than the entries of the
-- caller's list is what stops a partial list from pruning a resumable task's
-- registration: the check must agree with the repository, not with the snapshot.
local function residue_prune_safe(repo, opts)
  local entries = M.residue(repo, opts)
  for _, entry in ipairs(entries or {}) do
    if entry.type == "worktree" and entry.missing == true and entry.protected == true then
      return false
    end
  end
  return true
end

-- Clean what residue() found, and only that.
--
-- Markers in the git dir of a finished or truly unowned owner are dropped, an
-- orphan lock is removed, and a registered worktree that no active or resumable
-- task owns is unregistered with `git worktree remove --force` (its branch and
-- any checkpoint survive -- a retry re-attaches to them). Ownership must be
-- proven finished, not merely unproven: a task-named checkout whose record the
-- caller did not load stays protected unless `opts.remove` lists it, so a
-- failed/stalled/abandoned task's worktree is never destroyed.
--
-- A dead registration -- a worktree whose directory is gone -- is removed by
-- name rather than by `git worktree prune`. Prune is all-or-nothing: the
-- registration of a protected task whose checkout vanished makes it a no-op for
-- every other dead registration too, so relying on it either drops the protected
-- one or keeps the strays. `git worktree remove --force <missing path>` drops
-- exactly one registration, so unprotected dead registrations really go and
-- protected ones really stay; the global prune then runs only when no protected
-- registration is missing, and `report.pruned` says whether it ran.
--
-- Removing a marker also ends the operation it marks: `git rebase --abort`,
-- `git merge --abort` or `git cherry-pick --abort` runs in the owning checkout
-- first, because the marker file alone is not what makes git refuse a new
-- rebase -- `.git/rebase-merge` (or `.git/rebase-apply`) is. Leftover state
-- directories are swept after the abort attempt. A lock a live process holds is
-- reported and kept: the holder is re-probed at removal time, because a git may
-- have taken the lock since detection.
--
-- An entry a caller hand-pinned (`pinned = true`, or the older spelling
-- `removable = false` without a `pinned` field) stays protected whatever the
-- current status of its task looks like; only `opts.remove`, the caller's
-- positive proof a checkout is dead, may lift that. Entries produced by
-- residue() carry `pinned = false`, so a fresh task list can still turn one of
-- them removable -- a snapshot collected while a task was failed becomes
-- cleanable once its record says merged.
--
-- A marker or worktree belonging to a failed/stalled/abandoned or still-running
-- task is likewise reported, never touched -- the interrupted rebase it marks is
-- what a retry continues.
--
-- Idempotent: a second pass over the cleaned residue removes nothing and reports
-- no error.
function M.clear_residue(repo, residue, opts)
  if type(repo) ~= "string" or repo == "" then
    return nil, "clear_residue needs a repo"
  end
  if type(residue) ~= "table" then
    return nil, "clear_residue needs a residue list"
  end
  opts = type(opts) == "table" and opts or {}

  local report = { removed = {}, kept = {}, errors = {}, pruned = false }

  -- A caller's pin, in both its spellings: the explicit `pinned` flag the
  -- detector never sets, and the old `removable = false` from a hand-written
  -- entry that predates it.
  local function residue_pinned(entry)
    if entry.pinned ~= nil then
      return entry.pinned == true
    end
    return entry.removable == false
  end

  local ok, err = pcall(function()
    local lookup = residue_tasks(opts)
    for _, entry in ipairs(residue) do
      local kind = type(entry) == "table" and entry.type or nil
      local path = type(entry) == "table" and entry.path or nil
      if type(path) ~= "string" or path == "" then
        report.errors[#report.errors + 1] = "residue entry without a path"
      elseif RESIDUE_KINDS[kind] then
        local keep = nil
        if kind == "index_lock" then
          -- Re-probe the holder at removal time. A git process may have
          -- acquired the lock between detection and cleanup -- the whole point
          -- of the guard -- and breaking a live lock corrupts the index. The
          -- snapshot's `live`/`checked` flags are therefore informational only.
          local pid, checked = residue_lock_holder(path)
          if not checked then
            keep = { reason = "holder could not be checked" }
          elseif pid then
            keep = { reason = "held by a live process", pid = pid }
          end
        else
          -- A marker in the git dir of an active or resumable task may belong
          -- to a rebase or cherry-pick a retry would resume: honour the
          -- protection residue() computed, refreshed against the current task
          -- list, plus a caller's pin.
          local pinned = residue_pinned(entry)
          local protected = pinned or entry.protected == true
          local task = residue_associate(lookup, entry.worktree, entry.branch)
          if task and not pinned then
            protected = RESIDUE_DONE[tostring(task.status)] ~= true
          end
          -- A caller that hand-pinned the entry as non-removable keeps it: the
          -- status refresh may not lift that intent, only `opts.remove` may.
          if pinned then
            protected = true
          end
          -- An explicit removal list is positive knowledge that the checkout is
          -- dead, so its markers go with it; the main checkout never lists.
          if residue_has_path(opts.remove, entry.worktree) then
            protected = false
          end
          if protected then
            keep = {
              reason = pinned and "marked non-removable"
                or "task " .. tostring(entry.task_id or "unknown") .. " is active or resumable",
            }
          end
        end
        if keep then
          report.kept[#report.kept + 1] = {
            type = kind,
            path = path,
            reason = keep.reason,
            pid = keep.pid,
          }
        else
          -- End the operation before sweeping its traces: the abort is what
          -- restores the pre-operation HEAD, and the state directory next to
          -- the marker is what git actually consults before refusing a new
          -- rebase. Both are best-effort -- a hand-written marker has no
          -- operation to abort -- and the sweep below reports what really went.
          local aborted = residue_abort(entry.worktree, kind)
          -- A `rebase_state` entry is the directory itself, so it is swept by
          -- the recursive pass below, not by the single-file removal here.
          -- Some aborts drop the marker themselves (`git cherry-pick --abort`
          -- erases a stray CHERRY_PICK_HEAD even with no sequencer), so whether
          -- something went away is decided from the disk afterwards, not from
          -- which command deleted it.
          if kind ~= "rebase_state" and residue_exists(path) then
            maki.fs.rm(path)
            if residue_exists(path) then
              report.errors[#report.errors + 1] = "cannot remove " .. path
            else
              report.removed[#report.removed + 1] = path
            end
          elseif kind ~= "rebase_state" and aborted then
            report.removed[#report.removed + 1] = path
          end
          for _, state in ipairs(residue_state_dirs(entry.git_dir, kind, path)) do
            if residue_rm(state) then
              report.removed[#report.removed + 1] = state
            end
          end
        end
      elseif kind == "worktree" then
        local task = residue_associate(lookup, entry.worktree or path, entry.branch)
        local main = entry.main == true
        local pinned = residue_pinned(entry)
        local protected = main or entry.protected == true or pinned
        -- A fresh task list wins over a stale entry: a merged task's worktree
        -- becomes removable, and a task that went back to running becomes
        -- protected even if the residue was collected earlier. A caller's
        -- explicit pin is not stale knowledge about the task but an instruction,
        -- so the refresh never lifts it.
        if task and not pinned then
          protected = RESIDUE_DONE[tostring(task.status)] ~= true
        end
        -- Only positive knowledge authorizes removal of a task-identified
        -- checkout: a caller's removal list. Without it an unloaded task record
        -- leaves `entry.protected` true, so a resumable task's worktree is kept.
        if residue_has_path(opts.remove, path) then
          protected = false
        end
        -- The main checkout and an explicit keep list always win.
        if main or residue_has_path(opts.expected, path) then
          protected = true
        end
        if protected then
          report.kept[#report.kept + 1] = {
            type = "worktree",
            path = path,
            reason = residue_exists(path)
              and ("task " .. tostring(entry.task_id or "unknown") .. " is active or resumable")
              or ("task " .. tostring(entry.task_id or "unknown")
                .. " is active or resumable; checkout missing, registration kept"),
          }
        else
          -- `git worktree remove --force` drops exactly this registration,
          -- with or without a checkout on disk: it is the targeted form of
          -- prune, so one protected dead registration cannot shield a stray.
          local removed, rerr = M.worktree_remove(repo, path, { force = true })
          if removed then
            report.removed[#report.removed + 1] = path
          else
            report.errors[#report.errors + 1] = tostring(rerr)
          end
        end
      end
    end

    -- The global sweep is only the catch-all for registrations no entry named;
    -- it is skipped as soon as the repository holds a protected registration
    -- whose checkout is gone, because prune would take that one down with the
    -- strays. The dead entries that *are* removable went by name above.
    if opts.prune ~= false and residue_prune_safe(repo, opts) then
      local pruned, perr = worktree_prune(repo)
      if pruned then
        report.pruned = true
      else
        report.errors[#report.errors + 1] = tostring(perr)
      end
    end
  end)

  if not ok then
    report.errors[#report.errors + 1] = tostring(err)
  end
  return report
end

-- Commit everything staged in the worktree.
function M.commit(worktree, message)
  if type(message) ~= "string" or message:match("^%s*$") then
    return nil, "commit message is empty"
  end
  local added, aerr = run({ "git", "-C", worktree, "add", "-A" })
  if not added then
    return nil, aerr
  end
  if not added.ok then
    return fail("git add", added)
  end
  local committed, cerr = run({ "git", "-C", worktree, "commit", "-m", message })
  if not committed then
    return nil, cerr
  end
  if not committed.ok then
    -- An empty commit is a normal outcome for a no-op task, not a crash. Ask
    -- the repository rather than git's prose: after the `add -A` above, a clean
    -- `status --porcelain` and a resolvable HEAD mean the work is already
    -- committed. The answer is therefore the same whatever language the
    -- failure message was printed in ("nothing to commit" or "rien à valider,
    -- la copie de travail est propre"), and a message that merely looks benign
    -- on a real dirty tree is still an error.
    local status, serr = run({ "git", "-C", worktree, "status", "--porcelain" })
    if not status then
      return nil, serr
    end
    local clean = status.ok and (status.stdout:gsub("%s+$", "")) == ""
    if clean and M.head_sha(worktree) then
      return nil, NOTHING_TO_COMMIT
    end
    return fail("git commit", committed)
  end
  return M.head_sha(worktree)
end

-- How many commits the local `base` has that `remote/base` does not. A
-- positive count means the local base diverged from what the pipeline treats
-- as the truth (the remote base every worktree is cut from and every PR merges
-- into). Running on a diverged base makes the qualifier describe files the
-- worktree will not contain, so the caller must refuse rather than guess.
function M.ahead_count(repo, base, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" or type(base) ~= "string" or base == "" then
    return nil, "ahead_count needs a repo and a base"
  end
  local remote = (type(opts.remote) == "string" and opts.remote ~= "") and opts.remote or "origin"
  local result, err = run(
    { "git", "-C", repo, "rev-list", "--count", remote .. "/" .. base .. ".." .. base },
    { timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    local _, err = fail("git rev-list", result)
    return nil, err
  end
  local n = tonumber(tostring(result.stdout or ""):match("%d+"))
  if not n then
    return nil, "git rev-list returned no count"
  end
  return n
end

-- Resolve a ref (`origin/main`, a tag, a branch) to the commit it names.
-- `reset_hard` only accepts a sha on purpose, so a caller that holds a ref
-- resolves it here first instead of passing a name the reset would refuse.
function M.rev_parse(worktree, ref)
  if type(worktree) ~= "string" or worktree == "" then
    return nil, "rev_parse needs a worktree"
  end
  if type(ref) ~= "string" or ref == "" or ref:match("^%-") then
    return nil, "rev_parse needs a ref"
  end
  local result, err = run({ "git", "-C", worktree, "rev-parse", "--verify", ref .. "^{commit}" })
  if not result then
    return nil, err
  end
  if not result.ok then
    local _, ferr = fail("rev-parse " .. ref, result)
    return nil, ferr
  end
  local sha = (result.stdout:gsub("%s+$", ""))
  if not sha:match("^[0-9a-f]+$") then
    return nil, "rev-parse " .. ref .. " returned no commit"
  end
  return sha
end

-- True when `ref` is an ancestor of (or equal to) `of`. A branch may only be
-- fast-forwarded to another ref when this holds: resetting past a commit that
-- is not in the target would silently drop work.
function M.is_ancestor(worktree, ref, of)
  if type(worktree) ~= "string" or worktree == "" then
    return nil, "is_ancestor needs a worktree"
  end
  if type(ref) ~= "string" or ref == "" or type(of) ~= "string" or of == "" then
    return nil, "is_ancestor needs two refs"
  end
  local result, err = run({ "git", "-C", worktree, "merge-base", "--is-ancestor", ref, of })
  if not result then
    return nil, err
  end
  if result.ok then
    return true
  end
  -- exit 1 is the "not an ancestor" answer; anything else is a real failure.
  if result.code == 1 then
    return false
  end
  return nil, tostring(result.stderr or result.stdout or "merge-base failed")
end

function M.head_sha(worktree)
  local result, err = run({ "git", "-C", worktree, "rev-parse", "HEAD" })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("rev-parse HEAD", result)
  end
  return (result.stdout:gsub("%s+$", ""))
end

-- Send the worktree back to a recorded commit. A red check must restore both
-- the commit and the files: moving HEAD alone would leave the failed turn's
-- edits in place, which is exactly what the next turn must not inherit.
function M.reset_hard(worktree, sha)
  if type(sha) ~= "string" or not sha:match("^[0-9a-f]+$") or #sha < 7 or #sha > 40 then
    return nil, "reset needs a commit sha"
  end
  local result, err = run({ "git", "-C", worktree, "reset", "--hard", sha })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("reset --hard", result)
  end
  return M.head_sha(worktree)
end

-- Residue cleanup ------------------------------------------------------------

-- A deploy or a repair can be interrupted between two git calls: a killed
-- process leaves `.git/index.lock`, a conflicted rebase leaves `.git/REBASE_HEAD`
-- and a `rebase-merge`/`rebase-apply` directory behind. Those residues wedge
-- every later git call on the same worktree, so they are removed
-- systematically before the next turn -- never diagnosed by hand.
--
-- The paths are looked up through `git rev-parse --absolute-git-dir`, because
-- in a linked worktree `.git` is a file pointing at the real git directory.
-- Every step is best-effort: the caller gets the list of what was cleaned, and
-- a broken repository is reported as an `error` entry instead of a raise.

local function trim_text(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function path_exists(path)
  return fs.metadata(path) ~= nil
end

local function remove_path(path, recursive)
  pcall(fs.rm, path, { recursive = recursive and true or false, force = true })
  return not path_exists(path)
end

-- A lock file is only residue when nobody is holding it. `git` keeps the
-- `index.lock` file descriptor open for the whole duration of the operation
-- (add, commit, merge, rebase), so a live holder is visible to `fuser`/`lsof`;
-- deleting a lock that a concurrent merge owns would break the very operation
-- the scheduler is trying to finish. When no probe tool is available the file
-- age decides, and a lock younger than LOCK_STALE_AGE_S is left alone.
local LOCK_STALE_AGE_S = 60

local function probe_holder_pids(path)
  local pids = {}
  local probes = {
    { "lsof", "-t", "--", path },
    { "fuser", path },
  }
  for _, argv in ipairs(probes) do
    local result = run(argv)
    -- Exit 127 (from the `env` prefix) means the probe tool itself is missing.
    -- Exit 0 means it found holders; exit 1 with a clean stderr means it ran
    -- and found none. Any other outcome (a permission error, an unexpected
    -- exit) is not authoritative: the caller falls back to the age threshold
    -- rather than declaring a lock stale on a failed probe.
    if result and result.code ~= 127 then
      local answered = result.code == 0
        or (result.code == 1 and trim_text(result.stderr) == "")
      if answered then
        for value in result.stdout:gmatch("%d+") do
          pids[#pids + 1] = tonumber(value)
        end
        return pids, true
      end
    end
  end
  return pids, false
end

local function file_age_s(path)
  local result = run({ "stat", "-c", "%Y", path })
  if not (result and result.ok) then
    return nil
  end
  local mtime = tonumber(trim_text(result.stdout))
  if not mtime then
    return nil
  end
  return os.time() - mtime
end

-- (stale, why): a lock with a live holder is never stale, whatever its age.
local function lock_is_stale(path, opts)
  local pids, probed = probe_holder_pids(path)
  for _, pid in ipairs(pids) do
    if pid and pid > 0 and path_exists("/proc/" .. tostring(pid)) then
      return false, "held by live process " .. tostring(pid)
    end
  end
  if probed then
    return true, nil
  end
  local age = file_age_s(path)
  local max_age = tonumber(opts.lock_max_age_s) or LOCK_STALE_AGE_S
  if age ~= nil and age >= max_age then
    return true, nil
  end
  return false, "no live holder and lock is younger than " .. tostring(max_age) .. "s"
end

local function residue_git_dir(worktree, opts)
  if type(opts.git_dir) == "string" and opts.git_dir ~= "" then
    return opts.git_dir
  end
  local result = run({ "git", "-C", worktree, "rev-parse", "--absolute-git-dir" })
  if result and result.ok then
    local dir = trim_text(result.stdout)
    if dir ~= "" then
      return dir
    end
  end
  return fs.joinpath(worktree, ".git")
end

function M.cleanup_residue(worktree, opts)
  opts = type(opts) == "table" and opts or {}
  local cleaned = {}
  local skipped = {}
  local errors = {}

  local function failed(item, reason)
    errors[#errors + 1] = item .. ": " .. tostring(reason)
  end

  local called, err = pcall(function()
    if type(worktree) ~= "string" or worktree == "" then
      error("cleanup_residue needs a worktree")
    end

    local git_dir = residue_git_dir(worktree, opts)

    -- One of the two directories exists while a rebase is in progress. `git
    -- rebase --abort` is asked first, because it restores the branch (and
    -- releases whatever lock the rebase itself holds); a directory git no
    -- longer recognises is residue and is removed directly so the worktree is
    -- usable again either way.
    for _, name in ipairs({ "rebase-merge", "rebase-apply" }) do
      local rebase_dir = fs.joinpath(git_dir, name)
      if path_exists(rebase_dir) then
        local result = run({ "git", "-C", worktree, "rebase", "--abort" })
        if not (result and result.ok) or path_exists(rebase_dir) then
          if remove_path(rebase_dir, true) then
            cleaned[#cleaned + 1] = "rebase:" .. name
          else
            failed("rebase:" .. name, "could not be aborted or removed")
          end
        else
          cleaned[#cleaned + 1] = "rebase:" .. name
        end
        break
      end
    end

    -- REBASE_HEAD is left behind by an interrupted rebase; the abort above may
    -- already have removed it.
    local rebase_head = fs.joinpath(git_dir, "REBASE_HEAD")
    if path_exists(rebase_head) then
      if remove_path(rebase_head) then
        cleaned[#cleaned + 1] = "REBASE_HEAD"
      else
        failed("REBASE_HEAD", "could not be removed")
      end
    end

    -- The index lock is only residue when no git process holds it: a lock owned
    -- by a concurrent commit/merge in the same repository must survive.
    local index_lock = fs.joinpath(git_dir, "index.lock")
    if path_exists(index_lock) then
      local stale, why = lock_is_stale(index_lock, opts)
      if stale then
        if remove_path(index_lock) then
          cleaned[#cleaned + 1] = "index.lock"
        else
          failed("index.lock", "could not be removed")
        end
      else
        skipped[#skipped + 1] = "index.lock (" .. tostring(why) .. ")"
      end
    end
  end)

  if not called then
    errors[#errors + 1] = tostring(err)
  end
  if #errors > 0 then
    cleaned.error = table.concat(errors, "; ")
  end
  if #skipped > 0 then
    cleaned.skipped = skipped
  end
  return cleaned
end

-- The conflict markers git leaves in an unmerged file: a hunk starts at
-- `<<<<<<<` and closes at `>>>>>>>`. Reading the file is the only way to show
-- the caller the exact lines the repair must decide between; `git diff` on an
-- unmerged path prints a combined diff, not the marked-up file.
local function conflict_hunks(worktree, files)
  local hunks = {}
  for _, path in ipairs(files or {}) do
    local read_ok, text = pcall(fs.read, fs.joinpath(worktree, path))
    if read_ok and type(text) == "string" then
      local lines = {}
      local current = nil
      local start = nil
      local number = 0
      for line in (text .. "\n"):gmatch("(.-)\n") do
        number = number + 1
        if line:match("^<<<<<<<") then
          current = { line }
          start = number
        elseif current then
          current[#current + 1] = line
          if line:match("^>>>>>>>") then
            hunks[#hunks + 1] = {
              file = path,
              start = start,
              text = table.concat(current, "\n"),
            }
            current = nil
          end
        end
      end
      -- A block left unterminated by a truncated file is not a usable hunk:
      -- only closed marker blocks are reported, nothing is made up.
    end
  end
  return hunks
end

-- The commit a failed rebase could not replay: git names it in
-- "error: could not apply <sha>... <subject>". It is read, never invented: a
-- rebase that failed before replaying (a bad upstream, a dirty tree) leaves it
-- nil.
local function replay_commit(result)
  local output = (result.stderr or "") .. "\n" .. (result.stdout or "")
  return output:match("could not apply (%x+)")
end

-- Rebase the task branch onto the freshest base. A conflict is not a crash:
-- the unmerged files, the conflict hunks and the commit that could not be
-- replayed are named, the rebase is aborted so the worktree is left clean, and
-- the caller gets a message it can act on. The branch head is untouched by a
-- failed rebase, so a retry starts from the same commit. Every detail comes
-- from git's own output; what git did not say stays nil.
function M.rebase(worktree, upstream)
  if type(worktree) ~= "string" or worktree == "" then
    return nil, "rebase needs a worktree"
  end
  if type(upstream) ~= "string" or upstream == "" then
    return nil, "rebase needs an upstream"
  end
  local result, err = run({ "git", "-C", worktree, "rebase", upstream })
  if not result then
    return nil, err
  end
  if not result.ok then
    local diag = M.classify("rebase", result)
    -- A lost ref lock is contention, not a conflict of the work: report it as
    -- such so the caller replays the rebase instead of failing the task.
    if diag.cause == "git_lock" then
      run({ "git", "-C", worktree, "rebase", "--abort" })
      return nil, M.describe(diag), diag
    end
    local conflicts = {}
    local unmerged = run({ "git", "-C", worktree, "diff", "--name-only", "--diff-filter=U" })
    if unmerged and unmerged.ok then
      for line in unmerged.stdout:gmatch("[^\n]+") do
        if line ~= "" then
          conflicts[#conflicts + 1] = line
        end
      end
    end
    -- The hunks must be read before the abort: `git rebase --abort` restores
    -- the branch and removes the marked-up files.
    local hunks = conflict_hunks(worktree, conflicts)
    local commit = replay_commit(result)
    run({ "git", "-C", worktree, "rebase", "--abort" })
    local command = "git rebase " .. upstream
    local files = #conflicts > 0 and table.concat(conflicts, ", ") or "unknown"
    local detail = first_line(result.stderr) or first_line(result.stdout) or "no output"
    return nil, string.format(
      "rebase failed on %s (conflicts: %s): %s; resolve the conflict and re-run `%s`",
      upstream, files, detail, command),
      {
        conflict = #conflicts > 0 and conflicts or nil,
        hunks = #hunks > 0 and hunks or nil,
        commit = commit,
        upstream = upstream,
        command = command,
        -- The classifier's cause travels with the details: a ref lock is
        -- reported as `git_lock`, a work conflict as `git_error`.
        cause = diag and diag.cause or nil,
      }
  end
  return M.head_sha(worktree)
end

-- Create a branch from `from_ref`, idempotently.
--
-- The epic branch outlives one run: a retry or a resumed submit must reuse it,
-- never reset it, or the subtasks already merged into it would be lost. So an
-- existing local branch is returned untouched, and a branch that only exists
-- on the remote is re-created as a tracking branch from that remote ref.
function M.branch_create(repo, name, from_ref, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "branch_create needs a repo"
  end
  if type(name) ~= "string" or name == "" then
    return nil, "branch_create needs a branch name"
  end
  local local_ref = "refs/heads/" .. name
  local existing = run({ "git", "-C", repo, "rev-parse", "--verify", "--quiet", local_ref })
  if existing and existing.ok then
    return { ok = true, branch = name, created = false, ref = local_ref }
  end
  local remote = opts.remote or "origin"
  local remote_ref = "refs/remotes/" .. remote .. "/" .. name
  local on_remote = run({ "git", "-C", repo, "rev-parse", "--verify", "--quiet", remote_ref })
  local start = (on_remote and on_remote.ok) and remote_ref or from_ref
  if type(start) ~= "string" or start == "" then
    return nil, "branch_create needs a start ref"
  end
  local result, err = run({ "git", "-C", repo, "branch", name, start })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("branch create", result)
  end
  return { ok = true, branch = name, created = true, ref = local_ref, from = start }
end

-- Push a branch by name, from the repository itself rather than a worktree.
--
-- The epic branch has no worktree of its own (nothing is implemented on it),
-- so it is pushed from the repo. `--force-with-lease` is not used here: the
-- branch is only ever advanced by merges, so a plain push is correct and a
-- non-fast-forward means someone else moved it.
function M.push_branch(repo, name, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "push_branch needs a repo"
  end
  if type(name) ~= "string" or name == "" then
    return nil, "push_branch needs a branch name"
  end
  local result, err = run({ "git", "-C", repo, "push", "-u", opts.remote or "origin", name },
    { timeout_ms = opts.timeout_ms })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("push", result)
  end
  return true
end

-- Move a local branch to a ref without checking it out. The epic branch lives
-- on the remote and every subtask merge lands there through GitHub, so the
-- local ref is behind after a squash merge; the merge worktree must start from
-- the tip GitHub actually holds, not from a stale local branch.
function M.branch_reset(repo, name, ref)
  if type(repo) ~= "string" or repo == "" then
    return nil, "branch_reset needs a repo"
  end
  if type(name) ~= "string" or name == "" then
    return nil, "branch_reset needs a branch name"
  end
  if type(ref) ~= "string" or ref == "" then
    return nil, "branch_reset needs a ref"
  end
  local result, err = run({ "git", "-C", repo, "branch", "-f", name, ref })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("branch reset", result)
  end
  return true
end

-- Push a task branch. The pipeline owns `metronome/*` branches and rewrites
-- them on purpose (a rebase onto the fresh base, a rollback to the last
-- checkpoint), so a plain push is refused as non-fast-forward the moment the
-- branch was rebased. `--force-with-lease` is the right tool: it replaces the
-- remote branch only when the remote still holds what we last fetched, so a
-- concurrent push by someone else is still refused instead of overwritten.
function M.push(worktree, branch, opts)
  opts = opts or {}
  local args = { "git", "-C", worktree, "push", "-u" }
  if opts.force then
    args[#args + 1] = "--force-with-lease"
  end
  args[#args + 1] = opts.remote or "origin"
  args[#args + 1] = branch
  local result, err = run(args)
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("push", result)
  end
  return true
end

-- Split git's NUL-separated `--name-status -z` stream into tokens. Paths may
-- contain spaces, tabs or quotes, so a NUL is the only safe separator; a line
-- parser would misread a rename whose paths happen to look like a status line.
local function split_nul(text)
  local tokens = {}
  local start = 1
  while true do
    local at = text:find("\0", start, true)
    if not at then
      if start <= #text then
        tokens[#tokens + 1] = text:sub(start)
      end
      return tokens
    end
    tokens[#tokens + 1] = text:sub(start, at - 1)
    start = at + 1
  end
end

-- The status letter(s) of one `--name-status` record, e.g. "M", "D", "R100".
local function status_kind(status)
  return tostring(status):sub(1, 1)
end

-- Parse `--name-status -z` output into records.
--
-- A rename/copy record carries the source then the destination; every other
-- record carries a single path. The record keeps the raw status ("R100") so a
-- caller can quote exactly what git observed.
local function parse_name_status(text)
  local tokens = split_nul(text)
  local records = {}
  local i = 1
  while i <= #tokens do
    local status = tokens[i]
    if status == "" then
      i = i + 1
    else
      local kind = status_kind(status)
      if kind == "R" or kind == "C" then
        records[#records + 1] = {
          status = status,
          from = tokens[i + 1],
          to = tokens[i + 2],
          path = tokens[i + 2],
        }
        i = i + 3
      else
        records[#records + 1] = {
          status = status,
          path = tokens[i + 1],
        }
        i = i + 2
      end
    end
  end
  return records
end

-- Files a branch would change against its base, so the scheduler can refuse
-- overlapping work before it starts.
--
-- `opts.three_dot = true` asks for `<base>...HEAD`: the merge base compared to
-- the branch head. That is the range convergence needs, because it ignores
-- commits made on the base after the branch was cut.
--
-- Rename detection (`-M`) is on so a move is reported as one record rather
-- than a deletion plus an addition. The first return value stays the flat,
-- sorted list of paths the scheduler has always consumed -- a rename con-
-- tributes both its source and its destination, so the overlap check sees the
-- whole move. The third return value is the raw record list, where a rename
-- keeps `from`/`to`; callers that only need names ignore it.
function M.changed_files(worktree, base_ref, opts)
  opts = type(opts) == "table" and opts or {}
  local range = base_ref or "HEAD"
  if opts.three_dot then
    range = range .. "...HEAD"
  end
  local result, err = run({
    "git", "-C", worktree, "diff", "--name-status", "-M", "-z", range,
  })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("diff --name-status", result)
  end
  local records = parse_name_status(result.stdout or "")
  local seen, files = {}, {}
  for _, record in ipairs(records) do
    local paths = { record.path }
    if record.from then
      paths = { record.from, record.to }
    end
    for _, path in ipairs(paths) do
      if type(path) == "string" and path ~= "" and not seen[path] then
        seen[path] = true
        files[#files + 1] = path
      end
    end
  end
  table.sort(files)
  return files, nil, records
end

-- The files a ref contains, read from git rather than from the working tree.
--
-- The qualifier must describe the tree the worktree will be cut from
-- (`origin/<base>`), not whatever the local checkout happens to hold: a local
-- branch that diverged would make it name files the implementer never sees.
-- `git ls-tree -r --name-only` answers exactly that, and reads nothing that is
-- not committed.
function M.ls_tree(repo, ref, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "ls_tree needs a repo"
  end
  if type(ref) ~= "string" or ref == "" then
    return nil, "ls_tree needs a ref"
  end
  local result, err = run(
    { "git", "-C", repo, "ls-tree", "-r", "--name-only", ref },
    { timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    local _, err = fail("ls-tree " .. ref, result)
    return nil, err
  end
  local files = {}
  for line in result.stdout:gmatch("[^\n]+") do
    if line ~= "" then
      files[#files + 1] = line
    end
  end
  return files
end

-- The contents of one file at one ref. Used to excerpt the qualifier's key
-- files from the same tree `ls_tree` listed, so a listing and its excerpts can
-- never describe two different commits.
function M.show_file(repo, ref, path, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "show_file needs a repo"
  end
  if type(ref) ~= "string" or ref == "" then
    return nil, "show_file needs a ref"
  end
  if type(path) ~= "string" or path == "" then
    return nil, "show_file needs a path"
  end
  local result, err = run(
    { "git", "-C", repo, "show", ref .. ":" .. path },
    { timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    local _, err = fail("show " .. ref .. ":" .. path, result)
    return nil, err
  end
  return result.stdout
end

-- Pull requests -------------------------------------------------------------
--
-- The PR is opened with `gh`, in the task worktree, and only the three fields
-- the schema knows about are kept: a task stores `{ number, url, state }`, not
-- the whole `gh` payload.

local PR_STATES = { open = true, closed = true, merged = true }

-- `gh` answers in its own vocabulary (OPEN/CLOSED/MERGED, sometimes a numeric
-- string), so every PR goes through here before it reaches the state store:
-- what lands on a task always satisfies schemas/task.schema.json.
function M.normalize_pr(raw)
  if type(raw) ~= "table" then
    return nil, "pull request must be a table, got " .. type(raw)
  end
  local number = tonumber(raw.number)
  if not number or number < 1 or math.floor(number) ~= number then
    return nil, "pull request number must be an integer >= 1, got " .. tostring(raw.number)
  end
  local url = raw.url
  if type(url) ~= "string" or not url:match("^https?://") then
    return nil, "pull request url must start with http:// or https://, got " .. tostring(url)
  end
  local state = tostring(raw.state or "open"):lower()
  if not PR_STATES[state] then
    return nil, "pull request state must be open, closed or merged, got " .. tostring(raw.state)
  end
  return { number = number, url = url, state = state }
end

-- `gh` answers mergeability in its own vocabulary (MERGEABLE/CONFLICTING/
-- UNKNOWN). Only `conflicting` is actionable here, so the value is lowercased
-- and anything unexpected degrades to `unknown` rather than being trusted.
local MERGEABLE_STATES = { mergeable = true, conflicting = true, unknown = true }

local function normalize_mergeable(value)
  if value == nil then
    return "unknown"
  end
  local mergeable = tostring(value):lower()
  if MERGEABLE_STATES[mergeable] then
    return mergeable
  end
  return "unknown"
end

-- Read a PR back from GitHub. `ref` is a number, a branch or a URL -- `gh`
-- accepts all three, and pr_create uses the URL it just printed.
--
-- The live answer carries two fields the state store never sees: `mergeable`
-- (normalized to mergeable/conflicting/unknown) and `base` (baseRefName). A
-- recorded PR is only a cache -- pr_open re-reads it here before reusing it,
-- and merge.lua reads `mergeable` to turn a conflicting PR into a repairable
-- conflict instead of an opaque "not mergeable".
function M.pr_view(ref, opts)
  opts = opts or {}
  local result, err = run(
    { opts.gh or "gh", "pr", "view", tostring(ref),
      "--json", "number,url,state,mergeable,baseRefName" },
    { cwd = opts.worktree, timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("gh pr view", result)
  end
  local decoded_ok, decoded = pcall(maki.json.decode, result.stdout)
  if not decoded_ok or type(decoded) ~= "table" then
    return nil, "gh pr view returned invalid JSON: " .. result.stdout:sub(1, 200)
  end
  -- normalize_pr keeps only number/url/state: the two live-only fields are
  -- added afterwards so a caller cannot persist them by accident (pr_attach
  -- normalizes again on the way to the store).
  local pr, nerr = M.normalize_pr(decoded)
  if not pr then
    return nil, nerr
  end
  pr.mergeable = normalize_mergeable(decoded.mergeable)
  pr.base = type(decoded.baseRefName) == "string" and decoded.baseRefName ~= ""
    and decoded.baseRefName or nil
  return pr
end

-- Describe a conflicting PR in the shape runtime.conflict_details already
-- normalizes, so merge.lua can hand it to the bounded conflict repair instead of
-- surfacing gh's bare "not mergeable". Read-only: nothing is written.
function M.pr_conflict_details(pr, opts)
  opts = type(opts) == "table" and opts or {}
  pr = type(pr) == "table" and pr or {}
  local mergeable = normalize_mergeable(pr.mergeable)
  local number = pr.number
  if mergeable ~= "conflicting" then
    return nil, string.format("pull request %s is not conflicting (mergeable: %s)",
      number and ("#" .. tostring(number)) or "unknown", mergeable)
  end
  local base = (type(pr.base) == "string" and pr.base ~= "" and pr.base)
    or (type(opts.base) == "string" and opts.base ~= "" and opts.base)
    or "main"
  local remote = (type(opts.remote) == "string" and opts.remote ~= "" and opts.remote)
    or "origin"
  local upstream = remote .. "/" .. base
  local command = "git rebase " .. upstream
  local files = type(opts.conflict_files) == "table" and opts.conflict_files
    or (type(pr.conflict_files) == "table" and pr.conflict_files or nil)
  local message = string.format(
    "pull request #%s conflicts with %s: resolve with `%s`",
    tostring(number or "?"), base, command)
  if files and #files > 0 then
    message = message .. " (files: " .. table.concat(files, ", ") .. ")"
  end
  return {
    conflict = true,
    conflict_files = files,
    base = base,
    upstream = upstream,
    rebase_command = command,
    pr = number,
    mergeable = "conflicting",
  }, message
end

-- Every open pull request, with the branch it comes from. The reconciler
-- needs the branch name, not only the number: that is what ties a PR to a task.
function M.list_open_prs(opts)
  opts = type(opts) == "table" and opts or {}
  local result, err = run(
    { opts.gh or "gh", "pr", "list", "--state", "open", "--limit", "200",
      "--json", "number,headRefName,url,title" },
    { cwd = opts.repo, timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("gh pr list", result)
  end
  local ok, decoded = pcall(maki.json.decode, result.stdout)
  if not ok or type(decoded) ~= "table" then
    return nil, "gh pr list returned invalid JSON: " .. tostring(result.stdout):sub(1, 200)
  end
  local prs = {}
  for _, pr in ipairs(decoded) do
    prs[#prs + 1] = {
      number = pr.number,
      head = pr.headRefName,
      url = pr.url,
      title = pr.title,
    }
  end
  return prs
end

-- Remote branch names, optionally filtered by a prefix. `ls-remote` reads the
-- remote, so a branch deleted by a merge is not reported as still there.
function M.list_branches(repo, remote, opts)
  opts = type(opts) == "table" and opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "list_branches needs a repo"
  end
  local args = { "git", "-C", repo, "ls-remote", "--heads", remote or "origin" }
  if type(opts.pattern) == "string" and opts.pattern ~= "" then
    args[#args + 1] = opts.pattern
  end
  local result, err = run(args, { timeout_ms = opts.timeout_ms })
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("git ls-remote", result)
  end
  local names = {}
  for line in tostring(result.stdout or ""):gmatch("[^\n]+") do
    local name = line:match("refs/heads/(.+)$")
    if name then
      names[#names + 1] = name
    end
  end
  return names
end

-- Close a pull request without merging it. This is only for a task a human has
-- explicitly abandoned or deleted: a failed task is retryable by construction,
-- so it keeps its open PR (and its review threads) for the retry to update.
function M.pr_close(ref, opts)
  opts = type(opts) == "table" and opts or {}
  if ref == nil or tostring(ref) == "" then
    return nil, "pr_close needs a pull request"
  end
  local result, err = run(
    { opts.gh or "gh", "pr", "close", tostring(ref) },
    { cwd = opts.worktree, timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    -- Already closed or merged is not a failure: the goal is a closed PR.
    local text = tostring(result.stdout or "") .. tostring(result.stderr or "")
    if text:find("already closed", 1, true) or text:find("already merged", 1, true) then
      return { closed = true, already = true }
    end
    return fail("gh pr close", result)
  end
  return { closed = true }
end

-- Post one comment on a pull request. The reviewer's findings are mirrored
-- onto the PR so a human reads them on GitHub, not only in the panel. The
-- default binary is the `gh-axi` wrapper; `opts.gh` overrides it for tests.
function M.pr_comment(ref, body, opts)
  opts = type(opts) == "table" and opts or {}
  if ref == nil or tostring(ref) == "" then
    return nil, "pr_comment needs a pull request"
  end
  if type(body) ~= "string" or body:gsub("%s", "") == "" then
    return nil, "pr_comment needs a non-empty body"
  end
  local result, err = run(
    { opts.gh or "gh-axi", "pr", "comment", tostring(ref), "--body", body },
    { cwd = opts.worktree, timeout_ms = opts.timeout_ms }
  )
  if not result then
    return nil, err
  end
  if not result.ok then
    return fail("gh pr comment", result)
  end
  return { commented = true, ref = tostring(ref) }
end

-- Open a PR for the task branch, then read it back so the caller gets
-- number/url/state rather than the URL `gh` happens to print.
function M.pr_create(opts)
  opts = opts or {}
  local title = tostring(opts.title or ""):gsub("^%s+", ""):gsub("%s+$", "")
  -- Nothing is run for an empty title: `gh` would open a PR with a blank name,
  -- which is worse than a refusal.
  if title == "" then
    return nil, "PR title is empty"
  end

  local args = { opts.gh or "gh", "pr", "create" }
  local base = opts.base or ""
  local head = opts.head or ""
  if base ~= "" then
    args[#args + 1] = "--base"
    args[#args + 1] = base
  end
  if head ~= "" then
    args[#args + 1] = "--head"
    args[#args + 1] = head
  end
  args[#args + 1] = "--title"
  args[#args + 1] = title
  args[#args + 1] = "--body"
  args[#args + 1] = opts.body or ""
  if opts.draft then
    args[#args + 1] = "--draft"
  end

  local result, err = run(args, { cwd = opts.worktree, timeout_ms = opts.timeout_ms })
  if not result then
    return nil, err
  end
  if not result.ok then
    local diag = M.classify("gh pr create", result)
    -- A PR that already exists for the head branch is not a failure: opening
    -- the PR is idempotent, so look the existing one up and return it through
    -- the normal pr_view/normalize path. Only a lookup that itself fails (no
    -- PR actually exists) is reported as an error.
    if diag.cause == "pr_exists" and head ~= "" then
      local existing, verr, vdiag = M.pr_view(head, opts)
      if existing then
        return existing
      end
      return nil, verr, vdiag
    end
    return nil, M.describe(diag), diag
  end

  local url = result.stdout:match("https?://[%w%._%-/~:%?#%[%]@!$&'()*+,;=]+")
  if not url then
    return nil, "gh pr create printed no pull request URL: " .. (first_line(result.stdout) or "no output")
  end
  return M.pr_view(url, opts)
end

-- Store the PR on the task. Normalising here too means a caller cannot write a
-- PR that the schema would later reject.
function M.pr_attach(state, root, task_id, pr)
  local normalized, err = M.normalize_pr(pr)
  if not normalized then
    return nil, err
  end
  return state.set_fields(root, task_id, { pr = normalized })
end

-- The whole step: open the PR, record it on the task, then move the task.
--
-- When the task already carries an open PR, that PR is confirmed with GitHub
-- and reused as is -- same number, same url, same review threads -- and simply
-- re-recorded, so a retry of a failed task updates the preserved PR instead of
-- replacing it.
--
-- The PR is stored before the move so a refused transition still leaves the
-- work visible: the caller can retry the move without opening a second PR.
--
-- A repair re-enters this step while the previous PR is still open, so an open
-- PR carried by the task is reused -- but only after `gh` confirms it really is
-- OPEN. The recorded field is a cache, never the truth: a PR closed on GitHub
-- (T-20261122-0043 / T-20261122-004c) used to be reused as-is, and the later
-- `gh pr merge` failed with an opaque "not mergeable". A closed or merged PR
-- takes the creation path, and an unreadable `gh` never falls back to an
-- optimistic reuse: creation is attempted and the gh error is reported.
--
-- The verification always runs in the task worktree, never in the plugin's own
-- repository, and against the recorded number.
--
-- Closing a PR stays what `pr_close` is for -- an explicit abandonment -- and
-- is never done here.
function M.pr_open(state, root, task_id, opts)
  opts = opts or {}
  local loaded = type(state.load) == "function" and state.load(root) or nil
  local existing = loaded and loaded.tasks and loaded.tasks[task_id]
    and loaded.tasks[task_id].pr or nil
  local verify_error = nil
  if existing and existing.number
    and (existing.state == "open" or existing.state == nil) then
    local live, verr = M.pr_view(existing.number, {
      gh = opts.gh,
      worktree = opts.worktree,
      timeout_ms = opts.timeout_ms,
    })
    if live and live.state == "open" then
      -- Reuse, but persist the state just read so the task carries the truth.
      local task, aerr = M.pr_attach(state, root, task_id, live)
      if not task then
        return nil, aerr
      end
      if opts.attach_only then
        return live
      end
      local moved, terr = state.transition(root, task_id, "pr_open", { phase = opts.phase or "review" })
      if not moved then
        return nil, terr
      end
      return live
    end
    -- Closed, merged, or unreadable: never reuse what `gh` did not confirm.
    verify_error = verr
      or ("PR #" .. tostring(existing.number) .. " is "
        .. tostring(live and live.state or "unreadable"))
  end
  local pr, err, diag = M.pr_create(opts)
  if not pr then
    if verify_error then
      return nil, string.format("recorded PR cannot be reused (%s): %s",
        tostring(verify_error), tostring(err)), diag
    end
    return nil, err, diag
  end
  local task, aerr = M.pr_attach(state, root, task_id, pr)
  if not task then
    return nil, aerr
  end
  -- `attach_only` opens the PR and records it without moving the task to
  -- `pr_open`: the pipeline opens the PR before review, then reviews the exact
  -- SHA, and only then moves the task on.
  if opts.attach_only then
    return pr
  end
  local moved, terr = state.transition(root, task_id, "pr_open", { phase = opts.phase or "review" })
  if not moved then
    return nil, terr
  end
  return pr
end

return M
