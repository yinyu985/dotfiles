-- 配置随 dotfiles 同步；诊断只在本机显式启用。控制台 wetype.stop() 关闭并恢复输入法。
local M = {}
local bundle, app = 'com.tencent.inputmethod.wetype', '/Library/Input Methods/WeType.app'
local dir = hs.fs.temporaryDirectory():gsub('/+$', '') .. '/WeTypeVoicePacketDump'
local enabled, state = 'WeTypeClipEnabled', 'WeTypeClipState'
local pending, ignored = {}, {}
local watcher, guard, owned, lastAttempt

local function log(level, msg)
    hs.printf('-- [wetype] %-5s %s', level, msg:sub(1, 78))
end

-- 引号内可能包含空格、转义符，甚至字面量 end_flag=1。先拆出被引号包裹的值。
local escapes = { n = '\n', r = '\r', t = '\t', ['\\'] = '\\', ['"'] = '\1' }
local function final(line)
    local values = {}
    local meta = line:gsub('\\(.)', escapes):gsub(' ([%w_]+)="([^"]*)"', function(k, v)
        values[k] = v
        return ' '
    end) .. ' '
    if not (meta:find(' direction=response ', 1, true) and meta:find(' parsed=1 ', 1, true)
        and meta:find(' transport_code=0 ', 1, true) and meta:find(' ret=0 ', 1, true)
        and meta:find(' end_flag=1 ', 1, true)) then return end
    local text = values.result_text_v2 or ''
    if text == '' then text = values.result_text or '' end
    if text:find('%S') then return (text:gsub('\1', '"')) end
end

local function readResult(path)
    local f = io.open(path, 'rb')
    if not f then return end
    local header = f:read(64) or ''
    if not header:find('^# WeType voice request/response flow v1 voice_id=') then f:close(); return end
    -- 长语音会反复追加全文，只检查尾部的完整响应。
    local offset = math.max(0, f:seek('end') - 1024 * 1024)
    f:seek('set', offset)
    if offset > 0 then f:read('l') end
    local data = f:read('a') or ''
    f:close()
    local text
    for line in data:gmatch('([^\n]*)\n') do
        if line:find(' end_flag=1 ', 1, true) then text = final(line) or text end
    end
    return true, text
end

local function same(path, entry)
    local a = hs.fs.symlinkAttributes(path)
    return a and a.mode == 'file' and a.ino == entry.ino and a.size == entry.size
end

local function remove(path, entry)
    if not same(path, entry) then return end
    if not os.remove(path) then log('WARN', 'cleanup=failed') end
    pending[path] = nil
end

local function settle(path, entry)
    if pending[path] ~= entry or not same(path, entry) then return end
    local valid, text = readResult(path)
    if not valid then return end
    entry.valid = true
    if not text then return end
    -- 先等 WeType 完成临时粘贴/恢复；最后这段时间若用户另有复制，则不覆盖。
    local count = hs.pasteboard.changeCount()
    entry.timer = hs.timer.doAfter(0.25, function()
        if pending[path] ~= entry or not same(path, entry) then return end
        if not entry.secure and not hs.eventtap.isSecureInputEnabled() and hs.pasteboard.changeCount() == count then
            if hs.pasteboard.setContents(text) then
                log('INFO', 'clipboard=written')
                hs.settings.set('WeTypeClipLastCopy', os.time())
            else log('ERROR', 'clipboard=failed') end
        else log('INFO', 'clipboard=skipped') end
        remove(path, entry)
    end)
end

local function scan()
    if hs.fs.symlinkAttributes(dir, 'mode') ~= 'directory' then return end
    for name in hs.fs.dir(dir) do
        if name:match('%.txt$') then
            local path = dir .. '/' .. name
            local a = hs.fs.symlinkAttributes(path)
            local prev = pending[path]
            if a and a.mode == 'file' and a.ino ~= ignored[path] and
                (not prev or prev.ino ~= a.ino or prev.size ~= a.size) then
                if prev and prev.timer then prev.timer:stop() end
                local entry = {ino=a.ino, size=a.size, secure=hs.eventtap.isSecureInputEnabled() or (prev and prev.secure)}
                pending[path] = entry
                entry.timer = hs.timer.doAfter(0.65, function() settle(path, entry) end)
            elseif prev and prev.valid and a and os.time() - a.modification > 90 then
                remove(path, prev) -- 取消或失败的会话没有终稿
            end
        end
    end
    for path, entry in pairs(pending) do
        if not hs.fs.symlinkAttributes(path) then entry.timer:stop(); pending[path] = nil end
    end
