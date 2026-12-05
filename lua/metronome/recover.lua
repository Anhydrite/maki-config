-- Typed failure diagnosis and bounded retry policy.
--
-- A failed task or a stopped workflow is the worst outcome: every execution
-- error must be turned into a typed cause, an actionable remedy and a bounded
-- retry decision, so the scheduler can start the task again from its last
-- stable state instead of giving up. This module is the only authority that
-- makes that call.
--
-- It does no I/O, never raises and every function returns `(value, err)`. The
-- causes are a closed set, plus `unknown` as the last resort.
--
-- Contract consumed by the other tasks:
--   recover.classify(err, opts)   -> { cause, message, remedy, transient, retryable }
--   recover.record(err, prior, opts) -> failure = { cause, message, remedy,
--                                       transient, attempts, at, next_retry_at, phase }
--   recover.policy(failure, opts) -> the scheduler's decision (unified below)
--   recover.decide(failure, opts) -> the same decision; one policy, no variant
--   recover.describe(failure)     -> one short human line
--
-- There is exactly one policy, and `policy` and `decide` both run it: every
-- cause but the terminal ones (`auth`, `nothing_to_commit`) is retried
-- automatically, with a positive backoff, as long as the attempt budget is not
-- spent. A red check, a conflict, an unknown and a review escalation are
-- repaired by re-running the step that repairs them, so escalating them on the
-- first failure would leave an autonomous run stuck on a human for a problem it
-- can fix itself. Only a spent budget (or a terminal cause) escalates, and the
-- escalation carries the cause, the remedy and `attempts/max_attempts`.
--
-- `decide` used to keep a second, conservative verdict (only a transient cause
-- retried, everything else escalated at once) for the callers that never passed
-- `unified = true`. That variant was the dead end this module exists to remove:
-- a documented entry point that condemns a red check or a conflict on the first
-- failure. It is gone; `opts.unified` is still accepted (and ignored) so an old
-- caller passing it keeps working.

local M = {}

-- Default retry bounds. Every field can be overridden per call through `opts`
-- (max_attempts, backoff_base_secs, backoff_max_secs, factor).
M.DEFAULTS = {
  max_attempts = 3,
  backoff_base_secs = 30,
  backoff_max_secs = 900,
  factor = 2,
}

-- The closed set of causes. `nothing_to_commit` is benign: it is not a
-- failure at all, just a tree that was already at the requested state.
M.CAUSES = {
  "nothing_to_commit",
  "git_identity",
  "network",
  "binary_missing",
  "timeout",
  "killed",
  "session_dead",
  "quota",
  "conflict",
  "checks_failed",
  "convergence_missing_change",
  "convergence_unexpected_change",
  "auth",
  "review_escalated",
  "review_stuck",
  "unknown",
}

-- Causes no automatic retry can clear: only a human can act on them.
--   * `auth`              — the credentials must be refreshed first;
--   * `nothing_to_commit` — benign, the tree already holds the wanted state.
-- Every other cause of the closed set — a red check, a conflict, an unknown, a
-- review escalation — is repaired by a bounded automatic retry (see
-- `M.REPAIRABLE`); only a spent attempt budget escalates it.
M.TERMINAL = {
  auth = true,
  nothing_to_commit = true,
}

-- Causes whose repair is an action the pipeline performs itself, so a bounded
-- retry is meaningful even though they are not "transient" in the network
-- sense: the retry re-runs the step that repairs (a fresh isolated checks run
-- then an implementer turn for a red check, the conflict repair for a
-- conflict, a resume from the checkpoint for an unknown). They are the causes
-- that used to escalate on the first failure and leave the run waiting on a
-- human.
M.REPAIRABLE = {
  conflict = true,
  checks_failed = true,
  unknown = true,
  -- A review escalation's repair is a fresh review round budget: the retry
  -- re-runs the review with the counter reset (the runtime applies
  -- `review_budget_reset` before the task crosses back to `running`), so a
  -- bounded automatic attempt is meaningful instead of an empty re-escalation.
  review_escalated = true,
}

-- Does the unified policy retry this cause by itself (bounded)? False for the
-- terminal causes only, so `nothing_to_commit` — not a failure at all — is
-- excluded with them.
function M.automatic(cause)
  cause = tostring(cause or "unknown")
  return M.TERMINAL[cause] ~= true
