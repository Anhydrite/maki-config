-- Run one agent turn and record everything about it.
--
-- The runner owns the parts of a run that must be identical for every role:
-- opening the session, retrying what is worth retrying, writing a durable run
-- directory, and capturing cost and tokens. It deliberately does not decide
-- what a role does — that is the pipeline's job.
--
-- Two seams make it testable without spending a token:
--   * `opts.open_session` defaults to maki.agent.session and can be replaced.
--   * `opts.clock` defaults to os.time and can be replaced.
-- Everything else is real: the run directory, the retry policy, the cost
-- arithmetic.

local M = {}

local fs = maki.fs
local json = maki.json

-- Errors that mean "a human or the host stopped this". Retrying them would
-- fight the person who pressed Esc, so they end the run immediately.
local NOT_RETRYABLE = {
  ["cancelled"] = true,
  ["stopped by user"] = true,
  ["stopped by parent agent"] = true,
  ["session closed"] = true,
}

function M.classify_error(err)
  if not err then
    return "none"
  end
  local text = tostring(err):lower()
  for needle in pairs(NOT_RETRYABLE) do
    if text:find(needle, 1, true) then
      return "fatal"
    end
  end
  return "retryable"
end

-- A run directory is the evidence for one attempt: the prompt that was sent,
-- the answer that came back, and the metadata that ties them together.
function M.run_dir(state_root, task_id, phase, attempt)
  return fs.joinpath(state_root, "runs", task_id, phase, tostring(attempt))
end

local function write_attempt(dir, prompt, meta)
  fs.mkdir(dir, { parents = true })
  fs.write(fs.joinpath(dir, "prompt.txt"), prompt or "")
  fs.write(fs.joinpath(dir, "meta.json"), json.encode(meta))
end

local function write_result(dir, result)
  fs.write(fs.joinpath(dir, "result.json"), json.encode(result))
end

-- Run one role turn.
--
-- opts:
--   role, task_id, phase, prompt, system, model_spec, thinking, tools
--   state_root        where runs/ lives
--   max_attempts      default 3
--   deadline_secs     optional; a run slower than this is marked timed_out
--   open_session      injectable, defaults to maki.agent.session
--   clock             injectable, defaults to os.time
--
-- Returns a result table, never raises:
--   { ok, text, error, attempts, cost, input_tokens, output_tokens,
--     duration_ms, run_dir, timed_out, fatal }
-- Resolve the role's tool set into the definitions array
-- `maki.agent.session` expects. A config whitelist is a list of names, not
-- definitions: asking the host for those names is the only way to get tools a
-- subagent can actually call. Without this, the implementer opened a session
-- with no tools and answered with a plan instead of writing the file.
local function default_tools(ctx, tools)
  if type(tools) == "table" and type(tools[1]) == "table" then
    return tools
  end
  if not (maki.agent and type(maki.agent.tools) == "function") then
    return tools
  end
  local req = { audience = "general_sub" }
  if type(tools) == "table" and #tools > 0 then
    req.only = tools
  end
  local ok, defs
  if type(ctx) == "table" and type(ctx.session) == "string" then
    -- A background ctx is `{ session = sid }`. Without a LuaCtx, the tool
    -- resolver takes ONE table carrying the session id; passing it as a
    -- separate ctx would fail and leave the role with no tools at all.
    req.session = ctx.session
    ok, defs = pcall(maki.agent.tools, req)
  else
    ok, defs = pcall(maki.agent.tools, ctx, req)
  end
  if ok and defs then
    return defs
  end
  return tools
end

M._default_tools = default_tools

