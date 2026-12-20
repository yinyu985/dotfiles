-- MiDial: 红米显示器音量与 Mac 息屏、亮屏联动
--
-- 媒体音量读取、直设、回读优先走 ADB。原厂 HTTP 负责备用读数和音量键。
-- Hammerspoon 持有专用 ADB 子进程，不依赖终端启动的默认服务。
-- 只连固定端口 5555，断开时重连一次。写入结果不确定时先读回音量，再按需用 HTTP 音量键。
-- 息屏与亮屏只用 ADB。设备摘要保存在本机，未配置时只加载音量功能。
--
-- 用法：
--   1. cp mi_dial.lua ~/.hammerspoon/
--   2. 在 init.lua 里 require("mi_dial")
--   3. 点菜单栏图标，或者 miDial.toggle()
--
-- 接口（在你的显示器上需要先确认这条路通）：
--   GET /controller?action=getvolume                        -> {"status":0,"data":{"volume":26,"maxVolume":100}}
--   GET /controller?action=keyevent&keycode=volumeup
--   GET /controller?action=keyevent&keycode=volumedown

local hs = hs
local M = {}

local HOST = "192.168.31.164"
local PORT = 6095
local BASE_URL = "http://" .. HOST .. ":" .. PORT
local ADB = "/opt/homebrew/bin/adb"
local SERIAL = HOST .. ":5555"
-- 这个版本的 media_session 可能返回成功却不生效。仅对核对过的固件调用
-- IAudioService.setStreamVolume(媒体流, 原始音量, 不弹窗, shell 自己的包名)。
local BUILD = "xiaomi/beekeeper/beekeeper:14/UQ1A.240105.004.A1/OS3.0.109.0.UFFMAMN:user/release-keys"
local CHECK_BUILD = '[ "$(getprop ro.build.fingerprint)" = "' .. BUILD .. '" ] || exit 64; '
local GET_VOLUME = "cmd media_session volume --stream 3 --get"
local SET_VOLUME = CHECK_BUILD .. 'service call audio 12 i32 3 i32 %d i32 0 s16 com.android.shell'
local ADB_TIMEOUT = 1.5
local ADB_COOLDOWN = 30
local HTTP_TIMEOUT = 2
local VERIFY_EVERY = 5
local RETRY_SECONDS = 10
local WAKE_DIR = os.getenv("HOME") .. "/Library/Application Support/Redmi27U/"
local SOCKET_PATH = WAKE_DIR .. "midial-adb.sock"
local SERVER_SOCKET = "localfilesystem:" .. SOCKET_PATH
local DISPLAY_OFF_DELAY = 6
local DARK_CHECK_INTERVAL = 15
local HDMI_CHECK_INTERVAL = 12

local log = {}
local function emit(level, fmt, ...)
    local line = string.format("-- [mi_dial] %-5s %s", level, string.format(fmt, ...))
    hs.printf("%s", line:sub(1, 100))
    if level == "WAKE" then
        local file = io.open(WAKE_DIR .. "wake.log", "a")
        if file then
            file:write(os.date("!%F %T +0000"), string.format(" unix_ms=%.0f ", hs.timer.secondsSinceEpoch() * 1000), line, "\n")
            file:close()
        end
    end
end
function log:info(fmt, ...) emit("INFO", fmt, ...) end
function log:warn(fmt, ...) emit("WARN", fmt, ...) end
function log:error(fmt, ...) emit("ERROR", fmt, ...) end

if _G.miDial then _G.miDial.stop() end
_G.miDial = M

local s = {
    connected = false,
    visible = false,
    ready = false,
    actual = nil,
    actualRaw = nil,
    estimatedRaw = nil,
    max = nil,
    target = nil,
    targetRaw = nil,
    adjusting = false,
    error = nil,
    request = nil,
    stepsSinceRead = 0,
    sessionStarted = nil,
    keysSent = 0,
    adbWrites = 0,
    method = nil,
    lastDuration = nil,
    lastFinalError = nil,
    recoveries = 0,
}

local requestBusy = false
local stopped = false
local view, port, menu, retryTimer, pollTimer, httpTimer
local volumeJob = {}
local retryDelay = RETRY_SECONDS
local server
local stopWake
local adbRetryAt = 0
local render, drive, readVolume

local function clamp(n, lo, hi)
    return math.max(lo, math.min(hi, math.floor(n + 0.5)))
end

local function now()
    return hs.timer.absoluteTime() / 1000000000
end

local function httpResponse(code, body)
    -- LuaSkin 在 pcall 捕获异常之前就会记录解码错误。
    if code ~= 200 or type(body) ~= "string" or not body:match("^%s*{.*}%s*$") then return nil end
    local ok, value = pcall(hs.json.decode, body)
    if ok and type(value) == "table" and value.status == 0 and value.msg == "success" then
        return value
    end
end

local function percentFor(raw)
    if not raw or not s.max or s.max < 1 then return nil end
    return clamp(raw * 100 / s.max, 0, 100)
end

local function rawFor(percent)
    if not s.max or s.max < 1 then return nil end
    return clamp(percent * s.max / 100, 0, s.max)
end

local function stopRetry()
    if retryTimer then retryTimer:stop(); retryTimer = nil end
end

local function request(path, kind, callback)
    if stopped or requestBusy then return false end
    requestBusy = true
    s.request = kind
    render()
    local timer
    local function complete(code, body)
        -- asyncGet 无取消接口，超时后的迟到回复不能结束下一次请求。
        if stopped or httpTimer ~= timer then return end
        timer:stop()
        httpTimer = nil
        requestBusy = false
        s.request = nil
        callback(code, httpResponse(code, body))
    end
    timer = hs.timer.doAfter(HTTP_TIMEOUT, function() complete(-1) end)
    httpTimer = timer
    local ok = pcall(hs.http.asyncGet, BASE_URL .. path, { ["Cache-Control"] = "no-cache" }, complete)
    if not ok then complete(-1) end
    return true
end

local function scheduleRetry()
    if stopped or retryTimer then return end
    retryTimer = hs.timer.doAfter(retryDelay, function()
        retryTimer = nil
        if not stopped and not requestBusy then readVolume("retry") end
    end)
    retryDelay = math.min(retryDelay * 2, 60)
end

local function clearTarget()
    s.target = nil
    s.targetRaw = nil
    s.adjusting = false
    s.sessionStarted = nil
    s.stepsSinceRead = 0
end

local function beginTarget()
    stopRetry()
    if s.sessionStarted then return end
    s.sessionStarted = now()
    s.keysSent = 0
    s.adbWrites = 0
    s.method = nil
end

