-- Tool surface for Metronome.
--
-- The seven tools the conductor drives the engine with. A definition carries
-- no handler on purpose: `definitions()` is pure data, and `register` is what
-- copies a spec and attaches the forwarding handler. Each name is kept from the
-- old surface, and each call is answered by the engine CLI: `tick` decides what
-- starts, `board --json` says where it stands, `send` wakes a session and the
-- annex names a typed failure.

local M = {}

function M.definitions()
  return {
    {
      name = "metronome_submit",
      description = "Create an intent from an intention and start qualification. Call it as soon as the request is clear, with the intention verbatim: do not explore, read or analyze the repository first — the qualifier does that. The qualified plan is written to .metronome/plan.json and metronome tick starts what it can; this decides nothing itself.",
      permission = "run",
      schema = {
        type = "object",
        properties = {
          intention = {
            type = "string",
            description = "The intention to deliver, captured verbatim.",
          },
          complexity = {
            type = "string",
            enum = { "auto", "fast", "full" },
            description = "Leave it at `auto` unless the user explicitly asks for `fast` or `full`. Do not read the repository to choose it.",
          },
          wait = {
            type = "boolean",
            description = "Accepted for compatibility; qualification always runs before submit returns.",
          },
        },
        required = { "intention" },
      },
    },
    {
      name = "metronome_status",
      description = "Read where every task stands, or one task in detail, from `metronome board --json` and its annex.",
      permission = "fs_read",
      schema = {
        type = "object",
        properties = {
          id = {
            type = "string",
            description = "Task id to inspect. Omit to read every task.",
          },
        },
      },
    },
    {
      name = "metronome_answer",
      description = "Deliver answers to the pending question round; they are written into the plan's acceptance and the parked sessions are woken.",
      permission = "run",
      schema = {
        type = "object",
        properties = {
          answers = {
            type = "object",
            description = "Question id to answer text.",
            additionalProperties = { type = "string" },
          },
        },
        required = { "answers" },
      },
    },
    {
      name = "metronome_retry",
      description = "Restart a failed, stalled or abandoned task from its last stable phase: wakes its parked session and runs one `metronome tick` pass. The worktree, branch, checkpoints and transcript are kept.",
      permission = "run",
      schema = {
        type = "object",
        properties = {
          id = {
            type = "string",
            description = "Task id to restart.",
          },
        },
        required = { "id" },
      },
    },
    {
      name = "metronome_proceed",
      description = "Run one `metronome tick` pass: start what is ready, mark what is dead, and report what waits. Set deliver=true to push what is green, merge=true to also merge it.",
      permission = "run",
      schema = {
        type = "object",
        properties = {
          deliver = {
            type = "boolean",
            description = "Push the branches of tasks that are done with green checks and have no PR yet.",
          },
          merge = {
            type = "boolean",
            description = "Also merge the delivered pull requests (implies deliver).",
          },
          dry_run = {
            type = "boolean",
            description = "Rehearse the pass: report what would start, change nothing.",
          },
        },
      },
    },
    {
      name = "metronome_logs",
      description = "Read the tail of the newest turn log the engine wrote for a task.",
      permission = "fs_read",
      schema = {
        type = "object",
        properties = {
          id = {
            type = "string",
            description = "Task id whose turn log to read.",
          },
          tail = {
            type = "number",
            description = "How many trailing lines to keep (default 80).",
          },
        },
        required = { "id" },
      },
    },
    {
      name = "metronome_wait",
      description = "Poll `metronome board --json` until the task (or every task) reaches a terminal phase, or the bounded timeout expires.",
      permission = "fs_read",
      schema = {
        type = "object",
        properties = {
          id = {
            type = "string",
            description = "Task id to wait for. Omit to wait for every task.",
          },
          timeout_secs = {
            type = "number",
            description = "Maximum seconds to wait (default 30).",
          },
          interval_secs = {
            type = "number",
            description = "Seconds between two board reads (default 2).",
          },
        },
      },
    },
  }
end

-- Render a runtime result as the text a tool handler returns. A string is
-- already text, a scalar is stringified, and a table is encoded as JSON. A
-- table that cannot be encoded must not raise: fall back to tostring.
function M.format(result)
  local t = type(result)
  if t == "string" then
    return result
  end
  if t == "boolean" or t == "number" then
    return tostring(result)
  end
  if t == "table" then
    local ok, encoded = pcall(maki.json.encode, result)
    if ok and encoded then
      return encoded
    end
    return tostring(result)
  end
  return tostring(result)
end

-- Forward one call to the runtime and normalise the outcome. Every path
-- returns a table with an `llm_output`, and failures set `is_error` instead of
-- raising, so a broken runtime surfaces as a tool error and not a crash.
function M.call(runtime, name, input, ctx)
  -- `metronome_submit` is asynchronous by default: the caller gets
  -- `queued=true` at once and the qualifier runs in the background. Blocking
  -- is opt-in (`wait = true`), so a submit never holds the agent for the
  -- length of a qualifier model turn.
  if name == "metronome_submit" and type(input) == "table" and input.wait == nil then
    local copy = {}
    for key, value in pairs(input) do
      copy[key] = value
    end
    copy.wait = false
    input = copy
  end
  -- The tool surface names are prefixed (`metronome_submit`); the runtime
  -- table the commands share uses the bare verb (`submit`). Accept both so a
  -- single runtime can serve both adapters.
  local fn = nil
  if type(runtime) == "table" then
    fn = runtime[name] or runtime[tostring(name):gsub("^metronome_", "")]
  end
  if type(fn) ~= "function" then
    return { llm_output = "error: tool " .. tostring(name) .. " is not wired", is_error = true }
  end

  local ok, result, err = pcall(fn, input or {}, ctx)
  if not ok then
    return { llm_output = "error: " .. tostring(result), is_error = true }
  end

  if result == nil then
    return { llm_output = "error: " .. tostring(err or "no result"), is_error = true }
  end

  if type(result) == "table" then
    if result.ok == false then
      return { llm_output = "error: " .. tostring(result.error or "failed"), is_error = true }
    end
    if result.llm_output ~= nil then
      return result
    end
  end

  return { llm_output = M.format(result) }
end

-- The handler map maki expects: one forwarding function per tool name.
function M.handlers(runtime)
  local map = {}
  for _, def in ipairs(M.definitions()) do
    local name = def.name
    map[name] = function(input, ctx)
      return M.call(runtime, name, input, ctx)
    end
  end
  return map
end

-- Register every tool with maki. The spec is shallow-copied so the handler
-- attached here never leaks back into `definitions()`. `register` is injected
-- so a test can observe what would have been registered.
function M.register(runtime, register)
  register = register or maki.api.register_tool
  local names = {}
  for _, def in ipairs(M.definitions()) do
    local spec = {}
    for key, value in pairs(def) do
      spec[key] = value
    end
    spec.handler = function(input, ctx)
      return M.call(runtime, def.name, input, ctx)
    end
    register(spec)
    names[#names + 1] = def.name
  end
  return names
end

return M
