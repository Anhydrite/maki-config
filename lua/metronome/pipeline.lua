-- Pipeline scheduler for Metronome.
--
-- This module owns the global state machine's timing questions, not the steps
-- themselves: which tasks may start now, which must wait, which have stopped
-- making progress, and which were interrupted by a reload. The step functions
-- are injected (`dispatch`), so the scheduler is pure Lua and testable without
-- a model, a repository or a running session.
--
-- Three rules from the plan:
--   * dependencies: a task starts only once every `depends_on` task is merged
--     (or deployed);
--   * max_parallel: never more than the configured number of tasks in flight;
--   * runs alone: a task that declares no files has an unknown blast radius,
--     so it starts only when nothing else is in flight or selected.
--
-- Overlapping declared files are legal: each task works in its own branch and
-- worktree, so two tasks may touch the same file in parallel and any conflict
-- is resolved at merge time.
--
-- Stall detection is time-based, not poll-based: `stall()` compares each active
-- task's last progress with `stall_minutes`. `mark_stalled()` turns a stalled
-- `running` task into the `stalled` status (a legal transition) and flags the
-- others suspect, because their status has no `stalled` edge.
--
-- A failure is not a scheduling dead end. A `failed` task the recovery policy
-- retries (every cause but the terminal ones), is under its attempt bound and
-- whose backoff has elapsed is a retry candidate exactly like a `ready` task:
-- `retry_ready()` selects it, `tick()` starts it again through the legal
-- `failed -> running` edge and appends the `automatic retry:` note that proves
-- it, and a dependent waits for it ("retrying") instead of being declared
-- blocked. The module stays pure Lua: the clock comes from `opts.now` and the
-- recovery policy from `opts.recover` (falling back to the `recover` module).

local M = {}

-- The named wait reason for "no free slot". Every entry point that has to put
-- a task back in the queue (a tick skip, a retry without a slot, a resume
-- without a slot) writes this same sentence in the journal, so a human — and
-- metronome_status — read one wording, not three.
M.WAIT_SLOT = "waiting for a free slot"

-- The named reason for "another drain got there first". Two ticks over one
-- projection both select the same tasks; the one whose compare-and-set still
-- sees the expected status walks the task, and the loser must say why it
-- skipped instead of spawning the same worktree a second time. `running ->
-- running` is a legal no-op move (a resume uses it to re-emit the phase), so
-- without this reason (and the re-read behind it) the loser would look like a
-- normal dispatch: invisible to `max_parallel`, which would still count one
-- task per id.
--
-- Scope of the guarantee: the compare-and-set in `walk_with_cas` catches a peer
-- that already moved the task before this tick re-reads it, and the per-root
-- claim in `M.tick` serialises live ticks that overlap on one root inside this
-- Lua state, so a re-drain or an async overlap that starts mid-dispatch starts
-- nothing (`DRAIN_BUSY`) instead of walking the tasks a second time. What the
-- journal cannot offer here is a *cross-process* atomic compare-and-set: maki's
-- sandbox has no flock and `fs.write` is not an exclusive create, so moving the
-- status expectation into `state.transition` would only shrink, never close,
-- the window between its own read and its append. That belongs to `state.lua`
-- and is a follow-up outside this task's files; within the scheduler the root
-- claim is the bound that keeps `max_parallel` honest.
M.LOST_DISPATCH = "dispatch lost to another drain"

-- The named reason for "this tick moved the task partway, then another actor
-- took it": a walk (merging -> failed -> running) that fails its compare-and-set
-- on a later step has already emitted a journal event for the task, so it must
-- not be reported with the same "we lost the whole dispatch" wording — the task
-- is parked in an intermediate status this tick helped produce.
M.DISPATCH_OVERTAKEN = "dispatch overtaken mid-walk by another drain"

-- The named reason for "the projection could not be read". This is *not* a lost
-- dispatch: nobody else necessarily touched the task, the journal was simply
-- unreadable (an I/O error, a half-written file, a projection without a `tasks`
-- table). Reporting it as a lost dispatch would tell the operator another drain
-- won while the truth is the state could not be read, so it gets its own name.
M.UNREADABLE_STATUS = "cannot read task status"

-- The named reason for "another tick is already dispatching on this root".
--
-- `state.transition` validates only the legality of a move, and a same-status
-- move (`running -> running`) is legal, so two ticks that overlap between their
-- compare-and-set read and their append can both walk the same task. The
-- journal itself offers no cross-process atomic compare-and-set (maki's sandbox
-- has no flock and `fs.write` is not an exclusive create), so the scheduler
-- serialises overlapping ticks inside one Lua state instead: the first live
-- `tick` claims the root, and any other live `tick` on that root — a re-drain, a
-- nested dispatch, an async overlap — starts nothing and reports this reason
-- rather than dispatching a worktree the first tick already owns. This is the
-- bound that matters in practice: the runtime drives one drain per process, and
-- the journal append path cannot make a cross-process claim atomic without a
-- change to `state.lua`.
M.DRAIN_BUSY = "another drain is already dispatching on this root"

local ACTIVE = {
  running = true,
  verifying = true,
  reviewing = true,
  merging = true,
  deploying = true,
}

local DONE = {
  merged = true,
  deployed = true,
}

local DEAD = {
  failed = true,
  abandoned = true,
}

-- Statuses a `slot_wait` task can never be dispatched from. A parked task keeps
-- its original status, and `failed` / `abandoned` are legitimate ones (a retried
-- task keeps its original status while it waits), so this only refuses a task
-- that already landed. `state.transition` clears the wait on terminal moves, so
-- this is a second line of defence: a stale `slot_wait` on a landed task must
-- never resurrect it on the next drain. An `abandoned` task carrying the wait
-- is an explicit human retry — the only way to set the flag on one — so the
-- drain must dispatch it (`abandoned -> running` is a legal transition).
local NO_DISPATCH = {
  merged = true,
  deployed = true,
}