local function markUnavailable()
    s.connected = false
    s.readMethod = nil
    -- 两路都不可用时，下次刷新直接尝试 ADB，不必等 HTTP 回退期结束。
    adbRetryAt = 0
    -- 重连只刷新读数，不能在几分钟后突然应用上一次拖动的音量。
    clearTarget()
    s.error = "显示器暂不可达，正在后台重试"
    render()
    scheduleRetry()
end

local function finishTarget()
    local elapsed = s.sessionStarted and (now() - s.sessionStarted) or 0
    s.lastDuration = elapsed
    s.lastFinalError = math.abs(s.targetRaw - s.actualRaw)
    log:info("done volume=%d adb=%d keys=%d ms=%.0f", s.actualRaw, s.adbWrites, s.keysSent, elapsed * 1000)
    clearTarget()
    s.error = nil
    render()
end

local function fallback(reason)
    adbRetryAt = now() + ADB_COOLDOWN
    s.method = "http"
    if s.connected or retryDelay == RETRY_SECONDS then log:warn("fallback=http reason=%s", reason) end
end

local function validVolume(raw, maximum)
    return raw and maximum and math.tointeger(raw) and math.tointeger(maximum)
        and maximum > 0 and raw >= 0 and raw <= maximum
end

local function handleRead(raw, maximum, written, method)
    local wasDisconnected = not s.connected
    local unchanged = s.stepsSinceRead > 0 and raw == s.actualRaw
    stopRetry()
    retryDelay = RETRY_SECONDS
    s.connected = true
    s.readMethod = method
    s.max = math.floor(maximum)
    s.actualRaw = clamp(raw, 0, s.max)
    s.estimatedRaw = s.actualRaw
    s.actual = percentFor(s.actualRaw)
    s.stepsSinceRead = 0
    s.error = nil
    if wasDisconnected then
        s.recoveries = s.recoveries + 1
        log:info("connected volume=%d max=%d via=%s", s.actualRaw, s.max, method)
    end

    if s.target ~= nil and s.targetRaw == nil then s.targetRaw = rawFor(s.target) end
    if s.targetRaw ~= nil then
        s.targetRaw = clamp(s.targetRaw, 0, s.max)
        s.target = percentFor(s.targetRaw)
        if s.actualRaw == s.targetRaw then
            finishTarget()
        elseif unchanged then
            clearTarget()
            s.error = "音量未变化，已停止发送按键"
            render()
        else
            if written and s.actualRaw ~= written then
                fallback("mismatch")
                -- ADB 可能暂时读到写入前的值，发第一颗音量键前用备用接口核实。
                if method == "adb" then return readVolume("mismatch") end
            end
            drive()
        end
    else
        s.adjusting = false
        render()
    end
end

-- 唤醒和音量各自串行，互不取消。清空引用后再终止，忽略迟到的回调。
local function cancel(job)
    if job.timer then job.timer:stop(); job.timer = nil end
    local task = job.task
    job.task = nil
    if task and task:isRunning() then task:terminate() end
end

-- macOS 会把局域网访问归到启动 ADB 的应用。所有客户端都显式指定本机套接字。
local function adbTask(args, callback)
    local task = hs.task.new(ADB, callback, { "-L", SERVER_SOCKET, table.unpack(args) })
    if not task then return end
    local env = task:environment()
    env.ADB_SERVER_SOCKET, env.ANDROID_ADB_SERVER_ADDRESS, env.ANDROID_ADB_SERVER_PORT = nil, nil, nil
    env.ADB_MDNS, env.ADB_USB, env.ADB_EMU = "0", "0", "0"
    if task:setEnvironment(env) then return task end
end

local function ensureServer()
    if server and server:isRunning() then return true end
    if hs.fs.attributes(ADB, "mode") ~= "file" then return false end
    if not hs.fs.attributes(WAKE_DIR) and not hs.fs.mkdir(WAKE_DIR) then return false end
    -- SIGTERM 后旧套接字可能还在。客户端误判就绪会抢先派生第二个服务。
    local mode = hs.fs.symlinkAttributes(SOCKET_PATH, "mode")
    if mode and (mode ~= "socket" or not os.remove(SOCKET_PATH)) then
        log:warn("server=socket_unavailable")
        return false
    end
    local task
    task = adbTask({"server", "nodaemon"}, function(code)
        if server ~= task then return end
        server = nil
        if not stopped then log:warn("server=exit code=%d", code) end
    end)
    if not task then return false end
    -- 持续排空后台进程的输出，避免管道填满后阻塞。
    task:setStreamingCallback(function() return true end)
    server = task
    if task:start() then return true end
    server = nil
    return false
end

local function launch(job, bin, args, timeout, done, stillValid)
    local task
    local function complete(code, stdout, stderr)
        if stopped or job.task ~= task then return end
        cancel(job)
        -- dumpsys 成功时也可能向 stderr 写警告。只有失败时才合并诊断信息以识别断线。
        local reply = stdout or ""
        if code ~= 0 then reply = reply .. (stderr or "") end
        done(code, reply)
    end
    local function start()
        if bin == ADB then task = adbTask(args, complete)
        else task = hs.task.new(bin, complete, args) end
        job.task = task
        if not task then complete(-1); return end
        if timeout then job.timer = hs.timer.doAfter(timeout, function() complete(-2) end) end
        if not task:start() then complete(-1) end
    end
    if bin ~= ADB then return start() end
    if not ensureServer() then return done(-1, "") end
    -- 只在子进程启动时短暂等待它创建套接字。
    local function ready(left)
        if stopped then return end
        if not server or not server:isRunning() then return done(-1, "") end
        if hs.fs.attributes(SOCKET_PATH, "mode") == "socket" then
            if left < 20 and stillValid and not stillValid() then return done(-3, "") end
            return start()
        end
        if left == 0 then return done(-2, "") end
        job.timer = hs.timer.doAfter(0.05, function()
            job.timer = nil
            ready(left - 1)
        end)
    end
    ready(20)
end

local function runADB(kind, args, done, timeout)
    requestBusy = true
    s.request = kind
    render()
    launch(volumeJob, ADB, args, timeout or ADB_TIMEOUT, function(code, output)
        requestBusy = false
        s.request = nil
        done(code, output)
    end)
end

local function offline(output)
    return output:find("device '" .. SERIAL .. "' not found", 1, true)
        or output:find("device offline", 1, true)
end

local function connected(code, reply)
    local response = reply:match("^%s*(.-)%s*$")
    return code == 0 and (response == "connected to " .. SERIAL
        or response == "already connected to " .. SERIAL)
end

local function preferADB()
    return now() >= adbRetryAt and hs.fs.attributes(ADB, "mode") == "file"
end

