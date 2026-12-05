-- Merge: rebase onto the fresh base, squash-merge the PR, re-run the checks.
--
-- This is the last step that can still fail. The branch is first rebased onto
-- what the remote has now, so the merge is against the current base and not the
-- one the task was cut from. The PR is then merged through `gh`, and the
-- declared checks are re-run on a throwaway checkout of the merged base: a
-- merge that lands a red base is worse than a merge that never happened.
--
-- A successful merge stops at `merged`. The base it produced is written to the
-- persistent deploy-pending flag for a deployer to drain; merge never triggers
-- or waits for a deployment.
--
-- Every function returns `(value, err)` and never raises. git, state, checks
-- and the session options are injected, so the module is pure Lua and the whole
-- step is testable against a throwaway repository and a fake `gh`.

local M = {}

local fs = maki.fs

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- The three flags `gh pr merge` accepts, and nothing else: a typo must be
-- refused before a command is sent, not merged with the wrong strategy.
local METHOD_FLAGS = {
  squash = "--squash",
  merge = "--merge",
  rebase = "--rebase",
}

-- jobstart raises (rather than returning nil) when there is no active task to
-- own the job, which happens at plugin top level. Retrying with a plugin scope
-- keeps the same code usable from a tool handler and from a test. This mirrors
-- git.lua's runner, but for `gh`, whose result shape git.classify understands.
local function exec(args, cwd, timeout_ms)
  local job_opts = {
    cwd = cwd,
    tail = 200,
  }
  local ok_start, job, err = pcall(maki.fn.jobstart, args, job_opts)
  if not ok_start then
    err = job
    job = nil
  end
  if not job and tostring(err):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local ok_retry, retry_job, retry_err = pcall(maki.fn.jobstart, args, job_opts)
    if ok_retry then
      job, err = retry_job, retry_err
    else
      job, err = nil, retry_job
    end
  end
  if not job then
    return nil, "cannot start gh: " .. tostring(err)
  end
  local result, werr = maki.fn.jobwait(job, timeout_ms or 60000)
  if not result then
    return nil, "gh did not finish: " .. tostring(werr)
  end
  return {
    code = result.exit_code,
    stdout = result.stdout or "",
    stderr = result.stderr or "",
    command = table.concat(args, " "),
    ok = result.exit_code == 0,
  }
end

-- Rebase ---------------------------------------------------------------------

-- Rebase the task branch onto the freshest base before merging.
--
-- `auto_rebase = false` is a deliberate skip, not a failure: the caller gets
-- `{ ok = true, skipped = true }` and the merge proceeds on the branch as-is.
function M.rebase(opts)
  opts = type(opts) == "table" and opts or {}

  if opts.auto_rebase == false then
    return { ok = true, skipped = true }
  end

  local git = opts.git
  if type(git) ~= "table" or type(git.fetch) ~= "function" or type(git.rebase) ~= "function" then
    return nil, "rebase needs a git module with fetch and rebase"
  end
  if not is_non_empty(opts.repo) then
    return nil, "rebase needs a repo"
  end
  if not is_non_empty(opts.worktree) then
    return nil, "rebase needs a worktree"
  end
  if not fs.metadata(opts.worktree) then
    return nil, "worktree is gone: " .. tostring(opts.worktree)
      .. " (re-implement the task before merging)"
  end

  local remote = is_non_empty(opts.remote) and opts.remote or "origin"
  local base = is_non_empty(opts.base) and opts.base or "main"
  local upstream = remote .. "/" .. base

  local fetched, ferr = git.fetch(opts.repo, remote)
  if not fetched then
    return nil, ferr
  end

  local sha, rerr, info = git.rebase(opts.worktree, upstream)
  if not sha then
    -- A conflict is not a generic failure: the caller can repair it by moving
    -- the branch back to the fresh base and redoing the work there. Every
    -- detail git gave (files, hunks, the commit it could not replay) is handed
    -- back untouched; what git did not say stays nil rather than invented.
    info = type(info) == "table" and info or {}
    return nil, rerr, {
      conflict = info.conflict,
      conflict_files = info.conflict_files,
      hunks = info.hunks,
      commit = info.commit,
      upstream = is_non_empty(info.upstream) and info.upstream or upstream,
      command = is_non_empty(info.command) and info.command or ("git rebase " .. upstream),
    }
  end

  return { ok = true, base = upstream, sha = sha }
end

-- Conflict escalation --------------------------------------------------------

-- Reading state.jsonl is not free and the conflict hunks can be long: keep a
-- bounded amount per file so a journal note stays readable and a note written
-- on every repair cannot inflate the journal without limit.
local MAX_HUNK_LINES_PER_FILE = 80

