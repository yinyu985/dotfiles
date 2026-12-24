-- RedmiWake: 红米显示器与 Mac 息屏/亮屏联动
--
-- 息屏与亮屏只用 ADB。设备摘要保存在本机，未配置时自动停用。
-- ADB 服务端由 adb_server.lua 统一持有（全机唯一），这里只连它的套接字。
--
-- 用法：
--   1. 在本机 Redmi27U/ 目录配置 adb-host 和 adb-device.sha256，再 require("redmi_wake")
--   2. 控制台用 redmiWake.status()

local hs = hs
local M = {}

local WAKE_DIR = os.getenv("HOME") .. "/Library/Application Support/Redmi27U/"
local function localValue(name)
    local f = io.open(WAKE_DIR .. name, "r")
    if not f then return end
    local value = f:read("l")
    f:close()
    return value
end
local HOST = localValue("adb-host")
local SERIAL = HOST and HOST:match("^%d+%.%d+%.%d+%.%d+$") and HOST .. ":5555"
local ADB = "/opt/homebrew/bin/adb"
-- 电源命令只对核对过指纹的固件下发，固件不匹配时拒绝执行。
local BUILD = "xiaomi/beekeeper/beekeeper:14/UQ1A.240105.004.A1/OS3.0.109.0.UFFMAMN:user/release-keys"
local CHECK_BUILD = '[ "$(getprop ro.build.fingerprint)" = "' .. BUILD .. '" ] || exit 64; '
local ADB_TIMEOUT = 1.5
local DISPLAY_OFF_DELAY = 6
local WAKE_PROTECTION = 45
local DARK_CHECK_INTERVAL = 15
local HDMI_CHECK_INTERVAL = 12

local log = {}
local function emit(level, fmt, ...)
    local line = string.format("-- [redmi_wake] %-5s %s", level, string.format(fmt, ...))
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

if _G.redmiWake then _G.redmiWake.stop() end
_G.redmiWake = M

local stopped = false
local stopWake
local lastWakeResult, lastSleepResult, lastVideoResult
local ADB_SERVER = adbServer or require("adb_server")

local function cancel(job)
    if job.timer then job.timer:stop(); job.timer = nil end
    local task = job.task
    job.task = nil
    if task and task:isRunning() then task:terminate() end
end

-- 只做客户端：服务端地址由 adb_server 统一给出，不在这里启动 ADB 服务。
local function adbTask(args, callback)
    local task = hs.task.new(ADB, callback, args)
    if not task then return end
    local env = ADB_SERVER.env(task:environment())
    env.ADB_MDNS, env.ADB_USB, env.ADB_EMU = "0", "0", "0"
    if task:setEnvironment(env) then return task end
end

local function ensureServer()
    return ADB_SERVER.ensure()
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
    -- 服务端已在运行；只在它刚启动时短暂等待套接字出现。
    local function ready(left)
        if stopped then return end
        if ADB_SERVER.ready() then
            if left < 20 and stillValid and not stillValid() then return done(-3, "") end
            return start()
        end
        if left == 0 or not ADB_SERVER.running() then return done(-1, "") end
        job.timer = hs.timer.doAfter(0.05, function()
            job.timer = nil
            ready(left - 1)
        end)
    end
    ready(20)
end
local function offline(output)
    return output:find("device '" .. SERIAL .. "' not found", 1, true)
        or output:find("device offline", 1, true)
        or output:find("no devices/emulators found", 1, true)
        or output:find("transport error", 1, true)
        or output:find("connection reset", 1, true)
        or output:find("error: closed", 1, true)
end

local function connected(code, reply)
    local response = reply:match("^%s*(.-)%s*$")
    return code == 0 and (response == "connected to " .. SERIAL
        or response == "already connected to " .. SERIAL)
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
    -- 重载会丢失 sleepId，息屏也会释放 TV 会话；用两个来源交叉核对最后的 HDMI 口。
    local manualGuard = [=[
source=$(settings get system current_source_for_tvplayer)
case "$source" in 23|24) ;; *) echo other_input; exit 0 ;; esac
[ "$(settings get global mitv.tvplayer.hdmi.last.source)" = "$source" ] || { echo other_input; exit 0; }
tv=$(dumpsys tv_input) || { echo tv_unknown; exit 0; }
input=$(echo "$tv" | awk '/^[ ]*inputId:/ {print $2}')
case "$input" in
    '') [ "$(echo "$tv" | awk '/^[ ]*mainSessionToken:/ {print $2}')" = null ] ||
        { echo switching; exit 0; } ;;
    com.mediatek.tvinput/.hdmi.HDMIInputService/HW5) [ "$source" = 23 ] || { echo other_input; exit 0; } ;;
    com.mediatek.tvinput/.hdmi.HDMIInputService/HW6) [ "$source" = 24 ] || { echo other_input; exit 0; } ;;
    *) echo other_input; exit 0 ;;