readVolume = function(_, written)
    if stopped or requestBusy then return false end
    local function readHTTP()
        return request("/controller?action=getvolume", "read", function(_, root)
            local data = root and type(root.data) == "table" and root.data
            local raw = data and tonumber(data.volume)
            local maximum = data and tonumber(data.maxVolume)
            if not validVolume(raw, maximum) then return markUnavailable() end
            handleRead(raw, maximum, written, "http")
        end)
    end
    if not preferADB() or (s.adjusting and s.method == "http") then return readHTTP() end

    local function readADB(canConnect)
        runADB("read", {"-s", SERIAL, "shell", GET_VOLUME}, function(code, output)
            if code == 0 then
                local value, limit = output:match("volume is (%d+) in range %[0%.%.(%d+)%]%s*$")
                local raw, maximum = tonumber(value), tonumber(limit)
                if validVolume(raw, maximum) then return handleRead(raw, maximum, written, "adb") end
            elseif canConnect and offline(output) then
                return runADB("connect", {"connect", SERIAL}, function(status, reply)
                    if connected(status, reply) then return readADB(false) end
                    fallback("connect")
                    readHTTP()
                end)
            end
            fallback(code == 0 and "volume-format" or "read")
            readHTTP()
        end)
    end
    readADB(true)
    return true
end

local function writeVolume(canConnect)
    local raw = s.targetRaw
    s.method = "adb"
    s.adbWrites = s.adbWrites + 1
    runADB("adb", { "-s", SERIAL, "shell", string.format(SET_VOLUME, raw) }, function(code, output)
        if code == 0 then
            -- shell 返回成功也要检查真实音量，再处理期间积累的最新目标。
            readVolume("verify", raw)
            return
        end
        if canConnect and s.targetRaw and offline(output) then
            runADB("connect", { "connect", SERIAL }, function(status, reply)
                if not s.targetRaw then
                    readVolume("cancelled")
                elseif connected(status, reply) then
                    log:info("connected adb=%s", SERIAL)
                    writeVolume(false)
                else
                    fallback("connect")
                    readVolume("connect-failed")
                end
            end)
            return
        end
        fallback(code == 64 and "firmware" or code == -2 and "timeout" or "adb")
        readVolume("adb-uncertain")
    end)
end

local function handleKey(code, root, direction)
    if not root then
        log:warn("key uncertain dir=%d http=%s", direction, tostring(code))
        clearTarget()
        readVolume("key-uncertain")
        return
    end

    s.estimatedRaw = clamp((s.estimatedRaw or s.actualRaw or 0) + direction, 0, s.max)
    s.keysSent = s.keysSent + 1
    s.stepsSinceRead = s.stepsSinceRead + 1

    if s.targetRaw == nil then
        readVolume("cancelled")
    elseif s.estimatedRaw == s.targetRaw or s.stepsSinceRead >= VERIFY_EVERY then
        readVolume(s.estimatedRaw == s.targetRaw and "final" or "checkpoint")
    else
        drive()
    end
end

drive = function()
    if stopped or requestBusy or s.targetRaw == nil then return end
    if not s.connected or not s.estimatedRaw or not s.max then
        readVolume("drive")
        return
    end

    local delta = s.targetRaw - s.estimatedRaw
    if delta == 0 then
        readVolume("confirm")
        return
    end

    if s.method ~= "http" and preferADB() then
        writeVolume(true)
        return
    end

    s.method = "http"
    local direction = delta > 0 and 1 or -1
    local key = direction > 0 and "volumeup" or "volumedown"
    s.adjusting = true
    s.error = nil
    render()
    request("/controller?action=keyevent&keycode=" .. key, "key", function(code, root)
        handleKey(code, root, direction)
    end)
end

function M.setTarget(value)
    value = tonumber(value)
    if stopped or not value or value ~= value then return false end
    value = clamp(value, 0, 100)
    beginTarget()
    s.target = value
    s.targetRaw = rawFor(value)
    s.adjusting = true
    log:info("target=%d actual=%s", value, tostring(s.actual))
    render()
    if not requestBusy then
        if s.targetRaw == nil or not s.connected then readVolume("target") else drive() end
    end
    return true
end

function M.adjustStep(direction)
    direction = tonumber(direction)
    if stopped or not direction or direction == 0 then return false end
    if not s.max or not (s.estimatedRaw or s.actualRaw) then
        readVolume("step")
        return false
    end
    local base = s.targetRaw or s.estimatedRaw or s.actualRaw
    local raw = clamp(base + (direction > 0 and 1 or -1), 0, s.max)
    beginTarget()
    s.targetRaw = raw
    s.target = percentFor(raw)
    s.adjusting = true
    render()
    if not requestBusy then drive() end
    return true
end

function M.refresh()
    stopRetry()
    if not requestBusy then readVolume("manual") end
end

