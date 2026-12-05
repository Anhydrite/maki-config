-- The qualifier: turn an intention into task sheets.
--
-- This module reads the repository, builds the prompt that asks a model for
-- tasks and questions, and turns the answer into state the pipeline can carry.
-- It owns no session and no state module of its own: the runner function and
-- the state module are injected, because `require` cannot yield in this host
-- and because a test must be able to run the whole thing without a token.
--
-- Everything returns (value, err) and never raises: a bad answer from a model
-- is a normal outcome, not a crash.

local M = {}

local fs = maki.fs
local json = maki.json

M.MAX_QUESTIONS_DEFAULT = 15

-- Directories that are never part of the work: dependency caches, build
-- output, and the git database. Walking them wastes the budget and buries the
-- files that matter.
local SKIP_DIRS = {
  [".git"] = true,
  ["node_modules"] = true,
  ["vendor"] = true,
  ["dist"] = true,
  ["build"] = true,
  [".next"] = true,
  ["target"] = true,
  [".venv"] = true,
  ["__pycache__"] = true,
}

-- Files worth showing first: they describe the project and its commands.
local PREFERRED = {
  "README.md",
  "README",
  "package.json",
  "pyproject.toml",
  "Cargo.toml",
  "go.mod",
  "AGENTS.md",
  "CLAUDE.md",
  "Makefile",
}

local ID_PATTERN = "^T%-%d%d%d%d%d%d%d%d%-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]$"

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function contains(list, value)
  for _, item in ipairs(list or {}) do
    if item == value then
      return true
    end
  end
  return false
end

local function entry_name(entry)
  return entry.name or entry[1]
end

local function entry_kind(entry)
  return entry.kind or entry[2]
end

local function basename(path)
  return path:match("([^/]+)$") or path
end

-- Repository context ---------------------------------------------------------