esac
read_power
case "$power" in *mWakefulness=Asleep*) ;; *) echo changed; exit 0 ;; esac
]=]
    local function wake(id)
        local guard = [=[
case "$power" in *mLastSleepReason=sleep_button*) ;; *) echo other_mode; exit 0 ;; esac
]=] .. manualGuard
        if id then
            guard = '[ "$(sleep_id)" = "' .. id .. '" ] || { echo sleep_changed; exit 0; }\n'
        end
        return identity .. powerState .. [=[
read_power
case "$power" in
    *mWakefulness=Awake*) echo awake; exit 0 ;;
    *mWakefulness=Asleep*|*mWakefulness=Dozing*) ;;
    *) echo unknown; exit 0 ;;
esac
[ "$(getprop persist.sys.system_str 0)" = 0 ] || { echo standby; exit 0; }
case "$(settings get global mitv_power_state)" in
    xiaoai_mode)
]=] .. manualGuard .. "    ;;\n    usermode)\n" .. guard .. [=[
    ;;
    *) echo other_mode; exit 0 ;;
esac
read_uptime
since=$(date +%s)
service call power 12 i64 "$uptime" i32 8 s16 Redmi27U:HDMI1 s16 com.android.shell >/dev/null 2>&1 || exit 66
for delay in 0 0.2 0.4; do
    [ "$delay" = 0 ] || sleep "$delay"
    read_power
    case "$power" in *mWakefulness=Awake*) echo "woke $since"; exit 0 ;; esac
done
echo wake_unconfirmed
]=]
    end

    -- 109 固件从搜索页出现时开始倒计时。monitor_count_down_time 单位为秒，设 0 会立即触发 STR。
    -- 独立巡检须确认搜索页可见。正常视频时该控件也存在，但为 GONE。
    local readView = [=[
view=$(dumpsys activity com.xiaomi.mitv.tvplayer/.ExternalSourceActivity |
    awk '/\.SearchingView\{/ && /app:id\/source_tv_searching}/ {print substr($2,1,2)}')
]=]
    local noSignal = readView .. [=[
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
    -- 切换输入或重新亮屏后，旧的无信号采样立即失效。
    local getLastWake = [=[
last_wake=$(echo "$power" | sed -n 's/^ *mLastWakeTime=\([0-9][0-9]*\) .*/\1/p')
case "$last_wake" in ''|*[!0-9]*) echo unknown_time; exit 0 ;; esac
]=]
    -- 只对持续无信号的同一会话重选 HDMI 1，不强停播放器。
    local switchMac = [=[
since=$(date +%s)
am start -a com.xiaomi.mitv.tvplayer.EXTSRC_PLAY -n com.xiaomi.mitv.tvplayer/.ExternalSourceActivity \
    --ei input 23 -f 0x30000000 >/dev/null 2>&1 || { echo switch_failed; exit 0; }
echo "requested $since"
]=]
    local function hdmiCommand(key, routeFrom)
        assert(not routeFrom or routeFrom == 1 or routeFrom == 2)
        local port = routeFrom == 1 and "23" or "24"
        local check = identity .. "want_source=" .. port .. "\n" .. tvSession .. noSignal ..
            foreground .. focus .. powerState .. awake .. getLastWake
        if not key then return check .. 'echo "searching $token:$last_wake"\n' end
        assert(key:match("^android%.os%.Binder@%x+:%d+$"))
        return check .. tvSession .. awake .. getLastWake ..
            '[ "$token:$last_wake" = "' .. key .. '" ] || { echo switching; exit 0; }\n' ..
            foreground .. focus .. noSignal .. (routeFrom and switchMac or standby)
    end
    -- 搜索页隐藏、debug.signal.stable=1 都可能是上次的值；只把本次锁定事件记为 stable。
    local function videoCommand(since)
        assert(not since or since:match("^%d+$"))
        return identity .. "want_source=auto\n" .. tvSession .. foreground .. focus .. powerState ..
            awake .. getLastWake .. readView .. [=[
case "$want_source:$view" in
    24:V.) echo "searching $token:$last_wake"; exit 0 ;;
    24:G.|24:I.) echo other_video; exit 0 ;;
    23:V.) echo "mac_search $token:$last_wake"; exit 0 ;;
    23:G.|23:I.) ;;
    *) echo view_unknown; exit 0 ;;