local HTML = [=[
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
:root{color-scheme:light dark;--shell:#edf1f7;--card:#fff;--ink:#172033;--muted:#748096;--line:#dce3ee;--blue:#1769e0;--track:#dfe6f0;--warn:#a55b00}
@media(prefers-color-scheme:dark){:root{--shell:#20242c;--card:#2b303a;--ink:#f2f5fb;--muted:#aeb8ca;--line:#414957;--blue:#75aaff;--track:#424b5a;--warn:#ffc16b}}
*{box-sizing:border-box}html,body{margin:0;background:transparent;overflow:hidden}body{font:13px -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;color:var(--ink);-webkit-user-select:none;user-select:none}.panel{padding:12px;background:var(--card);border:1px solid var(--line);border-radius:5px}.card{padding:0;background:transparent}.head,.title,.values,.target-wrap{display:flex;align-items:center}.head{justify-content:space-between;gap:12px}.title{gap:7px;font-weight:600}.values{gap:6px;font-variant-numeric:tabular-nums;white-space:nowrap}.actual{font-weight:650}.target-wrap{gap:6px}.arrow{color:var(--muted)}.target{color:var(--blue);font-weight:650}.dot{width:7px;height:7px;border-radius:50%;background:#9aa4b5}.dot[data-mode=online]{background:#28a66a}.dot[data-mode=busy]{background:var(--blue)}.dot[data-mode=offline]{background:#d27a1d}input[type=range]{width:100%;height:6px;margin:15px 0 13px;padding:0;border:0;border-radius:6px;-webkit-appearance:none;appearance:none;background:linear-gradient(to right,var(--blue) 0%,var(--blue) var(--fill,0%),var(--track) var(--fill,0%),var(--track) 100%);cursor:pointer}input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:18px;height:18px;border-radius:50%;background:var(--card);border:2px solid var(--blue);box-shadow:0 1px 5px #0003}.actions{display:grid;grid-template-columns:1fr 1fr;gap:7px}button{height:31px;border:1px solid var(--line);border-radius:3px;background:var(--card);color:var(--ink);font:500 13px -apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif;cursor:pointer}button:hover{background:var(--shell)}button:disabled,input:disabled{opacity:.4;cursor:default}button:focus-visible,input:focus-visible{outline:2px solid var(--blue);outline-offset:2px}.notice{margin:8px 2px 1px;color:var(--warn);font-size:11px;line-height:1.35}[hidden]{display:none!important}
</style></head><body><main class="panel" aria-label="显示器音量">
<section class="card"><div class="head"><div class="title"><span class="dot" id="state" data-mode="offline"></span><span>音量</span></div><div class="values"><span class="actual" id="actual">—</span><span class="target-wrap" id="target-wrap" hidden><span class="arrow">→</span><span class="target" id="target">—</span></span></div></div>
<input id="volume" type="range" min="0" max="100" value="0" aria-label="目标音量" disabled>
<div class="actions"><button id="minus" aria-label="减音量" disabled>减音量</button><button id="plus" aria-label="加音量" disabled>加音量</button></div></section>
<div class="notice" id="notice" role="status" hidden></div>
</main><script>(()=>{const slider=document.getElementById('volume'),actual=document.getElementById('actual'),target=document.getElementById('target'),targetWrap=document.getElementById('target-wrap'),state=document.getElementById('state'),notice=document.getElementById('notice');let dragging=false,lastCommit=null;function post(action,value){window.webkit.messageHandlers.miDial.postMessage({action,value});}function fill(value){slider.value=value;slider.style.setProperty('--fill',value+'%');}function preview(){fill(+slider.value);target.textContent=slider.value+'%';targetWrap.hidden=false;}function commit(){if(!dragging&&lastCommit===+slider.value)return;dragging=false;lastCommit=+slider.value;post('target',lastCommit);}slider.addEventListener('pointerdown',()=>{dragging=true;});slider.addEventListener('input',preview);slider.addEventListener('change',commit);slider.addEventListener('pointerup',()=>{if(dragging)commit();});slider.addEventListener('keydown',e=>{if(['ArrowLeft','ArrowRight','ArrowUp','ArrowDown','Home','End','PageUp','PageDown'].includes(e.key))dragging=true;});document.getElementById('minus').onclick=()=>post('step',-1);document.getElementById('plus').onclick=()=>post('step',1);document.addEventListener('keydown',e=>{if(e.key==='Escape')post('close');});window.receiveState=s=>{actual.textContent=s.actual==null?'—':s.actual+'%';if(!dragging){const shown=s.target==null?s.actual:s.target;if(shown!=null)fill(shown);target.textContent=s.target==null?'—':s.target+'%';targetWrap.hidden=s.target==null;lastCommit=s.target;}const usable=s.actual!=null;slider.disabled=!usable;document.getElementById('minus').disabled=document.getElementById('plus').disabled=!usable;const mode=!s.connected?'offline':s.adjusting?'busy':'online';state.dataset.mode=mode;state.title=mode==='offline'?'自动重连中':mode==='busy'?'正在调整':'已连接';state.setAttribute('aria-label',state.title);notice.hidden=!s.error;notice.textContent=s.error||'';post('resize',Math.ceil(document.querySelector('.panel').getBoundingClientRect().height));};post('ready');})();</script></body></html>
]=]

render = function()
    if stopped or not view or not s.ready then return end
    view:evaluateJavaScript("window.receiveState(" .. hs.json.encode({
        connected = s.connected,
        actual = s.actual,
        target = s.target,
        adjusting = s.adjusting,
        error = s.error,
    }) .. ")")
end

function M.hide()
    s.visible = false
    clearTarget()
    stopRetry()
    if view then view:hide() end
    render()
end

local opening = false
local function createView()
    if view then return end
    port = hs.webview.usercontent.new("miDial"):setCallback(function(message)
        local b = message.body or message
        if type(b) ~= "table" or stopped then return end
        if b.action == "ready" then s.ready = true; render()
        elseif b.action == "target" then M.setTarget(b.value)
        elseif b.action == "step" then M.adjustStep(b.value)
        elseif b.action == "close" then M.hide()
        elseif b.action == "resize" and type(b.value) == "number" then
            local f = view:frame(); f.h = clamp(b.value, 105, 180); view:frame(f)
        end
    end)
    view = hs.webview.new({ x = 0, y = 0, w = 286, h = 120 },
        { javaScriptCanOpenWindowsAutomatically = false }, port)
        :windowStyle({ "borderless" }):allowTextEntry(true):allowNewWindows(false)
        :transparent(true):shadow(true):level(hs.drawing.windowLevels.floating)
        :windowTitle("显示器音量")
        :windowCallback(function(action, _, focus)
            if action == "focusChange" and not focus and s.visible and not opening then M.hide() end
        end)
    view:html(HTML)
end

function M.show()
    if stopped then return end
    createView()
    local screen = hs.mouse.getCurrentScreen():frame()
    local anchor = menu and menu:frame()
    local f = view:frame()
    local center = anchor and (anchor.x + anchor.w / 2) or (screen.x + screen.w - f.w / 2 - 12)
    f.x = math.max(screen.x + 8, math.min(center - f.w / 2, screen.x + screen.w - f.w - 8))
    f.y = screen.y
    view:frame(f)
    s.visible = true
    opening = true
    hs.timer.doAfter(0.3, function() opening = false end)
    view:show():bringToFront()
    local window = view:hswindow(); if window then window:focus() end
    M.refresh()
end

function M.toggle()
    if s.visible then M.hide() else M.show() end
end

-- 在同一个 shell 里校验固件、设备和输入源，不发电源切换键。
local function panelCommands(pin)
    local identity = CHECK_BUILD .. [=[
hash=$(getprop ro.serialno | sha256sum)
[ "${hash%% *}" = "]=] .. pin .. [=[" ] || exit 65
]=]
    -- 固件可能保留上次的源编号。要求实际 TV 主会话唯一且与所检查的端口一致。
    local tvSession = [=[
tv=$(dumpsys tv_input) || { echo tv_unknown; exit 0; }
input=$(echo "$tv" | awk '/^[ ]*inputId:/ {print $2}')
case "$input" in
    com.mediatek.tvinput/.hdmi.HDMIInputService/HW5)
        if [ "$want_source" = auto ]; then want_source=23; fi
        [ "$want_source" = 23 ] || { echo hdmi_one; exit 0; } ;;
    com.mediatek.tvinput/.hdmi.HDMIInputService/HW6)
        if [ "$want_source" = auto ]; then want_source=24; fi
        [ "$want_source" = 24 ] || { echo hdmi_two; exit 0; } ;;
    *) echo tv_unknown; exit 0 ;;
esac
token=$(echo "$tv" | awk '/^[ ]*sessionToken:/ {print $2}')
main=$(echo "$tv" | awk '/^[ ]*mainSessionToken:/ {print $2}')
[ -n "$token" ] && [ "$token" != null ] && [ "$token" = "$main" ] || { echo switching; exit 0; }
]=]
    local session = "want_source=23\n" .. tvSession
    local foreground = [=[
[ "$(settings get system current_source_for_tvplayer)" = "$want_source" ] || { echo other_input; exit 0; }
case "$(dumpsys activity activities | grep -E 'topResumedActivity=|mActivityComponent=' | sed -n '1p')" in
    *com.xiaomi.mitv.tvplayer/.ExternalSourceActivity*) ;;
    *) echo other_app; exit 0 ;;
esac
]=]
    local player = session .. foreground
    -- 两个电源调用都用 Android 自己的 uptime，不能用包含深睡时间的 /proc/uptime。
    local powerState = [=[
read_power() {
    power=$(dumpsys power | grep -E 'mWakefulness=|mLastWakeTime=|mLastSleepTime=|mLastSleepReason=')
}
read_uptime() {
    uptime=$(echo "$power" | awk -F '[=()]' '/mLast(Wake|Sleep)Time=[0-9]+ \([0-9]+ ms ago\)/ {printf "%.0f",$2+$3; exit}')
    case "$uptime" in ''|0|*[!0-9]*) echo unknown_time; exit 0 ;; esac
}
sleep_id() {
    case "$power" in *mLastSleepReason=sleep_button*) ;; *) return 1 ;; esac
    last=$(echo "$power" | sed -n 's/^ *mLastSleepTime=\([0-9][0-9]*\) .*/\1/p')
    [ -n "$last" ] || return 1
    boot=$(cat /proc/sys/kernel/random/boot_id) || return 1
    echo "$boot:$last"
}
]=]
    -- 息屏后播放器会暂停。核对本次休眠后，按 HDMI 原因 8 唤醒。
    -- 本机 PowerGroup 拒绝普通唤醒键的原因 6。109 固件的 IPowerManager.wakeUp 是事务 12。
    -- 手动息屏会释放 TV 会话。仅在音响模式下允许没有会话，且须确认最后输入是 Mac。
    local manualGuard = [=[
[ "$(getprop persist.sys.system_str)" != 1 ] || { echo standby; exit 0; }
[ "$(settings get global mitv.tvplayer.hdmi.last.source)" = 23 ] &&
    [ "$(settings get system current_source_for_tvplayer)" = 23 ] || { echo other_input; exit 0; }
tv=$(dumpsys tv_input) || { echo tv_unknown; exit 0; }
input=$(echo "$tv" | awk '/^[ ]*inputId:/ {print $2}')
case "$input" in
    '') [ "$(echo "$tv" | awk '/^[ ]*mainSessionToken:/ {print $2}')" = null ] ||
        { echo switching; exit 0; } ;;
    com.mediatek.tvinput/.hdmi.HDMIInputService/HW5) ;;
    *) echo other_input; exit 0 ;;