-- Walk the repository and return the file list plus a few excerpts.
--
-- The walk is deterministic (names sorted at every level) and capped, so a
-- huge repository cannot blow up the prompt. Reading is best-effort: a file
-- that disappears mid-walk is simply not excerpted.
--
-- `opts.ref` reads the tree from git instead of the working directory. That is
-- the mode the pipeline uses: the qualifier must describe `origin/<base>`,
-- because that is what the task worktree is cut from. A local checkout that
-- diverged would otherwise make the qualifier name files the implementer never
-- sees. `opts.git` is the git module (injected, like the state module, because
-- `require` cannot yield here).
function M.repo_context(repo, opts)
  opts = opts or {}
  if type(repo) ~= "string" or repo == "" then
    return nil, "no repository path"
  end

  local max_files = opts.max_files or 400
  local max_excerpts = opts.max_excerpts or 12
  local max_bytes = opts.max_bytes or 4096
  local max_depth = opts.max_depth or 6
  local ref = opts.ref
  local git = opts.git

  if ref ~= nil then
    if type(ref) ~= "string" or ref == "" then
      return nil, "repo_context ref must be a non-empty string"
    end
    if type(git) ~= "table" or type(git.ls_tree) ~= "function" then
      return nil, "repo_context needs the git module to read ref " .. ref
    end
  elseif not fs.dir(repo) then
    return nil, "cannot read repository: " .. repo
  end

  local files = {}
  local truncated = false

  local function walk(abs, rel, depth)
    local entries = fs.dir(abs)
    if not entries then
      return
    end
    local sorted = {}
    for _, entry in ipairs(entries) do
      local name, kind = entry_name(entry), entry_kind(entry)
      if type(name) == "string" and (kind == "file" or kind == "directory") then
        sorted[#sorted + 1] = { name = name, kind = kind }
      end
    end
    table.sort(sorted, function(a, b)
      return a.name < b.name
    end)

    for _, entry in ipairs(sorted) do
      if truncated then
        return
      end
      local child_rel = rel == "" and entry.name or (rel .. "/" .. entry.name)
      if entry.kind == "directory" then
        if not SKIP_DIRS[entry.name] and depth < max_depth then
          walk(fs.joinpath(abs, entry.name), child_rel, depth + 1)
        end
      elseif #files < max_files then
        files[#files + 1] = child_rel
      else
        -- One more file than the cap: the list is incomplete, and saying so
        -- is more useful than silently pretending it is whole.
        truncated = true
        return
      end
    end
  end

  local function read_at(path)
    if ref then
      local text = git.show_file(repo, ref, path)
      return text
    end
    return fs.read(fs.joinpath(repo, path))
  end

  if ref then
    -- `ls-tree` lists committed files only, so there is nothing to skip: the
    -- git database is not in the tree and dependency caches are whatever the
    -- repository committed. Sorting keeps the prompt stable across runs.
    local listed, lerr = git.ls_tree(repo, ref)
    if not listed then
      return nil, lerr
    end
    table.sort(listed)
    for _, path in ipairs(listed) do
      if #files < max_files then
        files[#files + 1] = path
      else
        truncated = true
        break
      end
    end
  else
    walk(repo, "", 0)
  end

  -- Excerpts: key files first, then whatever else fits.
  local excerpts = {}
  local seen = {}
  local function add(path)
    if #excerpts >= max_excerpts or seen[path] then
      return
    end
    local text = read_at(path)
    if type(text) ~= "string" then
      return
    end
    if #text > max_bytes then
      text = text:sub(1, max_bytes)
    end
    seen[path] = true
    excerpts[#excerpts + 1] = { path = path, text = text }
  end

  local by_basename = {}
  for _, path in ipairs(files) do
    local base = basename(path)
    if not by_basename[base] then
      by_basename[base] = path
    end
  end
  for _, name in ipairs(PREFERRED) do
    if by_basename[name] then
      add(by_basename[name])
    end
  end
  for _, path in ipairs(files) do
    add(path)
  end

  return {
    root = repo,
    ref = ref,
    files = files,
    excerpts = excerpts,
    truncated = truncated,
  }
end

-- Deterministic file inference ------------------------------------------------
--
-- The fast lane skips the qualifier, so it has no sheet to declare files. It
-- can still read the intention: a path or a file name the user wrote is a
-- declaration, not a guess. Only an exact repository path or a basename that
-- resolves to exactly one file counts, so "styles.css" is declared and "page"
-- is not. The result is sorted and capped, so two runs on the same intention
-- give the same contract.
function M.infer_files(intention, files, opts)
  opts = type(opts) == "table" and opts or {}
  local cap = tonumber(opts.max_files) or 8
  if type(intention) ~= "string" or intention == "" or type(files) ~= "table" then
    return {}
  end

  local paths = {}
  local by_basename = {}
  for _, path in ipairs(files) do
    if type(path) == "string" and path ~= "" then
      paths[path] = true
      local base = path:match("([^/]+)$") or path
      by_basename[base] = by_basename[base] or {}
      by_basename[base][#by_basename[base] + 1] = path
    end
  end

  local found = {}
  local seen = {}
  local function add(path)
    if not seen[path] and #found < cap then
      seen[path] = true
      found[#found + 1] = path
    end
  end

  for token in intention:gmatch("[%w%._/%-]+") do
    local clean = token:gsub("^[%./]+", ""):gsub("[%.,;:!?%)]+$", "")
    if clean ~= "" then
      if paths[clean] then
        add(clean)
      else
        local matches = by_basename[clean]
        if matches and #matches == 1 then
          add(matches[1])
        end
      end
    end
  end

  table.sort(found)
  return found
end

-- Prompt ---------------------------------------------------------------------

-- The widening rule, emitted verbatim in two places: the output contract (every
-- prompt) and the re-qualification section (after the answers). A binding
-- answer that names a repository path widens the perimeter; a qualifier that
-- forgot it would leave a modified file undeclared and block the diff.
M.WIDENING_RULE = "Every repository file path named by a binding answer to a question must be declared in files: an answer prevails over the guessed perimeter, and a path an answer adds is never removed."

function M.build_prompt(intent, context, opts)
  opts = opts or {}
  local max_questions = opts.max_questions or M.MAX_QUESTIONS_DEFAULT
  local out = {}

  local function line(s)
    out[#out + 1] = s
  end

  line("# Qualification")
  line("")
  line("## Intention (verbatim)")
  line("")
  line(intent or "")

  if context then
    line("")
    line("## Repository")
    line("")
    line("Root: " .. tostring(context.root))
    if context.ref then
      line("Ref: " .. tostring(context.ref) .. " (the tree every task worktree is cut from)")
    end
    line("")
    line("Files:")
    for _, path in ipairs(context.files or {}) do
      line("- " .. path)
    end
    if context.truncated then
      line("(the file list is truncated)")
    end
    for _, excerpt in ipairs(context.excerpts or {}) do
      line("")
      line("### " .. excerpt.path)
      line("```")
      line(excerpt.text)
      line("```")
    end
  end

  -- Re-qualification. A task goes back to `qualifying` after its questions are
  -- answered (questions.lua M.answer), and the sheet may still lag behind the
  -- journal, so the prompt renders the answers itself instead of trusting the
  -- sheet to carry them.
  local answers = opts.answers
  if type(answers) == "table" and #answers > 0 then
    line("")
    line("## Réponses déjà données (contraignantes)")
    line("")
    line("A human answered these questions after the first qualification, and the")
    line("task is back in qualification. The answers are binding and are rendered")
    line("verbatim: when an answer contradicts the guessed perimeter, the answer wins.")
    line("")
    for _, entry in ipairs(answers) do
      if type(entry) == "table" then
        line("- " .. tostring(entry.id or "?") .. ": " .. tostring(entry.text or ""))
        line("  - Réponse: " .. tostring(entry.answer or ""))
      end
    end
    line("")
    line(M.WIDENING_RULE)
    line("The pipeline also widens files deterministically when an answer is "
      .. "recorded: stay consistent with that widening and never remove a path "
      .. "an answer added.")
  end

  line("")
  line("## Output contract")
  line("")
  line("Return exactly one JSON object with this shape:")
  line("")
  line('{"tasks":[{"title":"...","intent":"...","files":["..."],"may_change":["..."],"unchanged_files":["..."],"checks":["..."],"acceptance":["..."],"depends_on":["..."],"questions":[{"id":"q1","text":"..."}]}]}')
  line("")
  line("Every task needs at least one file and at least one check.")
  line("A file whose acceptance requires it to stay unchanged goes in "
    .. "unchanged_files, never in files: files is exactly what the branch "
    .. "must modify, and a declared file the branch leaves alone is a "
    .. "missing_file. A path the branch MAY touch as a predictable "
    .. "repercussion — the existing test suite of a declared module "
    .. "(tests/lua/<module>_test.lua), a direct consumer named in the checks "
    .. "or acceptance — goes in may_change, never in files: a may_change path "
    .. "is declared when it changes and its absence is not a missing_file. A "
    .. "path outside the three lists stays blocking when it changes. A file "
    .. "appears in at most one of files, may_change and unchanged_files.")
  line(M.WIDENING_RULE)
  line("Declare depends_on for every cross-file contract: if a task's checks or "
    .. "acceptance name a file, route or payload another task produces, it must "
    .. "depend on that task. An undeclared edge runs both tasks together and "
    .. "fails review.")
  line("Questions are only for decisions the repository cannot answer.")
  line(string.format("At most %d questions in total.", max_questions))

  return table.concat(out, "\n")
end

-- JSON extraction ------------------------------------------------------------

-- Find the first balanced {...} starting at `start`, ignoring braces inside
-- strings and honouring backslash escapes.
local function balanced_object(text, start)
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
    elseif c == "{" then
      depth = depth + 1
    elseif c == "}" then
      depth = depth - 1
      if depth == 0 then
        return text:sub(start, i)
      end
    end
  end
  return nil
end

function M.extract_json(text)
  if type(text) ~= "string" then
    return nil, "no text"
  end

  local slice = text:match("```[^\n]*\n(.-)```")
  if not slice then
    slice = text:match("```(.-)```")
  end
  if not slice then
    local start = text:find("{", 1, true)
    if not start then
      return nil, "invalid JSON: no JSON object found"
    end
    slice = balanced_object(text, start)
    if not slice then
      return nil, "invalid JSON: unbalanced object"
    end
  end

  local decoded, derr = json.decode(slice)
  if decoded == nil then
    return nil, "invalid JSON: " .. tostring(derr)
  end
  return decoded
end

-- Schema validation ----------------------------------------------------------

-- The repository root, derived from this module's own source path. The module
-- is loaded with loadstring("@<path>"), so debug.getinfo gives the real file
-- and the root is what precedes /maki/lua/metronome/qualify.lua. Falling back
-- to the cwd keeps a host that hides debug working.
local function repo_root()
  local ok, info = pcall(debug.getinfo, 1, "S")
  if ok and type(info) == "table" and type(info.source) == "string" then
    local source = info.source
    if source:sub(1, 1) == "@" then
      source = source:sub(2)
    end
    local root = source:gsub("/maki/lua/metronome/qualify%.lua$", "")
    if root ~= source and root ~= "" then
      return root
    end
  end
  return nil
end

local function first_line(text)
  for line in (text or ""):gmatch("[^\n]+") do
    local trimmed = line:gsub("%s+$", "")
    if trimmed ~= "" then
      return trimmed
    end
  end
  return ""
end

-- The object task.schema.json governs: the qualifier's own fields, with an id
-- the schema accepts. `acceptance` is optional on the record and validated
-- structurally by M.normalize, so it does not need to enter this shape check.
-- A task that has not been applied yet has no id, so a placeholder that
-- matches the pattern stands in: the validator must judge the shape, not the
-- identity.
function M.task_projection(task, opts)
  opts = opts or {}
  task = type(task) == "table" and task or {}

  local id = opts.placeholder_id or "T-19700101-0000"
  if type(task.id) == "string" and task.id:match(ID_PATTERN) then
    id = task.id
  end

  local projection = {
    id = id,
    title = task.title or "",
    intent = task.intent or "",
    status = task.status or "draft",
    files = task.files or {},
    checks = task.checks or {},
  }
  -- maki.json.encode writes an empty Lua table as `{}`, which the schema
  -- rejects where an array is required. Omit empty arrays instead: absence is
  -- legal, an object where an array belongs is not.
  if type(task.unchanged_files) == "table" and #task.unchanged_files > 0 then
    projection.unchanged_files = task.unchanged_files
  end
  if type(task.may_change) == "table" and #task.may_change > 0 then
    projection.may_change = task.may_change
  end
  if type(task.depends_on) == "table" and #task.depends_on > 0 then
    projection.depends_on = task.depends_on
  end
  if type(task.questions) == "table" and #task.questions > 0 then
    projection.questions = task.questions
  end
  return projection
end

local validate_counter = 0

-- Validate a projection against the real schema.
--
-- `opts.validator` is a test seam: when it is a function it decides, and no
-- process is spawned. Otherwise tools/validate-task.py is the authority, run
-- through the same jobstart path git.lua uses so it works from a task, a tool
-- handler, and a test alike.
function M.validate_projection(projection, opts)
  opts = opts or {}

  if type(opts.validator) == "function" then
    return opts.validator(projection)
  end

  local root = repo_root()
  local tools_dir = opts.tools_dir
  if not tools_dir then
    tools_dir = root and fs.joinpath(root, "tools") or fs.joinpath(maki.uv.cwd(), "tools")
  end

  local tmp_dir = opts.tmp_dir or fs.joinpath(maki.env.state_dir(), "metronome-validate")
  local made, mkerr = fs.mkdir(tmp_dir, { parents = true })
  if not made then
    return nil, "cannot create validator directory: " .. tostring(mkerr)
  end

  validate_counter = validate_counter + 1
  local id = type(projection) == "table" and tostring(projection.id) or "task"
  local path = fs.joinpath(tmp_dir, string.format("%s-%d.json", id:gsub("[^%w%-%.]", "_"), validate_counter))

  local ok_enc, encoded = pcall(json.encode, projection)
  if not ok_enc or type(encoded) ~= "string" then
    return nil, "cannot encode task projection: " .. tostring(encoded)
  end
  local wrote, werr = fs.write(path, encoded)
  if not wrote then
    return nil, "cannot write task projection: " .. tostring(werr)
  end

  local args = { "python3", fs.joinpath(tools_dir, "validate-task.py"), path }
  local job_opts = { tail = 200 }
  -- jobstart raises (rather than returning nil) when there is no active task
  -- to own the job, which happens at plugin top level. Retrying with a plugin
  -- scope keeps the same code usable from a tool handler and from a test.
  local ok_start, job, serr = pcall(maki.fn.jobstart, args, job_opts)
  if not ok_start then
    serr = job
    job = nil
  end
  if not job and tostring(serr):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local ok_retry, retry_job, retry_err = pcall(maki.fn.jobstart, args, job_opts)
    if ok_retry then
      job, serr = retry_job, retry_err
    else
      job, serr = nil, retry_job
    end
  end
  if not job then
    fs.rm(path)
    return nil, "task validator did not finish: " .. tostring(serr)
  end

  local result, jerr = maki.fn.jobwait(job, opts.timeout_ms or 30000)
  if not result then
    fs.rm(path)
    return nil, "task validator did not finish: " .. tostring(jerr)
  end

  fs.rm(path)

  if result.exit_code == 0 then
    return true, nil
  end

  local detail = first_line(result.stderr)
  if detail == "" then
    detail = first_line(result.stdout)
  end
  return nil, string.format("task %s violates task.schema.json: %s", id, detail)
end

function M.validate_task(task, opts)
  return M.validate_projection(M.task_projection(task, opts), opts)
end

-- Check commands --------------------------------------------------------------
--
-- A check is a shell command the implementer really runs. The validator below
-- is lexical and pure: it judges the shape of the command, never whether its
-- program is installed here. A program word that does not resolve on this
-- machine may still be legitimate on the deploy machine, so it is a
-- non-blocking warning (see M.check_findings); the real failure is diagnosed
-- at execution, through the checks report.
--
-- What is refused is a command that cannot possibly be a check: empty or
-- whitespace-only text, an assignment with no program, prose, a composition
-- with unbalanced quoting/parentheses, or a background job that reads a
-- variable the same command never assigns (the classic `PORT=0 server & …
-- $PORT` composition).

-- Leading words that make a command prose rather than a program. A path or a
-- name that merely contains one of these ("./check.sh") is still a program.
local PROSE_LEADERS = {
  ["a"] = true, ["an"] = true, ["the"] = true, ["this"] = true, ["that"] = true,
  ["these"] = true, ["those"] = true, ["all"] = true, ["every"] = true,
  ["each"] = true, ["when"] = true, ["if"] = true, ["then"] = true,
  ["there"] = true, ["it"] = true, ["we"] = true, ["you"] = true,
  ["must"] = true, ["should"] = true, ["ensure"] = true, ["verify"] = true,
  ["check"] = true, ["assert"] = true, ["no"] = true, ["not"] = true,
  ["and"] = true, ["or"] = true,
  ["le"] = true, ["la"] = true, ["les"] = true, ["un"] = true, ["une"] = true,
  ["des"] = true, ["du"] = true, ["ce"] = true, ["cette"] = true,
  ["ces"] = true, ["il"] = true, ["elle"] = true, ["on"] = true,
  ["doit"] = true, ["doivent"] = true, ["tout"] = true, ["tous"] = true,
  ["vérifier"] = true, ["verifier"] = true,
}

-- Grammatical words that betray a sentence rather than a command. They only
-- count inside a run of bare words: a flag, a path, an assignment or a quote
-- breaks the run, so `grep -r the src` and `go test ./...` stay commands.
--
-- The set is split by strength, because a false refusal would quarantine a
-- legitimate check, which is worse than letting a rare sentence through:
--
-- * STRONG words are pronouns, modals and auxiliaries. They have no place as
--   a bare argument of a real invocation, so one of them in a run of three or
--   more bare words is enough to make it prose (`server must start`,
--   `pytest must succeed`, `make it work`).
-- * WEAK words are determiners, prepositions and conjugations. Real programs
--   take them as plain arguments all the time (`make all test`,
--   `grep the src`, `echo the result`), so they never make prose on their own:
--   a single stop-word, or several as plain arguments of a longer real
--   invocation (`make all of install`), stays a command.
-- * PREDICATE words are verbs/copulas of a sentence (`sure`, `passes`,
--   `works`). Combined with another grammatical word they betray prose
--   (`make sure the build passes`) while staying legal as a lone argument
--   (`grep sure file`).
local PROSE_STRONG = {
  ["it"] = true, ["we"] = true, ["you"] = true, ["they"] = true,
  ["he"] = true, ["she"] = true, ["this"] = true, ["that"] = true,
  ["these"] = true, ["those"] = true, ["must"] = true, ["should"] = true,
  ["shall"] = true, ["will"] = true, ["would"] = true, ["can"] = true,
  ["could"] = true, ["is"] = true, ["are"] = true, ["was"] = true,
  ["were"] = true, ["be"] = true, ["been"] = true, ["being"] = true,
  ["has"] = true, ["have"] = true, ["had"] = true, ["does"] = true,
  ["did"] = true, ["il"] = true, ["elle"] = true, ["doit"] = true,
  ["doivent"] = true, ["est"] = true, ["sont"] = true,
}

local PROSE_WEAK = {
  ["the"] = true, ["all"] = true, ["every"] = true, ["each"] = true,
  ["and"] = true, ["or"] = true, ["not"] = true, ["of"] = true,
  ["to"] = true, ["in"] = true, ["on"] = true, ["at"] = true,
  ["for"] = true, ["with"] = true, ["from"] = true, ["by"] = true,
  ["as"] = true, ["when"] = true, ["if"] = true, ["then"] = true,
  ["there"] = true,
  ["le"] = true, ["la"] = true, ["les"] = true, ["des"] = true,
  ["du"] = true, ["ce"] = true, ["cette"] = true, ["ces"] = true,
  ["et"] = true, ["ou"] = true, ["ne"] = true, ["pas"] = true,
  ["pour"] = true, ["dans"] = true, ["sur"] = true, ["avec"] = true,
  ["sans"] = true, ["quand"] = true, ["si"] = true, ["alors"] = true,
}

-- Sentence verbs/copulas. A bare argument may legitimately be one of them
-- (`grep sure file`), so one alone never makes prose; paired with a weak word
-- or another predicate it does (`make sure the build passes`).
local PROSE_PREDICATES = {
  ["sure"] = true, ["ensure"] = true, ["verify"] = true,
  ["passes"] = true, ["starts"] = true, ["works"] = true,
  ["exists"] = true, ["succeeds"] = true, ["fails"] = true,
}

-- English/French verbs that open a sentence, never a program call. A run that
-- starts with one of them and continues with a determiner is a sentence
-- (`run the tests`, `start the server`). The set deliberately omits programs
-- whose bare arguments look like determiners (`make all test`, `grep the
-- src`): a false refusal is worse than letting a rare sentence through.
local PROSE_VERBS = {
  ["run"] = true, ["ensure"] = true, ["verify"] = true, ["check"] = true,
  ["assert"] = true, ["confirm"] = true, ["validate"] = true,
  ["execute"] = true, ["launch"] = true, ["start"] = true, ["stop"] = true,
  ["install"] = true, ["create"] = true, ["remove"] = true,
  ["delete"] = true, ["update"] = true, ["rename"] = true, ["print"] = true,
  ["vérifier"] = true, ["verifier"] = true, ["lancer"] = true,
  ["démarrer"] = true, ["demarrer"] = true,
}

local PROSE_DETERMINERS = {
  ["the"] = true, ["a"] = true, ["an"] = true, ["this"] = true,
  ["that"] = true, ["these"] = true, ["those"] = true, ["all"] = true,
  ["every"] = true, ["each"] = true, ["my"] = true, ["our"] = true,
  ["your"] = true, ["its"] = true, ["their"] = true, ["some"] = true,
  ["any"] = true, ["no"] = true, ["le"] = true, ["la"] = true,
  ["les"] = true, ["un"] = true, ["une"] = true, ["des"] = true,
  ["ce"] = true, ["cette"] = true, ["ces"] = true,
}

-- Shell keywords and builtins that open a real, executable composition. They
-- are programs the shell itself runs (`if …; then …; fi`, `for x in …; do …;
-- done`), so they must not be mistaken for prose just because they are
-- grammatical words. `[` / `[[` are the test builtins and belong here too.
local SHELL_KEYWORDS = {
  ["if"] = true, ["then"] = true, ["else"] = true, ["elif"] = true,
  ["fi"] = true, ["for"] = true, ["while"] = true, ["until"] = true,
  ["do"] = true, ["done"] = true, ["case"] = true, ["esac"] = true,
  ["in"] = true, ["function"] = true, ["time"] = true, ["exec"] = true,
  ["command"] = true, ["builtin"] = true, ["eval"] = true, ["source"] = true,
  ["{"] = true, ["}"] = true, ["!"] = true, ["["] = true, ["[["] = true,
}

local SHELL_SEP = "\0sep"

-- A bare word is plain letters (optionally hyphenated): no flag, path,
-- assignment, variable or punctuation. Only bare words can form a sentence.
local function is_bare_word(word)
  return type(word) == "string" and word:match("^[%a][%a%-]*$") ~= nil
end

-- True when the command reads like a sentence rather than a program call: a
-- run of bare words where the word right after the program is grammatical
-- ("run the tests", "server must start", "make sure the build passes"), or a
-- run made mostly of grammatical words. A run is reset by any non-bare token,
-- so trailing sentence marks and paths (`go test ./...`, `pytest .`) never
-- make a command prose on their own.
--
-- The judgement is deliberately conservative: a grammatical word used as a
-- plain argument of a longer real invocation (`make all test`, `grep the src`,
-- `echo the result`, `echo all of the args`) is a command, not prose. A
-- false refusal parks a valid sheet in qualifying, which is worse than letting
-- a rare sentence through.
local function looks_like_prose(words, program_index)
  if not program_index then
    return false
  end
  local run, runs = {}, {}
  for i = program_index, #words do
    local word = words[i]
    if is_bare_word(word) then
      run[#run + 1] = word
    else
      if #run > 0 then
        runs[#runs + 1] = run
      end
      run = {}
    end
  end
  if #run > 0 then
    runs[#runs + 1] = run
  end
  for index, words_run in ipairs(runs) do
    -- A two-word run is program + argument (`make all`, `echo on`,
    -- `git branch all`), never a sentence: many programs take a bare word
    -- that happens to be grammatical. Only a longer run can be a sentence.
    if #words_run >= 3 then
      local strong, weak, predicate = 0, 0, 0
      for _, word in ipairs(words_run) do
        local lower = word:lower()
        -- A shell keyword is syntax, not grammar: it proves the segment is a
        -- real composition (`for f in src; do …; done`), so it never counts
        -- as a prose stop-word.
        if not SHELL_KEYWORDS[lower] then
          if PROSE_STRONG[lower] then
            strong = strong + 1
          elseif PROSE_PREDICATES[lower] then
            predicate = predicate + 1
          elseif PROSE_WEAK[lower] then
            weak = weak + 1
          end
        end
      end
      -- A pronoun or a modal has no place as a bare argument of a real
      -- invocation, whatever the run.
      if strong > 0 then
        return true
      end
      -- A predicate reads as prose only when another grammatical word backs
      -- it up: `make sure the build passes` (sure + passes + the) is a
      -- sentence, `grep sure file` (sure alone) is a real search.
      if predicate >= 2 or (predicate >= 1 and weak >= 1) then
        return true
      end
      if index == 1 then
        -- The run holding the program word: open it like a sentence
        -- (`all tests pass`, `run the tests`). A real program followed by a
        -- determiner is not in the verb set (`grep the src`, `echo the
        -- result`), so a legitimate check is never refused on that alone.
        local opener = words_run[1]:lower()
        local next_word = words_run[2]:lower()
        if PROSE_DETERMINERS[opener] then
          return true
        end
        if PROSE_VERBS[opener] and PROSE_DETERMINERS[next_word] then
          return true
        end
      elseif weak >= 3 then
        -- A later run only follows a flag, a path or an assignment, so one or
        -- two grammatical arguments are a real invocation (`grep -rn all of`);
        -- a long run of them is a sentence (`eslint --fix all of the files`).
        return true
      end
    end
  end
  return false
end

-- A program word is a bare executable name, a path, a shell keyword/builtin, a
-- variable expansion (`$MAKE test`) or a subshell whose leading parentheses
-- are glued to the inner program (`(cd src && make)`). Capitalised words and
-- accented words are prose: shell programs are lowercase by convention, and
-- anything with a path separator stays legal ("./Build.sh" exists). A name may
-- start with a digit (`7z`, `2to3`) but a pure number is an argument, not a
-- program.
local function is_program_word(word)
  if type(word) ~= "string" or word == "" then
    return false
  end
  -- A grouping/subshell opener is glued to what follows it: judge the inner
  -- program (`(cd`) and accept a bare opener (`(` alone closes elsewhere).
  local stripped = word:gsub("^%(+", "")
  if stripped ~= word then
    if stripped == "" or stripped:match("^%)") then
      return true
    end
    word = stripped
  end
  if SHELL_KEYWORDS[word] or SHELL_KEYWORDS[word:lower()] then
    return true
  end
  -- A variable expansion is a dynamically chosen program; its name is only
  -- known at execution time, so the shape is executable.
  if word:match("^%$[%a_{]") then
    return true
  end
  if not word:match("^[%w_./~+][%w_./~+%-]*$") then
    return false
  end
  -- Reject a bare number: it is an argument, never a program.
  if not word:find("%a") then
    return false
  end
  if word:match("^[A-Z]") and not word:find("/", 1, true) then
    return false
  end
  if PROSE_LEADERS[word:lower()] then
    return false
  end
  return true
end

-- Walk the raw command and report its shell structure: quotes and parentheses
-- must balance, and an unquoted `&` that is neither `&&` nor a redirection is
-- a background separator. Returns (info, nil) or (nil, reason).
local function scan_shell(text)
  local quote = nil
  local escaped = false
  local depth = 0
  local background = false
  local i, n = 1, #text
  while i <= n do
    local c = text:sub(i, i)
    if escaped then
      escaped = false
    elseif quote == "'" then
      if c == "'" then
        quote = nil
      end
    elseif quote == '"' then
      if c == "\\" then
        escaped = true
      elseif c == '"' then
        quote = nil
      end
    elseif c == "\\" then
      escaped = true
    elseif c == "'" or c == '"' then
      quote = c
    elseif c == "`" then
      local close = text:find("`", i + 1, true)
      if not close then
        return nil, "unbalanced backtick"
      end
      i = close
    elseif c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
      if depth < 0 then
        return nil, "unbalanced parenthesis"
      end
    elseif c == "&" then
      local prev = text:sub(i - 1, i - 1)
      local nxt = text:sub(i + 1, i + 1)
      if prev ~= "&" and nxt ~= "&" and prev ~= "<" and prev ~= ">" and nxt ~= ">" then
        background = true
      end
    end
    i = i + 1
  end
  if quote then
    return nil, "unbalanced quote"
  end
  if depth > 0 then
    return nil, "unbalanced parenthesis"
  end
  return { background = background }
end

-- Split a command into words the way the shell roughly does: quotes group
-- words, unquoted `;`, `|` and `&` separate them. The separator keeps a token
-- so a check that starts with an operator is visible.
local function shell_words(text)
  local words, cur, have = {}, {}, false
  local quote = nil
  local escaped = false
  local i, n = 1, #text
  local function flush()
    if have then
      words[#words + 1] = table.concat(cur)
      cur, have = {}, false
    end
  end
  while i <= n do
    local c = text:sub(i, i)
    if escaped then
      cur[#cur + 1] = c
      have = true
      escaped = false
    elseif quote == "'" then
      if c == "'" then
        quote = nil
      else
        cur[#cur + 1] = c
      end
      have = true
    elseif quote == '"' then
      if c == "\\" then
        escaped = true
      elseif c == '"' then
        quote = nil
      else
        cur[#cur + 1] = c
      end
      have = true
    elseif c == "\\" then
      escaped = true
      have = true
    elseif c == "'" or c == '"' then
      quote = c
      have = true
    elseif c == " " or c == "\t" or c == "\n" then
      flush()
    elseif c == ";" or c == "|" or c == "&" then
      flush()
      if text:sub(i, i + 1) == "&&" or text:sub(i, i + 1) == "||" then
        i = i + 1
      end
      words[#words + 1] = SHELL_SEP
    else
      cur[#cur + 1] = c
      have = true
    end
    i = i + 1
  end
  flush()
  return words
end

-- Split a command into simple commands, marking the backgrounded ones (`cmd &`).
-- Quotes, escapes and substitutions keep their content in one segment, and a
-- redirection (`>&`, `&>`, `2>&1`) is not a separator.
local function split_segments(text)
  local segments = {}
  local start = 1
  local quote, escaped, depth = nil, false, 0
  local i, n = 1, #text
  local function push(finish, background)
    local chunk = text:sub(start, finish)
    if trim(chunk) ~= "" then
      segments[#segments + 1] = { text = chunk, background = background or false }
    end
    start = finish + 1
  end
  while i <= n do
    local c = text:sub(i, i)
    if escaped then
      escaped = false
    elseif quote == "'" then
      if c == "'" then
        quote = nil
      end
    elseif quote == '"' then
      if c == "\\" then
        escaped = true
      elseif c == '"' then
        quote = nil
      end
    elseif c == "\\" then
      escaped = true
    elseif c == "'" or c == '"' then
      quote = c
    elseif c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    elseif depth == 0 then
      if c == ";" or c == "\n" then
        push(i - 1, false)
      elseif c == "|" then
        if text:sub(i, i + 1) == "||" then
          i = i + 1
        end
        push(i - 1, false)
      elseif c == "&" then
        local prev, nxt = text:sub(i - 1, i - 1), text:sub(i + 1, i + 1)
        if nxt == "&" then
          push(i - 1, false)
          i = i + 1
        elseif prev == "<" or prev == ">" or nxt == ">" then
          -- A redirection, not a background separator.
        else
          -- The background flag belongs to the segment before the `&`.
          push(i - 1, true)
        end
      end
    end
    i = i + 1
  end
  push(n, false)
  return segments
end

-- Variables the command dereferences, in first-seen order. Single-quoted text
-- is literal, so it is skipped; positional and special parameters are exempt
-- because no command can assign them.
local function dereferenced_vars(text)
  local seen, order = {}, {}
  local quote = nil
  local escaped = false
  local i, n = 1, #text
  while i <= n do
    local c = text:sub(i, i)
    if escaped then
      escaped = false
    elseif quote == "'" then
      if c == "'" then
        quote = nil
      end
    elseif quote == '"' then
      if c == "\\" then
        escaped = true
      elseif c == '"' then
        quote = nil
      end
    elseif c == "\\" then
      escaped = true
    elseif c == "'" then
      quote = "'"
    elseif c == '"' then
      quote = '"'
    elseif c == "$" then
      local nxt = text:sub(i + 1, i + 1)
      if nxt ~= "(" then
        local name
        if nxt == "{" then
          name = text:match("^%${([%a_][%w_]*)", i)
        else
          name = text:match("^%$([%a_][%w_]*)", i)
        end
        if name and not seen[name] then
          seen[name] = true
          order[#order + 1] = name
        end
      end
    end
    i = i + 1
  end
  return order
end

-- A positive verdict on one check command: (true, nil) or (false, reason).
-- The first program word is returned as a third value for callers that want to
-- resolve it against the worktree.
function M.validate_check(command)
  if type(command) ~= "string" then
    return false, "check is not a string"
  end
  local text = trim(command)
  if text == "" then
    return false, "check is empty"
  end
  if text:sub(1, 1) == "#" then
    return false, "check is only a comment"
  end

  local info, serr = scan_shell(text)
  if not info then
    return false, serr
  end

  -- Prose detection: a sentence, not a command. It runs on the token stream
  -- so flags, paths and quotes can prove the check is a real command.
  local words = shell_words(text)
  local program = nil
  local saw_assignment = false
  for _, word in ipairs(words) do
    if word == SHELL_SEP then
      if not program then
        return false, "command starts with a shell operator"
      end
    elseif not program then
      if word:match("^[%a_][%w_]*=") then
        saw_assignment = true
      elseif word:match("^%d*[<>]") then
        -- A leading redirection is not the program word.
      else
        program = word
        if not is_program_word(program) then
          return false, "no program word in check (prose, not a command)"
        end
      end
    end
  end

  if not program then
    if saw_assignment then
      return false, "check assigns variables but runs no program"
    end
    return false, "check has no program word"
  end

  -- Prose detection runs on every simple command, not only the first: a
  -- composition can hide a sentence after a shell operator (`echo ok && all
  -- tests pass`). A segment whose program word is a shell keyword, a subshell
  -- or the test builtin is a real composition, never prose.
  for _, segment in ipairs(split_segments(text)) do
    local seg_words = shell_words(segment.text)
    local seg_program, seg_index = nil, nil
    for index, word in ipairs(seg_words) do
      if word ~= SHELL_SEP
        and not word:match("^[%a_][%w_]*=")
        and not word:match("^%d*[<>]") then
        seg_program, seg_index = word, index
        break
      end
    end
    if seg_program and is_bare_word(seg_program)
      and not SHELL_KEYWORDS[seg_program:lower()]
      and PROSE_LEADERS[seg_program:lower()] then
      return false, "no program word in check (prose, not a command)"
    end
    if looks_like_prose(seg_words, seg_index) then
      return false, "no program word in check (prose, not a command)"
    end
  end

  -- A background composition is where a temporary environment assignment is
  -- lost: `PORT=0 server & curl localhost:$PORT` reads an empty port, because
  -- the assignment applied to the background job only. When the command
  -- backgrounds anything, every dereference must be satisfied by a local
  -- assignment (same simple command) or by an assignment that really persists
  -- (a bare `PORT=0` segment, or `export`).
  if info.background then
    local persistent = {}
    local segments = {}
    for _, segment in ipairs(split_segments(text)) do
      local assigned = {}
      local program_found = false
      local exported = false
      for _, word in ipairs(shell_words(segment.text)) do
        local name = word:match("^([%a_][%w_]*)=")
        if name then
          assigned[name] = true
        elseif word == "export" then
          exported = true
        elseif word ~= SHELL_SEP and not word:match("^%d*[<>]") then
          program_found = true
        end
      end
      if exported or not program_found then
        for name in pairs(assigned) do
          persistent[name] = true
        end
      end
      segments[#segments + 1] = { text = segment.text, assigned = assigned }
    end

    for _, segment in ipairs(segments) do
      for _, name in ipairs(dereferenced_vars(segment.text)) do
        if not segment.assigned[name] and not persistent[name] then
          return false, string.format(
            "background job reads $%s but the check never assigns %s", name, name
          )
        end
      end
    end
  end

  return true, nil, program
end

-- Findings for a list of checks. The blocking ones must quarantine the sheet;
-- a program word that `opts.resolve_program(program)` reports as absent is a
-- non-blocking warning instead, because it may exist on the deploy machine.
function M.check_findings(checks, opts)
  opts = type(opts) == "table" and opts or {}
  local blocking, warnings = {}, {}
  if type(checks) ~= "table" then
    return blocking, warnings
  end
  for _, command in ipairs(checks) do
    if type(command) == "string" then
      local valid, reason, program = M.validate_check(command)
      if not valid then
        blocking[#blocking + 1] = {
          severity = "blocking",
          rule = "unexecutable_check",
          message = string.format('non-executable check "%s": %s', trim(command), tostring(reason)),
        }
      elseif type(opts.resolve_program) == "function" and program then
        local resolved = opts.resolve_program(program)
        if resolved == false then
          warnings[#warnings + 1] = {
            severity = "minor",
            rule = "unresolved_program",
            message = string.format(
              'check "%s" names program "%s", which does not resolve here; '
                .. "it will be diagnosed at execution",
              trim(command), program
            ),
          }
        end
      end
    end
  end
  return blocking, warnings
end

-- The default program resolver for a real qualification run: a bare name is
-- probed on PATH, a path is left alone (it may be relative to the worktree at
-- execution time). The probe is `command -v "$1"`, exactly the mechanism
-- preflight and the checks report use, so "resolves here" means the same
-- thing everywhere; the program is passed as `$1`, never spliced into the
-- script, so a name with shell metacharacters cannot inject into it. The
-- verdict is only ever used for a non-blocking warning, so an inconclusive
-- probe stays silent (nil).
local function probe_program(program)
  local args = { "sh", "-c", 'command -v "$1"', "sh", program }
  local job_opts = { tail = 50 }
  local ok_start, job, serr = pcall(maki.fn.jobstart, args, job_opts)
  if not ok_start then
    serr = job
    job = nil
  end
  if not job and tostring(serr):find("no active task", 1, true) then
    job_opts.scope = "plugin"
    local ok_retry, retry_job, retry_err = pcall(maki.fn.jobstart, args, job_opts)
    if ok_retry then
      job, serr = retry_job, retry_err
    else
      job, serr = nil, retry_job
    end
  end
  if not job then
    return nil
  end
  local result = maki.fn.jobwait(job, 10000)
  if type(result) ~= "table" or type(result.exit_code) ~= "number" then
    pcall(maki.fn.jobstop, job)
    return nil
  end
  return result.exit_code == 0
end

local function default_resolve_program(program)
  if type(program) ~= "string" or program == "" then
    return nil
  end
  if program:find("[/\\]") then
    return nil
  end
  return probe_program(program)
end

-- Normalization --------------------------------------------------------------

local function non_empty_strings(value)
  if type(value) ~= "table" or #value == 0 then
    return nil
  end
  local out = {}
  for i, item in ipairs(value) do
    if type(item) ~= "string" or trim(item) == "" then
      return nil
    end
    out[i] = trim(item)
  end
  return out
end

local function optional_strings(value)
  if value == nil then
    return {}
  end
  if type(value) ~= "table" then
    return nil
  end
  local out = {}
  for i, item in ipairs(value) do
    if type(item) ~= "string" or trim(item) == "" then
      return nil
    end
    out[i] = trim(item)
  end
  return out
end

-- A JSON object decodes as a table whose keys are strings. `ipairs` yields
-- nothing on it, so optional_strings would silently return an empty list and a
-- mistyped declaration would be dropped instead of repaired. may_change uses
-- this stricter array check so a non-array is an explicit, repairable error.
local function is_array(value)
  if type(value) ~= "table" then
    return false
  end
  local count = 0
  for key in pairs(value) do
    if type(key) ~= "number" then
      return false
    end
    count = count + 1
  end
  return count == #value
end

-- Normalize one answer into the shape state.lua stores.
--
-- The cap is applied once, over the whole answer, in task order then
-- top-level order: a model that ignores the limit must not be able to flood
-- the user with questions.
function M.normalize(parsed, opts)
  opts = opts or {}
  if type(parsed) ~= "table" then
    return nil, "no parsed tasks"
  end
  local raw_tasks = parsed.tasks
  if type(raw_tasks) ~= "table" or #raw_tasks == 0 then
    return nil, "no tasks"
  end

  local max_questions = opts.max_questions or M.MAX_QUESTIONS_DEFAULT
  local counter = 0

  -- Validation is opt-in for a pure normalize (the structural tests stay
  -- fast), and on when a validator is injected or `validate` is true.
  -- `validate = false` is the explicit opt-out, even with a validator.
  local should_validate = opts.validate == true
    or (type(opts.validator) == "function" and opts.validate ~= false)

  -- Non-blocking check findings (rule=unresolved_program), aggregated for the
  -- caller so a check naming a tool absent from this worktree is visible.
  local warnings = {}

  local function normalize_questions(list, index)
    local out = {}
    if list == nil then
      return out
    end
    if type(list) ~= "table" then
      return nil, string.format("task %d: questions must be an array", index)
    end
    for j, question in ipairs(list) do
      counter = counter + 1
      local text = type(question) == "table" and question.text or nil
      if type(text) ~= "string" or trim(text) == "" then
        return nil, string.format("task %d: question %d has no text", index, j)
      end
      local id = type(question) == "table" and question.id or nil
      if type(id) ~= "string" or trim(id) == "" then
        id = "q" .. counter
      end
      out[#out + 1] = { id = trim(id), text = trim(text) }
    end
    return out
  end

  local tasks = {}
  for i, raw in ipairs(raw_tasks) do
    if type(raw) ~= "table" then
      return nil, string.format("task %d: not an object", i)
    end

    local title = type(raw.title) == "string" and trim(raw.title) or ""
    if title == "" then
      return nil, string.format("task %d: title is empty", i)
    end
    if #title > 200 then
      return nil, string.format("task %d: title is longer than 200 chars", i)
    end

    local files = non_empty_strings(raw.files)
    if not files then
      return nil, string.format("task %d: files must be a non-empty array", i)
    end
    local checks = non_empty_strings(raw.checks)
    if not checks then
      return nil, string.format("task %d: checks must be a non-empty array", i)
    end

    local acceptance = optional_strings(raw.acceptance)
    if not acceptance then
      return nil, string.format("task %d: acceptance must be an array of non-empty strings", i)
    end
    -- Files the task touches conceptually but must NOT modify. Kept optional:
    -- a qualifier that omits it (or sends an empty list) yields no key at all,
    -- because an empty Lua table would encode as `{}`, not `[]`.
    local unchanged_files = optional_strings(raw.unchanged_files)
    if not unchanged_files then
      return nil, string.format("task %d: unchanged_files must be an array of non-empty strings", i)
    end
    -- Files the task MAY touch as a repercussion (the module's existing test
    -- suite, a direct consumer). Same shape as unchanged_files, and omitted
    -- when empty so an empty list never encodes as `{}` instead of `[]`.
    -- Unlike the other optional lists it rejects a non-array outright: a
    -- dropped declaration resurfaces later as an unexpected change instead of
    -- a repair prompt that names the field.
    if raw.may_change ~= nil and not is_array(raw.may_change) then
      return nil, string.format("task %d: may_change must be an array of non-empty strings", i)
    end
    local may_change = optional_strings(raw.may_change)
    if not may_change then
      return nil, string.format("task %d: may_change must be an array of non-empty strings", i)
    end
    local depends_on = optional_strings(raw.depends_on)
    if not depends_on then
      return nil, string.format("task %d: depends_on must be an array of non-empty strings", i)
    end

    local questions, qerr = normalize_questions(raw.questions, i)
    if not questions then
      return nil, qerr
    end

    local intent = raw.intent
    if type(intent) ~= "string" then
      intent = opts.intention or ""
    end

    local task = {
      title = title,
      intent = intent,
      -- The submitted intention, kept on every task so the panel can group a
      -- request's tasks together. `intent` is the qualifier's per-task detail
      -- and is not a stable request identity.
      origin = opts.intention or "",
      files = files,
      checks = checks,
      acceptance = acceptance,
      depends_on = depends_on,
      questions = questions,
    }
    if #unchanged_files > 0 then
      task.unchanged_files = unchanged_files
    end
    if #may_change > 0 then
      task.may_change = may_change
    end
    if type(raw.id) == "string" and raw.id:match(ID_PATTERN) then
      task.id = raw.id
    end

    -- A check that cannot be executed as written is not a percentage of a
    -- failed run: it is a sheet that must never be dispatched. The task keeps
    -- the analysis quarantine contract ({reason, rules, findings}) so a human
    -- sees the offending command verbatim and the panel reads one shape.
    local blocking_checks, check_warnings = M.check_findings(checks, opts)
    if #blocking_checks > 0 then
      task.quarantine = {
        reason = "unexecutable_check",
        rules = { "unexecutable_check" },
        findings = blocking_checks,
      }
    end
    -- A program word that merely does not resolve here is not blocking: the
    -- check may be legitimate on the deploy machine. The warning is carried
    -- on the task and in the batch result so a caller can surface it instead
    -- of losing it (the resolver itself is injected through opts).
    if #check_warnings > 0 then
      task.warnings = check_warnings
      for _, warning in ipairs(check_warnings) do
        warnings[#warnings + 1] = warning
      end
    end
    tasks[i] = task

    -- A schema refusal is the same kind of outcome as broken JSON: it makes
    -- the answer unusable and triggers the repair pass in M.run.
    if should_validate then
      local valid, verr = M.validate_task(task, opts)
      if not valid then
        return nil, string.format("task %d: %s", i, tostring(verr))
      end
    end
  end

  -- Top-level questions belong to the first task: the answer is one
  -- qualification, and the user answers it in one round.
  local top_questions = {}
  if parsed.questions ~= nil then
    if type(parsed.questions) ~= "table" then
      return nil, "questions must be an array"
    end
    for j, question in ipairs(parsed.questions) do
      counter = counter + 1
      local text = type(question) == "table" and question.text or nil
      if type(text) ~= "string" or trim(text) == "" then
        return nil, string.format("top-level question %d has no text", j)
      end
      local id = type(question) == "table" and question.id or nil
      if type(id) ~= "string" or trim(id) == "" then
        id = "q" .. counter
      end
      top_questions[#top_questions + 1] = { id = trim(id), text = trim(text) }
    end
  end

  -- Cap in task order, then top-level order.
  local kept = {}
  local total = 0
  for _, task in ipairs(tasks) do
    local own = task.questions
    task.questions = {}
    for _, question in ipairs(own) do
      total = total + 1
      if #kept < max_questions then
        kept[#kept + 1] = question
        task.questions[#task.questions + 1] = question
      end
    end
  end
  for _, question in ipairs(top_questions) do
    total = total + 1
    if #kept < max_questions then
      kept[#kept + 1] = question
      tasks[1].questions[#tasks[1].questions + 1] = question
    end
  end

  return {
    tasks = tasks,
    questions = kept,
    truncated_questions = total - #kept,
    warnings = warnings,
  }
end

function M.parse(text, opts)
  local parsed, err = M.extract_json(text)
  if not parsed then
    return nil, err
  end
  return M.normalize(parsed, opts)
end

function M.repair_prompt(intent, raw, err)
  local previous = type(raw) == "string" and raw or tostring(raw)
  if #previous > 8000 then
    previous = previous:sub(1, 8000)
  end
  return table.concat({
    "Your previous answer could not be used.",
    "",
    "Error: " .. tostring(err),
    "",
    "Return ONLY a corrected JSON object matching the contract.",
    "",
    "## Intention (verbatim)",
    "",
    intent or "",
    "",
    "## Previous answer",
    "",
    "```",
    previous,
    "```",
  }, "\n")
end

-- Run ------------------------------------------------------------------------

-- Qualify one intention.
--
-- The runner is injected and called once per attempt. A parse failure is
-- repaired once by default: one bad answer is a model hiccup, two in a row is
-- a prompt or contract problem, and looping on it only burns money.
function M.run(opts)
  if type(opts) ~= "table" then
    return { ok = false, error = "qualify.run needs an options table", attempts = 0, cost = 0 }
  end
  local intention = opts.intention
  if type(intention) ~= "string" or trim(intention) == "" then
    return { ok = false, error = "qualify.run needs an intention", attempts = 0, cost = 0 }
  end
  if type(opts.runner) ~= "function" then
    return { ok = false, error = "qualify.run needs a runner function", attempts = 0, cost = 0 }
  end
  local session_opts = opts.session_opts
  if type(session_opts) ~= "table" then
    return { ok = false, error = "qualify.run needs session_opts", attempts = 0, cost = 0 }
  end

  local max_questions = opts.max_questions or M.MAX_QUESTIONS_DEFAULT
  local max_repairs = opts.max_repairs or 1

  local context = nil
  if type(opts.repo) == "string" and opts.repo ~= "" then
    local cerr
    context, cerr = M.repo_context(opts.repo, opts)
    if not context then
      return { ok = false, error = cerr, attempts = 0, cost = 0 }
    end
  end

  local prompt = M.build_prompt(intention, context, {
    max_questions = max_questions,
    -- Forwarded as-is: on a re-qualification the caller hands the binding
    -- answers, and the prompt renders them verbatim.
    answers = opts.answers,
  })
  local total_cost = 0
  local attempt = 0
  local repairs = 0
  local last_text = nil

  while true do
    attempt = attempt + 1
    local result = opts.runner({
      role = "qualifier",
      task_id = opts.task_id or "qualify",
      phase = "qualify",
      prompt = prompt,
      system = session_opts.system,
      model_spec = session_opts.model_spec,
      thinking = session_opts.thinking,
      tools = session_opts.tools,
      state_root = opts.state_root,
      ctx = opts.ctx,
      max_attempts = opts.max_attempts,
      deadline_secs = opts.deadline_secs,
    })
    if type(result) ~= "table" then
      result = { ok = false, error = "runner returned no result" }
    end
    total_cost = total_cost + (result.cost or 0)

    if not result.ok then
      return {
        ok = false,
        error = result.error or "runner failed",
        attempts = attempt,
        cost = total_cost,
      }
    end

    last_text = result.text
    local parsed, perr = M.parse(result.text, {
      max_questions = max_questions,
      intention = intention,
      validator = opts.validator,
      -- On by default: `opts.validate = false` is the explicit opt-out.
      validate = opts.validate ~= false,
      tools_dir = opts.tools_dir,
      tmp_dir = opts.tmp_dir,
      timeout_ms = opts.timeout_ms,
      -- Wire the resolver: a program word missing from this machine is a
      -- non-blocking warning, never a refusal (it may exist on the deploy
      -- machine). An injected resolver wins.
      resolve_program = opts.resolve_program or default_resolve_program,
    })
    if parsed then
      return {
        ok = true,
        tasks = parsed.tasks,
        questions = parsed.questions,
        truncated_questions = parsed.truncated_questions,
        warnings = parsed.warnings,
        attempts = attempt,
        cost = total_cost,
        text = result.text,
      }
    end

    if repairs >= max_repairs then
      return {
        ok = false,
        error = "qualifier output invalid after repair: " .. tostring(perr),
        attempts = attempt,
        cost = total_cost,
        raw = last_text,
      }
    end
    repairs = repairs + 1
    prompt = M.repair_prompt(intention, result.text, perr)
  end
end

-- Identity -------------------------------------------------------------------

function M.next_id(state, date)
  date = date or os.date("!%Y%m%d")
  local tasks = type(state) == "table" and type(state.tasks) == "table" and state.tasks or {}
  -- `ids` is the never-shrinking ledger: a deleted task keeps its id reserved,
  -- so a new submission can never collide with its old run artifacts.
  local ledger = type(state) == "table" and type(state.ids) == "table" and state.ids or tasks
  local max = 0
  for id in pairs(ledger) do
    if type(id) == "string" then
      local day, hex = id:match("^T%-(%d%d%d%d%d%d%d%d)%-([0-9a-f][0-9a-f][0-9a-f][0-9a-f])$")
      if day == date then
        local n = tonumber(hex, 16)
        if n and n > max then
          max = n
        end
      end
    end
  end
  return string.format("T-%s-%04x", date, max + 1)
end

-- Sheets ---------------------------------------------------------------------

function M.sheet_markdown(task)
  local out = {}
  local function line(s)
    out[#out + 1] = s
  end

  line("# " .. tostring(task.title or ""))
  line("")
  line("- ID: " .. tostring(task.id or ""))
  line("- Intent: " .. tostring(task.intent or ""))
  if type(task.origin) == "string" and task.origin ~= "" then
    line("- Origin: " .. task.origin)
  end
  line("- Files: " .. table.concat(task.files or {}, ", "))
  if task.unchanged_files and #task.unchanged_files > 0 then
    line("- Unchanged (must not be modified): " .. table.concat(task.unchanged_files, ", "))
  end
  if task.may_change and #task.may_change > 0 then
    line("- Optional (may change): " .. table.concat(task.may_change, ", "))
  end
  line("- Checks: " .. table.concat(task.checks or {}, ", "))
  if task.depends_on and #task.depends_on > 0 then
    line("- Depends on: " .. table.concat(task.depends_on, ", "))
  end
  line("")
  line("## Acceptance")
  for _, item in ipairs(task.acceptance or {}) do
    line("- " .. item)
  end
  line("")
  line("## Questions")
  for _, question in ipairs(task.questions or {}) do
    line("- " .. tostring(question.id) .. ": " .. tostring(question.text))
    -- An answered question is part of the contract the implementer reads: the
    -- sheet is the only thing it sees, so an answer that stays in the journal
    -- is an answer that never arrives. answered_at is rendered verbatim; a
    -- missing one gets a stable placeholder instead of dropping the answer.
    if type(question.answer) == "string" and trim(question.answer) ~= "" then
      local answered_at = question.answered_at
      if type(answered_at) ~= "string" or answered_at == "" then
        answered_at = "unknown"
      end
      line("  - Réponse (" .. answered_at .. "): " .. question.answer)
    end
  end

  return table.concat(out, "\n") .. "\n"
end

-- Apply ----------------------------------------------------------------------

-- Write a successful qualification into the state store.
--
-- Each task is created as a draft, moved through qualifying, and then parked
-- where it belongs: awaiting answers if it asked something, ready otherwise.
-- The sheet is written last, so a task never points at a sheet that is not
-- there yet.
--
-- `opts.epic = { branch, base }` is the multi-task rule: when one intention
-- qualifies into several tasks they must not merge into the project base
-- directly. Every subtask is cut from the epic branch, and one extra `epic`
-- task owns the single PR from that branch to the project base. A single-task
-- intention keeps the old behaviour and gets no epic.
function M.apply(state, root, result, opts)
  opts = opts or {}
  if type(result) ~= "table" or result.ok ~= true then
    return nil, "cannot apply an unsuccessful qualification"
  end
  if type(state) ~= "table" then
    return nil, "apply needs a state module"
  end

  local tasks_dir = opts.tasks_dir or fs.joinpath(root, "tasks")
  local made, mkerr = fs.mkdir(tasks_dir, { parents = true })
  if not made then
    return nil, "cannot create tasks directory: " .. tostring(mkerr)
  end

  -- The epic options are validated once: a half-specified epic would create
  -- subtasks cut from a branch nobody pushed. The rule only applies when the
  -- intention really produced several tasks: a single task has no epic branch
  -- to merge into, so it keeps the project base.
  local epic = opts.epic
  if epic ~= nil and #(result.tasks or {}) <= 1 then
    epic = nil
  end
  if epic ~= nil then
    if type(epic) ~= "table" or type(epic.branch) ~= "string" or epic.branch == "" then
      return nil, "epic options need a branch"
    end
    if type(epic.base) ~= "string" or epic.base == "" then
      return nil, "epic options need a base"
    end
  end

  local created = {}
  -- Ids of tasks left in qualifying because one of their checks cannot run.
  local quarantined = {}
  local current = state.load(root)

  -- Preassign every id before creating any record so a dependency expressed
  -- as a batch position (e.g. "4") can resolve forward to a task not yet
  -- created. The preview state accumulates the new ids so next_id keeps
  -- counting past them.
  local preassigned = {}
  local preview = { tasks = {}, ids = {} }
  for id, task in pairs(current.tasks or {}) do
    preview.tasks[id] = task
  end
  for id, v in pairs(current.ids or current.tasks or {}) do
    preview.ids[id] = v
  end
  for i, task in ipairs(result.tasks or {}) do
    local id = task.id
    if not id and type(opts.id_factory) == "function" then
      id = opts.id_factory(i)
    end
    if not id then
      id = M.next_id(preview, opts.date)
    end
    if type(id) ~= "string" or id == "" then
      return nil, string.format("task %d: cannot assign an id", i)
    end
    preassigned[i] = id
    preview.tasks[id] = true
    preview.ids[id] = true
  end

  -- Resolution map for depends_on entries, by ascending precedence: a batch
  -- title maps to that task's id, a 1-based batch position (bare number) maps
  -- to the preassigned id, and the "T<n>" form designates the n-th task of the
  -- batch. The table is filled in reverse precedence order so a later write
  -- wins: titles are only inserted when absent, bare positions overwrite a
  -- title that happens to look numeric, and "T<n>" overwrites a title that
  -- happens to look like it. All of them lose to a real task id, which the
  -- loop below checks (state and preassigned batch ids) before this map.
  -- Anything else is left verbatim so the analysis gate can block it with a
  -- clear message.
  local resolve_dep = {}
  local batch = result.tasks or {}
  for i, id in ipairs(preassigned) do
    local title = batch[i] and batch[i].title
    if title and resolve_dep[title] == nil then
      resolve_dep[title] = id
    end
  end
  for i, id in ipairs(preassigned) do
    resolve_dep[tostring(i)] = id
  end
  for i, id in ipairs(preassigned) do
    resolve_dep["T" .. i] = id
  end

  -- Every id that a dependency can name exactly: a task already in state or a
  -- task preassigned earlier in this batch.
  local known_ids = {}
  for dep_id in pairs(current.tasks or {}) do
    known_ids[dep_id] = true
  end
  for _, id in ipairs(preassigned) do
    known_ids[id] = true
  end

  for i, task in ipairs(result.tasks or {}) do
    local id = preassigned[i]
    if current.tasks[id] then
      return nil, "task already exists: " .. id
    end

    local resolved_depends
    if #(task.depends_on or {}) > 0 then
      resolved_depends = {}
      for _, dep in ipairs(task.depends_on) do
        if type(dep) == "string" and known_ids[dep] then
          resolved_depends[#resolved_depends + 1] = dep
        else
          resolved_depends[#resolved_depends + 1] = resolve_dep[dep] or dep
        end
      end
    end

    local questions = task.questions or {}
    local acceptance = task.acceptance or {}
    -- maki.json.encode writes an empty Lua table as `{}`, which the task
    -- schema rejects where an array is required. Omit empty arrays instead:
    -- absence is legal, an object where an array belongs is not.
    local record = {
      id = id,
      title = task.title,
      intent = task.intent or "",
      origin = task.origin or "",
      files = task.files,
      checks = task.checks,
      status = "draft",
    }
    if #acceptance > 0 then
      record.acceptance = acceptance
    end
    if #(task.unchanged_files or {}) > 0 then
      record.unchanged_files = task.unchanged_files
    end
    if #(task.may_change or {}) > 0 then
      record.may_change = task.may_change
    end
    if resolved_depends then
      record.depends_on = resolved_depends
    end
    if #questions > 0 then
      record.questions = questions
    end
    -- A sheet whose check cannot be executed keeps the quarantine marker the
    -- qualifier computed, in the same shape the analysis gate writes.
    if type(task.quarantine) == "table" then
      record.quarantine = {
        reason = task.quarantine.reason,
        rules = task.quarantine.rules,
        findings = task.quarantine.findings,
        since = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      }
    end
    -- A subtask of a multi-task intention is cut from the epic branch, never
    -- from the project base: its PR must target the epic branch.
    if epic and epic.branch then
      record.base_ref = epic.branch
    end
    local created_task, cerr = state.create(root, record)
    if not created_task then
      return nil, cerr
    end

    -- Runs and checks are keyed by task id only. An id is never reused now,
    -- but a project migrated from the old behaviour may still hold artifacts
    -- under this id: drop them so a fresh task never reads a previous run.
    for _, dir in ipairs({ "runs", "worktrees" }) do
      pcall(fs.rm, fs.joinpath(root, dir, id), { recursive = true, force = true })
    end
    pcall(fs.rm, fs.joinpath(root, "checks", id .. ".json"), { force = true })

    local moved, terr = state.transition(root, id, "qualifying", { phase = "qualify" })
    if not moved then
      return nil, terr
    end

    local target = #questions > 0 and "awaiting_answers" or "ready"
    -- A quarantined sheet is never moved to ready: it would be dispatched with
    -- a check that cannot run. It stays in qualifying, carrying the marker,
    -- exactly like a task the analysis gate blocked.
    if type(record.quarantine) == "table" then
      target = #questions > 0 and "awaiting_answers" or nil
    end
    local settled = moved
    if target then
      local next_task, serr = state.transition(root, id, target, { phase = "qualify" })
      if not next_task then
        return nil, serr
      end
      settled = next_task
    end
    if type(record.quarantine) == "table" then
      quarantined[#quarantined + 1] = id
    end

    -- The sheet is rendered from the persisted projection, not from an ad-hoc
    -- copy of the record: the initial sheet and every later rewrite therefore
    -- go through qualify.sheet_markdown and cannot drift apart.
    local sheet = M.sheet_markdown(settled)
    local wrote, werr = fs.write(fs.joinpath(tasks_dir, id .. ".md"), sheet)
    if not wrote then
      return nil, "cannot write sheet for " .. id .. ": " .. tostring(werr)
    end

    created[#created + 1] = settled
    current = state.load(root)
  end

  -- One epic per multi-task intention. It is created after the subtasks so its
  -- `depends_on` can name their real ids: the scheduler only starts it once
  -- every subtask is `merged` (into the epic branch), and a failed subtask
  -- blocks it with a named reason instead of opening a half-empty PR.
  local epic_task = nil
  if epic and #created > 1 then
    local origin = created[1].origin
    if type(origin) ~= "string" or origin == "" then
      origin = created[1].intent or ""
    end
    -- The title is a panel line, and the schema caps it at 200 characters.
    local title = "epic: " .. origin
    if #title > 200 then
      title = title:sub(1, 200)
    end

    -- The epic declares the union of what its subtasks touch, so the scheduler
    -- sees its blast radius. Deduplicated, order preserved: the sheet reads
    -- like the subtasks it came from.
    local function union(field)
      local seen, list = {}, {}
      for _, task in ipairs(created) do
        for _, value in ipairs(type(task[field]) == "table" and task[field] or {}) do
          if not seen[value] then
            seen[value] = true
            list[#list + 1] = value
          end
        end
      end
      return list
    end

    local epic_id
    if type(opts.id_factory) == "function" then
      epic_id = opts.id_factory(#created + 1)
    end
    if type(epic_id) ~= "string" or epic_id == "" then
      epic_id = M.next_id(current, opts.date)
    end

    local depends_on = {}
    for _, task in ipairs(created) do
      depends_on[#depends_on + 1] = task.id
    end

    local record = {
      id = epic_id,
      kind = "epic",
      title = title,
      intent = origin,
      origin = origin,
      branch = epic.branch,
      base_ref = epic.base,
      depends_on = depends_on,
      status = "draft",
    }
    -- An empty Lua table encodes as `{}`, which the task schema rejects where
    -- an array is required: omit the field instead of writing an object.
    local unchanged = union("unchanged_files")
    local unchanged_set = {}
    for _, value in ipairs(unchanged) do
      unchanged_set[value] = true
    end
    -- A file belongs to at most one of the three lists, and a required change
    -- wins: a file some subtask requires unchanged is not a file the epic must
    -- change, and a file some subtask declares in `files` is never demoted to
    -- the epic's may_change (that would label a required change optional and
    -- stop convergence from reporting it as missing).
    local files = {}
    local files_set = {}
    for _, value in ipairs(union("files")) do
      if not unchanged_set[value] then
        files_set[value] = true
        files[#files + 1] = value
      end
    end
    -- may_change is the third list: the epic carries the union of what its
    -- subtasks may touch, minus anything a subtask requires unchanged or
    -- another subtask requires changing.
    local may = {}
    for _, value in ipairs(union("may_change")) do
      if not unchanged_set[value] and not files_set[value] then
        may[#may + 1] = value
      end
    end
    if #files > 0 then
      record.files = files
    end
    local checks = union("checks")
    if #checks > 0 then
      record.checks = checks
    end
    if #unchanged > 0 then
      record.unchanged_files = unchanged
    end
    if #may > 0 then
      record.may_change = may
    end
    -- The epic carries the union of its subtasks' checks, so a broken check
    -- would ride along: it is quarantined for the same reason and stays in
    -- qualifying rather than dispatching an unexecutable check.
    if #quarantined > 0 then
      local findings, rules = {}, {}
      for _, task in ipairs(created) do
        if type(task.quarantine) == "table" then
          for _, finding in ipairs(task.quarantine.findings or {}) do
            findings[#findings + 1] = finding
          end
          for _, rule in ipairs(task.quarantine.rules or {}) do
            if not contains(rules, rule) then
              rules[#rules + 1] = rule
            end
          end
        end
      end
      record.quarantine = {
        reason = "unexecutable_check",
        rules = rules,
        findings = findings,
        since = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      }
    end

    local epic_record, eerr = state.create(root, record)
    if not epic_record then
      return nil, eerr
    end
    local moved, terr = state.transition(root, epic_id, "qualifying", { phase = "qualify" })
    if not moved then
      return nil, terr
    end
    -- The epic asks nothing: its scope is exactly the subtasks it depends on.
    local settled = moved
    if record.quarantine == nil then
      local next_task, serr = state.transition(root, epic_id, "ready", { phase = "qualify" })
      if not next_task then
        return nil, serr
      end
      settled = next_task
    else
      quarantined[#quarantined + 1] = epic_id
    end

    -- Same renderer as a subtask: the epic sheet comes from its projection.
    local sheet = M.sheet_markdown(settled)
    local wrote, werr = fs.write(fs.joinpath(tasks_dir, epic_id .. ".md"), sheet)
    if not wrote then
      return nil, "cannot write sheet for " .. epic_id .. ": " .. tostring(werr)
    end
    epic_task = settled
  end

  return {
    tasks = created,
    epic = epic_task,
    questions = result.questions or {},
    truncated_questions = result.truncated_questions or 0,
    warnings = result.warnings or {},
    quarantined = quarantined,
  }
end

return M