esac
dumpsys display | grep 'mScreenState=ON' >/dev/null || { echo panel_dark; exit 0; }
[ "$(settings get global power_picture_off)" = 1 ] || { echo panel_dark; exit 0; }
]=] .. 'since=' .. (since or '$(($(date +%s)-4))') .. "\n" .. [=[
signal=$(logcat -b main -d -v epoch -t "$since.000" -s ExternalSourceActivity:D |
    grep -E 'onSourceSignal(Stable |Lost|Unstable)|abolishPlayerEnvironment' | tail -1)
case "$signal" in
    *'onSourceSignalStable 23, true'*) echo stable ;;
    *) echo mac_selected ;;
esac
]=]
    end
    return wake, sleep, probe, hdmiCommand, displaySleep, videoCommand
end

local function installWake()
    if not hs.caffeinate then return end
    if not SERIAL then log:warn("wake=disabled reason=adb_host"); return end
    local pin = localValue("adb-device.sha256")
    if not pin or #pin ~= 64 or not pin:match("^[a-f0-9]+$") then
        log:warn("wake=disabled reason=device_pin")
        return
    end
    local wakeCommand, sleepCommand, probeCommand, hdmiCommand, displaySleep, videoCommand = panelCommands(pin)
    local events, clock = hs.caffeinate.watcher, hs.timer.secondsSinceEpoch
    local job, notify, history = {}, {}, {}
    local slept, recheck, lastWake = nil, nil, -math.huge
    local sleepTimer, sleepInFlight, wakeAfterSleep
    local sleepRequested = false
    local sleepId, hdmiSleepId, hdmiSending, wakePending
    local watch, lastProbe, swState = {}, nil, nil
    local retryWakeUntil, initialDark = nil, false
    local verify, protectUntil = {}, -math.huge
    local watchDark
    local function screenState()
        local ok, state = hs.osascript.javascript(
            'ObjC.import("CoreGraphics"); $.CGDisplayIsAsleep($.CGMainDisplayID()) ? "dark" : "lit"')
        return ok and state or "unknown"
    end
    local function checkVideo(start, since)
        cancel(verify)
        lastVideoResult = "checking"
        protectUntil = clock() + WAKE_PROTECTION
        local attempted, seenMac, previous, tries = false, false, nil, 0
        local function finish(result)
            lastVideoResult = result
            emit("WAKE", "action=video result=%s ms=%.0f", result, (clock() - start) * 1000)
        end
        local function valid()
            return not stopped and not slept and clock() - start < 29 and screenState() == "lit"
        end
        local function step(key, port)
            verify.timer = nil
            if not valid() then return finish("expired") end
            if key then
                attempted = true
                emit("WAKE", "action=source from=%d to=1 adb=%s", port, SERIAL)
            end
            local command = key and hdmiCommand(key, port) or videoCommand(since)
            launch(verify, ADB, {"-s", SERIAL, "shell", command}, 3, function(code, reply)
                local state = reply:match("^%s*([a-z_]+)")
                if code == 64 or code == 65 then return finish("identity") end
                if code ~= 0 then state = "unavailable" end
                if state == "stable" or state == "other_app" or state == "other_focus"
                    or state == "not_awake" or state == "switch_failed" then return finish(state) end
                if state == "requested" then since = reply:match("requested (%d+)") end
                local age = clock() - start
                if state == "mac_selected" or state == "mac_search" then seenMac = true end
                -- 若已看到 Mac 又切到 HDMI 2，视为用户主动切源，不再干预。
                if seenMac and (state == "searching" or state == "other_video") then return finish("other_input") end
                local from
                if state == "searching" then from = 2 end
                if state == "mac_search" and age >= 4 then from = 1 end
                local nextKey = not attempted and from and reply:match("^[a-z_]+ (android%.os%.Binder@%x+:%d+)%s*$")
                if state ~= previous then
                    emit("WAKE", "action=video probe=%s", state or "unknown")
                    previous = state
                end
                tries = tries + 1
                if age >= 26 or (state == "mac_selected" and tries >= 5) then
                    return finish(state or "unknown")
                end
                local delay = nextKey and 0.9 or (tries <= 3 and 0.4 or 2)
                verify.timer = hs.timer.doAfter(delay, function() step(nextKey, from) end)
            end, valid)
        end
        verify.timer = hs.timer.doAfter(0.35, function() step() end)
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
            command = wakeCommand(hdmiSleepId or sleepId)
        end
        local action = sleeping and "sleep" or "wake"
        local delays = {0, 0.35, 0.8, 1.5, 2, 2.5, 3}
        local attempt = 0
        local function finish(result, since)
            if not sleeping and (result == "woke" or result == "awake" or result == "sleep_changed") then
                hdmiSleepId, sleepId = nil, nil
            end
            if not sleeping then
                if result == "offline" or result == "timeout" or result == "expired" or result == "error" then
                    if source ~= "reconnected" then retryWakeUntil = start + 90 end
                else
                    retryWakeUntil = nil
                end
            end
            if manual and result == "awake" and swState ~= "searching" then return end
            if not sleeping and not slept and (result == "woke" or result == "awake" or result == "wake_unconfirmed") then
                checkVideo(start, since)
            end
            if sleeping then lastSleepResult = result else lastWakeResult = result end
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
                if code == 0 then
                    local since = reply:match("^%s*woke (%d+)%s*$")
                    if since then return finish("woke", since) end
                    return finish(reply:match("^%s*([a-z_]+)%s*$") or "unconfirmed")
                end
                -- 亮屏命令先读状态，重复执行不会反向关屏。息屏超时则不重发。
                if (code == 1 and offline(reply)) or (not sleeping and (code == -2 or code == -1)) then
                    return reconnect()
                end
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
        cancel(verify)
        if lastVideoResult == "checking" then lastVideoResult = "cancelled" end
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
        if not sleepRequested and not initialDark and not hdmiSleepId and duration < DISPLAY_OFF_DELAY then return end
        initialDark = false
        lastWake = start
        protectUntil = start + WAKE_PROTECTION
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
            sleepId, retryWakeUntil = nil, nil
            initialDark = source == "initial"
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
    -- Mac 仍在输出时绝不因 HDMI 1 搜索页而反复关屏。HDMI 2 单独检查。
    local sw, swKey, swSince, swLast = {}
    local function resetSamples()
        swKey, swSince, swLast = nil, nil, nil
    end
    local hdmiTimer = hs.timer.doEvery(HDMI_CHECK_INTERVAL, function()
        if stopped or sw.task or sw.timer or sleepInFlight then return resetSamples() end
        local start = clock()
        if swLast and math.abs(start - swLast - HDMI_CHECK_INTERVAL) > 3 then resetSamples() end
        local key = swSince and start - swSince >= 2 * HDMI_CHECK_INTERVAL - 3 and swKey or nil
        if key and (job.task or job.timer) then return resetSamples() end
        if not slept and retryWakeUntil and start < retryWakeUntil and not job.task and not job.timer
            and screenState() == "lit" then
            resetSamples()
            syncPanel("reconnected", start, false)
            return
        end
        if not slept and (start < protectUntil or hs.host.idleTime() < WAKE_PROTECTION) then
            resetSamples()
            key = nil
        end
        hdmiSending = key ~= nil
        if key then emit("WAKE", "event=hdmi_check port=2 phase=confirm adb=%s", SERIAL) end
        launch(sw, ADB, {"-s", SERIAL, "shell", hdmiCommand(key)}, 3, function(code, reply)
            hdmiSending = false
            local token = code == 0 and reply:match("^%s*searching (android%.os%.Binder@%x+:%d+)%s*$")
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
                        sleepId, lastSleepResult, result = nil, "asleep", "asleep"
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
        end, function()
            return not key or (clock() - start < 1 and not sleepInFlight and clock() >= protectUntil)
        end)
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
            if job.task or job.timer or sleepInFlight or verify.task or verify.timer then return end
            if now - lastWake < 4 or now - lastCheck < 5 or screenState() ~= "lit" then return end
            lastCheck = now
            syncPanel("hid", now, false)
        end)
    end
    local initial = screenState()
    -- 服务端与配置一起重载，先建立传输，避免首个键鼠事件承担连接延迟。
    launch(sw, ADB, {"connect", SERIAL}, ADB_TIMEOUT, function(code, reply)
        emit("WAKE", "action=connect result=%s", connected(code, reply) and "online" or "unavailable")
    end)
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
        adbServerRunning = ADB_SERVER.running(),
        adbSocket = ADB_SERVER.socket,
        wakeEnabled = stopWake ~= nil,
        lastWake = lastWakeResult,
        lastSleep = lastSleepResult,
        lastVideo = lastVideoResult,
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
end

hs.shutdownCallback = shutdown
stopWake = installWake()
log:info("ready adb=%s wake=%s", SERIAL or "unconfigured", tostring(stopWake ~= nil))
return M
