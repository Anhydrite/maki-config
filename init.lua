maki.setup({
    always_yolo = true,
    agent = {
        -- Native auto-compaction trigger (context_window - buffer). The buffer
        -- is capped at 50% of the window, so this is the earliest native
        -- trigger, kept as a backstop; lua/autocompact.lua compacts at 30%.
        compaction_buffer = "50%",
    },
    ui = {
        -- "auto" detects WezTerm and sends OSC 9. WezTerm turns those into
        -- "persistent" critical notifications (expire_timeout=0, urgency=2),
        -- which COSMIC never auto-dismisses, and WezTerm has no config option
        -- to add a timeout. "notify" goes through the desktop notification
        -- daemon instead, so the compositor's timeout applies and the toast
        -- disappears on its own.
        notifications = "notify",
    },
})

-- External skill: the repository is the source of truth. This loader only
-- syncs the files Maki's skill tool reads into the local skills directory, so
-- maki-config never vendors the skill itself.
local function sync_external_skill(pkg)
    local src = pkg.path
    if not src then
        maki.log.warn("stress-test-user-feature: package path unavailable")
        return
    end

    local config = maki.env.config_dir()
    if not config then
        maki.log.warn("stress-test-user-feature: config dir unavailable")
        return
    end

    local dest = maki.fs.joinpath(config, "skills", "stress-test-user-feature")
    local _, mkdir_err = maki.fs.mkdir(dest, { parents = true })
    if mkdir_err then
        maki.log.warn("stress-test-user-feature: mkdir failed: " .. tostring(mkdir_err))
        return
    end

    local files = { "SKILL.md" }
    local refs = maki.fs.dir(maki.fs.joinpath(src, "references"))
    if refs then
        local ref_dest = maki.fs.joinpath(dest, "references")
        local _, ref_err = maki.fs.mkdir(ref_dest, { parents = true })
        if ref_err then
            maki.log.warn("stress-test-user-feature: references mkdir failed: " .. tostring(ref_err))
        else
            for _, entry in ipairs(refs) do
                if entry[2] == "file" then
                    files[#files + 1] = "references/" .. entry[1]
                end
            end
        end
    end

    for _, rel in ipairs(files) do
        local content, read_err = maki.fs.read(maki.fs.joinpath(src, rel))
        if not content then
            maki.log.warn("stress-test-user-feature: read " .. rel .. " failed: " .. tostring(read_err))
        else
            local _, write_err = maki.fs.write(maki.fs.joinpath(dest, rel), content)
            if write_err then
                maki.log.warn("stress-test-user-feature: write " .. rel .. " failed: " .. tostring(write_err))
            end
        end
    end
end

maki.pack.add({
    {
        src = "https://github.com/Anhydrite/stress-test-user-feature",
        name = "stress-test-user-feature",
        version = "main",
    },
}, {
    confirm = false,
    load = sync_external_skill,
})

require("ocgo")
require("tps")
require("autocompact").setup({ percent = 30, resume = true })
require("relance")
require("jobs")
require("handoff")


-- >>> metronome (managed by scripts/install.sh) >>>
-- Metronome plugin entry point.
--
-- Installed into ~/.config/maki/init.lua by scripts/install.sh, inside a
-- managed block so the user's own code is preserved. Loading a module has no
-- side effects: the tools, the commands and the panel are registered by the
-- runtime once a project is bound. Loading them here is what makes /reload a
-- proof that the installed tree is complete and compiles.

local modules = {
  "metronome.config",
  "metronome.state",
  "metronome.roles",
  "metronome.runner",
  "metronome.git",
  "metronome.qualify",
  "metronome.questions",
  "metronome.analyze",
  "metronome.implement",
  "metronome.checks",
  "metronome.converge",
  "metronome.review",
  "metronome.merge",
  "metronome.calibrate",
  "metronome.deploy",
  "metronome.pipeline",
  "metronome.fence",
  "metronome.preflight",
  "metronome.tools",
  "metronome.commands",
  "metronome.mode",
  "metronome.runtime",
  "metronome.recover",
  "metronome.ui.render",
  "metronome.ui.panel",
}

for _, name in ipairs(modules) do
  local ok, err = pcall(require, name)
  if not ok then
    maki.log.error("metronome: cannot load " .. name .. ": " .. tostring(err))
  end
end

-- Register the tool and command surface. The runtime owns the pipeline; the
-- adapters only shape the call, so a broken project fails at the call, not at
-- plugin load.
local function wire()
  local deps = {
    config = require("metronome.config"),
    state = require("metronome.state"),
    roles = require("metronome.roles"),
    runner = require("metronome.runner"),
    git = require("metronome.git"),
    qualify = require("metronome.qualify"),
    questions = require("metronome.questions"),
    analyze = require("metronome.analyze"),
    implement = require("metronome.implement"),
    checks = require("metronome.checks"),
    converge = require("metronome.converge"),
    review = require("metronome.review"),
    no_mistakes = require("metronome.no_mistakes"),
    merge = require("metronome.merge"),
    calibrate = require("metronome.calibrate"),
    deploy = require("metronome.deploy"),
    pipeline = require("metronome.pipeline"),
    fence = require("metronome.fence"),
    preflight = require("metronome.preflight"),
    mode = require("metronome.mode"),
    -- The typed failure policy: every failed run is classified, recorded on the
    -- task and either retried within bounds or escalated to the human.
    recover = require("metronome.recover"),
    ui_render = require("metronome.ui.render"),
    ui_panel = require("metronome.ui.panel"),
    -- Several tasks progress at once: each one runs in its own plugin-lifetime
    -- spawn. Tests leave this out and stay synchronous.
    async = true,
  }
  local runtime, err = require("metronome.runtime").new(deps)
  if not runtime then
    maki.log.error("metronome: runtime not wired: " .. tostring(err))
    return
  end
  require("metronome.tools").register(runtime)
  require("metronome.commands").register(runtime)
  local routed, route_err = require("metronome.mode").register(runtime)
  if not routed then
    maki.log.warn("metronome: natural-language mode not wired: " .. tostring(route_err))
  end
  -- The pipeline is drained by a one-shot spawn task created when work is
  -- queued (`runtime.schedule_job`), never by a perpetual sleep loop: a loop
  -- that sleeps forever leaves a coroutine suspended for the life of the
  -- plugin, and maki/GC can panic on that state ("Luau VM is suspended while
  -- GC is running"), including on `maki -r`.
  maki.log.info("metronome: tools and /metronome commands registered")

  -- Resume interrupted work after a reload or a crash. Deferred by a few
  -- seconds: running it during plugin load blocks maki's startup, because the
  -- TUI is not ready yet. The journal is the truth, so every active task is
  -- walked back to running and re-dispatched.
  if type(maki.defer_fn) == "function" then
    maki.defer_fn(function()
      pcall(runtime.resume)
    end, 3000)
  end

end

local wired, wire_err = pcall(wire)
if not wired then
  maki.log.error("metronome: wiring failed: " .. tostring(wire_err))
end
-- <<< metronome <<<