end

local function current()
    local apps = hs.application.applicationsForBundleID(bundle)
    if #apps == 1 and apps[1]:path() == app then return apps[1]:pid() end
end

local function diagnostic(pid)
    -- 只取退出码，避免 hs.execute 在 io.popen 失败时解引用 nil。
    -- 仅在 ps 成功且明确缺少标志时返回 false；检查失败不能触发重启。
    local ok, kind, code = os.execute(([[
        cmd=$(/bin/ps eww -p %d -o command=) || exit 2
        [ -n "$cmd" ] || exit 2
        case " $cmd " in
            *' WETYPE_VOICE_DIAGNOSTICS=1 '*) exit 0 ;;
            *) exit 10 ;;
        esac
    ]]):format(pid))
    if ok then return true end
    if kind == 'exit' and code == 10 then return false end
    log('WARN', 'diagnostics=unknown pid=' .. pid .. ' rc=' .. tostring(code))
    return nil
end

-- 仅给这次启动传环境变量，不使用 launchctl setenv。只操作路径、PID 均匹配的进程。
local function restart(pid, on)
    if current() ~= pid then return end
    local ok = os.execute(([[
        /bin/kill -TERM %d || exit 1
        for i in {1..30}; do
            /bin/kill -0 %d 2>/dev/null || break
            /bin/sleep 0.05
        done
        /bin/kill -0 %d 2>/dev/null && exit 1
        /usr/bin/open -g %s '%s'
    ]]):format(pid, pid, pid, on and '--env WETYPE_VOICE_DIAGNOSTICS=1' or '', app))
    if not ok then log('ERROR', 'restart=failed') end
end

local function ensure()
    local pid = current()
    if not pid or pid == owned then return end
    local on = diagnostic(pid)
    if on == nil then
        hs.settings.set(state, 'check-failed')
        return
    end
    if on then
        owned = pid
        hs.settings.set(state, 'ready:' .. pid)
        log('INFO', 'watching pid=' .. pid)
    elseif not lastAttempt or os.time() - lastAttempt > 120 then
        lastAttempt = os.time()
        hs.settings.set(state, 'starting')
        restart(pid, true)
        M.check = hs.timer.doAfter(1.5, ensure)
    else
        hs.settings.set(state, 'restart-failed')
        log('WARN', 'diagnostics=unavailable')
    end
end

local function shutdown()
    if watcher then watcher:stop() end
    if guard then guard:stop() end
    if M.check then M.check:stop() end
    local pid = current()
    if pid and (owned == pid or lastAttempt) and diagnostic(pid) then restart(pid, false) end
    for path, entry in pairs(pending) do
        entry.timer:stop()
        if same(path, entry) and readResult(path) then remove(path, entry) end
    end
    hs.settings.set(state, 'stopped')
end

function M.stop()
    hs.settings.set(enabled, false)
    shutdown()
end

if hs.settings.get(enabled) and hs.fs.attributes(app, 'mode') == 'directory' then
    if not hs.fs.symlinkAttributes(dir) then hs.fs.mkdir(dir) end
    if hs.fs.symlinkAttributes(dir, 'mode') ~= 'directory' then log('ERROR', 'directory=invalid'); return M end
    for name in hs.fs.dir(dir) do
        if name:match('%.txt$') then ignored[dir .. '/' .. name] = hs.fs.symlinkAttributes(dir .. '/' .. name, 'ino') end
    end
    watcher = hs.pathwatcher.new(dir, scan)
    watcher:start()
    guard = hs.timer.doEvery(15, function() scan(); ensure() end)
    local previous = hs.shutdownCallback
    hs.shutdownCallback = function()
        local ok = pcall(shutdown)
        if not ok then log('ERROR', 'shutdown=failed') end
        if previous then previous() end
    end
    ensure()
end
return M