esac
read_power
case "$power" in *mWakefulness=Asleep*) ;; *) echo changed; exit 0 ;; esac
]=]
    local function wake(id, manual)
        local guard = player
        if manual then
            guard = "echo other_mode; exit 0\n"
        elseif id then
            guard = '[ "$(sleep_id)" = "' .. id .. '" ] || { echo sleep_changed; exit 0; }\n'
        end
        return identity .. powerState .. [=[
read_power
case "$power" in
    *mWakefulness=Awake*) echo awake; exit 0 ;;
    *mWakefulness=Asleep*|*mWakefulness=Dozing*) ;;
    *) echo unknown; exit 0 ;;
esac
if [ "$(settings get global mitv_power_state)" = xiaoai_mode ]; then
]=] .. manualGuard .. "else\n" .. guard .. [=[
fi
read_uptime
service call power 12 i64 "$uptime" i32 8 s16 Redmi27U:HDMI1 s16 com.android.shell >/dev/null 2>&1 || exit 66
for delay in 0 0.2 0.4; do
    [ "$delay" = 0 ] || sleep "$delay"
    read_power
    case "$power" in *mWakefulness=Awake*) echo woke; exit 0 ;; esac
done
echo wake_unconfirmed
]=]
    end

    -- 109 固件从搜索页出现时开始倒计时。monitor_count_down_time 单位为秒，设 0 会立即触发 STR。
    -- 独立巡检须确认搜索页可见。正常视频时该控件也存在，但为 GONE。
    local noSignal = [=[
view=$(dumpsys activity com.xiaomi.mitv.tvplayer/.ExternalSourceActivity |
    awk '/\.SearchingView\{/ && /app:id\/source_tv_searching}/ {print substr($2,1,2)}')
case "$view" in
    V.) ;;
    G.|I.) echo video; exit 0 ;;
    *) echo view_unknown; exit 0 ;;
esac
]=]
    local awake = [=[
read_power
case "$power" in
    *mWakefulness=Awake*) ;;
    *) echo not_awake; exit 0 ;;
esac
]=]
    local probe = identity .. powerState .. awake .. session .. noSignal .. "echo searching\n"
    local focus = [=[
[ "$(settings get global mitv_power_state)" = usermode ] || { echo other_mode; exit 0; }
case "$(dumpsys window | grep 'mCurrentFocus=' | sed -n '1p')" in
    *com.xiaomi.mitv.tvplayer/com.xiaomi.mitv.tvplayer.ExternalSourceActivity*) ;;
    *) echo other_focus; exit 0 ;;
esac
]=]
    -- 109 固件会把休眠键重定向到 STR。直接调用 IPowerManager.goToSleep(uptime, 6, 0)。
    local standby = [=[
read_uptime
service call power 13 i64 "$uptime" i32 6 i32 0 >/dev/null 2>&1
for delay in 0 0.2 0.4; do
    [ "$delay" = 0 ] || sleep "$delay"
    read_power
    case "$power" in
        *mWakefulness=Asleep*|*mWakefulness=Dozing*)
            id=$(sleep_id) || continue
            if [ "${id##*:}" -ge "$uptime" ]; then echo "asleep $id"; exit 0; fi ;;
    esac
done
echo sleep_unconfirmed
]=]
    -- Mac 已连续黑屏 6 秒时，HDMI 1 搜索页可能尚未出现。后续巡检仍须确认无信号。
    local sleepGuard = identity .. player .. powerState .. focus
    local displaySleep = sleepGuard .. awake .. standby
    local sleep = sleepGuard .. noSignal .. awake .. standby
    -- 两个端口都可能在 Mac 没有发息屏通知时丢信号。确认时锁定端口、会话和亮屏时间。
    local getLastWake = [=[
last_wake=$(echo "$power" | sed -n 's/^ *mLastWakeTime=\([0-9][0-9]*\) .*/\1/p')
case "$last_wake" in ''|*[!0-9]*) echo unknown_time; exit 0 ;; esac
]=]
    local function hdmiCommand(key, both)
        local source = both and "auto" or "24"
        if key then
            source = key:match("^23:") and "23" or "24"
            key = key:gsub("^23:", "")
            assert(key:match("^android%.os%.Binder@%x+:%d+$"))
        end
        local check = identity .. "want_source=" .. source .. "\n" .. tvSession .. noSignal ..
            foreground .. focus .. powerState .. awake .. getLastWake
        if not key then
            return check .. [=[
prefix=""
if [ "$want_source" = 23 ]; then prefix="23:"; fi
echo "searching $prefix$token:$last_wake"
]=]
        end
        return check .. tvSession .. noSignal .. awake .. getLastWake ..
            '[ "$token:$last_wake" = "' .. key .. '" ] || { echo switching; exit 0; }\n' ..
            standby
    end
    return wake, sleep, probe, hdmiCommand, displaySleep
