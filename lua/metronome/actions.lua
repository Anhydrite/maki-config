-- The commands that move a task by hand: ask, answer, review, deploy. They live
-- beside `engine.lua` (whose quoting and refusal rules they reuse) because each is
-- its own contract and each refuses before it acts.

local M = {}

-- A question the agent could not answer is written to the annex; the board carries
-- it until a human answers. Asking is not failing, and this never invents a
-- decision.
local function cmd_ask(engine, task, question, opts)
  opts = opts or {}
  local argv = engine.append_flags({ engine.binary(opts), "ask", "--task", tostring(task),
    "--question", tostring(question) }, opts)
  local result, err = engine.run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms or 15000 })
  if not result then return nil, err end
  if not result.ok then return nil, engine.refusal("ask", result) end
  return { ok = true, stdout = result.stdout, stderr = result.stderr, command = result.command }
end

-- The human's answer: recorded where the agent will read it, and delivered to the
-- parked session so the next turn reads the decision instead of guessing it.
local function cmd_answer(engine, task, text, opts)
  opts = opts or {}
  local argv = engine.append_flags({ engine.binary(opts), "answer", "--task", tostring(task),
    "--text", tostring(text) }, opts)
  local result, err = engine.run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms or 15000 })
  if not result then return nil, err end
  if not result.ok then return nil, engine.refusal("answer", result) end
  return { ok = true, stdout = result.stdout, stderr = result.stderr, command = result.command }
end

-- One review cycle per task; the second call is refused by the engine, by name.
local function cmd_review(engine, task, opts)
  opts = opts or {}
  local argv = engine.append_flags({ engine.binary(opts), "review", "--task", tostring(task) }, opts)
  local result, err = engine.run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms or 120000 })
  if not result then return nil, err end
  if not result.ok then return nil, engine.refusal("review", result) end
  return { ok = true, stdout = result.stdout, stderr = result.stderr, command = result.command }
end

-- The repository's own deployment, on the merged base.
local function cmd_deploy(engine, task, opts)
  opts = opts or {}
  local argv = engine.append_flags({ engine.binary(opts), "deploy", "--task", tostring(task) }, opts)
  local result, err = engine.run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms or 120000 })
  if not result then return nil, err end
  if not result.ok then return nil, engine.refusal("deploy", result) end
  return { ok = true, stdout = result.stdout, stderr = result.stderr, command = result.command }
end

function M.ask(engine, task, question, opts)
  return cmd_ask(engine, task, question, opts)
end

function M.answer(engine, task, text, opts)
  return cmd_answer(engine, task, text, opts)
end

function M.review(engine, task, opts)
  return cmd_review(engine, task, opts)
end

function M.deploy(engine, task, opts)
  return cmd_deploy(engine, task, opts)
end

-- Write every answer into the plan's acceptance, naming the day; return the
-- `question: answer` keys a summary can print.
function M.stamp(plan, answers, stamp)
  local keys = {}
  for question, text in pairs(answers) do
    keys[#keys + 1] = string.format("%s: %s", tostring(question), tostring(text))
    for _, task in ipairs(plan.tasks or {}) do
      task.acceptance = type(task.acceptance) == "table" and task.acceptance or {}
      task.acceptance[#task.acceptance + 1] = string.format(
        "answer %s (%s): %s", tostring(question), stamp, tostring(text))
    end
  end
  return keys
end

-- Deliver to the engine's parked questions, keyed by task id or by the question
-- text, because that is what the board showed the human.
function M.deliver_engine_questions(engine, board, answers, opts)
  local answered = {}
  for _, row in ipairs(type(board) == "table" and board.rows or {}) do
    local question = row.question
    if type(question) == "string" and question ~= "" then
      local text = answers[row.task] or answers[question]
      if type(text) == "string" and text:match("%S") then
        if M.answer(engine, row.task, text, opts) then
          answered[#answered + 1] = tostring(row.task)
        end
      end
    end
  end
  return answered
end

-- Wake every parked session with the decision.
function M.wake(engine, plan, message, opts)
  local woke = {}
  for _, task in ipairs(plan.tasks or {}) do
    if engine.send(task.id, message, opts) then
      woke[#woke + 1] = task.id
    end
  end
  return woke
end

return M
