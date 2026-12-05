-- Convergence: compare the diff to the task sheet before the PR.
--
-- The implementer works from a sheet that declares the files in scope. This
-- module is the last check before a pull request: the diff on the task branch
-- must match that declaration. A declared file that did not change is a missing
-- change; a file the sheet says may change is in scope whether or not it
-- changed; a changed file nobody declared is scope creep. Missing and
-- unexpected both block.
--
-- The repair turn is a loop, not a guess: the prompt names the missing and the
-- unexpected files, an injected runner makes the change, and the diff is
-- compared again. The comparison uses `base...HEAD`, so a commit made on the
-- base after the branch was cut is not mistaken for a branch change.
--
-- Nothing here moves the task status: the pipeline owns the state machine.
--
-- Every function returns `(value, err)` and never raises. git, state, runner
-- and the session options are injected, so the module is pure Lua and the whole
-- turn is testable against a throwaway repository.

local M = {}

local fs = maki.fs
local json = maki.json

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

local function now_iso()
  return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

-- Paths ----------------------------------------------------------------------

-- Diff output and sheets disagree about spelling: git says `src/a.lua`, a sheet
-- may say `./src/a.lua` or use backslashes. Normalising both sides is what
-- makes the comparison about files, not about typing.
function M.normalize_path(path)
  local text = trim(path)
  text = text:gsub("\\", "/")
  text = text:gsub("^%./", "")
  return text
end

-- A list of paths, normalised, deduplicated and sorted. Blank entries are
-- dropped: an empty line in a sheet is not a declared file.
local function normalize_list(list)
  local seen, out = {}, {}
  for _, item in ipairs(type(list) == "table" and list or {}) do
    local path = M.normalize_path(item)
    if path ~= "" and not seen[path] then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  table.sort(out)
  return out
end

-- Comparison -----------------------------------------------------------------