-- How a resumed task gets back to `running`, using only legal transitions.
-- `running` is already there and stays; the path is a no-op status event.
local RESUME_PHASE = {
  running = "implement",
  stalled = "implement",
  verifying = "verify",
  reviewing = "review",
  merging = "merge",
  deploying = "deploy",
  failed = "implement",
}

local RESUME_PATH = {
  running = { "running" },
  stalled = { "running" },
  verifying = { "running" },
  reviewing = { "changes_requested", "running" },
  merging = { "failed", "running" },
  deploying = { "failed", "running" },
  failed = { "running" },
}

-- Used only when neither `opts.max_attempts` nor the recover module's defaults
-- are available, so the scheduler never loses its bound.
local DEFAULT_MAX_ATTEMPTS = 3

-- The state roots a live `tick` currently owns in this Lua state. Keyed by
-- root so two different projects never block each other, and claimed for the
-- whole apply path (load, stall marking, dispatch) so a second tick that starts
-- while the first is mid-dispatch cannot select and start the same tasks.
-- Released in a `pcall` finally, so a raising dispatch callback never wedges the
-- scheduler on a stale claim.
local active_drains = {}

-- Helpers -------------------------------------------------------------------

local function trim(s)
  return (tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_non_empty(s)
  return type(s) == "string" and trim(s) ~= ""
end

-- The recovery policy: injected through `opts.recover` so the scheduler stays
-- testable without loading the module. When it is not injected, load it once
-- and cache it; a missing module is not an error, only a fallback to the
-- failure fields the task already carries.
local cached_recover
local function recover_module(opts)
  if type(opts) == "table" and type(opts.recover) == "table" then
    return opts.recover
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

-- The attempt bound for one call: per-call opts, then the recover defaults.
local function max_attempts(opts)
  local value = tonumber(type(opts) == "table" and opts.max_attempts or nil)
  if value then
    return value
  end
  local rec = recover_module(opts)
  if rec and type(rec.DEFAULTS) == "table" then
    value = tonumber(rec.DEFAULTS.max_attempts)
    if value then
      return value
    end
  end
  return DEFAULT_MAX_ATTEMPTS
end

-- The clock for one call: an explicit `opts.now`, else the host clock.
local function clock(opts)
  local now = tonumber(type(opts) == "table" and opts.now or nil)
  if now then
    return now
  end
  return os.time()
end

-- A failure is due when it carries no deadline yet or its backoff has elapsed.
-- Kept apart from `retryable` so a dependent waits on a not-yet-due retry
-- ("retrying") instead of calling it blocked, while only a due retry starts.
local function failure_due(failure, now)
  local next_at = tonumber(failure.next_retry_at)
  if next_at == nil then
    return true
  end
  return now >= next_at
end

-- Is the task allowed to retry at all (ignoring the backoff clock)? The
-- unified policy decides: every cause but the terminal ones (`auth`,
-- `nothing_to_commit`) is retried while the attempt budget is not spent,
-- including the repairable ones (a red check, a conflict, an unknown, a review
-- escalation) whose retry re-runs the step that repairs them. Uses
-- `recover.policy` when the module is available so the policy has a single
-- authority, and falls back to the persisted failure fields otherwise.
--
-- A non-positive bound disables automatic retries outright: the caller that
-- runs the drain beside the runtime's `schedule_retry` passes `max_attempts = 0`
-- precisely so `retry_ready` selects nothing. The unified policy clamps its own
-- bound up to 1, so the zero must be honoured here, before the policy is asked,
-- or the documented "a zero bound makes retry_ready select nothing" would be
-- false and the drain would dispatch a task the runtime owns.
--
-- A `slot_wait` task is only an automatic-retry candidate when it carries a
-- genuine retry record (a counted attempt and a planned deadline). A human
-- relaunch parks the task with `slot_wait` too, but zeroes the attempt budget
-- and drops the deadline; treating that as an automatic retry would journal a
-- fake `automatic retry: attempt=0/0` line and re-reset a review budget that is
-- already fresh. Such a task still dispatches — through the plain `slot_wait`
-- candidate path, not through `retry_ready`.
local function retryable(task, opts)
  if type(task) ~= "table" or task.status ~= "failed" then
    return false
  end
  local failure = task.failure
  if type(failure) ~= "table" or next(failure) == nil then
    return false
  end
  local limit = max_attempts(opts)
  if limit <= 0 then
    return false
  end
  if task.slot_wait then
    local attempts = tonumber(failure.attempts) or 0
    if attempts < 1 or tonumber(failure.next_retry_at) == nil then
      -- A human relaunch, not a scheduled retry.
      return false
    end
  end
  local rec = recover_module(opts)
  if rec and type(rec.policy) == "function" then
    local decision = rec.policy(failure, { max_attempts = limit })
    if type(decision) ~= "table" or decision.action ~= "auto_retry" then
      return false
    end
    return true
  end
  if rec and type(rec.decide) == "function" then
    -- No variant flag: `decide` *is* the unified policy (single authority).
    local decision = rec.decide(failure, { max_attempts = limit })
    if type(decision) ~= "table" or decision.action ~= "auto_retry" then
      return false
    end
    return true
  end
  if failure.transient ~= true then
    -- Without the policy module the scheduler still retries the repairable
    -- causes: their record is non-transient by classification, and their retry
    -- re-runs the step that repairs them. Kept in step with `recover.REPAIRABLE`.
    local cause = tostring(failure.cause or "unknown")
    if cause ~= "conflict" and cause ~= "checks_failed" and cause ~= "unknown"
      and cause ~= "review_escalated" then
      return false
    end
  end
  local attempts = tonumber(failure.attempts) or 0
  return attempts < limit
end

-- Was this task parked by an automatic retry rather than by a human relaunch?
-- `schedule_retry` persists a counted attempt and a planned deadline beside the
-- wait; a human relaunch zeroes the attempts and drops the deadline (see
-- `retryable`). Keyed on that record alone, so it answers for a parked retry
-- even when the attempt bound is spent or the caller passes `max_attempts = 0`
-- — exactly the drain that starts a retry the runtime had to park.
local function parked_retry(task)
  if type(task) ~= "table" or not task.slot_wait then
    return false
  end
  local failure = task.failure
  if type(failure) ~= "table" then
    return false
  end
  local attempts = tonumber(failure.attempts) or 0
  return attempts >= 1 and tonumber(failure.next_retry_at) ~= nil
end

-- A failed task whose review loop escalated: a human relaunch grants it a
-- fresh review budget instead of retrying it automatically. recover owns the
-- detection, so the runtime and the pipeline agree on one definition.
local function is_review_escalation(task, opts)
  local rec = recover_module(opts)
  if not rec or type(rec.is_review_escalation) ~= "function" then
    return false
  end
  local ok, escalated = pcall(rec.is_review_escalation, task)
  return ok and escalated == true
end

-- What the reset writes, when there is one: the review field patch, the note
-- naming the old round and the granted budget. recover builds both, so the
-- pipeline and `metronome_retry` reset in exactly the same words.
local function review_reset(task, opts)
  local rec = recover_module(opts)
  if not rec or type(rec.review_budget_reset) ~= "function" then
    return nil
  end
  local ok, reset = pcall(rec.review_budget_reset, task)
  if ok and type(reset) == "table" then
    return reset
  end
  return nil
end

-- Grant the fresh budget: the field patch and the journal note land before the
-- task crosses to `running`, so no reader ever sees the relaunch without its
-- reset. Without the note the reset would be invisible in the journal.
local function apply_review_reset(state, root, entry)
  local reset = entry.review_reset
  if type(state.set_fields) ~= "function" then
    return nil, "state module is missing set_fields"
  end
  local stored, serr = state.set_fields(root, entry.id, { review = reset.review })
  if not stored then
    return nil, serr or "cannot reset the review round budget"
  end
  if type(state.append) == "function" then
    local appended, aerr = state.append(root, {
      kind = "note",
      task_id = entry.id,
      text = reset.note,
    })
    if not appended then
      return nil, aerr or "cannot journal the review round reset"
    end
  end
  return true
end

-- Start candidates -----------------------------------------------------------

-- The failed tasks that may start again now: transient, under the attempt
-- bound, and due. Sorted by id so a redraw is deterministic.
function M.retry_ready(tasks, opts)
  opts = type(opts) == "table" and opts or {}
  local now = clock(opts)
  local ready = {}
  for _, task in ipairs(M.collect(tasks)) do
    if retryable(task, opts) and failure_due(task.failure, now) then
      ready[#ready + 1] = task
    end
  end
  table.sort(ready, function(a, b)
    return a.id < b.id
  end)
  return ready
end

-- Normalise the projection to a list. state.tasks is a map; accept an array
-- too and drop anything that is not a task.
function M.collect(tasks)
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

-- Parse an ISO-8601 UTC timestamp to a Unix epoch. The host's `os.time`
-- interprets a table as local time, so the UTC offset is added back.
function M.parse_iso(s)
  local y, mo, d, h, mi, se = tostring(s or ""):match(
    "^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)Z$"
  )
  if not y then
    return nil
  end
  local fields = {
    year = tonumber(y),
    month = tonumber(mo),
    day = tonumber(d),
    hour = tonumber(h),
    min = tonumber(mi),
    sec = tonumber(se),
    isdst = false,
  }
  local offset = os.difftime(os.time(), os.time(os.date("!*t")))
  return os.time(fields) + offset
end

-- Dependencies --------------------------------------------------------------

-- Is every dependency of `task` done? Returns true, or false and a reason.
-- A missing dependency is not done: silently starting would run against a task
-- that was never created. A failed dependency is blocked only when it cannot
-- retry; while a transient retry is pending (or due) the dependent waits on it
-- like on any in-flight task, so a recoverable failure never condemns the
-- workflow downstream.
function M.dependencies_met(task, tasks, opts)
  if type(task) ~= "table" or type(task.depends_on) ~= "table" then
    return true
  end
  local by_id = {}
  for _, other in ipairs(M.collect(tasks)) do
    by_id[other.id] = other
  end
  for _, dep_id in ipairs(task.depends_on) do
    local dep = by_id[dep_id]
    if not dep then
      return false, "missing dependency: " .. tostring(dep_id)
    end
    if DEAD[dep.status] then
      if retryable(dep, opts) then
        return false, "waiting on " .. tostring(dep_id) .. " (retrying)"
      end
      return false, "blocked by " .. tostring(dep_id) .. " (" .. tostring(dep.status) .. ")"
    end
    if not DONE[dep.status] then
      return false, "waiting on " .. tostring(dep_id) .. " (" .. tostring(dep.status) .. ")"
    end
  end
  return true
end

-- Scheduling ----------------------------------------------------------------

-- The slot accounting every entry point shares. `tasks` is a projection (a
-- list or a map); `opts.max_parallel` is the cap, defaulting exactly like
-- `pick()` does. Returns `in_flight` (how many tasks hold a slot),
-- `max_parallel` (the cap, at least 1) and `free` (the remaining slots, never
-- negative).
--
-- A slot is held by the statuses `pick()` already refuses to overbook: the
-- active ones. `opts.exclude` names one task id left out of the count, so a
-- retry of a task that is still active is not charged twice against the same
-- budget.
function M.slots(tasks, opts)
  opts = type(opts) == "table" and opts or {}
  local max_parallel = tonumber(opts.max_parallel) or 2
  if max_parallel < 1 then
    max_parallel = 1
  end

  local exclude = opts.exclude
  local in_flight = 0
  for _, task in ipairs(M.collect(tasks)) do
    -- A `slot_wait` task is parked, not in flight, even when its original
    -- status is an active one (a task interrupted in `reviewing` keeps that
    -- status while it waits). Counting it would charge the same task twice and
    -- could starve the very slot it is waiting for.
    if ACTIVE[task.status] and not task.slot_wait
      and (exclude == nil or task.id ~= exclude) then
      in_flight = in_flight + 1
    end
  end

  local free = max_parallel - in_flight
  if free < 0 then
    free = 0
  end
  return in_flight, max_parallel, free
end

-- Pick the tasks to start from an already-filtered candidate list. `running`
-- is the tasks already in flight (a list or a map). Returns `started, skipped`;
-- every skipped task carries a reason, so the panel and the logs can say why it
-- waited. Shared by `schedule` (ready tasks) and `tick` (ready + retries).
local function pick(candidates, tasks, running, opts)
  opts = type(opts) == "table" and opts or {}
  local in_flight, max_parallel = M.slots(running, { max_parallel = opts.max_parallel })

  local selected = {}
  local skipped = {}

  -- Declared-file candidates are considered first so the runs-alone rule holds
  -- in both directions: an undeclared task is examined only once every task
  -- that names its blast radius had its chance to be selected.
  table.sort(candidates, function(a, b)
    local a_declared = type(a.files) == "table" and #a.files > 0
    local b_declared = type(b.files) == "table" and #b.files > 0
    if a_declared ~= b_declared then
      return a_declared
    end
    return a.id < b.id
  end)

  for _, task in ipairs(candidates) do
    local met, reason = M.dependencies_met(task, tasks, opts)
    if not met then
      skipped[#skipped + 1] = { id = task.id, reason = reason }
    elseif in_flight + #selected >= max_parallel then
      skipped[#skipped + 1] = {
        id = task.id,
        reason = M.WAIT_SLOT .. " (max_parallel reached)",
      }
    else
      local files = type(task.files) == "table" and task.files or {}
      -- A task that declares no files has an unknown blast radius: it could
      -- touch anything, so it runs alone. It still starts on an empty
      -- pipeline; naming a file in the intention buys the parallelism back.
      if #files == 0 and (in_flight + #selected > 0) then
        skipped[#skipped + 1] = {
          id = task.id,
          reason = "no declared files: runs alone (name a file to run it in parallel)",
        }
      else
        selected[#selected + 1] = task
      end
    end
  end

  return selected, skipped
end

-- Pick the `ready` tasks to start now. `running` is the tasks already in
-- flight (a list or a map). Returns `started, skipped`; every skipped task
-- carries a reason, so the panel and the logs can say why it waited.
function M.schedule(tasks, running, opts)
  opts = type(opts) == "table" and opts or {}
  local candidates = {}
  for _, task in ipairs(M.collect(tasks)) do
    if task.status == "ready" then
      candidates[#candidates + 1] = task
    end
  end
  return pick(candidates, tasks, running, opts)
end

-- Named reasons for every ready task the scheduler would not start right now.
-- `status` shows them so a ready task that never gets dispatched (a ghost
-- dependency, a full queue) is visible instead of silently waiting forever.
-- `running` is derived from the tasks themselves: every active status occupies
-- a slot, exactly as the caller of `schedule` would count it.
function M.ready_reasons(tasks, opts)
  opts = type(opts) == "table" and opts or {}
  local running = {}
  for _, task in ipairs(M.collect(tasks)) do
    if ACTIVE[task.status] then
      running[#running + 1] = task
    end
  end
  local _, skipped = M.schedule(tasks, running, { max_parallel = opts.max_parallel })
  table.sort(skipped, function(a, b)
    return a.id < b.id
  end)
  return skipped
end

-- Stall detection -----------------------------------------------------------

-- Active tasks whose last progress is older than `stall_minutes`. `now` is a
-- Unix epoch; `now_iso` is accepted for a caller holding a timestamp. The
-- result is sorted by id so a redraw is deterministic.
function M.stall(tasks, opts)
  opts = type(opts) == "table" and opts or {}
  local minutes = tonumber(opts.stall_minutes) or 20
  local now = tonumber(opts.now)
  if not now then
    now = M.parse_iso(opts.now_iso) or os.time()
  end
  local limit = minutes * 60

  local stale = {}
  for _, task in ipairs(M.collect(tasks)) do
    if ACTIVE[task.status] then
      local last_iso = type(task.stall) == "table" and task.stall.last_progress_at or nil
      last_iso = last_iso or task.updated_at or task.created_at
      local last = M.parse_iso(last_iso)
      if last and now - last > limit then
        stale[#stale + 1] = {
          id = task.id,
          status = task.status,
          idle_secs = now - last,
          last_progress_at = last_iso,
        }
      end
    end
  end
  table.sort(stale, function(a, b)
    return a.id < b.id
  end)
  return stale
end

-- Apply the stall verdict. `running` has a legal `stalled` edge, so it moves;
-- the other active statuses have none, so they are flagged suspect instead of
-- being forced through an illegal transition.
function M.mark_stalled(state, root, opts)
  opts = type(opts) == "table" and opts or {}
  if type(state) ~= "table" or type(state.load) ~= "function" then
    return nil, "state module is required"
  end
  if not is_non_empty(root) then
    return nil, "state root is required"
  end

  local loaded, err = state.load(root)
  if not loaded then
    return nil, err or "cannot load state"
  end

  local stale = M.stall(loaded.tasks, opts)
  if opts.apply == false then
    return stale
  end

  local applied = {}
  for _, item in ipairs(stale) do
    if item.status == "running" then
      local moved, merr = state.transition(root, item.id, "stalled")
      if moved then
        applied[#applied + 1] = item
      else
        applied[#applied + 1] = { id = item.id, error = merr }
      end
    else
      local updated, uerr = state.set_fields(root, item.id, {
        stall = { last_progress_at = item.last_progress_at, suspect = true },
      })
      if updated then
        applied[#applied + 1] = item
      else
        applied[#applied + 1] = { id = item.id, error = uerr }
      end
    end
  end
  return applied
end

-- Walk a task along `path`, re-reading the journal before *every* step so a
-- task another actor moved is never walked from a status it no longer holds.
-- This is the one compare-and-set implementation shared by `resume` and `tick`:
-- keeping them in sync by hand is how the two drift, and the read cost (one
-- projection read per step, 16 to ~48 in a full drain) is the price of not
-- dispatching a worktree twice.
--
-- `extra` is merged into every step's append; `last_extra` only into the final
-- one. `prepare(index, to)` runs after the compare-and-set and before the move,
-- which is where `resume` re-grants a review budget without touching a task it
-- has already lost.
--
-- Returns `true` plus the task as re-read after the final move, or `nil` plus a
-- detail table:
--   { kind = "unreadable", step = i, to = t }  projection could not be read
--   { kind = "moved", step = i, to = t, status = s } task is at another status
--   { kind = "refused", step = i, to = t, reason = r } transition refused
--   { kind = "prepare", step = i, to = t, reason = r } prepare() declined
-- `step = 1` means nothing was moved; a larger value means the earlier steps of
-- this walk landed in the journal (a partial move).
local function walk_with_cas(state, root, id, expected, path, extra, last_extra, prepare)
  local landed = nil
  for index, to in ipairs(path) do
    local current_state = state.load(root)
    local current = type(current_state) == "table"
      and type(current_state.tasks) == "table" and current_state.tasks[id] or nil
    if not current or not is_non_empty(current.status) then
      return nil, { kind = "unreadable", step = index, to = to }
    end
    if current.status ~= expected then
      return nil, { kind = "moved", step = index, to = to, status = current.status }
    end
    if index == 1 and type(prepare) == "function" then
      local prepared, perr = prepare(index, to)
      if not prepared then
        return nil, { kind = "prepare", step = index, to = to, reason = perr }
      end
    end
    local step_extra = {}
    for key, value in pairs(extra or {}) do
      step_extra[key] = value
    end
    if index == #path then
      for key, value in pairs(last_extra or {}) do
        step_extra[key] = value
      end
    end
    local transitioned, merr = state.transition(root, id, to, step_extra)
    if not transitioned then
      return nil, { kind = "refused", step = index, to = to, reason = merr }
    end
    landed = transitioned
    expected = to
  end
  return true, landed
end

-- Resume after reload -------------------------------------------------------

-- Find the tasks a reload interrupted and, unless `apply = false`, walk each
-- back to `running` through legal transitions. `dispatch` is called for every
-- resumed task with `(task, phase)` — only for the entries actually applied.
-- Each step is a compare-and-set: the status is re-read just before the move,
-- so a task another actor already restarted is left untouched and reported as
-- skipped instead of being dispatched a second time.
function M.resume(state, root, opts)
  opts = type(opts) == "table" and opts or {}
  if type(state) ~= "table" or type(state.load) ~= "function" then
    return nil, "state module is required"
  end
  if not is_non_empty(root) then
    return nil, "state root is required"
  end

  local loaded, err = state.load(root)
  if not loaded then
    return nil, err or "cannot load state"
  end

  local entries = {}
  for _, task in ipairs(M.collect(loaded.tasks)) do
    local phase = RESUME_PHASE[task.status]
    -- A failed task is resumed only when it is actually retryable: a red
    -- permanent failure (auth, checks red, budget exhausted) stays failed until
    -- a human acts, so a reload does not loop it forever. A review escalation is
    -- the exception: it is not retried automatically, but a `/reload` relaunch
    -- is exactly the human act that grants it a fresh review budget.
    if phase and (task.status ~= "failed" or retryable(task, opts) or is_review_escalation(task, opts)) then
      if task.status == "failed" and type(task.failure) == "table" and is_non_empty(task.failure.phase) then
        phase = task.failure.phase
      end
      entries[#entries + 1] = {
        id = task.id,
        from = task.status,
        phase = phase,
        path = RESUME_PATH[task.status],
        task = task,
        review_reset = task.status == "failed" and review_reset(task, opts) or nil,
      }
    end
  end

  local stamp = opts.now_iso
  if not is_non_empty(stamp) then
    stamp = os.date("!%Y-%m-%dT%H:%M:%SZ")
  end

  local errors = {}
  local skipped = {}
  if opts.apply ~= false then
    for _, entry in ipairs(entries) do
      -- Compare-and-set: the entry comes from a projection read once, before
      -- the loop. Another actor (a late review verdict, a second resume, a
      -- repair in flight) may have moved the task since. `walk_with_cas`
      -- re-reads the status right before *every* step and refuses to walk a
      -- path from a status the task no longer holds: two pilots on one task is
      -- the bug this guards against, and a stale walk would dispatch a task
      -- already restarted.
      --
      -- A review-escalated task gets its round budget back in the same gesture
      -- as the move back to `running`, before it crosses over: the first
      -- review of the relaunch must be round 1, not round max+1 with no review.
      -- It lands *after* the compare-and-set, so only the task this pilot still
      -- owns is mutated; a task another actor took over is skipped untouched,
      -- with no misleading reset note in the journal.
      local prepare = nil
      if entry.review_reset then
        prepare = function()
          local applied, aerr = apply_review_reset(state, root, entry)
          return applied, aerr
        end
      end
      local moved, detail = walk_with_cas(
        state, root, entry.id, entry.from, entry.path,
        { phase = entry.phase }, nil, prepare
      )
      if not moved then
        if detail.kind == "unreadable" then
          -- Not a sequencing defect: the journal could not be read, so this
          -- pilot simply cannot prove it still owns the task. Like the `moved`
          -- case below, it is reported once in `skipped` and nowhere else —
          -- mirroring the two would surface the same unreadable projection in
          -- both `errors` and `skipped` for a move that was never attempted.
          entry.reason = string.format("status unreadable before %s at %s", detail.to, stamp)
        elseif detail.kind == "moved" then
          entry.reason = string.format("status already moved to %s at %s", detail.status, stamp)
        elseif detail.kind == "prepare" then
          entry.reason = detail.reason
          errors[#errors + 1] = { id = entry.id, skipped = true, reason = detail.reason }
        else
          -- A refused transition is a sequencing defect, not a fault of the
          -- task: record it and keep resuming the other entries. Nothing here
          -- is fatal to the run, and an "illegal transition" never escapes as
          -- the resume's own error.
          entry.reason = detail.reason
          errors[#errors + 1] = { id = entry.id, skipped = true, reason = detail.reason }
        end
      end
      entry.applied = moved and true or false
      if not moved then
        entry.skipped = true
        skipped[#skipped + 1] = { id = entry.id, skipped = true, reason = entry.reason }
      elseif type(opts.dispatch) == "function" then
        local current = state.load(root)
        local task = current and current.tasks and current.tasks[entry.id] or entry.task
        pcall(opts.dispatch, task, entry.phase)
      end
    end
  end

  return { resumed = entries, errors = errors, skipped = skipped }
end

-- One scheduling tick -------------------------------------------------------

-- Journal one task-scoped note, never raising: an incident (a crashed tick, a
-- stranded dispatch) and an automatic retry must leave a trace an external
-- verifier can find, and a journal that cannot take the note must not turn the
-- incident into a second one.
--
-- The note is scoped to the task it describes. A `note` is a task-scoped event
-- in the journal (`schemas/event.schema.json`), so it must carry a `task_id`:
-- an unscoped note would be rejected by the schema and dropped by
-- `state.replay`, which is exactly the silent gap the trace exists to close.
-- When no task is known yet (the crash happened while loading the projection)
-- there is nothing to scope the note to: the incident is reported by the
-- returned result and the runtime log instead of writing a schema-invalid line.
local function journal_note(state, root, text, task_id)
  if type(state) ~= "table" or type(state.append) ~= "function" then
    return false
  end
  if not is_non_empty(task_id) then
    return false
  end
  -- `state.append` signals a refused append by returning `nil, err` without
  -- raising: the pcall status alone would report a refused note as journaled.
  -- The returned state is the proof the note was written.
  local ok, appended = pcall(state.append, root, {
    kind = "note",
    task_id = task_id,
    text = text,
  })
  return (ok and appended ~= nil and appended ~= false) and true or false
end

-- The one machine-readable line an automatic retry appends to the journal
-- (`automatic retry: cause=<cause> attempt=<n>/<max> delay=<d>s phase=<p>`).
-- Its shape is the one the runtime's scheduled retry writes, so an external
-- verifier reads the same fields whether the retry went through the drain
-- (`pipeline.tick`) or through the runtime job. The delay is the backoff the
-- policy planned for that attempt (`next_retry_at - at`), falling back to the
-- policy's own backoff when the record predates the deadline.
local function retry_note_text(task, phase, opts)
  local failure = type(task) == "table" and type(task.failure) == "table" and task.failure or {}
  local cause = tostring(is_non_empty(failure.cause) and failure.cause or "unknown")
  local attempt = tonumber(failure.attempts) or 1
  local at = tonumber(failure.at)
  local next_at = tonumber(failure.next_retry_at)
  local delay
  if at ~= nil and next_at ~= nil then
    delay = math.floor(next_at - at)
  end
  if delay == nil or delay < 0 then
    local rec = recover_module(opts)
    delay = 0
    if rec and type(rec.backoff_secs) == "function" then
      local ok, planned = pcall(rec.backoff_secs, attempt, opts)
      if ok then
        delay = math.max(0, math.floor(tonumber(planned) or 0))
      end
    end
  end
  return string.format("automatic retry: cause=%s attempt=%d/%d delay=%ds phase=%s",
    cause, attempt, max_attempts(opts), delay, tostring(phase))
end

-- The body of one tick. Split from `M.tick` so the scheduler entry point can
-- wrap it: a step that raises must never escape into the loop.
local function tick_once(opts)
  opts = type(opts) == "table" and opts or {}
  local state = opts.state
  local root = opts.root

  local loaded, err = state.load(root)
  if not loaded then
    return { ok = false, error = err or "cannot load state" }
  end

  local stalled = {}
  if opts.stall ~= false then
    local applied, serr = M.mark_stalled(state, root, {
      now = opts.now,
      now_iso = opts.now_iso,
      stall_minutes = opts.stall_minutes,
      apply = opts.apply,
    })
    if not applied then
      return { ok = false, error = serr }
    end
    stalled = applied
    if opts.apply ~= false then
      loaded = state.load(root) or loaded
    end
  end

  local running = {}
  for _, task in ipairs(M.collect(loaded.tasks)) do
    if ACTIVE[task.status] then
      running[#running + 1] = task
    end
  end

  local schedule_opts = {
    max_parallel = opts.max_parallel,
    now = opts.now,
    max_attempts = opts.max_attempts,
    recover = opts.recover,
  }

  -- A failed but retryable task is a start candidate exactly like a ready one.
  -- Both compete for the same max_parallel budget and obey the same runs-alone
  -- rule, so a retry never wedges the drain.
  --
  -- A task carrying `slot_wait = true` is a candidate whatever its status: a
  -- retry keeps the task's original status (`failed`, `stalled`, ...) and a
  -- resume keeps the phase it was interrupted in (`reviewing`, `merging`, ...).
  -- The field is what marks it parked, so it must be picked here — and nowhere
  -- else — once a slot is free.
  local retries = M.retry_ready(loaded.tasks, schedule_opts)
  -- A retry is a retry whatever its parking flag: a due automatic retry that
  -- the runtime had to park for want of a slot keeps `slot_wait = true`, and
  -- the drain starting it must still grant its remedy (the review budget
  -- reset) and resume in the phase the failure named. Its retry trace was
  -- already journaled by `schedule_retry` when it was scheduled. The flag only
  -- decides *where* the candidate enters the list below.
  local retry_ids = {}
  for _, task in ipairs(retries) do
    retry_ids[task.id] = true
  end
  local candidates = {}
  for _, task in ipairs(M.collect(loaded.tasks)) do
    if task.slot_wait and not NO_DISPATCH[task.status] then
      candidates[#candidates + 1] = task
    elseif task.status == "ready" then
      candidates[#candidates + 1] = task
    end
  end
  for _, task in ipairs(retries) do
    -- A parked retry is already a candidate through the branch above; adding
    -- it twice would let one task take two slots in the same tick.
    if not task.slot_wait then
      candidates[#candidates + 1] = task
    end
  end

  local started, skipped = pick(candidates, loaded.tasks, running, schedule_opts)

  -- `started` is the contract callers read as "this drain dispatched it": the
  -- runtime breaks its drain loop on an empty `started`, and the e2e drivers
  -- take `started[1].id` as the task to drive. A task the compare-and-set lost,
  -- or whose transition was refused, must therefore be *removed* from it — it
  -- is reported in `skipped` (and, when another drain took it, in `lost`), never
  -- counted as started. Leaving it in would hand the caller a phantom dispatch
  -- and make the drain re-tick on a start that never happened.
  local lost = {}
  if opts.apply ~= false then
    local dispatched = {}
    for _, task in ipairs(started) do
      -- Remember the task in flight so a raise below can be journaled on its
      -- scope (a `note` needs a `task_id`); `M.tick` reads this on a crash.
      if type(opts._trace) == "table" then
        opts._trace.task_id = task.id
      end
      -- A review escalation retried by the tick is granted the same fresh
      -- review round budget the runtime's scheduled retry grants: without the
      -- reset the new attempt would escalate again on its very first round.
      -- A refused grant is not fatal — the bounded retry still escalates, so
      -- the task can never loop — and the transition below carries on.
      --
      -- The condition cannot key on `retry_ids` alone: a retry the runtime had
      -- to park for want of a slot is started by the drain, which runs with
      -- `max_attempts = 0`, so `retry_ready` names nothing and `retry_ids` is
      -- empty. The parking record is the authority there — `schedule_retry`
      -- parks *before* granting the remedy, so the reset must still land when
      -- the drain resumes the parked task, or the resumed attempt spends an
      -- already-spent budget and re-escalates without performing a review.
      local retried = retry_ids[task.id] or parked_retry(task)
      if retried and type(task.failure) == "table"
        and task.failure.cause == "review_escalated" then
        local reset = review_reset(task, opts)
        if reset then
          apply_review_reset(state, root, { id = task.id, review_reset = reset })
        end
      end
      local phase = "implement"
      if retried and type(task.failure) == "table" and is_non_empty(task.failure.phase) then
        phase = task.failure.phase
      elseif task.slot_wait and is_non_empty(task.phase) then
        phase = task.phase
      end
      -- A waiting task is walked back to `running` through the same legal path
      -- a resume uses: `reviewing` and `merging` have no direct edge to
      -- `running`, and forcing one would be the illegal transition the resume
      -- guard exists to prevent. The slot is claimed by the final move, and the
      -- wait is cleared in that same append.
      local path = { "running" }
      if task.slot_wait and task.status ~= "ready" then
        path = RESUME_PATH[task.status] or path
      end
      local last_extra = nil
      if task.slot_wait then
        last_extra = { fields = { slot_wait = false } }
      end
      -- Compare-and-set, exactly like `resume` (shared through `walk_with_cas`):
      -- the candidate list comes from a projection read once, before the loop.
      -- A second drain holding the same read may have moved the task since —
      -- and `running -> running` is a legal no-op, so the transition alone would
      -- not refuse it. Without this re-read the loser dispatches the same
      -- worktree a second time, doubling the load on a task the cap already
      -- counted once. Re-read before *every* step, so a walk (merging -> failed
      -- -> running) is not overtaken midway.
      local moved, outcome = walk_with_cas(
        state, root, task.id, task.status, path,
        { phase = phase }, last_extra, nil
      )
      if moved then
        -- `outcome` is the task as re-read after its final move: `started` and
        -- the dispatch callback both see the status this drain actually put in
        -- the journal (`running`, `slot_wait` cleared), not the stale candidate.
        local fresh = outcome or task
        dispatched[#dispatched + 1] = fresh
        -- The retry really started: leave the machine-readable trace an
        -- external verifier reads to prove a failed task was retried instead
        -- of inferring it from a silent gap. Journaled after the move, so a
        -- note never announces a retry the state refused. A parked retry was
        -- also announced when it was scheduled; this second note marks the
        -- moment it actually entered the pipeline, with the same fields.
        --
        -- Scope: the runtime's own drain is *not* this note's driver. It calls
        -- `M.tick` with `max_attempts = 0` because `schedule_retry` owns the
        -- automatic retries there, so `retry_ready` selects nothing and the
        -- production trace for a runtime retry is the `automatic retry:` note
        -- `schedule_retry` writes (same fields). This branch is the trace for a
        -- caller that runs the drain as the sole dispatch authority (a host
        -- without the runtime's scheduler job, the recover-policy tests), where
        -- `retry_ready` is what re-dispatches the failed task. Both paths share
        -- `slot_wait` admission and `retry_note_text`, so the contract (task id,
        -- typed cause, attempt, delay) is identical whichever wrote it.
        if retry_ids[task.id] then
          local text = retry_note_text(task, phase, schedule_opts)
          journal_note(state, root, text, task.id)
        end
        if type(opts.dispatch) == "function" then
          local called, derr = pcall(opts.dispatch, fresh, phase)
          if not called then
            -- A raising dispatch leaves a task `running` with no worker: that
            -- is the orphaned in-flight incident this scheduler must make
            -- visible. The tick still succeeds (the next one, or the stall
            -- detector, picks the task up) and the incident is journaled on
            -- the task's scope.
            local text = string.format(
              "dispatch of task %s failed after the move to %s: %s",
              tostring(task.id), tostring(phase), tostring(derr))
            journal_note(state, root, text, task.id)
            skipped[#skipped + 1] = { id = task.id, reason = text, dispatch_failed = true }
          end
        end
      else
        local detail = outcome
        local entry = { id = task.id }
        if detail.kind == "unreadable" then
          -- Not a lost dispatch: nobody necessarily touched the task, the
          -- journal simply could not be read. Say so, and let the next tick
          -- retry it.
          entry.reason = string.format("%s for %s", M.UNREADABLE_STATUS, task.id)
        elseif detail.kind == "moved" then
          local reason = string.format("%s (status already %s)", M.LOST_DISPATCH, detail.status)
          if detail.step > 1 then
            -- Earlier steps of *this* walk landed in the journal, so the task is
            -- parked mid-path by this tick. Blaming "another drain" for the
            -- whole dispatch would be inaccurate.
            reason = string.format(
              "%s (status already %s after %d step%s moved by this tick, no dispatch)",
              M.DISPATCH_OVERTAKEN, detail.status, detail.step - 1,
              detail.step - 1 == 1 and "" or "s"
            )
          end
          entry.reason = reason
          -- A clean loss (nothing moved) is a lost dispatch; a task this tick
          -- already stepped is reported as overtaken, not as lost.
          entry.lost = detail.step == 1
        else
          -- A task that cannot move is reported, never fatal: the tick succeeded
          -- and the next one can try again. But when earlier steps of *this*
          -- walk already landed, the journal has been mutated by this tick and
          -- the task is parked mid-path: say so, exactly like the `moved` branch
          -- above, instead of letting the raw transition error read as a plain
          -- refusal that left the task untouched.
          local reason = detail.reason
            or string.format("cannot move %s to %s", task.id, tostring(detail.to))
          if (detail.step or 1) > 1 then
            reason = string.format(
              "%s (%s after %d step%s moved by this tick, no dispatch)",
              M.DISPATCH_OVERTAKEN, reason, detail.step - 1,
              detail.step - 1 == 1 and "" or "s"
            )
          end
          entry.reason = reason
        end
        if entry.lost then
          lost[#lost + 1] = entry
        end
        skipped[#skipped + 1] = entry
      end
    end
    started = dispatched
  end

  return {
    ok = true,
    started = started,
    skipped = skipped,
    lost = lost,
    stalled = stalled,
    retrying = retries,
    running = running,
  }
end

-- Public tick: validate, then serialise live ticks on one state root ---------
--
-- The compare-and-set inside `tick_once` reads the journal right before every
-- step, but `state.transition` validates only the legality of the move: a
-- same-status move is legal, so two ticks that both read `ready` between one
-- read and its append can still both walk the task. The journal offers no
-- cross-process atomic compare-and-set (no flock, `fs.write` is not an exclusive
-- create), so overlapping ticks inside this Lua state are serialised here
-- instead. The first live tick claims the root for its whole apply path; a
-- second live tick on the same root starts nothing and reports `DRAIN_BUSY`,
-- which is exactly the "never one dispatch too many" bound the slot cap relies
-- on when a re-drain or an async overlap races the current drain.
--
-- A dry tick (`apply = false`) mutates nothing and is not serialised: a status
-- view may run while a drain is in flight.
--
-- A tick is the loop's heartbeat: nothing a step raises may escape it. A raise
-- is caught, journaled as a note on the task in flight (so an external verifier
-- sees the scheduler hit an incident instead of guessing from a silent stop)
-- and returned as a failed result — the loop reads `ok = false`, logs it and
-- runs the next tick. The tasks are untouched: an exception is a defect of the
-- step, never a verdict on the work in flight, so no task is failed for it.
function M.tick(opts)
  opts = type(opts) == "table" and opts or {}
  local state = opts.state
  local root = opts.root
  if type(state) ~= "table" or type(state.load) ~= "function" then
    return { ok = false, error = "state module is required" }
  end
  if not is_non_empty(root) then
    return { ok = false, error = "state root is required" }
  end

  local live = opts.apply ~= false
  if live then
    if active_drains[root] then
      return {
        ok = true,
        started = {},
        skipped = { { busy = true, reason = M.DRAIN_BUSY } },
        lost = {},
        stalled = {},
        retrying = {},
        running = {},
      }
    end
    active_drains[root] = true
  end

  -- A private trace the body fills as it walks the tasks: it is how a raise
  -- knows which task to scope the incident note to. The caller's table is
  -- copied, never mutated.
  local trace = {}
  local call = {}
  for key, value in pairs(opts) do
    call[key] = value
  end
  call._trace = trace

  local ok, result = pcall(tick_once, call)
  if live then
    active_drains[root] = nil
  end

  if ok and type(result) == "table" then
    return result
  end
  local message
  if ok then
    message = "the tick returned no result"
  else
    message = tostring(result)
  end
  local text = "scheduler tick crashed: " .. message
  local journaled = journal_note(opts.state, opts.root, text, trace.task_id)
  return {
    ok = false,
    error = text,
    caught = true,
    journaled = journaled,
    task_id = trace.task_id,
    started = {},
    skipped = {},
    stalled = {},
    retrying = {},
    running = {},
  }
end

-- The production entry point: a tick that applies its decisions.
function M.run(opts)
  opts = type(opts) == "table" and opts or {}
  local copy = {}
  for key, value in pairs(opts) do
    copy[key] = value
  end
  copy.apply = true
  return M.tick(copy)
end

return M
