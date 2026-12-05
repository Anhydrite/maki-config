-- Review: one exact commit, structured findings, a bounded loop.
--
-- The reviewer is the gate before the PR. It never reviews "the branch": it
-- reviews one commit SHA, and a branch that moved while the model was thinking
-- invalidates the answer. That is why the SHA is read before the turn, stored
-- with the findings, and checked again afterwards.
--
-- Three rules shape the module:
--   * Protected paths are checked before the model is called. A change to the
--     rules is a finding no model gets to waive, and spending a turn on it
--     would only invite the model to argue.
--   * The loop is bounded. At `max_rounds` the task escalates to a human
--     instead of spinning, and the escalation leaves a note in the journal.
--   * Nothing here opens the PR. A clean review returns `approved`; the
--     pipeline owns the move to `pr_open`.
--
-- Every function returns `(value, err)` and never raises. git, state, runner
-- and the session options are injected, so the module is pure Lua and the whole
-- turn is testable against a throwaway repository.

local M = {}

local fs = maki.fs

local SEVERITIES = {
  blocking = true,
  major = true,
  minor = true,
  nit = true,
}

-- The severities that open another implementation round. The review converges
-- on "no blocking defect left", not on "no remark left": `minor` and `nit` are
-- mirrored on the PR but never re-open a round. The set lives in code, with a
-- default a caller may narrow or widen through `opts.gating_severities`; an
-- unknown severity name falls back to this default rather than turning every
-- finding into a blocker.
local GATING = { blocking = true, major = true }

-- Stable display order for the severities, so a prompt or a note reads the
-- same way on every run (Lua tables do not guarantee `pairs` order).
local SEVERITY_ORDER = { "blocking", "major", "minor", "nit" }

local function is_valid_gating_name(name)
  return type(name) == "string" and SEVERITIES[name] == true
end

-- The gating set for this round: `opts.gating_severities` when it holds at
-- least one known severity name (array or map form), the default otherwise.
-- Unknown names are ignored; a set that ends up empty falls back to the
-- default, never to "everything blocks".
local function gating_set(opts)
  local raw = type(opts) == "table" and opts.gating_severities or nil
  if type(raw) ~= "table" then
    return GATING
  end
  local out = {}
  local count = 0
  for _, name in ipairs(raw) do
    if is_valid_gating_name(name) then
      out[name] = true
      count = count + 1
    end
  end
  if count == 0 then
    for name, enabled in pairs(raw) do
      if enabled == true and is_valid_gating_name(name) then
        out[name] = true
        count = count + 1
      end
    end
  end
  if count == 0 then
    return GATING
  end
  return out
end