-- Compare the diff against the three lists a sheet can carry:
--   * `declared` (files) must have changed;
--   * `optional` (may_change) MAY change: a change there is declared, and its
--     absence is not a missing declared file. The declared set is
--     files ∪ may_change, so a may_change file is in scope either way;
--   * `unchanged` (unchanged_files) must NOT have changed: a change there is a
--     named violation, not merely an unexpected file;
--   * any other changed file is an unexpected change (scope creep).
-- A file in more than one list is a sheet contradiction: `overlap` records the
-- paths and `conflicts` the offending lists, which analyze blocks on its own.
function M.compare(declared, changed, unchanged, may_change)
  local want = normalize_list(declared)
  local keep = normalize_list(unchanged)
  local got = normalize_list(changed)
  local maybe = normalize_list(may_change)

  local in_declared, in_optional, in_changed, in_unchanged = {}, {}, {}, {}
  for _, path in ipairs(want) do
    in_declared[path] = true
  end
  for _, path in ipairs(maybe) do
    in_optional[path] = true
  end
  for _, path in ipairs(got) do
    in_changed[path] = true
  end
  for _, path in ipairs(keep) do
    in_unchanged[path] = true
  end

  -- The declared set is files ∪ may_change: a may_change file is in scope, so
  -- a change there is never unexpected and its absence is never missing.
  local declared_set = {}
  for _, list in ipairs({ want, maybe }) do
    for _, path in ipairs(list) do
      declared_set[path] = true
    end
  end
  local declared_union = {}
  for path in pairs(declared_set) do
    declared_union[#declared_union + 1] = path
  end
  table.sort(declared_union)

  local missing, unexpected, touched, violations = {}, {}, {}, {}
  for _, path in ipairs(want) do
    if not in_changed[path] then
      missing[#missing + 1] = path
    end
  end
  for _, path in ipairs(declared_union) do
    if in_changed[path] then
      touched[#touched + 1] = path
    end
  end
  for _, path in ipairs(keep) do
    if in_changed[path] then
      violations[#violations + 1] = path
    end
  end
  for _, path in ipairs(got) do
    if not declared_set[path] and not in_unchanged[path] then
      unexpected[#unexpected + 1] = path
    end
  end

  -- Contradictions: a path present in more than one of the three lists. The
  -- lists are named in the canonical order files, may_change, unchanged_files,
  -- so the two-list message keeps its historical wording.
  local overlap, conflicts = {}, {}
  local all = {}
  for _, list in ipairs({ want, maybe, keep }) do
    for _, path in ipairs(list) do
      all[path] = true
    end
  end
  local paths = {}
  for path in pairs(all) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    local lists = {}
    if in_declared[path] then
      lists[#lists + 1] = "files"
    end
    if in_optional[path] then
      lists[#lists + 1] = "may_change"
    end
    if in_unchanged[path] then
      lists[#lists + 1] = "unchanged_files"
    end
    if #lists > 1 then
      overlap[#overlap + 1] = path
      conflicts[path] = lists
    end
  end

  return {
    missing = missing,
    unexpected = unexpected,
    touched = touched,
    violations = violations,
    overlap = overlap,
    conflicts = conflicts,
    declared = declared_union,
    files = want,
    optional = maybe,
    unchanged = keep,
    changed = got,
  }
end

-- The message a contradictory path deserves: it names the path and the lists
-- it sits in, so the implementer knows which declaration to drop.
local function contradiction_message(path, lists)
  lists = type(lists) == "table" and lists or {}
  if #lists == 2 then
    return "file " .. path .. " is declared in both " .. lists[1] .. " and " .. lists[2]
  end
  if #lists > 2 then
    return "file " .. path .. " is declared in all three lists: "
      .. table.concat(lists, ", ")
  end
  return "file " .. path .. " is declared in overlapping lists"
end

local function empty_comparison()
  return {
    missing = {}, unexpected = {}, touched = {}, violations = {}, overlap = {},
    conflicts = {}, declared = {}, files = {}, optional = {}, unchanged = {},
    changed = {},
  }
end

-- Diff -----------------------------------------------------------------------

-- Validate the injected module once, so a missing function fails with a name
-- instead of a nil call halfway through the turn. Only the function the caller
-- is about to use is required: diff_files does not need `run`, and diff_stat
-- does not need `changed_files`.
local function check_git(git, fn)
  if type(git) ~= "table" then
    return nil, "git module is required"
  end
  if type(git[fn]) ~= "function" then
    return nil, "git module is missing " .. fn
  end
  return true
end

-- Files the task branch changes against its base. The three-dot range is what
-- makes the answer about this branch: it compares the merge base to HEAD, not
-- the base tree to the working tree.
--
-- The third return value is the structured diff git observed: one record per
-- change, with the raw status letter and, for a rename/copy, its source and
-- destination. An older or faked git module may only return the flat list, in
-- which case every path is reported as a plain modification -- enough for the
-- comparison, never enough to claim a move happened.
function M.diff_files(worktree, base, opts)
  opts = type(opts) == "table" and opts or {}
  local ok, err = check_git(opts.git, "changed_files")
  if not ok then
    return nil, err
  end
  if not is_non_empty(worktree) then
    return nil, "diff_files needs a worktree"
  end

  local called, files, derr, records = pcall(opts.git.changed_files, worktree, base, { three_dot = true })
  if not called then
    return nil, tostring(files)
  end
  if not files then
    return nil, derr or "cannot list changed files"
  end
  if type(records) ~= "table" then
    records = {}
    for _, path in ipairs(files) do
      records[#records + 1] = { status = "M", path = path }
    end
  end
  return files, nil, records
end

-- The human-readable diff summary that goes into the prompt and the report.
function M.diff_stat(worktree, base, opts)
  opts = type(opts) == "table" and opts or {}
  local ok, err = check_git(opts.git, "run")
  if not ok then
    return nil, err
  end
  if not is_non_empty(worktree) then
    return nil, "diff_stat needs a worktree"
  end

  local range = tostring(base or "HEAD") .. "...HEAD"
  local called, result, rerr = pcall(opts.git.run, {
    "git", "-C", worktree, "diff", "--stat", range,
  })
  if not called then
    return nil, tostring(result)
  end
  if not result then
    return nil, rerr or "cannot run git diff --stat"
  end
  if not result.ok then
    local detail = trim(result.stderr or "")
    if detail == "" then
      detail = trim(result.stdout or "")
    end
    return nil, string.format("git diff --stat %s failed (exit %s): %s",
      range, tostring(result.code), detail)
  end
  return trim(result.stdout or "")
end

-- Analysis -------------------------------------------------------------------

-- The resolution a missing change invites. A sheet can contradict itself: a
-- file declared in `files` whose acceptance requires it to stay unchanged. The
-- message must name that contradiction and the two ways out, so a retry does
-- not push the implementer to invent an edit the task forbids.
local MISSING_RESOLUTION =
  "if the task requires it to stay unchanged, move it to unchanged_files; otherwise change it"

-- Typed causes and their remedies. The runtime persists `diagnosis`, so a
-- convergence failure never falls back to `unknown`.
local CONVERGENCE_CAUSES = {
  missing = {
    cause = "convergence_missing_change",
    remedy = "change the declared file, or move it to unchanged_files if the task requires it to stay unchanged.",
  },
  unexpected = {
    cause = "convergence_unexpected_change",
    remedy = "revert the change to the file that must not be modified or is out of scope, or declare it in the sheet.",
  },
}

-- One observed diff record as a short line: the status letter git reported and
-- the path(s) involved. Quoting this instead of a generic sentence is what lets
-- the implementer repair from the fact, not from a guess.
local function format_record(record)
  if type(record) ~= "table" then
    return ""
  end
  local status = tostring(record.status or "?")
  local kind = status:sub(1, 1)
  if kind == "R" or kind == "C" then
    return string.format("%s %s -> %s", status, tostring(record.from or ""), tostring(record.to or ""))
  end
  return string.format("%s %s", status, tostring(record.path or ""))
end

-- Index the observed records by every path they mention, so a lookup answers
-- "what did git do to this path?" for a rename source and destination alike.
local function index_records(records)
  local index = {}
  for _, record in ipairs(type(records) == "table" and records or {}) do
    local text = format_record(record)
    local kind = tostring(record.status or ""):sub(1, 1)
    if kind == "R" or kind == "C" then
      if is_non_empty(record.from) then
        index[M.normalize_path(record.from)] = { record = record, text = text, role = "from" }
      end
      if is_non_empty(record.to) then
        index[M.normalize_path(record.to)] = { record = record, text = text, role = "to" }
      end
    elseif is_non_empty(record.path) then
      index[M.normalize_path(record.path)] = { record = record, text = text, role = "path" }
    end
  end
  return index
end

-- Compare the sheet's declared files to the branch diff.
--
-- A task that declares nothing has nothing to compare: a sheet without files is
-- a qualification problem, not a convergence one, so it passes here.
--
-- A rename is not a free pass. The declared path must still be accounted for:
-- either the diff no longer moves it, or the sheet declares both the old and
-- the new path (the move was intended, both ends are in scope). A declared path
-- that the diff moved away but whose destination nobody declared is a loss and
-- blocks with a finding that quotes the move; a plain deletion of a declared
-- path blocks the same way. The comparison also carries the observed records so
-- the repair prompt can cite them verbatim.
function M.analyze(task, worktree, base, opts)
  opts = type(opts) == "table" and opts or {}
  task = type(task) == "table" and task or {}

  local declared = type(task.files) == "table" and task.files or {}
  local optional = type(task.may_change) == "table" and task.may_change or {}
  local unchanged = type(task.unchanged_files) == "table" and task.unchanged_files or {}
  if #normalize_list(declared) == 0 and #normalize_list(optional) == 0
    and #normalize_list(unchanged) == 0 then
    return { ok = true, findings = {}, comparison = empty_comparison(), stat = "" }
  end

  local changed, derr, records = M.diff_files(worktree, base, opts)
  if not changed then
    return nil, derr
  end

  local stat, serr = M.diff_stat(worktree, base, opts)
  if not stat then
    return nil, serr
  end

  local comparison = M.compare(declared, changed, unchanged, optional)
  comparison.records = records or {}
  local index = index_records(comparison.records)
  comparison.observed = {}
  for path, rec in pairs(index) do
    comparison.observed[path] = rec.text
  end

  local declared_set = {}
  for _, path in ipairs(comparison.declared) do
    declared_set[path] = true
  end
  local unchanged_set = {}
  for _, path in ipairs(comparison.unchanged) do
    unchanged_set[path] = true
  end

  local findings = {}
  local touched, missing = {}, {}
  -- Every declared file must be accounted for. A rename away or a deletion is
  -- only acceptable when the destination is declared too; otherwise the
  -- declared path is lost and the finding quotes the observed diff.
  for _, path in ipairs(comparison.files) do
    local rec = index[path]
    local rule, message, entry = nil, nil, nil
    if not rec then
      rule = "missing_file"
      message = "declared file " .. path .. " was not changed; " .. MISSING_RESOLUTION
      entry = "no diff entry"
    else
      local record = rec.record
      local kind = tostring(record.status or ""):sub(1, 1)
      if (kind == "R" or kind == "C") and rec.role == "from" then
        if not declared_set[M.normalize_path(record.to)] then
          rule = "moved_file"
          message = "declared file " .. path .. " was moved to " ..
            tostring(record.to) .. " (" .. rec.text ..
            "); declare both the old and the new path, or restore it"
          entry = rec.text
        end
      elseif kind == "D" then
        rule = "deleted_file"
        message = "declared file " .. path .. " was deleted (" .. rec.text ..
          "); restore it or declare its replacement"
        entry = rec.text
      end
    end

    if rule then
      missing[#missing + 1] = path
      findings[#findings + 1] = {
        severity = "blocking",
        rule = rule,
        message = message,
        file = path,
        entry = entry,
      }
    else
      touched[#touched + 1] = path
    end
  end
  for _, path in ipairs(comparison.violations) do
    findings[#findings + 1] = {
      severity = "blocking",
      rule = "unchanged_file",
      message = "file " .. path .. " is declared as a file that must not be modified",
      file = path,
    }
  end

  local unexpected = {}
  for _, path in ipairs(comparison.changed) do
    if not declared_set[path] and not unchanged_set[path] then
      local rec = index[path]
      local skip = false
      local entry = "no diff entry"
      local message = "file " .. path .. " was changed but is not declared"
      if rec then
        entry = rec.text
        local kind = tostring(rec.record.status or ""):sub(1, 1)
        if (kind == "R" or kind == "C") and rec.role == "to"
          and declared_set[M.normalize_path(rec.record.from)] then
          -- The declared source already reports this move; a second finding
          -- for its destination would only repeat the same fact.
          skip = true
        elseif kind == "R" or kind == "C" then
          message = message .. " (" .. rec.text .. ")"
        end
      end
      if not skip then
        unexpected[#unexpected + 1] = path
        findings[#findings + 1] = {
          severity = "blocking",
          rule = "unexpected_file",
          message = message,
          file = path,
          entry = entry,
        }
      end
    end
  end
  for _, path in ipairs(comparison.overlap) do
    findings[#findings + 1] = {
      severity = "blocking",
      rule = "contradictory_file",
      message = contradiction_message(path, comparison.conflicts[path]),
      file = path,
    }
  end

  local cause = nil
  if #missing > 0 then
    cause = CONVERGENCE_CAUSES.missing
  elseif #comparison.violations > 0 or #unexpected > 0 or #comparison.overlap > 0 then
    cause = CONVERGENCE_CAUSES.unexpected
  end

  comparison.touched = touched
  comparison.missing = missing
  comparison.unexpected = unexpected

  return {
    ok = #findings == 0,
    findings = findings,
    comparison = comparison,
    stat = stat,
    cause = cause and cause.cause or nil,
    remedy = cause and cause.remedy or nil,
  }
end

-- Prompt ---------------------------------------------------------------------

local function bullets(out, list, format, fallback)
  if #list == 0 then
    out[#out + 1] = fallback
    return
  end
  for _, item in ipairs(list) do
    out[#out + 1] = "- " .. format(item)
  end
end

-- The repair prompt is built from the comparison, not from the sheet alone:
-- the model must see exactly which files it owes and which it must undo.
function M.prompt(task, sheet, analysis, opts)
  opts = type(opts) == "table" and opts or {}
  task = type(task) == "table" and task or {}
  analysis = type(analysis) == "table" and analysis or {}
  local comparison = type(analysis.comparison) == "table" and analysis.comparison or empty_comparison()
  local fence = type(opts.fence) == "table" and opts.fence or nil

  local out = {}
  local function line(s)
    out[#out + 1] = s
  end

  line("# Convergence")
  line("")
  line("- Task: " .. tostring(task.id or "") ..
    (is_non_empty(task.title) and (" — " .. task.title) or ""))
  line("")
  line("## Task sheet")
  line("")
  line(tostring(sheet or ""))
  line("")
  line("## Declared files")
  line("")
  bullets(out, comparison.files or comparison.declared or {}, function(path) return path end,
    "- (none declared)")
  line("")
  line("## Optional (may change)")
  line("")
  bullets(out, comparison.optional or {}, function(path)
    return "file " .. path .. " may change"
  end, "- (none)")
  line("")
  line("## Unchanged (must not be modified)")
  line("")
  bullets(out, comparison.unchanged or {}, function(path)
    return "file " .. path .. " must not be modified"
  end, "- (none)")
  line("")
  line("## Missing (declared but unchanged)")
  line("")
  local missing_findings, unexpected_findings = {}, {}
  for _, finding in ipairs(type(analysis.findings) == "table" and analysis.findings or {}) do
    if finding.rule == "missing_file" or finding.rule == "moved_file" or finding.rule == "deleted_file" then
      missing_findings[#missing_findings + 1] = finding
    elseif finding.rule == "unexpected_file" then
      unexpected_findings[#unexpected_findings + 1] = finding
    end
  end
  if #missing_findings > 0 then
    for _, finding in ipairs(missing_findings) do
      local message = tostring(finding.message)
      if finding.rule == "missing_file" then
        message = message .. " (observed: no diff entry)"
      end
      line("- " .. message)
    end
  else
    bullets(out, comparison.missing or {}, function(path)
      return "declared file " .. path .. " was not changed; " .. MISSING_RESOLUTION
    end, "- (none)")
  end
  line("")
  line("## Unexpected (changed but not declared)")
  line("")
  if #unexpected_findings > 0 then
    for _, finding in ipairs(unexpected_findings) do
      local suffix = is_non_empty(finding.entry) and (" (observed: " .. finding.entry .. ")") or ""
      line("- " .. tostring(finding.message) .. suffix)
    end
  else
    bullets(out, comparison.unexpected or {}, function(path)
      return "file " .. path .. " was changed but is not declared"
    end, "- (none)")
  end
  line("")
  line("## Diff stat")
  line("")
  local stat = is_non_empty(analysis.stat) and analysis.stat or "(no diff)"
  if fence then
    line(fence.wrap_output(stat, { label = tostring(task.id or "") }))
  else
    line(stat)
  end
  line("")
  line("## Observed diff entries")
  line("")
  local records = type(comparison.records) == "table" and comparison.records or {}
  if #records == 0 then
    line("- (no structured diff entry)")
  else
    for _, record in ipairs(records) do
      line("- " .. format_record(record))
    end
  end
  line("")
  line("## What to do")
  line("")
  line("- Add the missing changes, or move the file to `unchanged_files` if the task requires it to stay unchanged.")
  line("- Revert any change to a file listed as unchanged: those files must not be modified.")
  line("- Revert the unexpected changes, or stop and report why they are necessary.")
  line("- If an unexpected change is genuinely required, stop and report it: declare it in files or may_change, never widen the scope on your own.")
  line("- Stay inside the declared files: do not widen the scope on your own.")
  line("- Commit with a conventional message that says what changed and why.")
  line("- Do not edit the checks or the rules.")
  return table.concat(out, "\n") .. "\n"
end

-- Sheet ----------------------------------------------------------------------

-- The sheet is what qualification wrote. A caller may pass it directly; when it
-- does not, it is read from tasks_dir (or root/tasks), and a missing sheet
-- degrades to an empty section rather than a crash.
local function read_sheet(task, opts)
  if type(opts.sheet) == "string" then
    return opts.sheet
  end
  local dir = opts.tasks_dir
  if not is_non_empty(dir) and is_non_empty(opts.root) then
    dir = fs.joinpath(opts.root, "tasks")
  end
  if not is_non_empty(dir) then
    return ""
  end
  local id = tostring(task.id or "")
  if id == "" then
    return ""
  end
  local text = fs.read(fs.joinpath(dir, id .. ".md"))
  return type(text) == "string" and text or ""
end

-- Commit message -------------------------------------------------------------

-- Conventional message scoped to the first path segment of the first declared
-- file, the same shape the implementation turn uses.
local function commit_message(task, opts)
  local kind = opts.commit_kind or "feat"
  local scope = opts.commit_scope
  if scope == nil then
    local files = type(task.files) == "table" and task.files or {}
    local first = files[1]
    if is_non_empty(first) then
      scope = M.normalize_path(first):match("^([^/]+)")
    end
  end

  local subject = trim(task.title)
  if subject == "" then
    subject = tostring(task.id or "task")
  end

  local git = opts.git
  if type(git) == "table" and type(git.conventional) == "function" then
    local line = git.conventional(kind, scope, subject)
    if line then
      return line
    end
  end

  if is_non_empty(scope) then
    return string.format("%s(%s): %s", kind, scope, subject)
  end
  return string.format("%s: %s", kind, subject)
end

-- Run ------------------------------------------------------------------------

-- The typed diagnosis a failed convergence hands to the runtime. It always has
-- a known cause and a remedy: never `unknown`.
local function diagnosis_for(analysis)
  if type(analysis) ~= "table" or analysis.ok then
    return nil
  end
  local first = type(analysis.findings) == "table" and analysis.findings[1] or nil
  local detail = first and (first.message or first.kind) or "diff does not match the sheet"
  local cause = analysis.cause or CONVERGENCE_CAUSES.unexpected.cause
  local remedy = analysis.remedy or CONVERGENCE_CAUSES.unexpected.remedy
  return {
    cause = cause,
    message = detail,
    remedy = remedy,
    transient = true,
    retryable = true,
    remediable = true,
  }
end

local function failed(analysis, extra)
  local result = {
    ok = false,
    findings = analysis.findings,
    comparison = analysis.comparison,
    stat = analysis.stat,
  }
  local diagnosis = diagnosis_for(analysis)
  if diagnosis then
    result.cause = diagnosis.cause
    result.remedy = diagnosis.remedy
    result.diagnosis = diagnosis
    result.error = "convergence failed: " .. tostring(diagnosis.message)
  end
  for key, value in pairs(extra or {}) do
    result[key] = value
  end
  return result
end

local function run_impl(opts)
  local task = type(opts.task) == "table" and opts.task or {}
  local worktree = opts.worktree
  local base = opts.base
  local git = opts.git

  local analysis, aerr = M.analyze(task, worktree, base, opts)
  if not analysis then
    return { ok = false, error = aerr }
  end

  if analysis.ok then
    return { ok = true, findings = {}, comparison = analysis.comparison, stat = analysis.stat }
  end

  -- Without a runner this is the dry run: report the findings and stop.
  if type(opts.runner) ~= "function" then
    return failed(analysis)
  end

  local sheet = read_sheet(task, opts)
  local prompt = M.prompt(task, sheet, analysis, opts)
  local session_opts = type(opts.session_opts) == "table" and opts.session_opts or {}

  local called, run = pcall(opts.runner, {
    role = "implementer",
    task_id = task.id,
    phase = "converge",
    prompt = prompt,
    findings = analysis.findings,
    system = session_opts.system,
    model_spec = session_opts.model_spec,
    thinking = session_opts.thinking,
    tools = session_opts.tools,
    state_root = opts.state_root,
    ctx = opts.ctx,
  })
  if not called then
    run = { ok = false, error = tostring(run) }
  elseif type(run) ~= "table" then
    run = { ok = false, error = "runner returned no result" }
  end

  if not run.ok then
    return {
      ok = false,
      error = run.error or "runner failed",
      findings = analysis.findings,
      comparison = analysis.comparison,
      stat = analysis.stat,
      run = run,
    }
  end

  local sha = nil
  if opts.commit ~= false then
    local before, berr = git.head_sha(worktree)
    if not before then
      return {
        ok = false,
        error = berr,
        findings = analysis.findings,
        comparison = analysis.comparison,
        stat = analysis.stat,
        run = run,
      }
    end

    local csha, cerr = git.commit(worktree, commit_message(task, opts))
    if not csha then
      if cerr == "nothing to commit" then
        -- A runner that committed by itself leaves nothing for us to do: the
        -- head it produced is the turn's result.
        sha = before
      else
        return {
          ok = false,
          error = cerr,
          findings = analysis.findings,
          comparison = analysis.comparison,
          stat = analysis.stat,
          run = run,
        }
      end
    else
      sha = csha
    end
  end

  -- The verdict is the diff after the turn, never the model's word.
  local after, after_err = M.analyze(task, worktree, base, opts)
  if not after then
    return {
      ok = false,
      error = after_err,
      findings = analysis.findings,
      comparison = analysis.comparison,
      stat = analysis.stat,
      run = run,
      sha = sha,
    }
  end

  -- A failed convergence must carry a reason and a typed diagnosis. Without
  -- them the caller falls back to "task failed"/"unknown" and the user never
  -- learns which file was missing or out of scope.
  if after.ok then
    return {
      ok = true,
      findings = after.findings,
      comparison = after.comparison,
      stat = after.stat,
      run = run,
      sha = sha,
    }
  end
  local first = type(after.findings) == "table" and after.findings[1] or nil
  local detail = first and (first.message or first.kind) or "diff does not match the sheet"
  return failed(after, {
    error = "convergence failed: " .. tostring(detail),
    run = run,
    sha = sha,
  })
end

-- A turn is a chain of injected calls; any one of them could raise. The
-- contract is a result table, so the unexpected becomes `{ ok = false }`.
function M.run(opts)
  opts = type(opts) == "table" and opts or {}
  local called, result = pcall(run_impl, opts)
  if not called then
    return { ok = false, error = tostring(result) }
  end
  return result
end

-- Gate -----------------------------------------------------------------------

-- Run convergence for one task and write the evidence next to the state root.
-- The task status is deliberately untouched: the pipeline owns that move.
function M.gate(state, root, opts)
  opts = type(opts) == "table" and opts or {}
  if type(state) ~= "table" or type(state.load) ~= "function" then
    return nil, "state module is required"
  end
  if not is_non_empty(root) then
    return nil, "state root is required"
  end

  local task = opts.task
  local task_id = type(task) == "table" and task.id or opts.task_id
  if not is_non_empty(task_id) then
    return nil, "gate needs a task or a task_id"
  end

  if type(task) ~= "table" then
    local loaded_ok, loaded = pcall(state.load, root)
    if not loaded_ok or type(loaded) ~= "table" then
      return nil, "cannot load state"
    end
    local tasks = type(loaded.tasks) == "table" and loaded.tasks or {}
    task = tasks[task_id]
    if type(task) ~= "table" then
      return nil, "unknown task: " .. tostring(task_id)
    end
  end

  local run_opts = {}
  for key, value in pairs(opts) do
    run_opts[key] = value
  end
  run_opts.task = task

  local result = M.run(run_opts)

  local dir = fs.joinpath(root, "converge")
  local made, mkdir_err = fs.mkdir(dir, { parents = true })
  if not made then
    return nil, "cannot create converge directory: " .. tostring(mkdir_err)
  end

  local payload = {
    at = opts.now or now_iso(),
    task_id = task_id,
    ok = result.ok,
    cause = result.cause,
    remedy = result.remedy,
    diagnosis = result.diagnosis,
    findings = result.findings or {},
    comparison = result.comparison or empty_comparison(),
    stat = result.stat or "",
  }

  local encoded_ok, encoded = pcall(json.encode, payload)
  if not encoded_ok or type(encoded) ~= "string" then
    return nil, "cannot encode converge report: " .. tostring(encoded)
  end

  local path = fs.joinpath(dir, tostring(task_id) .. ".json")
  local wrote, write_err = fs.write(path, encoded)
  if not wrote then
    return nil, "cannot write converge report: " .. tostring(write_err)
  end

  return result
end

return M