-- Split a hunk into its real lines. Unlike `text:gmatch("(.-)\n")` on a
-- newline-terminated copy, this keeps an empty hunk empty and never produces a
-- spurious trailing empty line that would be counted against the budget.
local function split_lines(text)
  local lines = {}
  if text == "" then
    return lines
  end
  local pos = 1
  while true do
    local nl = text:find("\n", pos, true)
    if not nl then
      lines[#lines + 1] = text:sub(pos)
      return lines
    end
    lines[#lines + 1] = text:sub(pos, nl - 1)
    pos = nl + 1
  end
end

-- Cap the hunks per file, marking the truncation instead of silently dropping
-- lines: the implementer must know the excerpt is partial. A hunk that finds
-- the file's budget already spent is dropped rather than emitted as an empty
-- body (a header with no content is noise, not conflict context), and the
-- marker is attached once to the last hunk actually kept for that file.
local function cap_hunks(hunks)
  if type(hunks) ~= "table" then
    return nil
  end
  local marker = "\n... (conflict hunks truncated at "
    .. MAX_HUNK_LINES_PER_FILE .. " lines)"
  local out = {}
  local used = {}
  local last = {}
  local truncated = {}

  local function truncate(file)
    if truncated[file] then
      return
    end
    truncated[file] = true
    local entry = last[file]
    if entry then
      entry.text = entry.text .. marker
    end
  end

  for _, hunk in ipairs(hunks) do
    if type(hunk) == "table" then
      local file = is_non_empty(hunk.file) and hunk.file or "unknown"
      local count = used[file] or 0
      if count >= MAX_HUNK_LINES_PER_FILE then
        truncate(file)
      else
        local lines = split_lines(tostring(hunk.text or ""))
        local kept = {}
        local cut = false
        for i = 1, #lines do
          if count >= MAX_HUNK_LINES_PER_FILE then
            cut = true
            break
          end
          kept[#kept + 1] = lines[i]
          count = count + 1
        end
        used[file] = count
        local entry = { file = file, start = hunk.start, text = table.concat(kept, "\n") }
        out[#out + 1] = entry
        last[file] = entry
        if cut then
          truncate(file)
        end
      end
    end
  end
  return #out > 0 and out or nil
end

-- A conflict reaches this module in three shapes: `conflict` as a list of
-- files, `conflict = true` (the classifier only knew it conflicted), and
-- `conflict_files` alone (a joined string or a list). All three are the same
-- repairable situation, so one predicate reads them: the files when git named
-- them (falling back to the files the hunks name), otherwise an empty list.
local function conflict_file_list(info)
  info = type(info) == "table" and info or {}

  local raw = info.conflict
  local out = {}
  if type(raw) == "table" then
    for _, name in ipairs(raw) do
      if is_non_empty(name) then
        out[#out + 1] = name
      end
    end
    if #out > 0 then
      return out
    end
  elseif is_non_empty(raw) then
    for piece in raw:gmatch("[^,]+") do
      local name = trim(piece)
      if name ~= "" then
        out[#out + 1] = name
      end
    end
    if #out > 0 then
      return out
    end
  end

  local files = info.conflict_files
  if type(files) == "table" then
    for _, name in ipairs(files) do
      if is_non_empty(name) then
        out[#out + 1] = name
      end
    end
  elseif is_non_empty(files) then
    for piece in files:gmatch("[^,]+") do
      local name = trim(piece)
      if name ~= "" then
        out[#out + 1] = name
      end
    end
  end
  if #out > 0 then
    return out
  end

  -- `conflict = true` carries no names of its own: the hunks git reported do.
  for _, hunk in ipairs(type(info.hunks) == "table" and info.hunks
    or (type(info.conflict_hunks) == "table" and info.conflict_hunks or {})) do
    if type(hunk) == "table" and is_non_empty(hunk.file) then
      out[#out + 1] = hunk.file
    end
  end
  return out
end

-- Whether a failed rebase is repairable, and with which files. A conflict is
-- repairable as soon as any of the three shapes flags it, even when git named
-- no file at all: the repair is the same work either way.
local function repairable_conflict(info)
  if type(info) ~= "table" then
    return nil
  end
  local files = conflict_file_list(info)
  local flagged = info.conflict == true
    or type(info.conflict) == "table"
    or is_non_empty(info.conflict)
    or info.conflict_files ~= nil
  if not flagged then
    return nil
  end
  return files
end

-- The facts a conflict message must name: the files, the base (with its actual
-- SHA when known), the exact command and, when git reported it, the commit.
-- Extracted once so the escalation and the repairable note stay consistent.
local function conflict_facts(result)
  local files = result.conflict_files
  if type(files) == "table" then
    files = table.concat(files, ", ")
  end
  if not is_non_empty(files) and type(result.conflict_file_list) == "table" then
    files = table.concat(result.conflict_file_list, ", ")
  end
  if not is_non_empty(files) and type(result.conflict) == "table" then
    files = table.concat(result.conflict, ", ")
  end
  if not is_non_empty(files) then
    local named = conflict_file_list(result)
    if #named > 0 then
      files = table.concat(named, ", ")
    end
  end
  if not is_non_empty(files) then
    files = "unknown"
  end

  local upstream = is_non_empty(result.upstream) and result.upstream or "origin/main"
  local command = is_non_empty(result.rebase_command) and result.rebase_command
    or ("git rebase " .. upstream)
  local base = upstream
  if is_non_empty(result.base_sha) then
    base = string.format("%s (%s)", upstream, result.base_sha)
  end
  return files, base, command
end

-- A conflict beyond the repair bound must reach a human with the means to act
-- on it: the files, the base (with the actual SHA), the exact command and the
-- commit that could not be replayed. A bare "rebase failed" leaves the reader
-- to reconstruct all of that from git's raw output.
function M.escalation(result)
  result = type(result) == "table" and result or {}

  local files, base, command = conflict_facts(result)
  local parts = {
    string.format("rebase conflict on %s cannot be repaired automatically", base),
    "files: " .. files,
    "command: `" .. command .. "`",
  }
  if is_non_empty(result.conflict_commit) then
    parts[#parts + 1] = "commit: " .. result.conflict_commit
  end
  return table.concat(parts, "; ")
end

-- A first conflict is auto-repaired, so its journal note must not claim the
-- opposite: same facts as the escalation, but stating that the work will be
-- redone on the fresh base instead of "cannot be repaired automatically".
local function repair_note(result)
  local files, base, command = conflict_facts(result)
  local parts = {
    string.format("rebase conflict on %s will be redone on the fresh base", base),
    "files: " .. files,
    "command: `" .. command .. "`",
  }
  if is_non_empty(result.conflict_commit) then
    parts[#parts + 1] = "commit: " .. result.conflict_commit
  end
  return table.concat(parts, "; ")
end

-- Journal a repairable conflict once and shape the result the runtime acts on.
-- Both conflict entries (a rebase conflict before merging, a conflicting PR
-- after `gh pr merge`) go through this single place, so the note wording and
-- the returned fields cannot drift apart and the note is never duplicated.
local function repairable_result(state, root, id, details)
  -- The escalation wording is what the runtime surfaces when the repair bound
  -- is reached (`error`), so it must carry the files, the base, the command and
  -- the faulty commit instead of git's raw "rebase failed".
  details.escalation = M.escalation(details)

  if type(state) == "table" and type(state.append) == "function" then
    local lines = { "merge conflict (repairable): " .. repair_note(details) }
    for _, hunk in ipairs(details.conflict_hunks or {}) do
      lines[#lines + 1] = string.format("--- %s:%s\n%s",
        tostring(hunk.file), tostring(hunk.start), tostring(hunk.text))
    end
    pcall(state.append, root, {
      kind = "note",
      task_id = id,
      text = table.concat(lines, "\n"),
    })
  end

  return {
    ok = false,
    error = details.escalation,
    conflict = true,
    conflict_files = details.conflict_files,
    conflict_file_list = details.conflict_file_list,
    conflict_hunks = details.conflict_hunks,
    conflict_commit = details.conflict_commit,
    base = details.base,
    base_sha = details.base_sha,
    upstream = details.upstream,
    rebase_command = details.rebase_command,
    escalation = details.escalation,
  }
end

-- Merge the PR ---------------------------------------------------------------

-- How many times an UNKNOWN PR is re-read before concluding, and how long to
-- wait between reads. Both are injectable: a test must never sleep for real,
-- and the bound must never grow into an unbounded wait.
local DEFAULT_MERGEABLE_ATTEMPTS = 3
local DEFAULT_MERGEABLE_DELAY_MS = 2000

-- The default pause between two reads. Guarded because a plugin-scope session
-- may not expose a uv module at all; a missing sleep degrades to an immediate
-- retry rather than an error, and the read count stays bounded either way.
local function default_sleep(ms)
  if type(maki.uv) == "table" and type(maki.uv.sleep) == "function" then
    maki.uv.sleep(ms)
  end
end

-- After `gh pr merge` answered "not mergeable", the classifier alone cannot
-- tell a real conflict from a PR GitHub has not finished computing. Re-read the
-- PR a bounded number of times:
--   - CONFLICTING -> the repairable conflict shaped by
--     git.pr_conflict_details (conflict=true, base, upstream, rebase_command);
--   - MERGEABLE   -> the merge is retried once, and read back;
--   - UNKNOWN     -> the injected sleep paces the next read;
--   - any other state (closed, merged) -> the classified failure, untouched.
-- When the bound is spent the conclusion names UNKNOWN and the read count, so
-- the caller knows the wait was bounded rather than skipped.
local function recover_not_mergeable(opts, git, gh, pr, diag, args)
  local attempts = math.floor(tonumber(opts.mergeable_attempts) or DEFAULT_MERGEABLE_ATTEMPTS)
  if attempts < 1 then
    attempts = 1
  end
  local delay = tonumber(opts.mergeable_delay_ms) or DEFAULT_MERGEABLE_DELAY_MS
  local sleep = type(opts.sleep) == "function" and opts.sleep or default_sleep

  local reads = 0
  for i = 1, attempts do
    reads = reads + 1
    local info, ierr = git.pr_view(pr, {
      gh = gh,
      worktree = opts.worktree,
      timeout_ms = opts.timeout_ms,
    })
    if not info then
      return nil, ierr
    end

    -- A closed or merged PR cannot be waiting on GitHub's mergeability: it is
    -- a real failure and waiting would only delay the classified verdict.
    if info.state ~= "open" then
      return nil, string.format("%s (pull request state: %s)",
        git.describe(diag), tostring(info.state)), diag
    end

    local mergeable = is_non_empty(info.mergeable) and info.mergeable or "unknown"
    if mergeable == "conflicting" then
      local details, message = git.pr_conflict_details(info, {
        base = opts.base,
        remote = opts.remote,
      })
      if details then
        return nil, message, details
      end
      return nil, tostring(message), diag
    end

    if mergeable == "mergeable" then
      local again, aerr = exec(args, opts.worktree, opts.timeout_ms)
      if not again then
        return nil, aerr
      end
      if again.ok then
        local after, aerr2 = git.pr_view(pr, {
          gh = gh,
          worktree = opts.worktree,
          timeout_ms = opts.timeout_ms,
        })
        if not after then
          return nil, aerr2
        end
        if after.state ~= "merged" then
          return nil, string.format("merge command succeeded but PR state is %s",
            tostring(after.state))
        end
        return { ok = true, state = "merged" }
      end
      local again_diag = git.classify("gh pr merge", again)
      if again_diag.cause == "already_merged" then
        return { ok = true, state = "merged", already_merged = true }
      end
      if again_diag.cause ~= "not_mergeable" then
        return nil, git.describe(again_diag), again_diag
      end
      diag = again_diag
    end

    if i < attempts then
      sleep(delay)
    end
  end

  return nil, string.format("%s (mergeable UNKNOWN after %d re-reads)",
    git.describe(diag), reads), diag
end

-- Squash-merge (by default) the PR through `gh`, then read it back.
--
-- The read-back is the verdict, not the exit code: `gh` can exit 0 while the PR
-- is still open (a queued auto-merge, for instance), and a task that claims
-- merged before GitHub agrees is a lie the next step would inherit. An
-- "already merged" failure is the one failure that is really a success.
--
-- A "not mergeable" failure is not a verdict either: GitHub says that for a
-- conflicting PR and for one whose mergeability is still being computed. The
-- PR is re-read (bounded) so a real conflict reaches the repair path instead of
-- dying as an opaque failure.
function M.merge_pr(opts)
  opts = type(opts) == "table" and opts or {}

  local git = opts.git
  if type(git) ~= "table"
    or type(git.classify) ~= "function"
    or type(git.describe) ~= "function"
    or type(git.pr_view) ~= "function" then
    return nil, "merge_pr needs a git module with classify, describe and pr_view"
  end

  local pr = opts.pr
  if pr == nil or (type(pr) == "string" and trim(pr) == "") then
    return nil, "merge_pr needs a pull request"
  end
  if not is_non_empty(opts.worktree) then
    return nil, "merge_pr needs a worktree"
  end
  if not fs.metadata(opts.worktree) then
    return nil, "worktree is gone: " .. tostring(opts.worktree)
      .. " (re-implement the task before merging)"
  end

  local method = is_non_empty(opts.method) and opts.method or "squash"
  local flag = METHOD_FLAGS[method]
  if not flag then
    return nil, "unknown merge method: " .. tostring(method)
  end

  local gh = is_non_empty(opts.gh) and opts.gh or "gh"
  local args = { gh, "pr", "merge", tostring(pr), flag }

  local result, rerr = exec(args, opts.worktree, opts.timeout_ms)
  if not result then
    return nil, rerr
  end

  if not result.ok then
    local diag = git.classify("gh pr merge", result)
    if diag.cause == "already_merged" then
      return { ok = true, state = "merged", already_merged = true }
    end
    if diag.cause == "not_mergeable" then
      return recover_not_mergeable(opts, git, gh, pr, diag, args)
    end
    return nil, git.describe(diag), diag
  end

  local info, ierr = git.pr_view(pr, { gh = gh, worktree = opts.worktree })
  if not info then
    return nil, ierr
  end
  if info.state ~= "merged" then
    return nil, string.format("merge command succeeded but PR state is %s", tostring(info.state))
  end

  return { ok = true, state = "merged" }
end

-- Verify after merge ---------------------------------------------------------

-- Re-run the declared checks on the merged base, in a detached worktree.
--
-- The checkout is detached on purpose: it must never claim a branch, and it is
-- a throwaway that is always removed, even when the checks are red. A removal
-- that fails is reported on the result as `cleanup_error` rather than hidden.
function M.verify_after_merge(opts)
  opts = type(opts) == "table" and opts or {}

  local git = opts.git
  if type(git) ~= "table"
    or type(git.fetch) ~= "function"
    or type(git.worktree_list) ~= "function"
    or type(git.worktree_add) ~= "function"
    or type(git.worktree_remove) ~= "function" then
    return nil, "verify_after_merge needs a git module with fetch, worktree_list, worktree_add and worktree_remove"
  end

  local checks = opts.checks
  if type(checks) ~= "table" or type(checks.run) ~= "function" then
    return nil, "verify_after_merge needs a checks module with run"
  end

  if not is_non_empty(opts.repo) then
    return nil, "verify_after_merge needs a repo"
  end
  if not is_non_empty(opts.root) then
    return nil, "verify_after_merge needs a root"
  end
  if not is_non_empty(opts.task_id) then
    return nil, "verify_after_merge needs a task_id"
  end

  local remote = is_non_empty(opts.remote) and opts.remote or "origin"
  local base = is_non_empty(opts.base) and opts.base or "main"

  local fetched, ferr = git.fetch(opts.repo, remote)
  if not fetched then
    return nil, ferr
  end

  local dir = fs.joinpath(opts.root, "merge-check")
  local made, mkerr = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create merge-check directory: " .. tostring(mkerr)
  end
  local temp = fs.joinpath(dir, tostring(opts.task_id))

  -- A previous run may have died before its cleanup: remove the stale worktree
  -- before adding a new one, or `worktree add` refuses the path.
  local listed, lerr = git.worktree_list(opts.repo)
  if not listed then
    return nil, lerr
  end
  for _, path in ipairs(listed) do
    if path == temp then
      local removed, rm_err = git.worktree_remove(opts.repo, temp, { force = true })
      if not removed then
        return nil, rm_err
      end
    end
  end

  local added, aerr = git.worktree_add(opts.repo, temp, nil, remote .. "/" .. base, { detach = true })
  if not added then
    return nil, aerr
  end

  local result, cerr = checks.run(opts.commands or {}, {
    worktree = temp,
    timeout_ms = opts.timeout_ms,
    -- The post-merge checks belong to the task being merged: give them the
    -- same private XDG_STATE_HOME as its in-worktree checks.
    root = opts.root,
    task_id = opts.task_id,
  })

  -- The temp worktree is removed whatever the verdict: a red base must not
  -- leave a checkout behind for the next run to trip over.
  local removed, rm_err = git.worktree_remove(opts.repo, temp, { force = true })
  if not result then
    if not removed then
      return nil, string.format("%s; cleanup failed: %s", tostring(cerr), tostring(rm_err))
    end
    return nil, cerr
  end
  if not removed then
    result.cleanup_error = rm_err or "cannot remove the temp worktree"
  end

  return result
end

-- Verify before merge -------------------------------------------------------

-- Prove the base the merge is about to land on, in a detached throwaway
-- worktree, with the project's own suite.
--
-- A task's declared checks say its change works on its own branch; they say
-- nothing about the base it lands on. With several tasks merging independently,
-- every task can be green while the union is red, so the base has to be proven
-- before the merge is asked for. `verify_after_merge` keeps its own role: it
-- proves the base the merge produced, this one proves the base it inherited.
function M.verify_base(opts)
  opts = type(opts) == "table" and opts or {}

  local git = opts.git
  if type(git) ~= "table"
    or type(git.fetch) ~= "function"
    or type(git.worktree_list) ~= "function"
    or type(git.worktree_add) ~= "function"
    or type(git.worktree_remove) ~= "function" then
    return nil, "verify_base needs a git module with fetch, worktree_list, worktree_add and worktree_remove"
  end

  local checks = opts.checks
  if type(checks) ~= "table" or type(checks.run) ~= "function" then
    return nil, "verify_base needs a checks module with run"
  end

  if not is_non_empty(opts.repo) then
    return nil, "verify_base needs a repo"
  end
  if not is_non_empty(opts.root) then
    return nil, "verify_base needs a root"
  end

  local remote = is_non_empty(opts.remote) and opts.remote or "origin"
  local base = is_non_empty(opts.base) and opts.base or "main"
  local upstream = remote .. "/" .. base

  local fetched, ferr = git.fetch(opts.repo, remote)
  if not fetched then
    return nil, "cannot fetch " .. upstream .. " before verifying it: " .. tostring(ferr)
  end

  local dir = fs.joinpath(opts.root, "merge-check")
  local made, mkerr = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create merge-check directory: " .. tostring(mkerr)
  end
  local temp = fs.joinpath(dir, "base")

  -- A previous run may have died before its cleanup: remove the stale worktree
  -- before adding a new one, or `worktree add` refuses the path.
  local listed, lerr = git.worktree_list(opts.repo)
  if not listed then
    return nil, lerr
  end
  for _, path in ipairs(listed) do
    if path == temp then
      local removed, rm_err = git.worktree_remove(opts.repo, temp, { force = true })
      if not removed then
        return nil, rm_err
      end
    end
  end

  local added, aerr = git.worktree_add(opts.repo, temp, nil, upstream, { detach = true })
  if not added then
    return nil, "cannot check out " .. upstream .. ": " .. tostring(aerr)
  end

  local result, cerr = checks.run(opts.commands or {}, {
    worktree = temp,
    timeout_ms = opts.timeout_ms,
    root = opts.root,
    -- One verify_base at a time per run: the base is shared, so the checks get a
    -- fixed identity instead of a task's.
    task_id = "base",
  })

  -- The temp worktree is removed whatever the verdict: a red base must not
  -- leave a checkout behind for the next merge to trip over.
  local removed, rm_err = git.worktree_remove(opts.repo, temp, { force = true })
  if not result then
    if not removed then
      return nil, string.format("%s; cleanup failed: %s", tostring(cerr), tostring(rm_err))
    end
    return nil, cerr
  end
  if not removed then
    result.cleanup_error = rm_err or "cannot remove the temp worktree"
  end
  result.upstream = upstream
  return result
end

-- Run ------------------------------------------------------------------------
-- A red merged base must be attributed to the task whose merge reddened it,
-- with the cause: which declared check failed, its status and the first line it
-- printed. `error` stays the stable summary the failure policy knows
-- ("post-merge checks failed"); the cause travels beside it and in the journal.
local MAX_CAUSE_CHARS = 240

-- The first non-empty line of a check's output, trimmed and bounded. stderr is
-- preferred: a check that fails with a message almost always writes it there.
local function first_output_line(entry)
  if type(entry) ~= "table" then
    return nil
  end
  for _, text in ipairs({ entry.stderr, entry.stdout }) do
    if is_non_empty(text) then
      for line in tostring(text):gmatch("[^\n]+") do
        if is_non_empty(line) then
          local trimmed = trim(line)
          if #trimmed > MAX_CAUSE_CHARS then
            trimmed = trimmed:sub(1, MAX_CAUSE_CHARS) .. "..."
          end
          return trimmed
        end
      end
    end
  end
  return nil
end

-- Name the failing check(s) on the merged base. The first failure is the one
-- that explains the verdict; the count tells whether more than one was red.
local function merge_check_failure(result, upstream, base_sha)
  result = type(result) == "table" and result or {}
  local failed = type(result.failed) == "table" and result.failed or {}
  local entry = failed[1]
  local command = type(entry) == "table" and is_non_empty(entry.command)
    and entry.command or "unknown check"
  local status
  if type(entry) == "table" and entry.timed_out then
    status = "timed out"
  elseif type(entry) == "table" and entry.code ~= nil then
    status = "exit " .. tostring(entry.code)
  else
    status = "failed"
  end
  local detail = first_output_line(entry)

  local on = is_non_empty(upstream) and upstream or "the merged base"
  if is_non_empty(base_sha) then
    on = string.format("%s (%s)", on, base_sha)
  end
  local message = string.format("post-merge checks failed on %s: `%s` %s",
    on, command, status)
  if detail then
    message = message .. ": " .. detail
  end

  return {
    message = message,
    command = command,
    code = type(entry) == "table" and entry.code or nil,
    timed_out = type(entry) == "table" and entry.timed_out or nil,
    detail = detail,
    base = upstream,
    base_sha = base_sha,
    failed = #failed,
  }
end

-- Name the reason the base refused the merge: the failing command, its status
-- and the first line it printed, on the exact upstream that was checked.
local function base_red_failure(result, upstream)
  result = type(result) == "table" and result or {}
  local failed = type(result.failed) == "table" and result.failed or {}
  local entry = failed[1]
  local command = type(entry) == "table" and is_non_empty(entry.command)
    and entry.command or "unknown check"
  local status
  if type(entry) == "table" and entry.timed_out then
    status = "timed out"
  elseif type(entry) == "table" and entry.code ~= nil then
    status = "exit " .. tostring(entry.code)
  else
    status = "failed"
  end
  local detail = first_output_line(entry)

  local message = string.format(
    "base %s is red before this merge: `%s` %s; fix the base, then resume the task",
    tostring(upstream or "the base"), command, status)
  if detail then
    message = message .. ": " .. detail
  end

  return {
    message = message,
    command = command,
    code = type(entry) == "table" and entry.code or nil,
    timed_out = type(entry) == "table" and entry.timed_out or nil,
    detail = detail,
    upstream = upstream,
    failed = #failed,
  }
end

-- Move the task to failed, recording why first. The note is appended before the
-- transition so the reason survives even if the move itself is refused.
local function fail_task(state, root, id, err)
  if type(state) == "table" and type(state.append) == "function" then
    pcall(state.append, root, {
      kind = "note",
      task_id = id,
      text = "merge failed: " .. tostring(err),
    })
  end

  if type(state) == "table"
    and type(state.transition) == "function"
    and type(state.can_transition) == "function" then
    local loaded = type(state.load) == "function" and state.load(root) or nil
    local current = type(loaded) == "table" and type(loaded.tasks) == "table"
      and loaded.tasks[id] or nil
    local status = type(current) == "table" and current.status or nil
    if status and state.can_transition(status, "failed") then
      return state.transition(root, id, "failed", { phase = "merge" })
    end
  end

  return nil
end

local function run_impl(opts)
  local git = opts.git
  local state = opts.state
  if type(git) ~= "table" then
    return { ok = false, error = "git module is required" }
  end
  if type(state) ~= "table" or type(state.load) ~= "function" then
    return { ok = false, error = "state module is required" }
  end
  if not is_non_empty(opts.root) then
    return { ok = false, error = "run needs a state root" }
  end
  local root = opts.root

  -- Resolve the task: a table, an id, or `task_id`. A task that state knows is
  -- always re-read, so the status the transition sees is the current one.
  local task = opts.task
  local id
  if type(task) == "table" then
    id = task.id
  elseif is_non_empty(task) then
    id = task
  elseif is_non_empty(opts.task_id) then
    id = opts.task_id
  end
  if not is_non_empty(id) then
    return { ok = false, error = "run needs a task or a task id" }
  end

  local loaded = state.load(root)
  local stored = type(loaded) == "table" and type(loaded.tasks) == "table"
    and loaded.tasks[id] or nil
  if type(stored) == "table" then
    task = stored
  elseif type(task) ~= "table" then
    return { ok = false, error = "unknown task: " .. tostring(id) }
  end
  task.id = id

  local worktree = is_non_empty(opts.worktree) and opts.worktree or task.worktree
  if not is_non_empty(worktree) then
    return { ok = false, error = "run needs a worktree" }
  end

  -- The PR may be passed explicitly, or come from the task it was stored on.
  local pr = opts.pr
  if pr == nil or (type(pr) == "string" and trim(pr) == "") then
    if type(task.pr) == "table" then
      pr = task.pr.number or task.pr.url
    else
      pr = task.pr
    end
  end
  if pr == nil or (type(pr) == "string" and trim(pr) == "") then
    return { ok = false, error = "run needs a pull request" }
  end

  -- pr_open -> merging. Any other status is refused by name: a task that is
  -- already merged (or never reached the PR) must not be merged twice.
  local status = task.status
  if status == "pr_open" then
    local moved, merr = state.transition(root, id, "merging", { phase = "merge" })
    if not moved then
      return { ok = false, error = merr }
    end
    status = moved.status
  end
  if status ~= "merging" then
    return { ok = false, error = "cannot merge from " .. tostring(status) }
  end

  local base = is_non_empty(opts.base) and opts.base
    or (is_non_empty(task.base_ref) and task.base_ref or "main")
  local remote = is_non_empty(opts.remote) and opts.remote or "origin"

  -- The head the branch held before the rebase. It is only a fallback: the
  -- publish decision below compares HEAD to the branch's remote-tracking ref,
  -- because that comparison survives a retry (see the publish block).
  local head_before_rebase = type(git.head_sha) == "function"
    and git.head_sha(worktree) or nil

  -- Rebase onto the fresh base.
  local rebase, rerr, rinfo = M.rebase({
    git = git,
    repo = opts.repo,
    worktree = worktree,
    base = base,
    remote = remote,
    auto_rebase = opts.auto_rebase,
  })
  if not rebase then
    -- The three shapes of a repairable conflict are recognised here, not by a
    -- single field: `conflict = true`, `conflict` as the file list, or
    -- `conflict_files` alone. A `failed` must never be written on a turn the
    -- journal calls repairable.
    local conflict_files = repairable_conflict(rinfo)
    local repairable = conflict_files ~= nil

    -- A rebase conflict is a repairable result, not a failure: the branch can
    -- be moved back to the fresh base and the work redone there. Writing
    -- `failed` here would decide the task's fate before the runtime can, and
    -- the repair details would arrive too late to be acted on. The status is
    -- left untouched (`merging`) and the full conflict is returned.
    if repairable then
      local upstream = is_non_empty(rinfo and rinfo.upstream) and rinfo.upstream
        or (remote .. "/" .. base)
      local base_sha = nil
      if type(git.rev_parse) == "function" then
        base_sha = git.rev_parse(worktree, upstream)
      end
      local joined = #conflict_files > 0 and table.concat(conflict_files, ", ") or nil
      local details = {
        conflict = true,
        conflict_files = joined,
        conflict_file_list = #conflict_files > 0 and conflict_files or nil,
        conflict_hunks = cap_hunks(rinfo and rinfo.hunks),
        conflict_commit = is_non_empty(rinfo and rinfo.commit) and rinfo.commit or nil,
        base = base,
        base_sha = is_non_empty(base_sha) and base_sha or nil,
        upstream = upstream,
        rebase_command = is_non_empty(rinfo and rinfo.command) and rinfo.command
          or ("git rebase " .. upstream),
      }
      -- The escalation wording is what the runtime surfaces when the repair
      -- bound is reached (`error`), so it must carry the files, the base, the
      -- command and the faulty commit instead of git's raw "rebase failed".
      details.escalation = M.escalation(details)

      -- The repairable wording is returned, not journaled here. `merge.lua`
      -- cannot know whether the caller will actually be able to repair (the
      -- fresh base may not resolve, the worktree may be gone): announcing "will
      -- be redone" before the repair is committed lets the note coexist with a
      -- `failed` on the same turn. The runtime journals this note once it has
      -- committed to the repair, with the hunks attached.
      return {
        repair_note = repair_note(details),
        ok = false,
        error = details.escalation,
        rebase = rebase,
        conflict = true,
        conflict_files = details.conflict_files,
        conflict_file_list = details.conflict_file_list,
        conflict_hunks = details.conflict_hunks,
        conflict_commit = details.conflict_commit,
        base = details.base,
        base_sha = details.base_sha,
        upstream = details.upstream,
        rebase_command = details.rebase_command,
        escalation = details.escalation,
      }
    end

    -- Anything else (no worktree, a dead remote, a failed fetch) is not
    -- repairable by redoing the work: it stays a real failure.
    fail_task(state, root, id, rerr)
    return {
      ok = false,
      error = rerr,
      rebase = rebase,
      conflict = rinfo and rinfo.conflict or nil,
    }
  end

  -- Publish the rebased branch before asking GitHub to merge it -------------
  --
  -- The rebase rewrote the commits, but GitHub merges the branch IT holds: a
  -- local rebase that is never pushed leaves the PR on the very tip the rebase
  -- just replaced. Concurrent tasks make that the normal case, not the corner
  -- one -- another merge lands between this branch's cut and this merge -- and
  -- the consequences are both bad: on a base that requires an up-to-date branch
  -- (the usual protection once several PRs race) `gh` simply refuses the merge,
  -- and on any base the merge lands work that was never rebased onto the fresh
  -- base the checks were just run against.
  --
  -- So a branch whose remote is behind its local head is republished, with the
  -- same lease the rest of the pipeline uses for every rewritten branch: a
  -- concurrent push is refused rather than silently overwritten. A branch whose
  -- remote already holds this head publishes nothing, so a merge never creates
  -- or moves a remote branch for nothing.
  --
  -- The requirement is read from what the REMOTE holds (`origin/<branch>`), not
  -- from whether the rebase in this one call moved the head. The two differ
  -- exactly when it matters: after a failed push the local branch is already
  -- rebased while `origin/<branch>` still points at the old tip, and the retry's
  -- rebase is a no-op. Keying on the remote is the only comparison that still
  -- says "publish me" on that retry, so the retry can recover instead of looping
  -- on the stale tip `gh` refuses.
  local rebase_publish = nil
  if type(rebase) == "table" and not rebase.skipped then
    local branch = is_non_empty(task.branch) and task.branch
      or (is_non_empty(opts.branch) and opts.branch or nil)
    local head_sha = type(git.head_sha) == "function" and git.head_sha(worktree) or nil
    if not is_non_empty(head_sha) and is_non_empty(rebase.sha) then
      head_sha = rebase.sha
    end
    local remote_sha = nil
    if is_non_empty(branch) and type(git.rev_parse) == "function" then
      -- nil means the remote does not hold the branch yet: it has to be
      -- published all the same.
      remote_sha = git.rev_parse(worktree, remote .. "/" .. branch)
    end
    local needs_publish
    if is_non_empty(branch) and type(git.rev_parse) == "function" then
      needs_publish = is_non_empty(head_sha) and head_sha ~= remote_sha
    else
      -- Without a remote-tracking ref to read, fall back to "this rebase moved
      -- the head" -- weaker, but it never publishes a no-op rebase.
      needs_publish = is_non_empty(rebase.sha) and rebase.sha ~= head_before_rebase
    end

    if needs_publish then
      local perr
      if not branch then
        perr = "the branch is behind its remote but no branch name is known to publish it"
      elseif type(git.push) ~= "function" then
        perr = "the branch " .. branch .. " is behind its remote but the git module cannot push it"
      end
      if perr then
        fail_task(state, root, id, perr)
        return { ok = false, error = perr, rebase = rebase }
      end

      local pushed, push_err, push_diag = git.push(worktree, branch, {
        remote = remote,
        force = true,
      })
      if not pushed then
        -- The merge would run on the stale tip, so this turn cannot succeed --
        -- but it is not a broken task. The local branch is already rebased and
        -- `origin/<branch>` still holds the old tip, so the next attempt
        -- republishes (the decision above reads the remote) and the merge
        -- proceeds. Journaling a permanent "merge failed" here would outlive
        -- that retry and condemn a task that merges on the next turn, so the
        -- typed git diagnosis travels in the result instead and the failure
        -- policy owns the retry.
        local message = string.format("cannot publish the rebased branch %s: %s",
          branch, tostring(push_err))
        local diag = type(push_diag) == "table" and push_diag or nil
        local cause = (diag and diag.cause) or "git_error"
        -- `git.classify` files a `push_rejected` as non-transient because it
        -- judges a bare replay of the same push, which stays refused. That is
        -- not what the next attempt does: it refetches, rebases and
        -- republishes, and the branch is already rebased locally, so a
        -- rejected tip (or a ref lost to a racing git process) is exactly the
        -- case that repairs itself. Typing it permanent here would hand it to
        -- the recovery policy as `human` again: the task would be written
        -- `failed` and paged to an operator even though the retry merges it.
        -- The two causes a retry cannot fix -- bad credentials and an
        -- unreachable remote -- keep their permanent typing, and an
        -- undiagnosed push stays conservative.
        local repairable = diag ~= nil
          and cause ~= "auth_failed"
          and cause ~= "remote_missing"
        local diagnosis = {
          cause = cause,
          message = message,
          remedy = (diag and diag.hint)
            or "retry: the branch is already rebased, so the next attempt republishes it.",
          transient = repairable,
          retryable = repairable,
          remediable = true,
        }
        return {
          ok = false,
          error = message,
          rebase = rebase,
          push = push_diag,
          diagnosis = diagnosis,
        }
      end
      rebase_publish = { ok = true, branch = branch, sha = head_sha }
    end
  end

  -- Prove the base before asking for the merge -----------------------------
  --
  -- `checks.suite` runs on the base the PR is rebased onto, not on the branch:
  -- a base already reddened by another task refuses this merge. With no suite
  -- configured the gate is off and the previous behaviour is kept.
  local base_gate = nil
  if type(opts.suite) == "table" and #opts.suite > 0 then
    local gate, gerr = M.verify_base({
      git = git,
      checks = opts.checks,
      repo = opts.repo,
      root = root,
      base = base,
      remote = remote,
      commands = opts.suite,
      timeout_ms = opts.timeout_ms,
    })
    local upstream = remote .. "/" .. base
    if not gate then
      local message = "cannot verify the base before merging: " .. tostring(gerr)
      fail_task(state, root, id, message)
      return { ok = false, error = message, rebase = rebase, base_red = true }
    end
    base_gate = gate
    if gate.ok == false then
      local failure = base_red_failure(gate, gate.upstream or upstream)
      fail_task(state, root, id, failure.message)
      return {
        ok = false,
        error = failure.message,
        rebase = rebase,
        base_red = true,
        base_gate = gate,
        base_failure = failure,
        -- Nothing about this task is broken: the base is. The task resumes from
        -- its checkpoint once the base is green again.
        diagnosis = {
          cause = "base_red",
          message = failure.message,
          remedy = "fix the base, then resume the task",
          transient = true,
          retryable = true,
          remediable = true,
        },
      }
    end
  end

  -- Merge the PR.
  local merged, mg_err, mg_diag = M.merge_pr({
    git = git,
    gh = opts.gh,
    pr = pr,
    worktree = worktree,
    method = opts.method,
    timeout_ms = opts.timeout_ms,
    base = base,
    remote = remote,
    mergeable_attempts = opts.mergeable_attempts,
    mergeable_delay_ms = opts.mergeable_delay_ms,
    sleep = opts.sleep,
  })
  if not merged then
    -- A PR GitHub reports as CONFLICTING is the same repairable conflict as a
    -- conflicting rebase: the work has to be redone on the fresh base, not the
    -- task killed. Rebase once for diagnostics only -- git.rebase aborts the
    -- rebase on conflict, so the worktree is left clean -- and fold whatever it
    -- found (files, hunks, commit) into the conflict details. A diagnostic
    -- rebase that finds no conflict (GitHub's mergeability alone disagreed)
    -- still returns the conflict shape: the runtime stamps "unknown" on it,
    -- never a bare `failed`.
    if type(mg_diag) == "table" and mg_diag.conflict == true then
      local conflict_base = is_non_empty(mg_diag.base) and mg_diag.base or base
      local upstream = is_non_empty(mg_diag.upstream) and mg_diag.upstream
        or (remote .. "/" .. conflict_base)
      local rebase_command = is_non_empty(mg_diag.rebase_command) and mg_diag.rebase_command
        or ("git rebase " .. upstream)

      local _, _, diag_info = M.rebase({
        git = git,
        repo = opts.repo,
        worktree = worktree,
        base = conflict_base,
        remote = remote,
      })
      diag_info = type(diag_info) == "table" and diag_info or {}
      local conflict_file_list = type(diag_info.conflict) == "table" and diag_info.conflict
        or nil
      local has_conflict = type(conflict_file_list) == "table" and #conflict_file_list > 0
      if has_conflict then
        upstream = is_non_empty(diag_info.upstream) and diag_info.upstream or upstream
        rebase_command = is_non_empty(diag_info.command) and diag_info.command or rebase_command
      end

      local base_sha = nil
      if type(git.rev_parse) == "function" then
        base_sha = git.rev_parse(worktree, upstream)
      end

      local details = {
        conflict = true,
        conflict_files = has_conflict and table.concat(conflict_file_list, ", ") or nil,
        conflict_file_list = has_conflict and conflict_file_list or nil,
        conflict_hunks = has_conflict and cap_hunks(diag_info.hunks) or nil,
        conflict_commit = has_conflict and is_non_empty(diag_info.commit)
          and diag_info.commit or nil,
        base = conflict_base,
        base_sha = is_non_empty(base_sha) and base_sha or nil,
        upstream = upstream,
        rebase_command = rebase_command,
        pr = mg_diag.pr,
      }
      local result = repairable_result(state, root, id, details)
      result.rebase = rebase
      result.merge = merged
      result.merge_diag = mg_diag
      return result
    end
    fail_task(state, root, id, mg_err)
    return { ok = false, error = mg_err, rebase = rebase, merge = merged }
  end

  -- Record the merged PR on the task, keeping the fields it already had.
  local existing = type(task.pr) == "table" and task.pr or {}
  local pr_number = existing.number
  local pr_url = existing.url
  if pr_number == nil and tonumber(pr) then
    pr_number = math.floor(tonumber(pr))
  end
  if pr_url == nil and type(pr) == "string" and pr:match("^https?://") then
    pr_url = pr
  end
  if pr_number == nil or pr_url == nil then
    local perr = "task has no PR number/url to record"
    fail_task(state, root, id, perr)
    return { ok = false, error = perr, rebase = rebase, merge = merged }
  end

  local stored_task, serr = state.set_fields(root, id, {
    pr = { number = pr_number, url = pr_url, state = "merged" },
  })
  if not stored_task then
    fail_task(state, root, id, serr)
    return { ok = false, error = serr, rebase = rebase, merge = merged }
  end

  -- The PR is merged: the task branch has no reason to survive. Remove the
  -- worktree first (the branch is checked out there, and git refuses to delete
  -- a checked-out branch), then delete the branch on the remote and locally.
  -- A cleanup failure is reported on the result, never turned into a failed
  -- task: the merge already happened, and a merged task must stay merged.
  local branch_cleanup = nil
  if opts.delete_branch ~= false then
    local branch = is_non_empty(task.branch) and task.branch or nil
    if branch then
      if is_non_empty(worktree) and type(git.worktree_remove) == "function" then
        pcall(git.worktree_remove, opts.repo, worktree, { force = true })
      end
      if type(git.delete_branch) == "function" then
        branch_cleanup = git.delete_branch(opts.repo, branch, {
          remote = remote,
          timeout_ms = opts.timeout_ms,
        })
      end
    end
  end

    -- Re-run the checks on the merged base, unless the caller opted out.
  local checks_result = nil
  if opts.verify ~= false then
    local commands = opts.commands
    if commands == nil then
      commands = type(task.checks) == "table" and task.checks or {}
    end
    if type(opts.suite) == "table" and #opts.suite > 0 then
      -- With a project suite declared, the merged base is proven by the suite:
      -- the task's own checks already ran on its branch, and a green branch on a
      -- red union is exactly what the suite exists to catch.
      commands = opts.suite
    end
    local cres, cverr = M.verify_after_merge({
      git = git,
      checks = opts.checks,
      repo = opts.repo,
      root = root,
      task_id = id,
      base = base,
      remote = remote,
      commands = commands,
      timeout_ms = opts.timeout_ms,
    })
    if not cres then
      -- The checks could not be run at all: there is no report to write and no
      -- path to cite. The error is the verify failure plus its cause (the temp
      -- worktree cleanup, when that also failed), which is what the operator
      -- has to act on.
      fail_task(state, root, id, cverr)
      return { ok = false, error = cverr, rebase = rebase, merge = merged, checks = cres, branch_cleanup = branch_cleanup }
    end
    checks_result = cres
    if cres.ok == false then
      -- A red base is the failure the operator is sent to fix: the message says
      -- "read the checks report", so the report has to be on disk *before*
      -- `fail_task` moves the task and before the result is returned. It goes
      -- through the injected checks module — the single writer for both
      -- verdicts — which returns the absolute path it wrote, or nil and the
      -- reason it could not write.
      local report_path, report_err
      if type(opts.checks) == "table" and type(opts.checks.write_report) == "function" then
        local called, path, werr = pcall(opts.checks.write_report, root, id, cres, {})
        if called and is_non_empty(path) then
          report_path = path
        elseif called then
          report_err = tostring(werr or "unknown error")
        else
          report_err = tostring(path)
        end
      else
        report_err = "the checks module has no write_report"
      end

      -- Attribute the red base to THIS task and name the cause, so the journal
      -- says which check reddened the merged base instead of a mute
      -- "checks failed". The cause travels as `check_failure`, next to the
      -- stable summary the failure policy keys on.
      local merged_base = remote .. "/" .. base
      local merged_base_sha = type(git.rev_parse) == "function"
        and git.rev_parse(opts.repo, merged_base) or nil
      local cause = merge_check_failure(cres, merged_base,
        is_non_empty(merged_base_sha) and merged_base_sha or nil)

      -- The failure keeps the "post-merge checks failed" wording `recover`
      -- classifies as `checks_failed`. When the report landed, the message and
      -- the diagnosis cite its real path; when the write itself failed, no path
      -- is cited and the write error takes its place, so the operator is never
      -- sent to a file that does not exist.
      local failure
      if is_non_empty(report_path) then
        local message = "post-merge checks failed: read the checks report at " .. report_path
          .. "; " .. cause.message
        failure = {
          error = message,
          checks_report = report_path,
          check_failure = cause,
          diagnosis = {
            cause = "checks_failed",
            -- A short head keeps the path as early as `describe` allows.
            message = "post-merge checks failed; report: " .. report_path,
            checks_report = report_path,
            remedy = "read the checks report at " .. report_path
              .. " and fix the failing checks; the last checkpoint is still available.",
            transient = false,
            retryable = false,
            remediable = true,
          },
        }
      else
        local message = "post-merge checks failed; the checks report could not be written: "
          .. tostring(report_err) .. "; " .. cause.message
        failure = {
          error = message,
          check_failure = cause,
          diagnosis = {
            cause = "checks_failed",
            message = message,
            remedy = "the checks report could not be written (" .. tostring(report_err)
              .. "); read the journal and the run transcript instead, then fix the failing checks.",
            transient = false,
            retryable = false,
            remediable = true,
          },
        }
      end

      fail_task(state, root, id, failure.error)
      failure.ok = false
      failure.rebase = rebase
      failure.merge = merged
      failure.checks = cres
      failure.branch_cleanup = branch_cleanup
      return failure
    end
  end

  -- Record the base this merge produced as the thing a deployer must drain.
  -- Merge owns the merge and nothing else: it never triggers or waits for a
  -- deploy, it hands the base off through the persistent deploy-pending flag
  -- and returns at `merged`. Recording it before the transition means a task
  -- that cannot be marked merged is retried rather than silently undeployed.
  --
  -- A subtask merging into an epic branch opts out (`deploy_pending = false`):
  -- the epic branch is not a deployable base, and marking it pending would
  -- have the deployer ship work that never reached the project base.
  local pending = nil
  if opts.deploy_pending == false then
    local final, ferr = state.transition(root, id, "merged", { phase = "merge" })
    if not final then
      return {
        ok = false,
        error = ferr,
        rebase = rebase,
        merge = merged,
        checks = checks_result,
        branch_cleanup = branch_cleanup,
        publish = rebase_publish,
      }
    end
    return {
      ok = true,
      rebase = rebase,
      merge = merged,
      checks = checks_result,
      branch_cleanup = branch_cleanup,
      publish = rebase_publish,
    }
  end
  if type(state.set_deploy_pending) ~= "function" then
    return {
      ok = false,
      error = "state module cannot record a deploy-pending base",
      rebase = rebase,
      merge = merged,
      checks = checks_result,
      branch_cleanup = branch_cleanup,
      publish = rebase_publish,
    }
  end
  local perr
  pending, perr = state.set_deploy_pending(root, base)
  if not pending then
    return {
      ok = false,
      error = perr,
      rebase = rebase,
      merge = merged,
      checks = checks_result,
      branch_cleanup = branch_cleanup,
      publish = rebase_publish,
    }
  end

  local final, ferr = state.transition(root, id, "merged", { phase = "merge" })
  if not final then
    return {
      ok = false,
      error = ferr,
      rebase = rebase,
      merge = merged,
      checks = checks_result,
      branch_cleanup = branch_cleanup,
      deploy_pending = pending,
      publish = rebase_publish,
    }
  end

  return {
    ok = true,
    rebase = rebase,
    merge = merged,
    checks = checks_result,
    branch_cleanup = branch_cleanup,
    deploy_pending = pending,
    publish = rebase_publish,
  }
end

-- A merge is a chain of injected calls; any one of them could raise. The
-- contract is a result table, so the unexpected becomes `{ ok = false }`.
function M.run(opts)
  opts = type(opts) == "table" and opts or {}
  local called, result = pcall(run_impl, opts)
  if not called then
    return { ok = false, error = tostring(result) }
  end
  return result
end

return M