end

local function installWake()
    if not hs.caffeinate then return end
    local file = io.open(WAKE_DIR .. "adb-device.sha256", "r")
    local pin = file and file:read("l")
    if file then file:close() end
    if not pin or #pin ~= 64 or not pin:match("^[a-f0-9]+$") then
        log:warn("wake=disabled reason=device_pin")
        return
    end
    local wakeCommand, sleepCommand, probeCommand, hdmiCommand, displaySleep = panelCommands(pin)
    local events, clock = hs.caffeinate.watcher, hs.timer.secondsSinceEpoch
    local job, notify, history = {}, {}, {}
    local slept, recheck, lastWake = nil, nil, -math.huge
    local sleepTimer, sleepInFlight, wakeAfterSleep
    local sleepRequested = false
    local sleepId, hdmiSleepId, hdmiSending, wakePending
    local watch, lastProbe = {}, nil
    local watchDark
    local function screenState()
        local ok, state = hs.osascript.javascript(
            'ObjC.import("CoreGraphics"); $.CGDisplayIsAsleep($.CGMainDisplayID()) ? "dark" : "lit"')
        return ok and state or "unknown"
    end
    local function syncPanel(source, start, sleeping)
        if hdmiSending and not sleeping then
            wakePending = source
            return
        end
        local manual = source == "hid"
        local command
        if sleeping then
            command = source == "display_sleep" and displaySleep or sleepCommand
        else
            command = wakeCommand(hdmiSleepId or sleepId, manual and not hdmiSleepId)
        end
        local action = sleeping and "sleep" or "wake"
        local delays = {0, 0.35, 0.8, 1.5, 2, 2.5, 3}
        local attempt = 0
        local function finish(result)
            if not sleeping and (result == "woke" or result == "awake" or result == "sleep_changed") then
                hdmiSleepId = nil
            end
            if manual and result == "awake" then return end
            if sleeping then s.lastSleep = result else s.lastWake = result end
            emit("WAKE", "action=%s result=%s retries=%d ms=%.0f", action, result, attempt, (clock() - start) * 1000)
            if sleeping and wakeAfterSleep then
                local nextWake = wakeAfterSleep
                wakeAfterSleep = nil
                nextWake()
            elseif sleeping and slept and result ~= "firmware" and result ~= "device" then
                watchDark()
            end
        end
        local function valid()
            local elapsed = clock() - start
            return not stopped and (slept ~= nil) == sleeping and elapsed >= 0 and elapsed < 12
        end
        local send, reconnect
        reconnect = function()
            local delay = delays[attempt + 1]
            if not delay or not valid() then return finish("offline") end
            attempt = attempt + 1
            job.timer = hs.timer.doAfter(delay, function()
                job.timer = nil
                if not valid() then return finish("expired") end
                launch(job, ADB, {"connect", SERIAL}, ADB_TIMEOUT, function(code, reply)
                    if connected(code, reply) then send() else reconnect() end
                end)
            end)
        end
        send = function()
            if not valid() then return finish("expired") end
            if sleeping then
                if (source ~= "system_sleep" or attempt > 0) and screenState() ~= "dark" then
                    return finish("mac_not_dark")
                end
                sleepInFlight = true
                sleepRequested = true
            elseif attempt > 0 and screenState() ~= "lit" then
                return finish("mac_dark")
            end
            launch(job, ADB, {"-s", SERIAL, "shell", command}, 2.5, function(code, reply)
                if sleeping then sleepInFlight = false end
                if sleeping and code == 0 then
                    local boot, stamp = reply:match("^%s*asleep ([0-9a-f%-]+):(%d+)%s*$")
                    if boot and #boot == 36 then
                        sleepId = boot .. ":" .. stamp
                        hdmiSleepId = nil
                        return finish("asleep")
                    end
                end
                if code == 0 then return finish(reply:match("^%s*([a-z_]+)%s*$") or "unconfirmed") end
                -- 只重试明确没有传输连接的情况，超时后不能假定请求未送达。
                if code == 1 and offline(reply) then return reconnect() end
                finish(code == 64 and "firmware" or code == 65 and "device" or code == 66 and "wake_error"
                    or code == -2 and "timeout" or code == -3 and "expired" or "error")
            end, function()
                return valid() and screenState() == (sleeping and "dark" or "lit")
            end)
        end
        if not manual then
            emit("WAKE", "action=%s event=%s adb=%s guard=%s", action, source, SERIAL,
                (hdmiSleepId or sleepId) and "sleep" or "input")
        end
        send()
    end
    -- Mac 持续息屏时，红米仍可能被遥控器唤醒去玩游戏，再切回无信号的 Mac。
    -- 只读探测与电源命令分开，搜索页持续出现才重新核对全部条件。
    watchDark = function()
        local start = slept
        local function valid() return not stopped and slept == start and start ~= nil end
        local function check()
            watch.timer = nil
            if not valid() then return end
            launch(watch, ADB, {"-s", SERIAL, "shell", probeCommand}, 2.5, function(code, reply)
                if not valid() or code == 64 or code == 65 then return end
                local state = code == 0 and reply:match("^%s*([a-z_]+)%s*$") or "unavailable"
                if state ~= lastProbe then
                    emit("WAKE", "event=dark_check result=%s", state)
                    lastProbe = state
                end
                if state == "searching" then
                    watch.timer = hs.timer.doAfter(DISPLAY_OFF_DELAY, function()
                        watch.timer = nil
                        if valid() and screenState() == "dark" then
                            sleepId = nil
                            syncPanel("no_signal", clock(), true)
                        end
                    end)
                elseif code == 1 and offline(reply) then
                    launch(watch, ADB, {"connect", SERIAL}, ADB_TIMEOUT, function()
                        if valid() then watchDark() end
                    end, valid)
                else
                    watchDark()
                end
            end, valid)
        end
        watch.timer = hs.timer.doAfter(DARK_CHECK_INTERVAL, check)
    end
    local function stopWaiting()
        cancel(watch)
        lastProbe = nil
        cancel(notify)
        cancel(history)
        if sleepTimer then sleepTimer:stop(); sleepTimer = nil end
        if recheck then recheck:stop(); recheck = nil end
    end
    local function resume(source, start, step)
        if stopped or not slept then return end
        if recheck then recheck:stop(); recheck = nil end
        -- 系统维护唤醒时屏幕可能一直是黑的。只在此次通知后短暂复查。
        if source ~= "display" and screenState() ~= "lit" then
            local delay = ({0.03, 0.07, 0.2, 0.5, 1, 1.7})[step + 1]
            if delay then
                recheck = hs.timer.doAfter(delay, function() resume(source, start, step + 1) end)
            end
            return
        end
        local duration = start - slept
        slept = nil
        stopWaiting()
        -- 还在等待本地 ADB 就绪时，息屏命令尚未发出。
        if sleepInFlight and not job.task then
            cancel(job)
            sleepInFlight, sleepRequested = false, false
            return
        end
        if not sleepInFlight then cancel(job) end
        if not sleepRequested and (duration < DISPLAY_OFF_DELAY or start - lastWake < 15) then return end
        lastWake = start
        sleepRequested = false
        -- 息屏请求可能已经到达显示器。等它返回或超时，再确认是否需要亮屏。
        if sleepInFlight then
            wakeAfterSleep = function() syncPanel(source, start, false) end
        else
            syncPanel(source, start, false)
        end
    end
    -- 漏掉息屏通知时，仅在亮屏事件后核对最近一对 off/on，避免把解锁当亮屏。
    local function missedSleep(start)
        if history.task or start - lastWake < 15 then return end
        local query = [[/usr/bin/pmset -g log | /usr/bin/awk '/Display is turned (on|off)/{prev=last;last=$1" "$2" "$3" "$NF} END{print prev;print last}']]
        launch(history, "/bin/sh", {"-c", query}, 2, function(code, text)
            if code ~= 0 or slept then return end
            local off, on = text:match("^([^\n]+) off\n([^\n]+) on%s*$")
            local function timestamp(line)
                local y,m,d,h,i,s,z = line:match("^(%d+)%-(%d+)%-(%d+) (%d+):(%d+):(%d+) ([+-]%d+)$")
                if z ~= os.date("%z") then return end
                return os.time({year=y, month=m, day=d, hour=h, min=i, sec=s})
            end
            if not on then return end
            off, on = timestamp(off), timestamp(on)
            if off and on and on - off >= DISPLAY_OFF_DELAY and start - on >= -2 and start - on < 12 then
                slept = off
                resume("history", start, 0)
            end
        end)
    end
    -- 只在息屏期间等待一次 powerd 通知。标准屏幕回调先到时立即释放等待进程。
    local function waitForActivity()
        launch(notify, "/usr/bin/notifyutil", {"-v", "-1", "com.apple.system.powermanagement.useractivity"},
            nil, function(code, text)
                if code ~= 0 or not slept then return end
                if text:find(" 1 port", 1, true) then
                    resume("powerd", clock(), 0)
                elseif text:find(" 0 port", 1, true) then
                    waitForActivity()
                end
            end)
    end
    local function sleep(source)
        if not slept then
            cancel(job)
            stopWaiting()
            sleepId = nil
            sleepInFlight, sleepRequested, wakeAfterSleep = false, false, nil
            slept = clock()
            emit("WAKE", "event=sleep source=%s", source)
            waitForActivity()
        elseif source ~= "system_sleep" or sleepRequested then
            return
        end
        -- 重载时若 Mac 已黑屏，先恢复只读检查，避免错过之前的息屏事件。
        if source == "initial" then
            watchDark()
        elseif source == "system_sleep" then
            if sleepTimer then sleepTimer:stop(); sleepTimer = nil end
            syncPanel(source, clock(), true)
        elseif source == "display_sleep" then
            local start = slept
            sleepTimer = hs.timer.doAfter(DISPLAY_OFF_DELAY, function()
                sleepTimer = nil
                if not stopped and slept == start then syncPanel(source, start, true) end
            end)
        end
    end
    local observer = events.new(function(event)
        if stopped then return end
        if event == events.screensDidSleep then sleep("display_sleep")
        elseif event == events.systemWillSleep then sleep("system_sleep")
        elseif event == events.screensDidWake then
            if slept then resume("display", clock(), 0) else missedSleep(clock()) end
        elseif event == events.systemDidWake then resume("system", clock(), 0) end
    end)
    observer:start()
    -- Mac 已息屏时 HDMI 1 有独立检测，避免两路同时请求息屏。
    local sw, swKey, swSince, swLast, swState = {}
    local function resetSamples()
        swKey, swSince, swLast = nil, nil, nil
    end
    local hdmiTimer = hs.timer.doEvery(HDMI_CHECK_INTERVAL, function()
        if stopped or sw.task or sw.timer or sleepInFlight then return resetSamples() end
        local start = clock()
        if swLast and math.abs(start - swLast - HDMI_CHECK_INTERVAL) > 3 then resetSamples() end
        local key = swSince and start - swSince >= 2 * HDMI_CHECK_INTERVAL - 3 and swKey or nil
        if key and (job.task or job.timer) then return resetSamples() end
        if slept and swKey and swKey:match("^23:") then return resetSamples() end
        hdmiSending = key ~= nil
        if key then
            emit("WAKE", "event=hdmi_check port=%d phase=confirm adb=%s", key:match("^23:") and 1 or 2, SERIAL)
        end
        launch(sw, ADB, {"-s", SERIAL, "shell", hdmiCommand(key, not slept)}, 3, function(code, reply)
            hdmiSending = false
            local token = code == 0 and reply:match("^%s*searching (android%.os%.Binder@%x+:%d+)%s*$")
            if code == 0 and not slept and not token then
                token = reply:match("^%s*searching (23:android%.os%.Binder@%x+:%d+)%s*$")
            end
            local result = code == 0 and reply:match("^%s*([a-z_]+)%s*$") or "unavailable"
            if not key and token and clock() - start <= 3 then
                if token ~= swKey then swKey, swSince = token, start end
                swLast = start
                result = "searching"
            else
                resetSamples()
                if key and code == 0 then
                    local boot, stamp = reply:match("^%s*asleep ([0-9a-f%-]+):(%d+)%s*$")
                    if boot and #boot == 36 then
                        hdmiSleepId = boot .. ":" .. stamp
                        sleepId, s.lastSleep, result = nil, "asleep", "asleep"
                        if slept then sleepRequested = true end
                    end
                end
            end
            if result ~= swState or key then
                emit("WAKE", "event=hdmi_check result=%s", result)
                swState = result
            end
            if wakePending then
                local source = wakePending
                wakePending = nil
                if not slept and screenState() == "lit" then syncPanel(source, clock(), false) end
            end
            if not key and code == 1 and offline(reply) and not slept then
                launch(sw, ADB, {"connect", SERIAL}, ADB_TIMEOUT, function() end)
            end
        end, function() return not key or (clock() - start < 1 and not sleepInFlight) end)
    end)
    -- 只关红米时 Mac 可能一直在输出，没有 screensDidWake。只看 HID 空闲时长，不监听按键内容。
    local activity
    if hs.host and hs.host.idleTime then
        local idleBefore, lastCheck = 0, -math.huge
        activity = hs.timer.doEvery(0.5, function()
            local idle = hs.host.idleTime()
            local resumed = idleBefore >= 5 and idle < 1
            idleBefore = idle
            if not resumed or stopped then return end
            local now = clock()
            -- 漏掉亮屏通知时，以键鼠活动和实际亮屏状态恢复联动。
            if slept then
                if screenState() == "lit" then resume("hid_resume", now, 0) end
                return
            end
            if job.task or job.timer or sleepInFlight then return end
            if now - lastWake < 4 or now - lastCheck < 5 or screenState() ~= "lit" then return end
            lastCheck = now
            syncPanel("hid", now, false)
        end)
    end
    local initial = screenState()
    if initial == "dark" then sleep("initial") end
    emit("WAKE", "listener=ready display=%s delay=%ds dark=%ds hdmi=3x%ds",
        initial, DISPLAY_OFF_DELAY, DARK_CHECK_INTERVAL, HDMI_CHECK_INTERVAL)
    return function()
        observer:stop()
        hdmiTimer:stop()
        cancel(sw)
        if activity then activity:stop() end
        stopWaiting()
        cancel(job)
    end
