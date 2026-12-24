-- 本机显示器指纹及授权开关均放在 dotfiles 之外。控制台用 hideRedmiAudio.status() / disable()。
local M = {}
local dir = os.getenv("HOME") .. "/Library/Application Support/Redmi27U/hdmi/"
local patch = require("hide_redmi_audio.edid")
local function read(name)
    local f = io.open(dir .. name, "rb")
    if not f then return nil end
    local data = f:read("a")
    f:close()
    return data
end

local function log(level, message)
    local line = ("-- [hide_redmi] %-5s %s"):format(level, message:gsub("%s+", " ")):sub(1, 100)
    hs.printf("%s", line)
    local f = io.open(dir .. "status.log", "a")
    if f then f:write(os.date("%F %T "), line, "\n"); f:close() end
end

local function profileOK()
    local raw, video = read("factory.bin"), read("video.bin")
    local a, b = (read("pins") or ""):match("^(%x+)\n(%x+)\n?$")
    if not raw or not video or hs.hash.SHA256(raw) ~= a or hs.hash.SHA256(video) ~= b then return false end
    local ok, data = pcall(patch, raw)
    return ok and data == video and raw ~= video
end

local function output()
    local dev = hs.audiodevice.findOutputByName("Mi Monitor")
    return dev and dev:transportType() or "absent"
end

local task, timer, paused, attempted, lastAttempt = nil, nil, false, false, -math.huge
local function enabled() return hs.fs.attributes(dir .. "enabled", "mode") == "file" end

function M.status()
    return { enabled = enabled(), audio = output(), busy = task ~= nil, profile = profileOK() }
end

local function run(action)
    if task then return end
    task = hs.task.new(dir .. "bridge", function(code, stdout, stderr)
        task = nil
        local result = (code == 0 and stdout or stderr):match("%S+") or "unknown"
        log(code == 0 and "INFO" or "WARN", "action=" .. action .. " result=" .. result .. " audio=" .. output())
        if action == "apply" and not enabled() then run("restore") end
    end, { action })
    if not task or not task:start() then
        task = nil
        log("ERROR", "action=" .. action .. " result=launch_failed")
    end
end

-- Do not retry an unsuccessful override in a flicker loop. Rearm only after
-- the device disappeared, or after a genuine sleep/wake cycle.
local function reconcile()
    if paused or task or not enabled() then return end
    local transport = output()
    if transport == "absent" then attempted = false; return end
    local now = hs.timer.secondsSinceEpoch()
    if transport ~= "HDMI" or attempted or now - lastAttempt < 30 then return end
    if not hs.screen.find("^Mi Monitor$") then return end
    if hs.application.get("com.eoleedi.cowl") then return end
    attempted, lastAttempt = true, now
    if not profileOK() then log("ERROR", "profile=invalid"); return end
    run("apply")
end

local function schedule()
    if timer then timer:stop() end
    timer = hs.timer.doAfter(2, reconcile)
end

function M.disable()
    os.remove(dir .. "enabled")
    if enabled() then log("ERROR", "disable=failed"); return end
    if not task then run("restore") end
end

function M.enable()
    assert(profileOK(), "EDID profile mismatch")
    assert(not hs.application.get("com.eoleedi.cowl"), "Quit Cowl first")
    assert(io.open(dir .. "enabled", "w")):close()
    attempted = false
    schedule()
end

local wake = hs.caffeinate.watcher
M.power = wake.new(function(event)
    if event == wake.systemWillSleep or event == wake.screensDidSleep then
        paused = true
    elseif event == wake.systemDidWake or event == wake.screensDidWake then
        paused, attempted = false, false
        schedule()
    end
end):start()
M.screen = hs.screen.watcher.new(schedule):start()
-- Audio services sometimes register later than the display callback.
M.poll = hs.timer.doEvery(10, reconcile)
if profileOK() then
    log("INFO", "screen=" .. tostring(hs.screen.find("^Mi Monitor$") ~= nil) .. " enabled=" .. tostring(enabled()))
    run("check")
    schedule()
else
    log("ERROR", "profile=invalid")
end
return M