local function gating_list(gating)
  local names = {}
  for _, name in ipairs(SEVERITY_ORDER) do
    if gating[name] then
      names[#names + 1] = name
    end
  end
  return table.concat(names, ", ")
end

-- The paths a task may never touch without a human. Kept in sync with
-- config.lua's review.protected_paths default; the caller can override it.
local DEFAULT_PROTECTED = { "review-rules.md", "AGENTS.md", ".metronome/", "deploy.md" }

local DEFAULT_MAX_ROUNDS = 3
local DEFAULT_MAX_DIFF = 120000

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

local function is_integer(value)
  return type(value) == "number" and value == math.floor(value)
end

-- JSON extraction -------------------------------------------------------------

-- The first balanced {...} or [...] starting at `start`, ignoring brackets
-- inside strings and honouring backslash escapes. A diff or a message may
-- contain braces, so counting characters would cut the answer short.
local function balanced(text, start, open, close)
  local depth = 0
  local in_string = false
  local escaped = false
  for i = start, #text do
    local c = text:sub(i, i)
    if in_string then
      if escaped then
        escaped = false
      elseif c == "\\" then
        escaped = true
      elseif c == '"' then
        in_string = false
      end
    elseif c == '"' then
      in_string = true
    elseif c == open then
      depth = depth + 1
    elseif c == close then
      depth = depth - 1
      if depth == 0 then
        return text:sub(start, i)
      end
    end
  end
  return nil
end

-- Every place the answer might be: fenced ```json blocks first, because a
-- fence is an explicit claim, then each balanced {...} or [...] starting at
-- every brace in order of appearance. A reviewer that quotes a rule, a diff or
-- a snippet of CSS puts braces in prose before the real answer, so the caller
-- must try each one until something decodes to findings.
local function candidates(text)
  local out = {}
  local seen = {}

  local function push(slice)
    if slice and slice ~= "" and not seen[slice] then
      seen[slice] = true
      out[#out + 1] = slice
    end
  end

  local pos = 1
  while true do
    local _, fence_end = text:find("```%s*[Jj][Ss][Oo][Nn]", pos)
    if not fence_end then
      break
    end
    local close_start = text:find("```", fence_end + 1, true)
    if not close_start then
      -- An unterminated fence must not hide a later, well-formed one.
      pos = fence_end + 1
    else
      local body = text:sub(fence_end + 1, close_start - 1)
      push(body:gsub("^%s+", ""):gsub("%s+$", ""))
      pos = close_start + 3
    end
  end

  for i = 1, #text do
    local c = text:sub(i, i)
    if c == "{" or c == "[" then
      local close = c == "{" and "}" or "]"
      push(balanced(text, i, c, close))
    end
  end
  return out
end

-- A JSON `null` decodes to a userdata sentinel, which would make the error read
-- "got userdata". "got null" is what a model (and a human) can act on.
local function value_type(value)
  local kind = type(value)
  if kind == "userdata" then
    return "null"
  end
  return kind
end

-- Normalise one finding to the five keys schemas/task.schema.json knows about.
-- The contract is deliberately tolerant: a bare string is a message (minor), an
-- unknown severity falls back to major. What is never guessed is the message:
-- a finding without one is refused, because a review with no claim is noise.
-- Unknown keys are dropped rather than refused: a model that adds a helpful
-- `file` or `suggestion` is not wrong, it is just verbose. A wrong value in a
-- known key is an error, because silently coercing it would store a lie.
local function normalize_finding(raw, index)
  if type(raw) == "string" then
    if not is_non_empty(raw) then
      return nil, string.format("finding %d: message must be a non-empty string", index)
    end
    return { severity = "minor", message = raw }
  end

  if type(raw) ~= "table" then
    return nil, string.format(
      "finding %d: expected an object with severity and message (got %s)",
      index, value_type(raw)
    )
  end

  local severity = raw.severity
  if type(severity) ~= "string" or not SEVERITIES[severity] then
    severity = "major"
  end

  local message = raw.message
  if not is_non_empty(message) then
    return nil, string.format("finding %d: message must be a non-empty string", index)
  end

  local finding = { severity = severity, message = message }

  if raw.path ~= nil then
    if type(raw.path) ~= "string" then
      return nil, string.format("finding %d: path must be a string", index)
    end
    finding.path = raw.path
  end

  if raw.line ~= nil then
    if not is_integer(raw.line) or raw.line < 1 then
      return nil, string.format("finding %d: line must be an integer >= 1", index)
    end
    finding.line = raw.line
  end

  if raw.rule ~= nil then
    if type(raw.rule) ~= "string" then
      return nil, string.format("finding %d: rule must be a string", index)
    end
    finding.rule = raw.rule
  end

  return finding
end

-- Delta identity ----------------------------------------------------------------

-- A finding's identity across rounds: path + rule + normalised message, with a
-- path + message fallback when no rule was reported. Case and whitespace are
-- not the defect; a reviewer that re-words the same complaint must not be read
-- as reporting a new one.
local function normalize_message(message)
  return (tostring(message or ""):lower():gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

local function finding_key(finding, bare)
  local path = trim(finding.path or "")
  local message = normalize_message(finding.message)
  if not bare and is_non_empty(finding.rule) then
    return path .. "\0" .. trim(finding.rule) .. "\0" .. message
  end
  return path .. "\0" .. message
end

-- Split a round's findings into the gating ones, the gating ones that are new
-- with respect to the previous round, and the gating ones already reported
-- then. Returns three arrays.
local function assess(findings, previous_findings, gating)
  local previous_keys = {}
  for _, finding in ipairs(type(previous_findings) == "table" and previous_findings or {}) do
    if type(finding) == "table" and gating[finding.severity] then
      -- Both forms, so a rule vanishing or appearing between rounds still
      -- matches on the path + message fallback.
      previous_keys[finding_key(finding)] = true
      previous_keys[finding_key(finding, true)] = true
    end
  end

  local current, fresh, repeated = {}, {}, {}
  for _, finding in ipairs(findings or {}) do
    if type(finding) == "table" and gating[finding.severity] then
      current[#current + 1] = finding
      if previous_keys[finding_key(finding)] or previous_keys[finding_key(finding, true)] then
        repeated[#repeated + 1] = finding
      else
        fresh[#fresh + 1] = finding
      end
    end
  end
  return current, fresh, repeated
end

-- A one-line description used by the escalation note and reason: severity,
-- path:line, message. Every finding must stand on its own for the human who
-- receives the escalation.
local function describe_finding(finding)
  local where = ""
  if is_non_empty(finding.path) then
    where = " " .. tostring(finding.path)
    if type(finding.line) == "number" then
      where = where .. ":" .. tostring(finding.line)
    end
  end
  return string.format("%s%s — %s", tostring(finding.severity or "finding"),
    where, tostring(finding.message or ""))
end

local function describe_findings(findings)
  local parts = {}
  for _, finding in ipairs(type(findings) == "table" and findings or {}) do
    if type(finding) == "table" then
      parts[#parts + 1] = describe_finding(finding)
    end
  end
  return table.concat(parts, "; ")
end

-- The findings list inside one decoded candidate, or `false` when the candidate
-- is valid JSON but not shaped like an answer. The decoded table cannot tell an
-- empty array from an empty object, so the slice's first character decides. For
-- an object answer, the character after `"findings":` must be `[` for the same
-- reason: `{"findings":{}}` is not a findings array, and treating it as an empty
-- one would approve a malformed answer.
local function findings_of(slice, decoded)
  local first = slice:match("^%s*(.)")
  local list
  if first == "[" then
    list = decoded
  else
    local opener = slice:match('"findings"%s*:%s*(%S)')
    if opener ~= "[" then
      return nil, "invalid JSON: expected a findings array", false
    end
    list = decoded.findings
    if type(list) ~= "table" then
      return nil, "invalid JSON: expected a findings array", false
    end
  end

  local findings = {}
  for i, raw in ipairs(list) do
    local finding, err = normalize_finding(raw, i)
    if not finding then
      return nil, err, true
    end
    findings[i] = finding
  end
  return findings, nil, true
end

-- Parse the reviewer's answer. Accepts `{findings:[...]}` or a bare array,
-- fenced or surrounded by prose. Every candidate is tried in turn: a decodable
-- findings answer wins, a candidate that is not shaped like an answer is
-- skipped, and a candidate that decodes to findings with a bad value is an
-- error rather than something to look past. Returns (findings, err).
function M.parse_findings(text)
  if type(text) ~= "string" then
    return nil, "no text"
  end

  local slices = candidates(text)
  if #slices == 0 then
    return nil, "invalid JSON: no JSON object found"
  end

  local decode_err, shape_err
  for _, slice in ipairs(slices) do
    local ok, decoded, pcall_err = pcall(maki.json.decode, slice)
    if not ok then
      decode_err = decode_err or ("invalid JSON: " .. tostring(decoded))
    elseif decoded == nil then
      decode_err = decode_err or ("invalid JSON: " .. tostring(pcall_err))
    elseif type(decoded) ~= "table" then
      shape_err = shape_err or "invalid JSON: expected an object or an array"
    else
      local findings, err, shaped = findings_of(slice, decoded)
      if shaped then
        if findings then
          return findings
        end
        return nil, err
      end
      shape_err = shape_err or err
    end
  end

  return nil, shape_err or decode_err or "invalid JSON: no JSON object found"
end

-- Protected paths -------------------------------------------------------------

-- A protected entry matches a changed path three ways: the same file, a path
-- under it (`entry/...`), or a directory entry with a trailing slash. The
-- trailing-slash form is what makes `.metronome/` mean "the whole directory"
-- rather than a file with an odd name.
local function matches_protected(path, entry)
  if path == entry then
    return true
  end
  if entry:sub(-1) == "/" then
    return path:sub(1, #entry) == entry
  end
  return path:sub(1, #entry + 1) == entry .. "/"
end

-- Findings for the changed files that touch a protected path. Always blocking:
-- the caller uses `#protected > 0` as the signal to skip the model entirely.
function M.protected_findings(changed_files, protected_paths)
  local findings = {}
  local seen = {}
  local changed = type(changed_files) == "table" and changed_files or {}
  local protected = type(protected_paths) == "table" and protected_paths or {}

  for _, raw_path in ipairs(changed) do
    local path = trim(raw_path)
    if path ~= "" then
      for _, raw_entry in ipairs(protected) do
        local entry = trim(raw_entry)
        if entry ~= "" and matches_protected(path, entry) then
          local key = entry .. "\0" .. path
          if not seen[key] then
            seen[key] = true
            findings[#findings + 1] = {
              severity = "blocking",
              rule = "protected_path",
              message = "protected path " .. entry .. " was modified",
              path = path,
            }
          end
        end
      end
    end
  end

  return findings
end

-- Diff size -------------------------------------------------------------------

-- A diff nobody can read is a diff nobody reviews: past the bound, the change is
-- refused with the count and the remedy instead of being handed to a model that
-- will skim it. 0 (the default) disables the gate.
function M.diff_size_findings(diff_text, max_lines)
  local bound = tonumber(max_lines) or 0
  if bound < 1 then
    return {}
  end
  local text = tostring(diff_text or "")
  local lines, changed = 0, 0
  for line in text:gmatch("[^\n]+") do
    lines = lines + 1
    local head = line:sub(1, 1)
    if head == "+" or head == "-" then
      if line:sub(1, 3) ~= "+++" and line:sub(1, 3) ~= "---" then
        changed = changed + 1
      end
    end
  end
  -- `changed` counts only real diff lines, so a long context does not trip a
  -- gate that is about the size of the change.
  if changed <= bound then
    return {}
  end
  return {
    {
      severity = "blocking",
      rule = "diff_too_large",
      message = string.format(
        "the change is %d lines (bound %d): split the task so each pull request stays reviewable and revertable",
        changed, bound),
      path = nil,
      changed_lines = changed,
      max_diff_lines = bound,
    },
  }
end

-- Diff ------------------------------------------------------------------------

-- The diff of exactly the commit under review, against the merge base of the
-- base ref. A long diff is truncated with a marker rather than dropped: the
-- reviewer must know it saw only the head of the change.
function M.diff(worktree, base, sha, opts)
  opts = type(opts) == "table" and opts or {}
  local git = opts.git
  if type(git) ~= "table" or type(git.run) ~= "function" then
    return nil, "git module is missing run"
  end
  if not is_non_empty(worktree) then
    return nil, "diff needs a worktree"
  end
  if not is_non_empty(sha) then
    return nil, "diff needs a commit sha"
  end

  local range = tostring(base or "HEAD") .. "..." .. sha
  local called, result, rerr = pcall(git.run, { "git", "-C", worktree, "diff", range })
  if not called then
    return nil, tostring(result)
  end
  if not result then
    return nil, rerr or ("cannot run git diff " .. range)
  end
  if not result.ok then
    local detail = trim(result.stderr or "")
    if detail == "" then
      detail = trim(result.stdout or "")
    end
    return nil, string.format("git diff %s failed (exit %s): %s",
      range, tostring(result.code), detail)
  end

  local text = result.stdout or ""
  local max_diff = tonumber(opts.max_diff) or DEFAULT_MAX_DIFF
  if max_diff < 1 then
    max_diff = DEFAULT_MAX_DIFF
  end
  if #text > max_diff then
    text = text:sub(1, max_diff) .. "\n[truncated]"
  end
  return text
end

-- Evidence --------------------------------------------------------------------

-- The checks report the verification step wrote, or a placeholder. A missing
-- report is not an error here: the reviewer can still read the diff, and the
-- pipeline decides whether a missing report is acceptable.
function M.checks_report(root, task_id, opts)
  opts = type(opts) == "table" and opts or {}
  if not is_non_empty(root) or not is_non_empty(task_id) then
    return "(no checks report)"
  end
  local text = fs.read(fs.joinpath(root, "checks", tostring(task_id) .. ".json"))
  if type(text) ~= "string" or trim(text) == "" then
    return "(no checks report)"
  end
  return text
end

-- The repository's review rules, read from `rules_path` or the repo root.
function M.rules(opts)
  opts = type(opts) == "table" and opts or {}
  local path = opts.rules_path
  if not is_non_empty(path) then
    if not is_non_empty(opts.repo) then
      return "(no review rules)"
    end
    path = fs.joinpath(opts.repo, "review-rules.md")
  end
  local text = fs.read(path)
  if type(text) ~= "string" or trim(text) == "" then
    return "(no review rules)"
  end
  return text
end

-- Prompt ----------------------------------------------------------------------

-- The prompt is built around the exact SHA. The contract is stated once, in
-- the shape the parser accepts, so a model that follows it cannot produce an
-- answer this module refuses.
function M.prompt(task, sheet, sha, diff, checks, rules, opts)
  opts = type(opts) == "table" and opts or {}
  task = type(task) == "table" and task or {}
  sha = tostring(sha or "")

  local out = {}
  local function line(s)
    out[#out + 1] = s
  end

  local id = tostring(task.id or "")
  local title = trim(task.title)
  local fence = type(opts.fence) == "table" and opts.fence or nil

  line("# Review")
  line("")
  line("- Task: " .. id .. (title ~= "" and (" — " .. title) or ""))
  line("- Commit: " .. sha)
  line("")
  line("## Task sheet")
  line("")
  line(tostring(sheet or ""))
  line("")
  line("## Commit under review")
  line("")
  line(sha)
  line("")
  line("Review this exact commit. If the branch moved, this review no longer applies.")
  line("")
  line("## Diff")
  line("")
  local diff_text = tostring(diff or "")
  if trim(diff_text) == "" then
    diff_text = "(no diff)"
  end
  if fence then
    line(fence.wrap_diff("```diff\n" .. diff_text .. "\n```", { label = id }))
  else
    line("```diff")
    line(diff_text)
    line("```")
  end
  line("")
  line("## Checks")
  line("")
  local checks_text = tostring(checks or "(no checks report)")
  if fence then
    line(fence.wrap_checks(checks_text, { label = id }))
  else
    line(checks_text)
  end
  line("")
  line("## Review rules")
  line("")
  line(tostring(rules or "(no review rules)"))
  line("")
  line("## Output contract")
  line("")
  local gating = gating_set(opts)
  local gating_names = gating_list(gating)
  line("Return ONE JSON object and nothing else:")
  line("")
  line('{"findings":[{"severity":"blocking|major|minor|nit","message":"...","path":"...","line":1,"rule":"..."}]}')
  line("")
  line('- If the commit is clean, return {"findings":[]}.')
  line("- Review THIS commit (" .. sha .. "), not the branch: a branch that moved is a different change.")
  line("- `path` and `line` are optional; `line` is 1-based.")
  line("- Only findings with severity " .. gating_names
    .. " are blocking: they alone open another implementation round.")
  line("- `minor` and `nit` findings are mirrored on the PR and never open a round;"
    .. " a round with no blocking finding is approved.")
  line("- Protected paths are always blocking.")
  line("- You do not edit code. Report what you found and stop.")

  return table.concat(out, "\n") .. "\n"
end

-- Store -----------------------------------------------------------------------

-- Validate a review before it reaches the journal. schemas/task.schema.json
-- forbids extra keys and requires a hex commit_sha, so a malformed review is
-- refused here rather than written and caught later by the validator.
local function validate_review(review)
  if type(review) ~= "table" then
    return nil, "review must be a table"
  end

  if not is_integer(review.round) or review.round < 0 then
    return nil, "review.round must be an integer >= 0"
  end
  if not is_integer(review.max_rounds) or review.max_rounds < 1 then
    return nil, "review.max_rounds must be an integer >= 1"
  end

  local sha = review.commit_sha
  if type(sha) ~= "string" or not sha:match("^[0-9a-f]+$") or #sha < 7 or #sha > 40 then
    return nil, "review.commit_sha must be a 7-40 character lowercase hex sha"
  end

  local findings = {}
  if review.findings ~= nil then
    if type(review.findings) ~= "table" then
      return nil, "review.findings must be an array"
    end
    for i, raw in ipairs(review.findings) do
      local finding, err = normalize_finding(raw, i)
      if not finding then
        return nil, err
      end
      findings[i] = finding
    end
  end

  return {
    round = review.round,
    max_rounds = review.max_rounds,
    commit_sha = sha,
    findings = findings,
  }
end

-- Review comments on the PR ---------------------------------------------------

-- The PR a review belongs to. Runtime opens it before the review (attach_only),
-- so the task carries it; `opts.pr` lets a caller pass it explicitly.
local function pr_number_of(opts, task_id)
  if type(opts.pr) == "table" and opts.pr.number then
    return opts.pr.number
  end
  if type(opts.state) == "table" and type(opts.state.load) == "function" then
    local ok, loaded = pcall(opts.state.load, opts.root)
    if ok and type(loaded) == "table" and type(loaded.tasks) == "table" then
      local task = loaded.tasks[task_id]
      local pr = type(task) == "table" and task.pr or nil
      if type(pr) == "table" and pr.number then
        return pr.number
      end
    end
  end
  return nil
end

-- One markdown comment per review round: the exact commit, then one bullet per
-- finding with its severity, path:line, rule and message. A human reads this
-- on GitHub, so every finding must stand on its own.
function M.format_comment(findings, round, sha, task)
  if type(findings) ~= "table" or #findings == 0 then
    return nil
  end
  local lines = {
    string.format("## Metronome review — round %s", tostring(round or "?")),
    "",
    string.format("Reviewed commit `%s`.", tostring(sha or "?")),
  }
  if type(task) == "table" and is_non_empty(task.title) then
    lines[#lines + 1] = ""
    lines[#lines + 1] = "**" .. tostring(task.title) .. "**"
  end
  lines[#lines + 1] = ""
  for _, finding in ipairs(findings) do
    local where = ""
    if is_non_empty(finding.path) then
      where = " `" .. tostring(finding.path)
      if type(finding.line) == "number" then
        where = where .. ":" .. tostring(finding.line)
      end
      where = where .. "`"
    end
    local rule = is_non_empty(finding.rule) and (" (" .. tostring(finding.rule) .. ")") or ""
    lines[#lines + 1] = string.format("- **%s**%s%s — %s",
      tostring(finding.severity or "finding"), where, rule, tostring(finding.message or ""))
  end
  return table.concat(lines, "\n")
end

-- Publish a round's findings on the PR. Best effort by contract: a missing PR,
-- a git module without `pr_comment`, or a failed post never changes the
-- verdict. Returns `(ok, err)` so the caller can surface `comment_error`.
local function post_findings(opts, task_id, findings, round, sha)
  if type(findings) ~= "table" or #findings == 0 then
    return nil
  end
  local git = opts.git
  if type(git) ~= "table" or type(git.pr_comment) ~= "function" then
    return nil
  end
  local number = pr_number_of(opts, task_id)
  if not number then
    return nil
  end
  local task = nil
  if type(opts.state) == "table" and type(opts.state.load) == "function" then
    local ok, loaded = pcall(opts.state.load, opts.root)
    if ok and type(loaded) == "table" and type(loaded.tasks) == "table" then
      task = loaded.tasks[task_id]
    end
  end
  local body = M.format_comment(findings, round, sha, task)
  if not body then
    return nil
  end
  local called, result, err = pcall(git.pr_comment, number, body, {
    worktree = opts.repo,
    gh = opts.gh,
    timeout_ms = opts.comment_timeout_ms,
  })
  if not called then
    return nil, tostring(result)
  end
  if not result then
    return nil, err
  end
  return result
end

-- Store the review on the task. An empty findings array is omitted: maki
-- encodes an empty table as `{}`, which the schema rejects as an array, so the
-- only schema-safe way to say "no findings" is to leave the key out.
function M.store(state, root, task_id, review)
  if type(state) ~= "table" or type(state.set_fields) ~= "function" then
    return nil, "state module is missing set_fields"
  end
  if not is_non_empty(root) then
    return nil, "store needs a root"
  end
  if not is_non_empty(task_id) then
    return nil, "store needs a task_id"
  end

  local normalized, err = validate_review(review)
  if not normalized then
    return nil, err
  end

  local payload = {
    round = normalized.round,
    max_rounds = normalized.max_rounds,
    commit_sha = normalized.commit_sha,
  }
  if #normalized.findings > 0 then
    payload.findings = normalized.findings
  end

  local called, task, serr = pcall(state.set_fields, root, task_id, { review = payload })
  if not called then
    return nil, tostring(task)
  end
  if not task then
    return nil, serr or "cannot store the review"
  end
  return task
end

-- Escalate --------------------------------------------------------------------

-- Hand the task to a human. The note is written first: if the transition is
-- refused, the reason for the escalation still survives in the journal.
function M.escalate(state, root, task_id, opts)
  opts = type(opts) == "table" and opts or {}
  if type(state) ~= "table" or type(state.append) ~= "function" then
    return nil, "state module is missing append"
  end
  if not is_non_empty(root) then
    return nil, "escalate needs a root"
  end
  if not is_non_empty(task_id) then
    return nil, "escalate needs a task_id"
  end

  local round = tonumber(opts.round)
  local loaded = type(state.load) == "function" and state.load(root) or nil
  local task = type(loaded) == "table" and type(loaded.tasks) == "table"
    and loaded.tasks[task_id] or nil
  if not round then
    round = task and type(task.review) == "table" and tonumber(task.review.round)
      or tonumber(opts.max_rounds) or 0
  end
  round = math.floor(round)

  -- The escalation carries the evidence that caused it: the findings of the
  -- last round (severity, path:line, message) and the reviewed SHA. A human
  -- reading the note must not have to dig through the journal. A `review_stuck`
  -- cause is a reviewer/implementer disagreement on a repeated blocking
  -- finding, not an exhausted budget.
  local findings = type(opts.findings) == "table" and opts.findings or {}
  local details = describe_findings(findings)
  local sha = is_non_empty(opts.sha) and tostring(opts.sha) or nil
  local cause = is_non_empty(opts.cause) and tostring(opts.cause) or nil
  local summary
  if cause == "review_stuck" then
    summary = "review stuck: repeated finding"
    if details ~= "" then
      summary = summary .. " " .. details
    end
    if sha then
      summary = summary .. " at sha " .. sha
    end
  elseif details ~= "" then
    summary = string.format("%d unresolved finding%s", #findings, #findings == 1 and "" or "s")
    if sha then
      summary = summary .. " at sha " .. sha
    end
    summary = summary .. ": " .. details
  else
    summary = "human review required"
  end

  local note = string.format("review escalated after %d rounds: %s", round, summary)
  local appended, aerr = state.append(root, {
    kind = "note",
    task_id = task_id,
    text = note,
  })
  if not appended then
    return nil, aerr or "cannot append the escalation note"
  end

  if type(task) ~= "table" then
    return nil, "unknown task: " .. tostring(task_id)
  end
  if not state.can_transition(task.status, "failed") then
    return nil, string.format(
      "cannot escalate %s from %s: failed is not a legal transition",
      tostring(task_id), tostring(task.status)
    )
  end

  -- The transition carries the reason, not only the note: a mute `failed` is
  -- an empty diagnosis for the user and for recover. The wording names the
  -- task, the phase, the escalation, the round count and the same evidence as
  -- the note, and keeps the "review escalated after N rounds" prefix recover
  -- classifies.
  local reason = string.format(
    "task %s failed in phase review: review escalated after %d rounds",
    tostring(task_id), round
  )
  if summary ~= "human review required" then
    reason = reason .. ": " .. summary
  end
  reason = reason .. " (see note)"
  local moved, merr = state.transition(root, task_id, "failed", {
    phase = "review",
    reason = reason,
  })
  if not moved then
    return nil, merr
  end
  return true
end

-- Verdict ---------------------------------------------------------------------

-- Apply a round's verdict. A round converges when it carries no gating finding:
-- `minor`/`nit` are approved and merely mirrored on the PR. A gating finding
-- that is new since the previous round re-opens a round. A gating finding that
-- is a repetition of the previous round is a reviewer/implementer disagreement,
-- not a new defect: it escalates as `review_stuck` instead of spending another
-- round. `max_rounds` is only the safety valve for rounds that keep producing
-- new gating findings.
--
-- `extra` carries the caller's result fields (protected, run, comment_error).
local function apply_verdict(opts, task_id, root, round, max_rounds, findings,
    previous_findings, sha, extra)
  local result = {}
  for key, value in pairs(type(extra) == "table" and extra or {}) do
    result[key] = value
  end
  result.findings = findings
  result.round = round
  result.sha = sha

  local gating = gating_set(opts)
  if type(extra) == "table" and extra.protected == true and not gating.blocking then
    -- A protected change is always blocking, whatever the configured threshold
    -- says. A narrowed `gating_severities` must never approve a change to a
    -- protected path: widen a copy of the set rather than touching the default.
    local widened = {}
    for name, enabled in pairs(gating) do
      widened[name] = enabled
    end
    widened.blocking = true
    gating = widened
  end
  local current, fresh = assess(findings, previous_findings, gating)

  if #current == 0 then
    -- Approved, but the status is untouched: the pipeline opens the PR. The
    -- findings (minor/nit) stay stored and were mirrored by the caller.
    result.ok = true
    result.approved = true
    return result
  end

  if #fresh == 0 then
    -- Every gating finding was already reported last round. Re-asking for the
    -- same change would loop; escalate with the typed cause instead.
    local escalated, eerr = M.escalate(opts.state, root, task_id, {
      round = round,
      max_rounds = max_rounds,
      findings = current,
      sha = sha,
      cause = "review_stuck",
    })
    result.ok = false
    if not escalated then
      result.error = eerr
      return result
    end
    result.escalated = true
    result.escalation = "review_stuck"
    result.escalation_cause = "review_stuck"
    return result
  end

  if round >= max_rounds then
    -- The safety valve: new gating findings keep arriving and there is no
    -- round left. The escalation carries the last round's findings and SHA.
    local escalated, eerr = M.escalate(opts.state, root, task_id, {
      round = round,
      max_rounds = max_rounds,
      findings = findings,
      sha = sha,
    })
    result.ok = false
    if not escalated then
      result.error = eerr
      return result
    end
    result.escalated = true
    return result
  end

  local moved, merr = opts.state.transition(root, task_id, "changes_requested", { phase = "review" })
  result.ok = false
  if not moved then
    result.error = merr
    return result
  end
  result.changes_requested = true
  return result
end

-- Review ----------------------------------------------------------------------

local function check_module(name, module, functions)
  if type(module) ~= "table" then
    return nil, name .. " module is required"
  end
  for _, fn in ipairs(functions) do
    if type(module[fn]) ~= "function" then
      return nil, string.format("%s module is missing %s", name, fn)
    end
  end
  return true
end

-- A caller may pass the task table it already holds, or only an id. An id is
-- loaded from state so the round counter is always the journal's, never a
-- stale copy in the caller.
local function resolve_task(opts)
  local task = opts.task
  if type(task) == "table" and is_non_empty(task.id) then
    return task, task.id
  end

  local task_id = type(task) == "string" and task or opts.task_id
  if not is_non_empty(task_id) then
    return nil, nil, "review needs a task or a task_id"
  end

  local state = opts.state
  if type(state) ~= "table" or type(state.load) ~= "function" then
    return nil, task_id, "state module is missing load"
  end
  if not is_non_empty(opts.root) then
    return nil, task_id, "review needs a state root"
  end

  local loaded = state.load(opts.root)
  local found = type(loaded) == "table" and type(loaded.tasks) == "table"
    and loaded.tasks[task_id] or nil
  if type(found) ~= "table" then
    return nil, task_id, "unknown task: " .. tostring(task_id)
  end
  return found, task_id
end

-- Stale verdicts ---------------------------------------------------------------

-- The statuses a round's own verdict may still land on. `reviewing` is where a
-- round is dispatched. `changes_requested` is the status that round's own
-- previous verdict left behind: a retry of the same round belongs to the same
-- turn, not to another driver. Any other status means the task has been moved
-- on to something else (re-implemented, merged, failed) and the verdict is
-- stale.
local VERDICT_STATUSES = {
  reviewing = true,
  changes_requested = true,
}

-- Where a discarded verdict is logged. `opts.log` wins when the caller has one;
-- otherwise the line goes to the same runtime.log the pipeline writes, so a
-- dropped verdict is never silent.
local function log_line(opts, message)
  if type(opts.log) == "function" then
    pcall(opts.log, message)
    return
  end
  if is_non_empty(opts.root) then
    pcall(fs.append, fs.joinpath(opts.root, "runtime.log"), string.format(
      "[%s] %s\n", os.date("!%Y-%m-%dT%H:%M:%SZ"), tostring(message)
    ))
  end
end

-- Is this verdict still about the task as it stands?
--
-- A verdict belongs to the round that asked for it: the task must still be in
-- a status that round owns (see VERDICT_STATUSES), and the worktree must still
-- hold the commit under review. Both are re-read here, from the journal and
-- from git, never taken from the table the turn started with — another driver
-- may have moved the task back to `running` (or the branch forward) while this
-- round was running. Applying such a verdict would only be refused as an
-- illegal transition, and an internal sequencing defect is not something the
-- task should fail for. The verdict is journaled as a note and dropped instead.
--
-- Returns nil when the verdict is current, or a non-failing result when it is
-- stale. Nothing is transitioned and no round is stored either way.
local function discard_if_stale(opts, task_id, reviewed_sha, extra)
  local state = opts.state
  local root = opts.root

  local loaded = type(state.load) == "function" and state.load(root) or nil
  local current = type(loaded) == "table" and type(loaded.tasks) == "table"
    and loaded.tasks[task_id] or nil
  local status = type(current) == "table" and is_non_empty(current.status)
    and tostring(current.status) or "unknown"

  local head = opts.git.head_sha(opts.worktree)
  if not is_non_empty(head) then
    head = "unknown"
  end

  if VERDICT_STATUSES[status] == true and head == tostring(reviewed_sha) then
    return nil
  end

  local text = string.format(
    "stale review verdict discarded: status=%s, sha=%s vs %s",
    status, head, tostring(reviewed_sha)
  )
  local appended, aerr = state.append(root, {
    kind = "note",
    task_id = task_id,
    text = text,
  })
  log_line(opts, text)

  local result = {
    ok = true, stale = true, discarded = true,
    status = status, current_sha = head, sha = reviewed_sha,
  }
  if not appended then
    result.note_error = aerr or "cannot append the stale verdict note"
  end
  if type(extra) == "table" then
    for key, value in pairs(extra) do
      if result[key] == nil then
        result[key] = value
      end
    end
  end
  return result
end

-- The sheet is what qualification wrote. A caller may pass it directly; when
-- it does not, it is read from tasks_dir (or root/tasks), and a missing sheet
-- degrades to a minimal one rather than a crash.
local function read_sheet(task, root, opts)
  if type(opts.sheet) == "string" then
    return opts.sheet
  end
  local dir = opts.tasks_dir
  if not is_non_empty(dir) then
    dir = fs.joinpath(root, "tasks")
  end
  local id = tostring(task.id or "")
  if is_non_empty(dir) and id ~= "" then
    local text = fs.read(fs.joinpath(dir, id .. ".md"))
    if type(text) == "string" then
      return text
    end
  end
  return "# Task " .. id .. "\n\n- Title: " .. tostring(task.title or "") .. "\n"
end

-- The raw answer of an invalid attempt is evidence: without it, a review that
-- failed on a format error is indistinguishable from one that returned nothing.
-- The runner records its own run_dir; when a caller's runner does not, fall back
-- to the same layout the runner would have used under the state root.
local function raw_review_dir(opts, task_id, attempt, run)
  local dir = type(run) == "table" and run.run_dir or nil
  if type(dir) == "string" and dir ~= "" then
    return dir
  end
  if is_non_empty(opts.state_root) then
    return fs.joinpath(opts.state_root, "runs", tostring(task_id), "review", tostring(attempt))
  end
  return nil
end

local function write_raw_review(opts, task_id, attempt, run)
  local dir = raw_review_dir(opts, task_id, attempt, run)
  if not dir then
    return nil
  end
  local name = "review-raw-" .. tostring(attempt) .. ".txt"
  local path = fs.joinpath(dir, name)
  pcall(function()
    fs.mkdir(dir, { parents = true })
    local text = type(run) == "table" and run.text or ""
    fs.write(path, type(text) == "string" and text or tostring(text))
  end)
  return path
end

-- The replay keeps the same SHA and round; only the prompt changes, and it
-- names the exact defect so the model can fix the format rather than guess.
local function correction_prompt(prompt, parse_error)
  return table.concat({
    prompt,
    "",
    "## Correction",
    "",
    "Your previous answer was not a valid review: " .. tostring(parse_error),
    "",
    "Return ONLY valid JSON, with no prose and no code fences, in this shape:",
    '{"findings":[{"severity":"blocking|major|minor|nit","message":"..."}]}',
    "Every finding must be an object with a non-empty message string.",
    "",
  }, "\n")
end

local function review_impl(opts)
  local ok, err = check_module("git", opts.git, { "head_sha", "changed_files", "run" })
  if not ok then
    return { ok = false, error = err }
  end
  ok, err = check_module("state", opts.state, {
    "load", "set_fields", "transition", "can_transition", "append",
  })
  if not ok then
    return { ok = false, error = err }
  end

  local task, task_id, terr = resolve_task(opts)
  if not task then
    return { ok = false, error = terr }
  end

  local worktree = opts.worktree
  if not is_non_empty(worktree) then
    return { ok = false, error = "review needs a worktree" }
  end
  local root = opts.root
  if not is_non_empty(root) then
    return { ok = false, error = "review needs a state root" }
  end

  -- The SHA is read once, before anything else. Everything below is about
  -- this commit, and the final check refuses to store a review of a commit
  -- that is no longer the head.
  local sha, sherr = opts.git.head_sha(worktree)
  if not sha then
    return { ok = false, error = sherr or "cannot read HEAD" }
  end

  -- A caller that dispatched this round may name the commit it means to review.
  -- Without one, the commit the round is about is the HEAD read above.
  local reviewed_sha = is_non_empty(opts.sha) and tostring(opts.sha) or sha

  local previous = type(task.review) == "table" and task.review or {}
  local round = (tonumber(previous.round) or 0) + 1
  local max_rounds = tonumber(opts.max_rounds) or tonumber(previous.max_rounds) or DEFAULT_MAX_ROUNDS
  if max_rounds < 1 then
    max_rounds = DEFAULT_MAX_ROUNDS
  end
  max_rounds = math.floor(max_rounds)

  -- The round is about to spend a model turn (or to decide a protected path
  -- without one). Before any of that, check that the task is still in the round
  -- this verdict would belong to: a task another driver re-dispatched is not.
  local stale = discard_if_stale(opts, task_id, reviewed_sha, {
    round = round, sha = reviewed_sha,
  })
  if stale then
    return stale
  end

  -- The stored round already sits at the budget: there is no round left to
  -- run. Escalating here would journal "review escalated after N rounds" for a
  -- review that never happened — the empty escalation that made a relaunch of
  -- T-20261122-0043 fail with zero reviewer turns. Refuse truthfully instead,
  -- without a note and without a model turn: the caller must relaunch the task
  -- so the review round budget is reset.
  local stored_round = math.floor(tonumber(previous.round) or 0)
  if stored_round >= max_rounds then
    return {
      ok = false,
      error = string.format(
        "review budget exhausted: round %d of %d, no review performed; relaunch the task to reset the review round budget",
        stored_round, max_rounds
      ),
      round = stored_round,
      max_rounds = max_rounds,
      sha = sha,
      budget_exhausted = true,
    }
  end

  local base = opts.base or task.base_ref or "main"
  local changed, cerr = opts.git.changed_files(worktree, base, { three_dot = true })
  if not changed then
    return { ok = false, error = cerr or "cannot list changed files", round = round, sha = sha }
  end

  local protected_paths = opts.protected_paths
  if type(protected_paths) ~= "table" then
    protected_paths = DEFAULT_PROTECTED
  end
  local protected = M.protected_findings(changed, protected_paths)

  -- A protected change is decided here, without a model turn. The review is
  -- still stored, so the evidence survives the escalation.
  if #protected > 0 then
    local stored, serr = M.store(opts.state, root, task_id, {
      round = round,
      max_rounds = max_rounds,
      commit_sha = sha,
      findings = protected,
    })
    if not stored then
      return {
        ok = false, error = serr, findings = protected,
        round = round, sha = sha, protected = true,
      }
    end
    local _, comment_error = post_findings(opts, task_id, protected, round, sha)
    return apply_verdict(opts, task_id, root, round, max_rounds, protected,
      previous.findings, sha, {
        protected = true,
        comment_error = comment_error,
      })
  end

  -- Past the bound there is nothing left to review: escalate rather than
  -- review a fourth time.
  if round > max_rounds then
    local escalated, eerr = M.escalate(opts.state, root, task_id, {
      round = round, max_rounds = max_rounds,
    })
    if not escalated then
      return { ok = false, error = eerr, round = round, sha = sha }
    end
    return { ok = false, escalated = true, round = round, sha = sha }
  end

  local sheet = read_sheet(task, root, opts)
  local diff_text, derr = M.diff(worktree, base, sha, opts)
  if not diff_text then
    return { ok = false, error = derr, round = round, sha = sha }
  end

  -- A change past the size bound is decided here, without a model turn: the
  -- remedy is "split the task", not "review harder".
  local size = M.diff_size_findings(diff_text, opts.max_diff_lines)
  if #size > 0 then
    local stored, serr = M.store(opts.state, root, task_id, {
      round = round,
      max_rounds = max_rounds,
      commit_sha = sha,
      findings = size,
    })
    if not stored then
      return {
        ok = false, error = serr, findings = size,
        round = round, sha = sha, diff_too_large = true,
      }
    end
    local _, comment_error = post_findings(opts, task_id, size, round, sha)
    return apply_verdict(opts, task_id, root, round, max_rounds, size,
      previous.findings, sha, {
        diff_too_large = true,
        comment_error = comment_error,
      })
  end

  local checks = M.checks_report(root, task_id, opts)
  local rules = M.rules(opts)
  local prompt = M.prompt(task, sheet, sha, diff_text, checks, rules, opts)

  if type(opts.runner) ~= "function" then
    return { ok = false, error = "review needs a runner function", round = round, sha = sha }
  end

  local session_opts = type(opts.session_opts) == "table" and opts.session_opts or {}
  local function call_runner(turn_prompt)
    local called, result = pcall(opts.runner, {
      role = "reviewer",
      task_id = task_id,
      phase = "review",
      prompt = turn_prompt,
      system = session_opts.system,
      model_spec = session_opts.model_spec,
      thinking = session_opts.thinking,
      tools = session_opts.tools,
      state_root = opts.state_root,
      ctx = opts.ctx,
    })
    if not called then
      result = { ok = false, error = tostring(result) }
    elseif type(result) ~= "table" then
      result = { ok = false, error = "runner returned no result" }
    end
    return result
  end

  local run = call_runner(prompt)
  if not run.ok then
    return {
      ok = false, error = run.error or "runner failed",
      round = round, sha = sha, run = run,
    }
  end

  local findings, perr = M.parse_findings(run.text)
  if not findings then
    -- A malformed review is a format problem, not a verdict: give the model
    -- one replay with the exact defect before letting the task fail. The same
    -- SHA and round are kept: nothing moved, so the answer can be repaired.
    write_raw_review(opts, task_id, 1, run)

    local retry_run = call_runner(correction_prompt(prompt, perr))
    if not retry_run.ok then
      return {
        ok = false, error = retry_run.error or "runner failed",
        round = round, sha = sha, run = retry_run,
      }
    end

    local retry_findings, retry_err = M.parse_findings(retry_run.text)
    if not retry_findings then
      write_raw_review(opts, task_id, 2, retry_run)
      -- Typed and transient: the checkpoint, branch and transcript stay put,
      -- so recovery can resume the task instead of declaring it failed.
      return {
        ok = false,
        cause = "review_invalid",
        transient = true,
        error = "review_invalid: " .. tostring(retry_err),
        round = round, sha = sha, run = retry_run,
      }
    end

    run = retry_run
    findings = retry_findings
  end

  -- The branch may have moved while the model was reading. A review of a
  -- commit that is no longer the head is evidence of nothing, so it is not
  -- stored.
  local after_sha, aerr = opts.git.head_sha(worktree)
  if not after_sha then
    return {
      ok = false, error = aerr or "cannot re-read HEAD",
      round = round, sha = sha, run = run,
    }
  end
  if after_sha ~= sha then
    return {
      ok = false,
      error = string.format("branch moved during review: %s -> %s", sha, after_sha),
      round = round, sha = sha, run = run,
    }
  end

  -- Same guard, once more, right before the verdict is applied: the model turn
  -- may have taken long enough for the task to be re-dispatched. A stale verdict
  -- is dropped, not applied, so it can never be refused as an illegal
  -- transition.
  local stale_after = discard_if_stale(opts, task_id, reviewed_sha, {
    round = round, sha = reviewed_sha, findings = findings, run = run,
  })
  if stale_after then
    return stale_after
  end

  local stored, serr = M.store(opts.state, root, task_id, {
    round = round,
    max_rounds = max_rounds,
    commit_sha = sha,
    findings = findings,
  })
  if not stored then
    return {
      ok = false, error = serr, findings = findings,
      round = round, sha = sha, run = run,
    }
  end
  local _, comment_error = post_findings(opts, task_id, findings, round, sha)
  return apply_verdict(opts, task_id, root, round, max_rounds, findings,
    previous.findings, sha, {
      run = run,
      comment_error = comment_error,
    })
end

-- One round, never raises: a reviewer that dies cannot report why.
function M.review(opts)
  opts = type(opts) == "table" and opts or {}
  local called, result = pcall(review_impl, opts)
  if not called then
    return { ok = false, error = tostring(result) }
  end
  return result
end

-- Loop ------------------------------------------------------------------------

local function loop_impl(opts)
  local max_iter = tonumber(opts.max_rounds) or DEFAULT_MAX_ROUNDS
  if max_iter < 1 then
    max_iter = 1
  end
  max_iter = math.floor(max_iter)

  local last = nil
  for _ = 1, max_iter do
    -- Re-read the task from state each round when we have an id: the round
    -- counter lives in the journal, and a stale table would review round 1
    -- forever.
    local call_opts = opts
    local id = type(opts.task) == "table" and opts.task.id or opts.task
    if is_non_empty(id) and opts.state and is_non_empty(opts.root) then
      call_opts = {}
      for key, value in pairs(opts) do
        call_opts[key] = value
      end
      call_opts.task = id
    end

    local result = M.review(call_opts)
    last = result

    if result.ok or result.escalated or result.error then
      return result
    end
    if not result.changes_requested then
      return result
    end
    if type(opts.fix) ~= "function" then
      return result
    end

    local called, fixed = pcall(opts.fix, result)
    if not called then
      return {
        ok = false, error = tostring(fixed),
        round = result.round, sha = result.sha, findings = result.findings,
      }
    end
    if fixed == false or fixed == nil then
      local message = "fix failed"
      if type(fixed) == "table" and is_non_empty(fixed.error) then
        message = fixed.error
      end
      return {
        ok = false, error = message,
        round = result.round, sha = result.sha, findings = result.findings,
      }
    end
  end

  -- The bound ran out without a verdict. Escalate once so the caller never has
  -- to interpret an exhausted loop.
  local id = type(opts.task) == "table" and opts.task.id or opts.task
  if is_non_empty(id) and opts.state and is_non_empty(opts.root) then
    local escalated, eerr = M.escalate(opts.state, opts.root, id, {
      round = last and last.round,
      max_rounds = max_iter,
    })
    if not escalated then
      return {
        ok = false, error = eerr,
        round = last and last.round, sha = last and last.sha,
      }
    end
  end
  return {
    ok = false, escalated = true,
    round = last and last.round,
    sha = last and last.sha,
    findings = last and last.findings,
  }
end

-- A bounded loop of review rounds, with an optional fix callback between them.
-- Stops at the first verdict, error, or escalation.
function M.loop(opts)
  opts = type(opts) == "table" and opts or {}
  local called, result = pcall(loop_impl, opts)
  if not called then
    return { ok = false, error = tostring(result) }
  end
  return result
end

return M