end

function M.status()
    return {
        host = HOST,
        adbEndpoint = SERIAL,
        adbServerRunning = server ~= nil and server:isRunning(),
        adbSocket = SERVER_SOCKET,
        wakeEnabled = stopWake ~= nil,
        lastWake = s.lastWake,
        lastSleep = s.lastSleep,
        connected = s.connected,
        readMethod = s.readMethod,
        actual = s.actual,
        actualRaw = s.actualRaw,
        max = s.max,
        target = s.target,
        targetRaw = s.targetRaw,
        adjusting = s.adjusting,
        request = s.request,
        error = s.error,
        keysSent = s.keysSent,
        adbWrites = s.adbWrites,
        method = s.method,
        lastDuration = s.lastDuration,
        lastFinalError = s.lastFinalError,
        recoveries = s.recoveries,
    }
end

local previousShutdown = hs.shutdownCallback
local function shutdown()
    M.stop()
    if previousShutdown then previousShutdown() end
end
function M.stop()
    if stopped then return end
    stopped = true
    if hs.shutdownCallback == shutdown then hs.shutdownCallback = previousShutdown end
    if stopWake then stopWake(); stopWake = nil end
    cancel(volumeJob)
    if httpTimer then httpTimer:stop(); httpTimer = nil end
    if server and server:isRunning() then server:terminate() end
    server = nil
    stopRetry()
    if pollTimer then pollTimer:stop(); pollTimer = nil end
    s.target = nil
    s.targetRaw = nil
    if view then view:delete(); view = nil end
    if menu then menu:delete(); menu = nil end