end

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Collapse any whitespace run to a single space, so a description stays on one
-- line whatever the tool printed.
local function one_line(s, limit)
  local out = trim(s):gsub("%s+", " ")
  limit = tonumber(limit) or 300
  if limit > 0 and #out > limit then
    out = out:sub(1, limit) .. "..."
  end
  return out
end

local function default_opts(opts)
  return type(opts) == "table" and opts or {}
end

local function number(value, fallback)
  local n = tonumber(value)
  if n == nil then
    return fallback
  end
  return n
end

-- The bounds for one call: per-call opts first, then M.DEFAULTS.
local function bounds(opts)
  opts = default_opts(opts)
  local d = M.DEFAULTS
  return {
    max_attempts = math.max(1, number(opts.max_attempts, d.max_attempts)),
    backoff_base_secs = math.max(0, number(opts.backoff_base_secs, d.backoff_base_secs)),
    backoff_max_secs = math.max(0, number(opts.backoff_max_secs, d.backoff_max_secs)),
    factor = math.max(1, number(opts.factor, d.factor)),
  }
end

-- Gather every piece of text an error can carry. A bare string is used as is;
-- a table is read for its usual fields (message, error, stderr, stdout, output,
-- command) and its exit code, so `exit 137` and `429` are visible to matching.
local function err_text(err, depth)
  local t = type(err)
  if err == nil then
    return ""
  end
  if t == "string" then
    return err
  end
  if t == "number" or t == "boolean" then
    return tostring(err)
  end
  if t ~= "table" then
    return tostring(err)
  end
  depth = depth or 0
  if depth > 3 then
    return ""
  end
  local parts = {}
  for _, key in ipairs({ "message", "msg", "error", "err", "stderr", "stdout", "output", "command" }) do
    local v = err[key]
    if type(v) == "string" and v ~= "" then
      parts[#parts + 1] = v
    elseif type(v) == "table" then
      parts[#parts + 1] = err_text(v, depth + 1)
    end
  end
  for _, key in ipairs({ "exit_code", "code", "status" }) do
    local v = err[key]
    if type(v) == "number" then
      parts[#parts + 1] = "exit " .. tostring(v)
    end
  end
  return table.concat(parts, "\n")
end

local function contains(haystack, needle)
  return haystack:find(needle, 1, true) ~= nil
end

local function any_of(haystack, needles)
  for _, needle in ipairs(needles) do
    if contains(haystack, needle) then
      return true
    end
  end
  return false
end

-- ---------------------------------------------------------------------------
-- Structured conflicts.
--
-- A merge or rebase failure does not always come with text: the runtime and
-- `merge.run` report it as fields (`conflict = true` or the file table,
-- `conflict_files`, `conflict_file_list`, `base`, `base_sha`,
-- `rebase_command`). Reading only message/error/stderr left such a failure as
-- "conflict: no error details", which a human cannot act on. These helpers
-- gather those facts from the error and its sub-tables (bounded depth, cycles
-- broken) so `classify` can name the files, the base and the command.
-- ---------------------------------------------------------------------------

local function non_empty_string(value)
  return type(value) == "string" and trim(value) ~= ""
end

-- Collect file names from any shape: a comma/newline separated string, an
-- array of names, or an array of `{ file = ... }` hunk-like tables.
local function add_conflict_files(files, seen, value)
  if type(value) == "string" then
    for piece in value:gmatch("[^\n,]+") do
      local name = trim(piece)
      if name ~= "" and not seen[name] then
        seen[name] = true
        files[#files + 1] = name
      end
    end
  elseif type(value) == "table" then
    for _, item in ipairs(value) do
      if type(item) == "table" then
        add_conflict_files(files, seen, item.file or item.path or item.name)
      else
        add_conflict_files(files, seen, item)
      end
    end
  end
end

local CONFLICT_FIELDS = { "error", "err", "message", "msg", "details", "result", "output", "stderr", "stdout" }
local CONFLICT_HUNK_FIELDS = { "conflict_hunks", "hunks" }

-- Walk the error graph for conflict facts. Returns nil when no conflict marker
-- is present, so a purely textual error keeps its existing classification.
local function conflict_facts(err)
  if type(err) ~= "table" then
    return nil
  end
  local files, seen_files = {}, {}
  local facts = {}
  local visited = {}
  local function scan(node, depth)
    if type(node) ~= "table" or depth > 3 or visited[node] then
      return
    end
    visited[node] = true
    local marked = false
    local conflict = node.conflict
    if conflict == true then
      marked = true
    elseif type(conflict) == "table" then
      marked = true
      add_conflict_files(files, seen_files, conflict)
    elseif non_empty_string(conflict) then
      marked = true
      add_conflict_files(files, seen_files, conflict)
    end
    for _, key in ipairs({ "conflict_files", "conflict_file_list" }) do
      local value = node[key]
      if non_empty_string(value) then
        marked = true
        add_conflict_files(files, seen_files, value)
      elseif type(value) == "table" then
        marked = true
        add_conflict_files(files, seen_files, value)
      end
    end
    for _, key in ipairs(CONFLICT_HUNK_FIELDS) do
      if type(node[key]) == "table" then
        add_conflict_files(files, seen_files, node[key])
      end
    end
    if marked then
      facts.found = true
    end
    if facts.base == nil and non_empty_string(node.base) then
      facts.base = node.base
    end
    if facts.base_sha == nil and non_empty_string(node.base_sha) then
      facts.base_sha = node.base_sha
    end
    if facts.command == nil and non_empty_string(node.rebase_command) then
      facts.command = node.rebase_command
    end
    if facts.command == nil and non_empty_string(node.command) then
      facts.command = node.command
    end
    if facts.commit == nil and non_empty_string(node.conflict_commit) then
      facts.commit = node.conflict_commit
    end
    if facts.commit == nil and non_empty_string(node.commit) then
      facts.commit = node.commit
    end
    for _, key in ipairs(CONFLICT_FIELDS) do
      scan(node[key], depth + 1)
    end
  end
  scan(err, 0)
  if not facts.found then
    return nil
  end
  facts.files = files
  return facts
end

-- The actionable one-line message for a structured conflict: the files, the
-- base (with its SHA), the exact command and the commit git could not replay.
-- It is never empty, so a detailed conflict can never degrade to the dead-end
-- "no error details".
local function conflict_message(facts)
  local files = #facts.files > 0 and table.concat(facts.files, ", ") or "unknown"
  local parts = { "merge/rebase conflict, files: " .. files }
  local base = facts.base or facts.base_sha
  if base ~= nil and facts.base and facts.base_sha and facts.base_sha ~= facts.base then
    base = string.format("%s (%s)", facts.base, facts.base_sha)
  end
  if base ~= nil then
    parts[#parts + 1] = "base: " .. base
  end
  if facts.command ~= nil then
    parts[#parts + 1] = "command: `" .. facts.command .. "`"
  end
  if facts.commit ~= nil then
    parts[#parts + 1] = "commit: " .. facts.commit
  end
  return table.concat(parts, "; ")
end

-- Per-cause classification rules, in priority order. The first match wins, so
-- the specific and benign patterns come before the broad ones.
local RULES = {
  {
    cause = "convergence_missing_change",
    -- A file declared in `files` was not changed. The message names the file
    -- and the contradiction (the task may require it to stay unchanged) with
    -- its resolution, so a bounded retry can hand it back to the implementer.
    patterns = {
      "convergence_missing_change",
      "declared file",
      "was not changed",
      "missing change",
    },
    transient = true,
    remedy = "change the declared file, or move it to unchanged_files if the task requires it to stay unchanged.",
  },
  {
    cause = "convergence_unexpected_change",
    -- A changed file was not declared, or a file declared as unchanged was
    -- modified. Both are repairable by reverting or declaring the file.
    patterns = {
      "convergence_unexpected_change",
      "is not declared",
      "changed but is not declared",
      "must not be modified",
    },
    transient = true,
    remedy = "revert the change to the file that must not be modified or is out of scope, or declare it in the sheet.",
  },
  {
    cause = "review_stuck",
    -- The reviewer and the implementer disagree: the same gating finding comes
    -- back after a correction. It is not a spent budget and never a silent
    -- auto-retry, so the cause stays typed and non-transient: a human has to
    -- arbitrate the named finding, its file and the reviewed SHA. But the
    -- escalation IS relaunchable: a human relaunch gets a fresh review round
    -- budget (see review_budget_reset), otherwise it would replay the already
    -- consumed round and re-escalate before any review could happen.
    patterns = {
      "review stuck",
      "review_stuck",
    },
    transient = false,
    remedy = "arbitrate the reviewer/implementer disagreement by hand: the named finding, its file and the reviewed SHA are the subject, then relaunch with metronome_retry (or /metronome resume) to grant a fresh review budget while the findings stay as implementer feedback.",
  },
  {
    cause = "review_escalated",
    -- The review loop ran out of rounds and handed the task to a human. It is
    -- not transient in the retry sense: re-running the same attempt would
    -- escalate on its first round again. A human relaunch (metronome_retry,
    -- /metronome resume) grants a fresh review budget; no automatic retry loop
    -- is created for it.
    patterns = {
      "review escalated",
    },
    transient = false,
    remedy = "relaunch the task with metronome_retry (or /metronome resume): it resets the review round budget and keeps the last findings as feedback.",
  },
  {
    cause = "nothing_to_commit",
    -- A commit that found nothing to do is not a failure. The French forms are
    -- the real incident: `git commit` exits 1 with "Sur la branche ... / rien a
    -- valider" when the machine runs in a French locale, and the tree was in
    -- fact clean.
    -- Only the specific phrases count. A bare branch header ("Sur la branche",
    -- "On branch") must never match: a real failure (hook rejection, conflict)
    -- often carries a `git status` dump that starts with it, and dropping that
    -- failure as benign would leave it unrecovered.
    patterns = {
      "nothing to commit",
      "working tree clean",
      "no changes added to commit",
      "rien a valider",
      "rien à valider",
      "arbre de travail est propre",
      "arbre de travail propre",
    },
    transient = false,
    remedy = "none: the tree already holds the requested state; carry on.",
  },
  {
    cause = "quota",
    -- The numeric status is only a quota signal in an HTTP context: a bare
    -- "429" would swallow a genuine message such as "timed out after 429s".
    patterns = {
      "http 429",
      "status 429",
      "status code 429",
      "error: 429",
      "429 too many",
      "rate limit",
      "ratelimit",
      "rate_limit",
      "too many requests",
      "quota",
      "api_key_expired",
      "insufficient_quota",
    },
    transient = true,
    remedy = "wait for the quota window to reset, then retry with the slower backoff.",
  },
  {
    cause = "auth",
    -- Same rule for auth: "401"/"403" are only credentials signals when they
    -- carry an HTTP-status context ("timed out after 401s" is a timeout).
    patterns = {
      "http 401",
      "http 403",
      "status 401",
      "status 403",
      "status code 401",
      "status code 403",
      "error: 401",
      "error: 403",
      "401 unauthorized",
      "403 forbidden",
      "permission denied",
      "authentication",
      "unauthorized",
      "not authorized",
      "bad credentials",
      "invalid api key",
      "invalid token",
      "could not read username",
    },
    transient = false,
    remedy = "refresh the credentials (gh auth login, API key) before retrying.",
  },
  {
    cause = "git_identity",
    patterns = {
      "please tell me who you are",
      "user.email",
      "user.name",
      "unable to auto-detect email",
      "author identity unknown",
      "empty ident",
    },
    transient = true,
    remedy = "set git user.email and user.name (git config --global user.email/user.name), then retry.",
  },
  {
    cause = "network",
    patterns = {
      "could not resolve host",
      "unable to access",
      "connection refused",
      "connection timed out",
      "connection reset",
      "network is unreachable",
      "could not connect",
      "temporary failure in name resolution",
      "econnreset",
      "etimedout",
      "ssl connect error",
    },
    transient = true,
    remedy = "check the network or the remote, then retry once it answers.",
  },
  {
    cause = "binary_missing",
    patterns = {
      "command not found",
      "executable file not found",
      "not found in path",
      "no such file or directory: gh",
      "no such file or directory: no-mistakes",
      "no such file or directory: git",
    },
    transient = true,
    remedy = "install the missing binary (gh, no-mistakes, git) or fix PATH, then retry.",
  },
  {
    cause = "session_dead",
    patterns = {
      "session closed",
      "session is closed",
      "session ended",
      "open failed",
      "stopped by parent agent",
      "no such session",
      "subagent session",
    },
    transient = true,
    remedy = "reopen the session; the worktree, branch and transcript are still there.",
  },
  {
    cause = "timeout",
    patterns = {
      "timed out after",
      "timed out",
      "deadline exceeded",
      "deadline",
      "timeout",
    },
    transient = true,
    remedy = "retry; if it keeps timing out, raise the timeout or shrink the step.",
  },
  {
    cause = "killed",
    patterns = {
      "exit 137",
      "exit 143",
      "killed",
      "sigkill",
      "sigterm",
      "signal",
      -- `oom` must be bounded: "boom", "room", "zoom" are not OOM kills.
      "oom-kill",
      "oom kill",
      "out of memory",
      "out-of-memory",
      "killed process",
    },
    transient = true,
    remedy = "retry; the process was killed by a signal or the OOM killer.",
  },
  {
    cause = "conflict",
    patterns = {
      "merge conflict",
      "rebase conflict",
      "automatic merge failed",
      "fix conflicts",
      "could not apply",
      "conflict (content)",
      "conflicts:",
    },
    transient = false,
    remedy = "resolve the merge/rebase conflict in the worktree, then retry.",
  },
  {
    cause = "checks_failed",
    patterns = {
      "checks failed",
      "check failed",
      "checks are red",
      "red check",
      "check(s) failed",
    },
    transient = false,
    remedy = "read the checks report and fix the code; the last checkpoint is still available.",
  },
}

-- A binary may be missing while the text only says "No such file or directory".
-- That phrase alone is ambiguous, so it counts as binary_missing only when a
-- known tool is named next to it.
local function missing_binary_fallback(lower)
  if not contains(lower, "no such file or directory") and not contains(lower, "enoent") then
    return false
  end
  return any_of(lower, { "gh", "no-mistakes", "git", "command" })
end

local UNKNOWN = {
  cause = "unknown",
  transient = false,
  remedy = "inspect the transcript and the worktree, then retry or fix by hand.",
}

-- Read one context field of `opts` without ever raising, whatever the table.
local function field(opts, key)
  local ok, value = pcall(function()
    return opts[key]
  end)
  if ok then
    return value
  end
  return nil
end

-- The first non-empty text among `values`, collapsed to one line, or nil.
local function first_text(limit, ...)
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if value ~= nil then
      local ok, text = pcall(one_line, value, limit)
      if ok and type(text) == "string" and text ~= "" then
        return text
      end
    end
  end
  return nil
end

-- An empty error still happened somewhere, for a reason, at a status. Build a
-- message out of the context the caller carries, so a failure is never logged
-- without a diagnostic:
--   "task <id> failed in phase <phase>: <detail> (status <status>)"
-- where <detail> is the reason, else the latest note flagged "(see note)",
-- else a plain statement that nothing more was recorded. Without a task id the
-- head is "failure in phase <phase>"; a missing phase is "unknown phase".
local function contextual_message(opts)
  local ok, message = pcall(function()
    opts = default_opts(opts)
    local task = first_text(80, field(opts, "task_id"), field(opts, "task"))
    local phase = first_text(80, field(opts, "phase")) or "unknown phase"
    local status = first_text(40, field(opts, "status"))
    local reason = first_text(200, field(opts, "reason"))
    local note = first_text(200, field(opts, "note"))

    local detail
    local detail_names_status = false
    if reason then
      detail = reason
    elseif note then
      detail = note .. " (see note)"
    elseif status then
      detail = "status " .. status .. ", no detail recorded"
      detail_names_status = true
    else
      detail = "no detail recorded"
    end

    local head
    if task then
      head = string.format("task %s failed in phase %s", task, phase)
    else
      head = string.format("failure in phase %s", phase)
    end
    local out = head .. ": " .. detail
    if status and not detail_names_status then
      out = out .. " (status " .. status .. ")"
    end
    return one_line(out, 300)
  end)
  if ok and type(message) == "string" and message ~= "" then
    return message
  end
  return "failure in phase unknown phase: no detail recorded"
end

-- The conflict rule, reused for a structured conflict so its cause, remedy and
-- transience stay identical to the textual one.
local CONFLICT_RULE
for _, rule in ipairs(RULES) do
  if rule.cause == "conflict" then
    CONFLICT_RULE = rule
    break
  end
end

-- Diagnose one execution error. `opts` is accepted for symmetry (a caller may
-- pass the phase or extra hints). Classification reads the text and, for a
-- conflict, the structured fields the merge/rebase carries. With a nil error
-- the result is `unknown`, never an exception.
function M.classify(err, opts)
  local ok, rule, raw, synthesized = pcall(function()
    local raw = err_text(err)
    local lower = raw:lower()
    -- A structured conflict wins over any text: it is unambiguous, and the
    -- message must name its files, base and command rather than the text.
    local facts = conflict_facts(err)
    if facts then
      return CONFLICT_RULE, raw, conflict_message(facts)
    end
    for _, rule in ipairs(RULES) do
      if any_of(lower, rule.patterns) then
        return rule, raw
      end
    end
    if missing_binary_fallback(lower) then
      return {
        cause = "binary_missing",
        transient = true,
        remedy = "install the missing binary (gh, no-mistakes, git) or fix PATH, then retry.",
      }, raw
    end
    return UNKNOWN, raw
  end)
  if not ok then
    return { cause = "unknown", message = contextual_message(opts), remedy = UNKNOWN.remedy,
      transient = false, retryable = false, remediable = false }
  end
  local transient = rule.transient == true
  local benign = rule.cause == "nothing_to_commit"
  local message
  if synthesized ~= nil then
    -- Keep any raw text, but always append the facts. A conflict carrying
    -- details is never reported with the dead-end message.
    local rawline = one_line(raw, 0)
    if rawline == "" or rawline == "no error details" then
      message = synthesized
    else
      message = rawline .. " — " .. synthesized
    end
  else
    message = one_line(raw)
    if message == "" then
      message = benign and "nothing to commit" or contextual_message(opts)
    end
  end
  return {
    cause = rule.cause,
    message = message,
    remedy = rule.remedy,
    transient = transient,
    retryable = transient,
    -- Benign is explicitly not something to remedy; everything else is.
    remediable = not benign,
  }
end

-- The backoff for a given attempt number, capped by backoff_max_secs:
-- min(base * factor^(attempts-1), max). Attempt 1 waits the base delay.
function M.backoff_secs(attempts, opts)
  local b = bounds(opts)
  attempts = math.max(1, number(attempts, 1))
  local delay = b.backoff_base_secs * (b.factor ^ (attempts - 1))
  if delay > b.backoff_max_secs then
    delay = b.backoff_max_secs
  end
  return math.floor(delay)
end

-- Turn an error plus the prior attempt record into a failure record.
-- `opts` may carry: phase, now, the failure context (task_id/task, status,
-- reason, note) and the retry bounds. The context is forwarded to classify, so
-- the message and the phase of the record are the same as classify's.
function M.record(err, prior, opts)
  opts = default_opts(opts)
  prior = type(prior) == "table" and prior or {}
  local phase = field(opts, "phase") or field(prior, "phase")
  local context = {
    task_id = field(opts, "task_id"),
    task = field(opts, "task"),
    phase = phase,
    status = field(opts, "status"),
    reason = field(opts, "reason"),
    note = field(opts, "note"),
  }
  local diagnosis = M.classify(err, context)
  local b = bounds(opts)
  local attempts = number(prior.attempts, 0) + 1
  local now = number(opts.now, number(prior.at, nil))
  if now == nil then
    now = os.time()
  end
  local delay = M.backoff_secs(attempts, opts)
  local next_retry_at
  if diagnosis.transient or M.automatic(diagnosis.cause) then
    -- A backoff is planned for every cause the unified policy retries: a
    -- transient one, and a repairable one (a red check, a conflict, an
    -- unknown) whose retry re-runs the repairing step. The planner is the
    -- record, so the delay the decision reports and the deadline the journal
    -- keeps are the same number.
    next_retry_at = now + delay
  else
    -- Nothing to schedule: a benign cause or a terminal one.
    next_retry_at = now
  end
  return {
    cause = diagnosis.cause,
    message = diagnosis.message,
    remedy = diagnosis.remedy,
    transient = diagnosis.transient,
    retryable = diagnosis.retryable,
    remediable = diagnosis.remediable,
    attempts = attempts,
    at = now,
    next_retry_at = next_retry_at,
    phase = opts.phase or prior.phase,
  }
end

-- Decide what to do with a failure record: the unified policy, always.
-- `opts.unified` is accepted for backward compatibility and changes nothing.
function M.decide(failure, opts)
  return M.policy(failure, opts)
end

-- Unified policy --------------------------------------------------------------

-- The one-line escalation a human gets: the cause, the remedy and the budget
-- that was spent, so the message is actionable without the transcript.
local function human_reason(failure, attempts, max_attempts, why)
  local parts = {
    string.format("%s: %s", tostring(failure.cause or "unknown"), why),
  }
  local remedy = one_line(failure.remedy or "", 200)
  parts[#parts + 1] = "remedy: " .. (remedy ~= "" and remedy or "inspect the transcript")
  parts[#parts + 1] = string.format("attempts %d/%d", attempts, max_attempts)
  return one_line(table.concat(parts, " — "), 400)
end

-- The delay the unified policy waits before the next attempt. A record plans
-- its own backoff in `next_retry_at`; the remaining time is honoured when
-- `opts.now` is known. Without a planned deadline (a record written by an
-- older caller) the attempt's backoff is the delay, so a retry never fires
-- without one, and a project that configured a zero base still gets 0.
local function unified_delay(failure, attempts, opts)
  local now = number(default_opts(opts).now, nil)
  local next_at = tonumber(failure.next_retry_at)
  if next_at ~= nil and now ~= nil then
    local remaining = math.floor(next_at - now)
    if remaining > 0 then
      return remaining
    end
    return math.max(0, M.backoff_secs(attempts, opts))
  end
  return math.max(0, M.backoff_secs(attempts, opts))
end

-- The unified, bounded automatic-recovery policy: the decision the scheduler
-- acts on. Every cause is retried automatically with a positive backoff while
-- the attempt budget is not spent, except the terminal ones
-- (`M.TERMINAL`). A spent budget — and only a spent budget, or a terminal
-- cause — escalates, with the cause, the remedy and the attempts/max count.
--
-- A caller's explicit `transient = false` on a cause the classifier treats as
-- transient is respected (the environment is broken for good, retrying it is
-- pointless), while the repairable causes (`M.REPAIRABLE`) ignore it: their
-- record is non-transient by classification, and their retry is precisely the
-- step that repairs them.
function M.policy(failure, opts)
  opts = default_opts(opts)
  local max_attempts = bounds(opts).max_attempts

  if type(failure) ~= "table" then
    return {
      action = "none",
      delay_secs = 0,
      max_attempts = max_attempts,
      phase = opts.phase,
      reason = "no failure to recover from",
    }
  end

  local phase = failure.phase or opts.phase
  local attempts = number(failure.attempts, 1)
  local cause = tostring(failure.cause or "unknown")

  if cause == "nothing_to_commit" then
    return {
      action = "none",
      delay_secs = 0,
      max_attempts = max_attempts,
      phase = phase,
      reason = "benign: nothing to commit, this is not a failure",
    }
  end

  if M.TERMINAL[cause] then
    local why
    if cause == "auth" then
      why = "authentication must be fixed before any retry can succeed"
    else
      why = "this cause is not retried automatically"
    end
    return {
      action = "human",
      delay_secs = 0,
      max_attempts = max_attempts,
      phase = phase,
      reason = human_reason(failure, attempts, max_attempts, why),
    }
  end

  if failure.transient == false and not M.REPAIRABLE[cause] then
    return {
      action = "human",
      delay_secs = 0,
      max_attempts = max_attempts,
      phase = phase,
      reason = human_reason(failure, attempts, max_attempts,
        "the step diagnosed it as permanent"),
    }
  end

  if attempts >= max_attempts then
    return {
      action = "human",
      delay_secs = 0,
      max_attempts = max_attempts,
      phase = phase,
      reason = human_reason(failure, attempts, max_attempts,
        "attempt budget exhausted, no automatic retry is left"),
    }
  end

  local delay = unified_delay(failure, attempts, opts)
  return {
    action = "auto_retry",
    delay_secs = delay,
    max_attempts = max_attempts,
    phase = phase,
    cause = cause,
    attempt = attempts,
    reason = one_line(string.format("%s, attempt %d/%d: automatic retry in %ds",
      cause, attempts, max_attempts, delay), 200),
  }
end

-- One short line for the status panel and the logs:
-- "cause: message — remedy — action (attempt n/max, next at ...)".
function M.describe(failure, opts)
  if type(failure) ~= "table" then
    return "unknown: no failure details"
  end
  local cause = failure.cause or "unknown"
  local message = one_line(failure.message or "", 160)
  if message == "" then
    message = "(no message)"
  end
  local remedy = one_line(failure.remedy or "", 160)
  if remedy == "" then
    remedy = "inspect the transcript"
  end
  local decision = M.policy(failure, opts)
  local attempts = number(failure.attempts, 0)
  local action
  if decision.action == "auto_retry" then
    action = string.format("retry in %ds", decision.delay_secs)
  elseif decision.action == "human" then
    action = "human intervention"
  else
    action = "no action"
  end
  local parts = {
    cause .. ": " .. message,
    remedy,
    action,
  }
  local line = table.concat(parts, " — ")
  local suffix = string.format(" (attempt %d/%d", attempts, decision.max_attempts)
  if decision.action == "auto_retry" and type(failure.next_retry_at) == "number" then
    suffix = suffix .. string.format(", next at %d", failure.next_retry_at)
  end
  suffix = suffix .. ")"
  return line .. suffix
end

-- Review budget ---------------------------------------------------------------

-- Is this task's failure a review escalation? Two typed causes are admitted:
--   * `review_escalated`, written by the current pipeline for an exhausted
--     safety budget;
--   * `review_stuck`, a reviewer/implementer disagreement over a finding that
--     survived a correction. It stays non-transient (no silent auto-retry) but
--     it is a relaunchable escalation: a human relaunch needs a fresh budget,
--     otherwise it restarts at the round already consumed and re-escalates
--     before any review could happen (T-20261122-0057 / #85).
-- A legacy escalation is also admitted, where the task carries a stored round
-- that reached its budget AND the review phase or the escalation wording proves
-- the review is what failed it. A task that simply reached its round count (an
-- in-flight round, a task parked for another reason) is not one.
function M.is_review_escalation(task)
  if type(task) ~= "table" then
    return false
  end
  local failure = type(task.failure) == "table" and task.failure or nil
  if failure and (failure.cause == "review_stuck" or failure.cause == "review_escalated") then
    return true
  end

  local review = type(task.review) == "table" and task.review or {}
  local round = tonumber(review.round)
  local max_rounds = tonumber(review.max_rounds)
  if round == nil or max_rounds == nil or round < max_rounds then
    return false
  end
  if failure and failure.phase == "review" then
    return true
  end
  local text = tostring(
    (failure and (failure.message or failure.reason)) or task.failure_reason or task.reason or ""
  ):lower()
  return contains(text, "review escalated")
end

-- The fresh review budget a relaunch grants an escalated task (both typed
-- causes, `review_escalated` and `review_stuck`, plus the legacy shape): the
-- counter goes back to 0 in the same gesture as the move back to `running`, the
-- last round's findings stay as the implementer's feedback (otherwise the
-- relaunch repeats the same diff), and the reset carries the note that makes it
-- auditable. A `review_stuck` without a fresh budget would restart at the round
-- already consumed and re-escalate before any review could happen. Returns nil
-- when the task was not escalated by its review; no I/O.
function M.review_budget_reset(task)
  if not M.is_review_escalation(task) then
    return nil
  end
  local previous = type(task.review) == "table" and task.review or nil
  if previous == nil then
    return nil
  end
  local round = tonumber(previous.round)
  local max_rounds = tonumber(previous.max_rounds)
  if round == nil or max_rounds == nil or max_rounds < 1 then
    return nil
  end
  round = math.floor(round)
  max_rounds = math.floor(max_rounds)

  local review = {}
  for key, value in pairs(previous) do
    review[key] = value
  end
  review.round = 0
  review.max_rounds = max_rounds

  local note = string.format(
    "review.round %d -> 0: review budget %d granted, findings kept as implementer feedback",
    round, max_rounds
  )
  return {
    review = review,
    previous_round = round,
    max_rounds = max_rounds,
    note = note,
  }
end

return M
