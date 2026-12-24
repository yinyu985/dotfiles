-- ADB: 全机唯一的服务端，由 Hammerspoon 启动并守护
--
-- 为什么必须由 Hammerspoon 派生：macOS 15「本地网络」权限按启动 ADB 的应用授予，
-- 本机的规则里有 org.hammerspoon.Hammerspoon，没有 adb 自己。
-- 从终端或其它无权限的进程启动 ADB，连接局域网会直接被系统拒绝
--（日志：libinfo check path: unsatisfied (Local network prohibited)）。
--
-- 因此：服务端只有一个，由这里启动；其它进程只连本机套接字，不碰局域网。
--   终端 / 脚本：export ADB_SERVER_SOCKET=localfilesystem:<adbServer.socketPath>
--   其它 Hammerspoon 模块：用 adbServer.env(task:environment()) 设置环境。

local M = {}

local ADB = "/opt/homebrew/bin/adb"
local DIR = os.getenv("HOME") .. "/.android"
local SOCKET_PATH = DIR .. "/adb-shared.sock"
local SOCKET = "localfilesystem:" .. SOCKET_PATH
local RETRY_SECONDS = 2

M.socketPath = SOCKET_PATH
M.socket = SOCKET

local task
local retryTimer
local stopping = false
local startedAt = 0
local lastRestart = 0
local guardTimer, knownTimer

local function emit(fmt, ...)
    hs.printf("%s", string.format("-- [adb_server] " .. fmt, ...):sub(1, 100))
end

-- 从实际任务取环境。为读环境而创建但不启动的 hs.task 会一直持有三对管道。
function M.env(env)
    env.ADB_SERVER_SOCKET = SOCKET
    env.ANDROID_ADB_SERVER_ADDRESS, env.ANDROID_ADB_SERVER_PORT = nil, nil
    return env
end

function M.running()
    return task ~= nil and task:isRunning()
end

-- 套接字文件在服务端退出后可能残留，客户端会误判服务端就绪。
local function clearStaleSocket()
    local mode = hs.fs.symlinkAttributes(SOCKET_PATH, "mode")
    if mode and mode ~= "socket" then
        os.remove(SOCKET_PATH)
    elseif mode == "socket" and not M.running() then
        -- 只有一个服务端；到这里说明旧进程已经不在，可以安全清理。
        os.remove(SOCKET_PATH)
    end
end

function M.start()
    if stopping then return false end
    if M.running() then return true end
    if hs.fs.attributes(ADB, "mode") ~= "file" then return false end
    if not hs.fs.attributes(DIR) then hs.fs.mkdir(DIR) end
    clearStaleSocket()

    local started
    -- adb 的 StderrLogger 可能在写满 hs.task 管道后锁住整个服务。exec 保留受管 PID。
    started = hs.task.new("/bin/sh", function(code)
        if task ~= started then return end
        task = nil
        if stopping then return end
        emit("WARN server=exit code=%d", code)
        if not retryTimer then
            retryTimer = hs.timer.doAfter(RETRY_SECONDS, function()
                retryTimer = nil
                M.start()
            end)
        end
    end, { "-c", 'exec "$@" >/dev/null 2>&1', "adb-server", ADB, "-L", SOCKET, "server", "nodaemon" })
    if not started then return false end

    local env = M.env(started:environment())
    env.ADB_SERVER_SOCKET = nil
    env.ADB_MDNS = "0"
    if not started:setEnvironment(env) then return false end
    task = started
    if started:start() then
        startedAt = hs.timer.secondsSinceEpoch()
        return true
    end
    task = nil
    return false
end

-- 客户端启动前调用：返回服务端是否可用。
function M.ensure()
    if M.running() then return true end
    return M.start()
end

-- 套接字出现说明服务端已经能接受连接。
function M.ready()
    return M.running() and hs.fs.attributes(SOCKET_PATH, "mode") == "socket"
end

local function adbClient(args, onDone)
    local t = hs.task.new(ADB, onDone, args)
    if not t or not t:setEnvironment(M.env(t:environment())) or not t:start() then return nil end
    return t
end

-- 每类检查只允许一个在途任务。服务端换代后，旧快照不能触发断连或重启。
local probes = {}
local function probe(key, path, args, done)
    if stopping or probes[key] or not M.running() then return end
    local owner, job, timeout = task
    job = hs.task.new(path, function(code, out, err)
        if probes[key] ~= job then return end
        timeout:stop()
        probes[key] = nil
        if not stopping and task == owner and M.running() then
            done(code, out or "", err or "")
        end
    end, args)
    if not job or (path == ADB and not job:setEnvironment(M.env(job:environment()))) or not job:start() then
        emit("WARN probe=%s start=failed", key)
        return
    end
    probes[key] = job
    timeout = hs.timer.doAfter(4, function()
        if probes[key] ~= job then return end
        probes[key] = nil
        if job:isRunning() then job:terminate() end
        emit("WARN probe=%s timeout=4", key)
    end)