end

menu = hs.menubar.new(true, "miDial")
if menu then
    -- Xiaomi 2021 logo: https://commons.wikimedia.org/wiki/File:Xiaomi_logo_(2021-).svg
    local svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="-200.008 -199.727 512 512">'
        .. '<path fill="#000" fill-rule="evenodd" d="M258.626-146.231c-48.304-48.118-117.759-53.496-202.634-53.496-84.982 0-154.542 5.44-202.826 53.688-48.277 48.228-53.174 117.676-53.174 202.561 0 84.899 4.897 154.368 53.194 202.613 48.281 48.255 117.833 53.139 202.806 53.139 84.974 0 154.514-4.884 202.795-53.139 48.294-48.254 53.205-117.714 53.205-202.613 0-84.994-4.964-154.517-53.366-202.753z '
        .. 'M204.546-41.122a3.2 3.2 0 0 1 3.223 3.161v189.386a3.2 3.2 0 0 1-3.223 3.139H163.05a3.2 3.2 0 0 1-3.228-3.139V-37.961a3.2 3.2 0 0 1 3.228-3.161h41.496zM24.468-41.122c31.303 0 64.033 1.435 80.176 17.589 15.871 15.897 17.59 47.549 17.656 78.286v96.671a3.2 3.2 0 0 1-3.219 3.139h-41.49a3.2 3.2 0 0 1-3.229-3.139V53.09c-.044-17.167-1.031-34.81-9.884-43.692C56.858 1.757 42.639.007 27.853-.356h-75.21a3.2 3.2 0 0 0-3.208 3.136v148.645a3.2 3.2 0 0 1-3.237 3.139h-41.516a3.2 3.2 0 0 1-3.201-3.139V-37.961a3.2 3.2 0 0 1 3.201-3.161H24.468zm9.287 75.427a3.2 3.2 0 0 1 3.201 3.143v113.977a3.2 3.2 0 0 1-3.201 3.139H-9.829a3.2 3.2 0 0 1-3.228-3.139V37.448a3.2 3.2 0 0 1 3.228-3.143h43.584z"/></svg>'
    local icon = hs.image.imageFromURL("data:image/svg+xml;base64," .. hs.base64.encode(svg))
    if icon then menu:setIcon(icon:setSize({ w = 18, h = 18 }), true) else menu:setTitle("mi") end
    menu:setTooltip("REDMI 显示器音量"):setClickCallback(M.toggle)
else
    log:error("menubar=unavailable")
end

pollTimer = hs.timer.doEvery(5, function()
    if stopped or requestBusy or retryTimer then return end
    if s.targetRaw ~= nil then drive()
    elseif not s.connected or s.visible then readVolume("poll") end
end)
hs.shutdownCallback = shutdown
stopWake = installWake()
-- 等专用服务完成连接再发首次查询，避免重载瞬间误判离线。
runADB("connect", {"connect", SERIAL}, function(code, reply)
    if connected(code, reply) then log:info("connected adb=%s", SERIAL)
    else fallback("startup") end
    readVolume("startup")
end, 3)
log:info("ready adb=%s http=%d", SERIAL, PORT)
return M