-- Process hygiene -----------------------------------------------------------
--
-- A run is not over when the model stops: the session must be closed and no
-- child it started may outlive the run. Both halves are injectable, so the
-- policy is testable without maki -- no real session, no real process table:
--
--   * `session` / `sessions` are closed, each with pcall (a `close` that raises
--     is reported, never propagated);
--   * `scan(opts)` returns the survivors found after the session was closed.
--     `runner.run` defaults to `M.scan_session_jobs`, which names what maki
--     still reports for the sessions this run owned: their jobs when a row
--     carries their id, and the sessions themselves through the agent registry
--     (`maki.agent.list`), whose entries carry exactly the id `Session:id()`
--     returns.
--
-- Both the ids and the session values are read without assuming a Lua type: a
-- real `maki.agent.session()` is a `lua_class` USERDATA, not a table, and a
-- `type(session) == "table"` guard would silently skip every real session and
-- leave the whole scan empty -- the 16-way leak this scan exists to catch.
--
-- The scan is scoped by ownership, never by the ctx: only an id the RUN's own
-- sessions report is scanned, never the one its ctx names, because in the
-- pipeline every task shares that id (`runtime.lua`'s `background_ctx` reuses
-- the orchestrator's session and every role request forwards it unchanged).
-- The chat id is used for one thing only -- seeding the agent listing -- and
-- every row is still matched on an id this run owns, so a sibling task's
-- session or job is never named, let alone stopped, and a clean 16-way run
-- stays green.
--
-- Returns `{ ok, closed, survivors }` where every survivor is named by pid,
-- command and task, plus the class that found it (`kind`).

local function close_session(session)
  if session == nil then
    return true
  end
  local ok_get, close = pcall(function()
    return session.close
  end)
  if not ok_get or type(close) ~= "function" then
    return true
  end
  local ok, err = pcall(close, session)
  if ok then
    return true
  end
  return nil, err
end

local function no_survivors()
  return {}
end

-- Still running, whatever shape the row takes: maki documents `status` as
-- "running" or "exited", and a hand-made row in a test may only carry
-- `running`/`exited`.
local function is_running(row)
  if type(row) ~= "table" then
    return false
  end
  if row.status ~= nil then
    return row.status == "running"
  end
  if row.running ~= nil then
    return row.running == true
  end
  if row.exited ~= nil then
    return row.exited == false
  end
  return false
end

-- The session ids that belong to THIS run: only the ones an opened session
-- reports (`id()` or an `id` field), never `opts.ctx.session`.
--
-- In the parallel pipeline `ctx.session` is shared by every task: `background_ctx`
-- reuses the orchestrator's session id and every role request forwards it
-- unchanged (`ctx = opts.ctx` in implement/review/qualify, `ctx = request.ctx
-- or opts.ctx` in the real_runner). A scan scoped to it would `joblist` the
-- jobs of every sibling task and `jobstop` the ones still running, so one task
-- finishing would stop another's work and turn a green 16-way run red. Only
-- the ids the sessions this run opened report are attributable; when they are
-- empty (a session that cannot report an id, or one opened on the shared ctx
-- id) the scan reports nothing rather than guessing. A bare global process
-- scan would be worse still.
--
-- `id` is a `lua_class` method (`fn id(_lua, this)`), so it is called BOUND to
-- its session: an unbound call raises on the first `self.` access and the pcall
-- that guards it would swallow the error, leaving the run with no id at all and
-- the survivor scan permanently empty.
--
-- The session itself is never type-checked. `maki.agent.session()` hands back a
-- `maki.agent.Session` USERDATA (`lua.create_userdata(LuaSession ...)` in
-- agent.rs), so `type(session)` is `"userdata"` and a table-only guard would
-- read no id from a real session at all: the scan would return an empty list
-- for every 16-way run and report orphans it never looked for. Every member is
-- therefore probed through pcall, which accepts a table and a userdata alike
-- and answers nil for a member the object does not have.
local function member(obj, key)
  local ok, value = pcall(function()
    return obj[key]
  end)
  if not ok then
    return nil
  end
  return value
end

-- The chat session ids the ctx names, as a set. In the pipeline every task
-- shares them (`background_ctx` reuses the orchestrator's session and every
-- role request forwards it unchanged), so they are never attributable to one
-- run -- but they are what `maki.agent.list` takes to enumerate the agents
-- opened on that chat.
local function shared_session_ids(ctx)
  local ids = {}
  if type(ctx) ~= "table" then
    return ids
  end
  for _, key in ipairs({ "session", "session_id" }) do
    local value = ctx[key]
    if type(value) == "number" then
      value = tostring(value)
    end
    if type(value) == "string" and value ~= "" then
      ids[value] = true
    end
  end
  return ids
end

-- One chat session id, for a host call that takes a single one.
local function one_session_id(ctx)
  for id in pairs(shared_session_ids(ctx)) do
    return id
  end
  return nil
end

local function owned_session_ids(ctx, sessions)
  -- The ctx id is shared by every task of the pipeline: an opened session that
  -- reports it back does not make its jobs attributable to this run.
  local shared = shared_session_ids(ctx)

  local ids, seen = {}, {}
  local function add(value, owner)
    local id = value
    if type(id) == "function" then
      local ok, got = pcall(id, owner)
      id = ok and got or nil
    end
    if type(id) == "table" then
      id = id.id
    end
    if type(id) == "number" then
      id = tostring(id)
    end
    if type(id) == "string" and id ~= "" and not seen[id] and not shared[id] then
      seen[id] = true
      ids[#ids + 1] = id
    end
  end

  for i = 1, #(sessions or {}) do
    local session = sessions[i]
    if session ~= nil then
      add(member(session, "id"), session)
      add(member(session, "session_id"), session)
    end
  end
  return ids
end

-- The session a job row belongs to, normalised to a string like the ids
-- `owned_session_ids` returns. A plugin/task job carries no `MakiId`, and
-- `maki.fn.joblist` parses its argument as one, so the row's `session` field is
-- the only handle that ties a job back to the session that started it.
local function row_session(row)
  local session = type(row) == "table" and row.session or nil
  if type(session) == "table" then
    session = session.id or session.session or session.session_id
  end
  if type(session) == "number" then
    session = tostring(session)
  end
  return type(session) == "string" and session or nil
end


-- Default survivor scan: the jobs of this run's own session that are still
-- running once it is closed. Each one is named (pid, command, task) before it
-- is stopped, so the report survives the kill, and `run` fails: a job alive
-- after its session closed is exactly the orphan that sixteen parallel tasks
-- would otherwise multiply.
--
-- `opts.joblist` / `opts.jobstop` are injectable, so the policy is testable
-- without maki. A host without `joblist` reports nothing rather than guessing:
-- an unscoped process scan would name another task's child.
--
-- Two listing shapes are supported, because the real one is the second:
-- `joblist(sid)` when the host can address a session's jobs by id, and
-- `joblist()` with the rows filtered by their `session` field. A `MakiId` is
-- what `joblist` parses, and a plugin/task job never carries one, so the by-id
-- shape cannot be trusted to be either complete or scoped: it typically yields
-- an empty table (the session owns no plugin job) rather than `nil, err`, and a
-- host that ignores the argument would return sibling rows. The by-id shape is
-- therefore never authoritative -- the session-field match runs whenever the
-- by-id listing found no running job -- and any row that names a session is
-- only stopped when that session is one this run owns.
--
-- The scan is strictly scoped to `opts.session_ids`, the ids the run itself can
-- attribute to itself. There is deliberately no fallback to
-- `maki.session.current()`: a foreground run whose opened session does not
-- report an id would otherwise scan whatever session happens to be current --
-- the orchestrator's, or a sibling consumer's -- and `jobstop` every running
-- job found there, failing a clean run and stopping unrelated background work.
-- For the same reason an id shared by the whole parallel pipeline (the ctx's
-- `session`) must never be passed here: `owned_session_ids` only yields the
-- ids the sessions this run opened report.
--
-- The job rows are not the only thing that can outlive a run, and on the real
-- host they are not even the useful one: `maki.fn.joblist` documents that
-- "plugin and task jobs carry no session, so a filter never matches them", and
-- metronome's checks are task-scoped, so a real run's job rows carry no id this
-- run could own. The ID a session reports (`Session:id()`, documented as "the
-- task id of this session ... in `maki.task.list()`") is exactly the `id` of a
-- `maki.agent.list` entry, and closing a session removes that entry
-- (`SessionCancellation::close` -> `registry.remove`). The agent registry is
-- therefore the source that actually describes a real run, and it is consulted
-- with `opts.chat_session`: the listing is shared with every sibling task, the
-- match is not -- a row is reported only when its id is one this run owns.
function M.scan_session_jobs(opts)
  opts = type(opts) == "table" and opts or {}
  local list = {}
  local joblist = opts.joblist
  if type(joblist) ~= "function" then
    joblist = maki and maki.fn and maki.fn.joblist or nil
  end
  if type(joblist) ~= "function" then
    return list
  end

  local stop = opts.jobstop
  if type(stop) ~= "function" then
    stop = maki and maki.fn and maki.fn.jobstop or nil
  end

  local ids = opts.session_ids or {}
  if #ids == 0 then
    -- Nothing this run owns: scanning a session it does not own would blame a
    -- sibling for its jobs. Reporting nothing is the only safe answer.
    return list
  end

  local owned = {}
  for i = 1, #ids do
    owned[ids[i]] = true
  end

  local seen = {}
  -- Absorb the running rows that belong to this run, returning how many it
  -- claimed. `scoped` is true only for a listing the host produced for an owned
  -- session id: only then may a row with no `session` field be attributed to
  -- the run. A row that names a session is ALWAYS checked against `owned`, so a
  -- host whose by-id listing is not actually scoped to the id it was given can
  -- never make this run name -- let alone `jobstop` -- a sibling's job.
  local function absorb(jobs, scoped)
    local running = 0
    for _, row in ipairs(jobs) do
      local id = type(row) == "table" and row.id or nil
      if id ~= nil and not seen[id] and is_running(row) then
        local session = row_session(row)
        local mine
        if session ~= nil then
          mine = owned[session] == true
        else
          mine = scoped == true
        end
        if mine then
          seen[id] = true
          running = running + 1
          list[#list + 1] = {
            kind = "job",
            pid = tonumber(row.pid),
            command = row.command or row.name or ("job " .. tostring(id)),
            task = row.task or opts.task_id,
          }
          -- Name first, stop after: the report must not depend on the kill.
          if type(stop) == "function" then
            pcall(stop, id)
          end
        end
      end
    end
    return running
  end

  -- First shape: the host lists a session's jobs by id. A plugin/task job never
  -- carries the `MakiId` that `joblist` parses its argument as, though, so on
  -- the real API this path usually returns an EMPTY table -- which is why an
  -- empty (or all-foreign) answer must not be read as "no survivor".
  local running_by_id = 0
  for i = 1, #ids do
    local ok, jobs = pcall(joblist, ids[i])
    if ok and type(jobs) == "table" then
      running_by_id = running_by_id + absorb(jobs, true)
    end
  end

  -- Second shape: list every job and keep the rows whose `session` is one this
  -- run opened. It runs whenever the by-id shape claimed no running job, so an
  -- empty-by-id answer never hides a survivor. The row's `session` field is the
  -- real owner of a job, so a survivor is still named against a host that cannot
  -- address jobs by session id; a row of a sibling's session is never touched.
  if running_by_id == 0 then
    local ok, jobs = pcall(joblist)
    if ok and type(jobs) == "table" then
      local mine = {}
      for _, row in ipairs(jobs) do
        local session = row_session(row)
        if session and owned[session] then
          mine[#mine + 1] = row
        end
      end
      absorb(mine, false)
    end
  end

  -- Third source, and the one that sees a real run: the agent registry. Its
  -- entries carry the id a session reports through `id()` and disappear when
  -- the session is closed, so a row of ours still listed here is a session this
  -- run failed to drain. Listing takes the shared chat id; the match is on
  -- `owned`, so a sibling task's session is never named.
  local agentlist = opts.agentlist
  if type(agentlist) ~= "function" then
    agentlist = maki and maki.agent and maki.agent.list or nil
  end
  local chat = opts.chat_session
  if type(chat) == "number" then
    chat = tostring(chat)
  end
  if type(agentlist) == "function" and type(chat) == "string" and chat ~= "" then
    local ok, agents = pcall(agentlist, { session = chat })
    if ok and type(agents) == "table" then
      for _, row in ipairs(agents) do
        local id = type(row) == "table" and row.id or nil
        if type(id) == "number" then
          id = tostring(id)
        end
        if type(id) == "string" and owned[id] and not seen[id] then
          seen[id] = true
          list[#list + 1] = {
            kind = "session",
            -- A session has no pid: it is named by its registry id instead, so
            -- the report says which task of a 16-way run leaked.
            command = string.format(
              "%s [%s]", tostring(row.name or row.command or "session"), id),
            task = row.task or opts.task_id,
          }
        end
      end
    end
  end
  return list
end

function M.reap(opts)
  opts = type(opts) == "table" and opts or {}
  local task_id = opts.task_id or opts.role
  local survivors = {}
  local closed = 0

  local sessions = {}
  if opts.session ~= nil then
    sessions[#sessions + 1] = opts.session
  end
  if type(opts.sessions) == "table" then
    for i = 1, #opts.sessions do
      sessions[#sessions + 1] = opts.sessions[i]
    end
  end
  for i = 1, #sessions do
    local ok, cerr = close_session(sessions[i])
    if ok then
      closed = closed + 1
    else
      survivors[#survivors + 1] = {
        kind = "session",
        command = "session:close",
        task = task_id,
        error = tostring(cerr),
      }
    end
  end

  local scan = opts.scan or no_survivors
  local ok_scan, scanned = pcall(scan, opts)
  if not ok_scan then
    survivors[#survivors + 1] = {
      kind = "reaper",
      command = "survivor scan",
      task = task_id,
      error = tostring(scanned),
    }
  elseif type(scanned) == "table" then
    for i = 1, #scanned do
      local item = scanned[i]
      if type(item) == "table" then
        survivors[#survivors + 1] = {
          kind = item.kind or "process",
          pid = tonumber(item.pid),
          command = item.command or item.name or item.error,
          task = item.task or task_id,
          error = item.error,
        }
      else
        survivors[#survivors + 1] = {
          kind = "process",
          command = tostring(item),
          task = task_id,
        }
      end
    end
  end

  return {
    ok = #survivors == 0,
    closed = closed,
    survivors = survivors,
  }
end

-- One line a human can act on: who survived, what it runs, for which task.
function M.describe_survivors(survivors)
  local parts = {}
  for i = 1, #(survivors or {}) do
    local entry = survivors[i] or {}
    local pid = entry.pid and ("pid " .. tostring(entry.pid)) or "no pid"
    local text = string.format(
      "%s (%s) in task %s",
      tostring(entry.command or "unknown"),
      pid,
      tostring(entry.task or "unknown")
    )
    if entry.error then
      text = text .. ": " .. tostring(entry.error)
    end
    parts[#parts + 1] = text
  end
  return table.concat(parts, "; ")
end

function M.run(opts)
  if type(opts) ~= "table" then
    return { ok = false, error = "runner.run needs an options table", attempts = 0 }
  end
  if type(opts.prompt) ~= "string" or opts.prompt == "" then
    return { ok = false, error = "runner.run needs a prompt", attempts = 0 }
  end

  local clock = opts.clock or os.time
  local open_session = opts.open_session or maki.agent.session
  local resolve_tools = opts.resolve_tools or default_tools
  local max_attempts = opts.max_attempts or 3
  local state_root = opts.state_root
  local task_id = opts.task_id or "unknown"
  local phase = opts.phase or "run"

  local total_cost = 0
  local total_in, total_out = 0, 0
  local last_error = nil
  local last_timed_out = false
  local started = clock()

  local survivors = {}
  local sessions_closed = 0
  -- Every session this run opened, kept so the end-of-run scan can be scoped to
  -- the jobs it owned -- and only those.
  local owned_sessions = {}

  -- Close the session of one attempt and remember what refused to close.
  local function reap_session(session)
    if session == nil then
      return
    end
    local report = M.reap({ session = session, task_id = task_id })
    sessions_closed = sessions_closed + report.closed
    for i = 1, #report.survivors do
      survivors[#survivors + 1] = report.survivors[i]
    end
  end

  -- The single exit of every path: scan for what outlived the run, attach the
  -- draining report, and never let a green run hide an orphan. The default
  -- scan is scoped to the sessions this run actually opened -- never to the
  -- ctx's (shared) session -- so production detects its own survivors without
  -- ever stopping a sibling task's jobs or naming a sibling's session.
  local function finish(fields)
    local scanned = M.reap({
      task_id = task_id,
      scan = opts.scan_survivors or M.scan_session_jobs,
      session_ids = owned_session_ids(opts.ctx, owned_sessions),
      -- The shared chat id the registry is listed by. It seeds the listing
      -- only: every row is still matched on an id this run owns.
      chat_session = one_session_id(opts.ctx),
      agentlist = opts.agentlist,
      joblist = opts.joblist,
      jobstop = opts.jobstop,
    })
    for i = 1, #scanned.survivors do
      survivors[#survivors + 1] = scanned.survivors[i]
    end
    fields.reaped = { sessions_closed = sessions_closed, survivors = survivors }
    fields.survivors = survivors
    if #survivors > 0 and fields.ok then
      fields.ok = false
      fields.error = "process survived the run: " .. M.describe_survivors(survivors)
    end
    return fields
  end

  for attempt = 1, max_attempts do
    local dir = state_root and M.run_dir(state_root, task_id, phase, attempt) or nil
    local attempt_started = clock()

    pcall(function()
      maki.log.info("metronome runner ctx type=" .. type(opts.ctx)
        .. " session=" .. tostring(type(opts.ctx) == "table" and opts.ctx.session))
    end)
    local tool_ctx = opts.ctx
    if type(opts.ctx) == "table" and opts.ctx.session ~= nil then
      tool_ctx = { session = opts.ctx.session }
    end
    local session_opts = {
      name = "metronome-" .. tostring(opts.role or "role"),
      model_spec = opts.model_spec,
      thinking = opts.thinking,
      system = opts.system,
      tools = resolve_tools(tool_ctx, opts.tools),
      -- A background run opens its sessions by chat id; `session` keeps them
      -- alive across the tool call that spawned the scheduler.
      scope = "session",
    }
    local session, open_err
    local ok_open, opened_a, opened_b = pcall(function()
      if type(opts.ctx) == "table" and opts.ctx.session ~= nil then
        -- Without a ctx, maki.agent.session takes ONE table: the session id and
        -- every option together. Passing the options as a second argument would
        -- be ignored, and the session would fall back to the default scope.
        local merged = { session = opts.ctx.session, session_id = opts.ctx.session }
        for key, value in pairs(session_opts) do
          merged[key] = value
        end
        return open_session(merged)
      end
      return open_session(opts.ctx, session_opts)
    end)
    if ok_open then
      session, open_err = opened_a, opened_b
    else
      session, open_err = nil, opened_a
    end

    if not session then
      last_error = "open failed: " .. tostring(open_err)
      if dir then
        write_attempt(dir, opts.prompt, { attempt = attempt, error = last_error })
      end
      -- An open failure is a configuration problem; retrying it just burns
      -- time, so it ends the run.
      return finish({
        ok = false,
        error = last_error,
        attempts = attempt,
        cost = total_cost,
        input_tokens = total_in,
        output_tokens = total_out,
        duration_ms = (clock() - started) * 1000,
        run_dir = dir,
        fatal = true,
      })
    end

    owned_sessions[#owned_sessions + 1] = session

    -- A prompt that raises is an error like any other, not a leaked session:
    -- the exception is caught so the session is closed and drained below.
    local ok_prompt, prompt_result, prompt_err = pcall(function()
      return session:prompt(opts.prompt)
    end)
    if not ok_prompt then
      prompt_result, prompt_err = nil, "session raised: " .. tostring(prompt_result)
    end
    local result = prompt_result
    reap_session(session)
    session = nil

    local elapsed = clock() - attempt_started
    local timed_out = opts.deadline_secs ~= nil and elapsed > opts.deadline_secs

    local tokens_in = (result and result.input_tokens) or 0
    local tokens_out = (result and result.output_tokens) or 0
    total_in = total_in + tokens_in
    total_out = total_out + tokens_out

    local attempt_record = {
      attempt = attempt,
      role = opts.role,
      task_id = task_id,
      phase = phase,
      duration_secs = elapsed,
      input_tokens = tokens_in,
      output_tokens = tokens_out,
      timed_out = timed_out,
      error = prompt_err and tostring(prompt_err) or nil,
      text = result and result.text or nil,
    }
    if dir then
      write_attempt(dir, opts.prompt, attempt_record)
      write_result(dir, attempt_record)
    end

    if not prompt_err and not timed_out then
      return finish({
        ok = true,
        text = result and result.text or "",
        attempts = attempt,
        cost = total_cost,
        input_tokens = total_in,
        output_tokens = total_out,
        duration_ms = (clock() - started) * 1000,
        run_dir = dir,
        timed_out = false,
      })
    end

    last_error = timed_out and ("timed out after " .. tostring(elapsed) .. "s") or tostring(prompt_err)
    last_timed_out = timed_out

    local kind = timed_out and "retryable" or M.classify_error(prompt_err)
    if kind == "fatal" then
      return finish({
        ok = false,
        error = last_error,
        attempts = attempt,
        cost = total_cost,
        input_tokens = total_in,
        output_tokens = total_out,
        duration_ms = (clock() - started) * 1000,
        run_dir = dir,
        timed_out = timed_out,
        fatal = true,
      })
    end
  end

  return finish({
    ok = false,
    error = last_error,
    attempts = max_attempts,
    cost = total_cost,
    input_tokens = total_in,
    output_tokens = total_out,
    duration_ms = (clock() - started) * 1000,
    timed_out = last_timed_out,
    exhausted = true,
  })
end

return M