end

-- 记住 adb connect 进来的设备（电视由 redmi_volume / redmi_wake 自己重连，手机不会），30 秒刷新一次
local knownTcp = {}

local function rememberDevices()
    if not M.ready() then return end
    probe("devices", ADB, { "devices" }, function(_, out)
        for line in (out or ""):gmatch("[^\n]+") do
            local serial, state = line:match("^(%S+)%s+(%S+)")
            if serial and state == "device" and serial:find(":", 1, true)
                and not serial:find("127.0.0.1", 1, true)
                and not serial:find("emulator-", 1, true) then
                knownTcp[serial] = true
            end
        end
    end)
end

local function reconnectKnown()
    if not M.running() then return end
    for serial in pairs(knownTcp) do
        adbClient({ "connect", serial }, function(code, out)
            emit("RE %s code=%s %s", serial, tostring(code),
                 ((out or ""):gsub("%s+", " "):sub(1, 30)))
        end)
    end
end

-- ---------------------------------------------------------------------------
-- 归属看门狗：adb 客户端连不上服务端时会自己 fork 一个（fork-server），把
-- socket 路径 unlink 后重绑，本模块的 server 就成了孤儿。每 5 秒确认一次。
-- ---------------------------------------------------------------------------
local function restartServer(reason)
    local now = hs.timer.secondsSinceEpoch()
    if now - lastRestart < 10 then return end
    lastRestart = now
    local old = task
    task = nil
    if old and old:isRunning() then old:terminate() end
    emit("WARN restart reason=%s", reason)
    hs.timer.doAfter(1, function()
        if not M.running() then M.start() end
        -- 服务端重启会丢掉 adb connect 建立的 transport，接回去
        hs.timer.doAfter(3, function() pcall(reconnectKnown) end)
    end)
end

local function inspectServers(code, out)
    if code ~= 0 or out == "" then return end
    local me, mine, killArgs = task:pid(), false, { "-9" }
    for line in out:gmatch("[^\n]+") do
        local pid, args = line:match("^%s*(%d+)%s+adb%s+(.+)$")
        local prefix = " -L " .. SOCKET .. " "
        if pid and (args:find(prefix .. "server nodaemon", 1, true)
            or args:find(prefix .. "fork-server server", 1, true)) then
            if tonumber(pid) == me then mine = true else killArgs[#killArgs + 1] = pid end
        end
    end
    if #killArgs > 1 then
        -- 路径被顶过，即使本进程还在也要重绑（被杀的冒牌留下的 socket 是死的）。
        probe("guard", "/bin/kill", killArgs, function(exit)
            emit("WARN squatter_count=%d kill_exit=%d", #killArgs - 1, exit)
            restartServer("squatter")
        end)
    elseif not mine then
        emit("WARN socket_lost me=%s", tostring(me))
        restartServer("socket_lost")
    end
end

function M.checkOwnership()
    if hs.timer.secondsSinceEpoch() - startedAt < 8 then return end
    -- 只读取 adb 的参数，避免全机命令行输出填满 hs.task 管道。
    probe("guard", "/usr/bin/pgrep", { "-x", "adb" }, function(code, out)
        if code ~= 0 then return end
        local pids = {}
        for pid in out:gmatch("%d+") do pids[#pids + 1] = pid end
        if #pids > 0 then
            probe("guard", "/bin/ps", { "-ww", "-p", table.concat(pids, ","), "-o", "pid=,ucomm=,args=" }, inspectServers)
        end
    end)
end

function M.stop()
    stopping = true
    if retryTimer then retryTimer:stop(); retryTimer = nil end
    if guardTimer then guardTimer:stop(); guardTimer = nil end
    if knownTimer then knownTimer:stop(); knownTimer = nil end
    for key, job in pairs(probes) do
        probes[key] = nil
        if job:isRunning() then job:terminate() end
    end
    if task and task:isRunning() then task:terminate() end
    task = nil
end

-- Hammerspoon 退出时由 init.lua 调 stop()；Hammerspoon 崩溃时子进程会被内核带走。
M.start()
guardTimer = hs.timer.doEvery(5, function() pcall(M.checkOwnership) end)
knownTimer = hs.timer.doEvery(30, function() pcall(rememberDevices) end)
rememberDevices()

return M