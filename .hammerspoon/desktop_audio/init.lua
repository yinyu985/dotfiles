-- Loaded on the Mac mini only. The system audio graph remains owned by Audio MIDI Setup.
local M = {}
local mixer = require("desktop_audio.mixer")
local audio, timer = hs.audiodevice, hs.timer
local root = os.getenv("HOME") .. "/Library/Application Support/DesktopAudio/"
local plist = "/Library/Preferences/Audio/com.apple.audio.SystemSettings.plist"
local key = "desktopAudio."
local function log(level, msg)
    hs.printf("%s", ("-- [audio] %-5s %s"):format(level, msg:gsub("%s+", " ")):sub(1, 100))
end
local function read(path)
    local f = io.open(path, "rb")
    if not f then return end
    local data = f:read("a"); f:close()
    return data
end
local html = assert(read(hs.configdir .. "/desktop_audio/panel.html"))
local function wave()
    -- 100 ms of signed 16-bit stereo PCM, no tone and no change to device gain.
    local pcm = string.rep("\0", 4410 * 4)
    local data = string.pack("<c4I4c4c4I4I2I2I4I4I2I2c4I4", "RIFF", 36 + #pcm, "WAVE", "fmt ",
        16, 1, 2, 44100, 176400, 4, 16, "data", #pcm) .. pcm
    local path = root .. "zero.wav"
    if read(path) ~= data then
        hs.fs.mkdir(root)
        local f = io.open(path, "wb")
        if not f then return end
        f:write(data); f:close()
        if read(path) ~= data then return end
    end
    return path
end
local wavePath = wave()
local groupUID = hs.settings.get(key .. "group")
local keep = hs.settings.get(key .. "keep") ~= false
local sound, pulseUID, lastPulse, lastFailure, busy
local stopped, sleeping, visible, ready, opening = false, false, false, false, false
local view, port, menu, iconState, openTimer, meterTimer, wakeTimer, keyTimer
local members, lookup, target, jbl, previousGroup = {}, {}, nil, nil, false
local rememberedGroup = true
local devices, inputs, outputs, jblUID = {}, {}, {}
local plistMtime, lastScan, nextDeviceID = nil, nil, 0
local function find(uid)
    local d = devices[uid] and devices[uid].device
    -- Core Audio may reuse a device ID between unplug and the next watcher callback.
    if d and d:uid() == uid then return d end
end
local function label(name, output)
    if name:match("^智能音箱 Pro%-%d+$") then return output and "小米音箱" or "小米麦克风" end
    if name == "Mac mini扬声器" then return "Mac mini" end
    if name:find("iPhone", 1, true) then return "iPhone 麦克风" end
    return name
end
local function pretty(uid)
    if uid == groupUID then return "桌面音响" end
    return devices[uid] and devices[uid].label or "音频设备"
end
local function scanDevices()
    local catalog, ins, outs, ids, speaker = {}, {}, {}, {}
    for _, d in ipairs(audio.allDevices()) do
        local uid, name, output = d:uid(), d:name() or "音频设备", d:isOutputDevice()
        if uid then
            -- A click from the previous frame must never select a new device at the same list position.
            local id = devices[uid] and devices[uid].id
            if not id then nextDeviceID = nextDeviceID + 1; id = tostring(nextDeviceID) end
            ids[id] = uid
            catalog[uid] = {device=d, id=id, name=name, label=label(name, output), output=output}
            if output then
                outs[#outs + 1] = uid
                if name == "JBL Go 3" then speaker = uid end
            end
            if d:isInputDevice() then ins[#ins + 1] = uid end
        end
    end
    devices, inputs, outputs, lookup, jblUID = catalog, ins, outs, ids, speaker
    lastScan = timer.secondsSinceEpoch()
end
local balance = hs.fs.attributes(root .. "balance.plist") and hs.plist.read(root .. "balance.plist")
if balance then
    local function valid()
        if type(balance.levels) ~= "table" or #balance.levels < 2 then return false end
        local previous = {0,0,0}
        for _, pair in ipairs(balance.levels) do
            if type(pair) ~= "table" then return false end
            for i=1,3 do
                local v = pair[i]
                if type(v) ~= "number" or v ~= v or v < previous[i] or v > 100 then return false end
            end
            previous = pair
        end
        return true
    end
    if not valid() then balance=nil; log("WARN", "balance=invalid") end
end
local delayTool = root .. "delay"
local profile = hs.fs.attributes(delayTool) and hs.plist.read(root .. "delay.plist")
local offset, pending, writing, delayError, bufferedDelay, previewError
local function readDelay(info)
    if not profile or M.delayTask or pending then return end
    offset = nil
    if groupUID ~= profile.group or not info or not info.stacked or #members ~= 2 then return end
    local peer, frames
    for _, sub in ipairs(info.subdevices) do
        if sub.uid == profile.speaker then frames = sub["latency-out"] or 0 end
        if sub.uid == profile.peer then peer = sub["latency-out"] or 0 end
    end
    if frames and peer == 0 and find(profile.speaker) and find(profile.peer) then
        local ms = math.floor(frames * 1000 / profile.rate + 0.5)
        if ms >= 0 and ms <= 100 then offset = ms end
    end
end
local function refreshGroup(initial)
    scanDevices()
    plistMtime = hs.fs.attributes(plist, "modification")
    local data = hs.plist.read(plist) or {}
    local group = find(groupUID)
    if not group then
        for _, uid in ipairs(outputs) do
            local p = data["MetaDevice." .. uid]
            if p and p.stacked and devices[uid].name == "多输出设备" then
                group = devices[uid].device
                groupUID = uid
                hs.settings.set(key .. "group", groupUID)
                break
            end
        end
    end
    local info = group and data["MetaDevice." .. groupUID]
    local ids = {}
    for _, sub in ipairs(info and info.stacked and info.subdevices or {}) do
        if sub.uid then ids[#ids + 1] = sub.uid end
    end
    members = ids
    readDelay(info)
    local current = audio.defaultOutputDevice()
    local available = #ids > 0
    if available and (initial or (not previousGroup and rememberedGroup)) then
        local connected = false
        for _, uid in ipairs(ids) do if find(uid) then connected = true end end
        if connected and (not current or current:uid() ~= groupUID) then
            if not group:setDefaultOutputDevice() then log("WARN", "default=failed") end
        end
    end
    if available and previousGroup and current then rememberedGroup = current:uid() == groupUID end
    previousGroup = available
end
local function state()
    local d = audio.defaultOutputDevice()
    local uid = d and d:uid()
    local grouped = uid and uid == groupUID
    local list = {}
    if grouped then
        for _, id in ipairs(members) do
            local child = find(id)
            if child and devices[id].output then list[#list + 1] = child end
        end
    elseif d then list[1] = d end
    local calibrated = grouped and balance and balance.group == uid and #members == 2
    local s = mixer.read(list, calibrated and balance)
    s.device, s.uid, s.grouped = d, uid, grouped
    return s
end

local function stopPulse()
    if sound then sound:setCallback(nil); sound:stop() end
    sound, pulseUID, lastPulse, lastFailure, busy = nil, nil, nil, nil, nil
end
local function pulse()
    if not keep or stopped or sleeping then return end
    local d = find(jblUID)
    if not d or d:transportType() ~= "Bluetooth" then
        stopPulse()
        jbl = nil
        return
    end
    jbl = d:uid()
    if sound and (pulseUID ~= jbl or sound:device() ~= jbl) then stopPulse() end
    -- Check the actual Bluetooth endpoint, including streams from a multi-output device.
    -- Sample before playback so our own 100 ms sound won't count as an active stream.
    if sound and sound:isPlaying() then return end
    busy = d:inUse()
    if busy == nil then
        for _, uid in ipairs(members) do
            if uid == jbl then
                local group = find(groupUID)
                busy = group and group:inUse()
                break
            end
        end
    end
    if busy then return end
    if not wavePath then lastFailure = true; return end
    if not sound then
        sound = hs.sound.getByFile(wavePath)
        if not sound then lastFailure = true; return end
        pulseUID = jbl
        sound:device(jbl)
        sound:setCallback(function(ok, played)
            if stopped or not keep or sleeping then return end
            if ok and played:device() == pulseUID then
                if not lastPulse or lastFailure then log("INFO", "keepalive=ok route=JBL") end
                lastPulse, lastFailure = timer.secondsSinceEpoch(), false
            else lastFailure = true end
        end)
    end
    if sound:device() ~= jbl or not sound:play() then
        if not lastFailure then log("WARN", "keepalive=failed") end
        stopPulse()
        lastFailure = true
    end
end
local function keepState()
    if not keep then return "关闭" end
    if not jbl then return "等待连接" end
    if busy then return "播放中，无需保活" end
    if lastFailure then return "播放失败" end
    if lastPulse and timer.secondsSinceEpoch() - lastPulse < 12 then return "空闲保活中" end
    return "等待播放"
end
local function icon(n)
    local waves = {
        '<path d="M14 7l5 6m0-6-5 6"/>',
        '<path d="M14 8q2 2 0 4"/>',
        '<path d="M13 7q3 3 0 6m3-9q5 6 0 12"/>',
    }
    local svg = '<svg xmlns="http://www.w3.org/2000/svg" width="22" height="20" viewBox="0 0 22 20">'
        .. '<path fill="black" d="M2 7h3l5-4v14l-5-4H2Q1 13 1 12V8Q1 7 2 7Z"/>'
        .. '<g stroke="black" stroke-width="1.7" stroke-linecap="round" fill="none">' .. waves[n] .. '</g></svg>'
    return hs.image.imageFromURL("data:image/svg+xml;base64," .. hs.base64.encode(svg)):setSize({w=20,h=18})
end
local icons = { icon(1), icon(2), icon(3) }
-- AppKit resolves dynamic system colors for the current appearance. WebKit expects sRGB.
local accessibilityPrefs = os.getenv("HOME") .. "/Library/Preferences/com.apple.universalaccess.plist"
local palette, accessibilityMtime
local function refreshPalette()
    accessibilityMtime = hs.fs.attributes(accessibilityPrefs, "modification")
    local ok, json = hs.osascript.javascript([[
ObjC.import('AppKit')
function color(key) {
    const c = $.NSColor[key].colorUsingColorSpace($.NSColorSpace.sRGBColorSpace)
    const rgb = [c.redComponent, c.greenComponent, c.blueComponent]
    return 'rgb(' + rgb.map(x => Math.round(255 * x)).join(',') + ')'
}
const old = $.NSAppearance.currentAppearance
let result
try {
    $.NSAppearance.setCurrentAppearance($.NSApplication.sharedApplication.effectiveAppearance)
    result = { accent: color('controlAccentColor'), highlight: color('selectedTextBackgroundColor'),
        panel: color('windowBackgroundColor'), text: color('labelColor'),
        opacity: $.NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceTransparency ? '100%' : '94%' }
} finally { $.NSAppearance.setCurrentAppearance(old) }
JSON.stringify(result)
]])
    if ok and type(json) == "string" then palette = hs.json.decode(json) end
end
local panelScript
local function render(s)
    if stopped or not menu then return end
    s = s or state()
    local n = (s.muted or s.level < 0.5) and 1 or (s.level < 45 and 2 or 3)
    if n ~= iconState then menu:setIcon(icons[n], true); iconState = n end
    local title = s.uid and pretty(s.uid) or "无输出"
    menu:setTooltip(("声音 · %s · %s · JBL %s"):format(title,
        s.muted and "静音" or (s.writable and math.floor(s.level + 0.5) .. "%" or "不可调"), keepState()))
    local ui = { title=title, balanced=s.profile~=nil, volume=s.level, muted=s.muted, mutable=s.mutable, writable=s.writable,
        keep=keep, status=keepState(), palette=palette, rows={}, inputs={}, outputs={} }
    if s.profile then
        ui.steps = {}
        for i, level in ipairs(s.profile.levels) do ui.steps[i] = level[1] end
    end
    if s.grouped and offset then
        ui.delay = {value=pending or writing or offset, reference=profile.reference,
            buffered=bufferedDelay, failed=delayError, saving=writing~=nil or pending~=nil,
            preview=M.preview~=nil, previewError=previewError}
    end
    local input = audio.defaultInputDevice()
    local inputUID = input and input:uid()
    if s.grouped then
        for _, r in ipairs(s.rows) do
            local uid = r.device:uid()
            if devices[uid] then
                ui.rows[#ui.rows + 1] = {id=devices[uid].id, name=pretty(uid), value=r.value, muted=r.muted}
            end
        end
    end
    for _, uid in ipairs(outputs) do
        local name = pretty(uid)
        if uid == s.uid or (name ~= "小米音箱" and devices[uid].name ~= "Mi Monitor") then
            local item = {id=devices[uid].id, name=name, selected=uid==s.uid}
            if uid == groupUID then table.insert(ui.outputs,1,item) else table.insert(ui.outputs,item) end
        end
    end
    for _, uid in ipairs(inputs) do
        ui.inputs[#ui.inputs + 1] = {id=devices[uid].id, name=pretty(uid), selected=inputUID==uid}
    end
    target = s.uid
    panelScript = "window.updateAudio(" .. hs.json.encode(ui) .. ")"
    if ready and visible then view:evaluateJavaScript(panelScript) end
end
local function stopPreview()
    if M.preview then
        local task = M.preview
        M.preview = nil
        if task:isRunning() then task:terminate() end
    end
end
local function togglePreview()
    if M.preview then stopPreview(); render(); return end
    if not offset or not state().grouped then return end
    previewError = false
    local task
    task = hs.task.new(delayTool, function(code)
        if M.preview ~= task then return end
        M.preview = nil
        previewError = code ~= 0
        bufferedDelay = nil
        render()
    end, function() return true end, {"--preview"})
    M.preview = task
    if not task or not task:start() then M.preview = nil; previewError = true end
    render()
end
local function writeDelay(readOnly)
    if stopped or writing or M.delayTask then return end
    if not pending and not readOnly then return end
    local ms = pending
    pending, writing = nil, ms
    local function done(code, out)
        M.delayTask, writing = nil, nil
        if stopped then return end
        local saved, buffered = (out or ""):match("^(%d+)%s+(%-?%d+)")
        saved, buffered = tonumber(saved), tonumber(buffered)
        if code == 0 and saved and (not ms or saved == ms) then
            offset, bufferedDelay = saved, buffered
            if ms then delayError = false end
        elseif ms then
            delayError = true
            log("WARN", "delay=failed code=" .. tostring(code))
        end
        if pending then writeDelay() else render() end
    end
    local args = {"--state"}
    if ms then args[2] = tostring(ms) end
    M.delayTask = hs.task.new(delayTool, done, args)
    if not M.delayTask or not M.delayTask:start() then done(-1, "") end
end
local function setDelay(ms)
    if type(ms) ~= "number" or ms%1 ~= 0 or ms<0 or ms>100 or not offset then return end
    local current = audio.defaultOutputDevice()
    if not current or current:uid() ~= profile.group then return end
    if ms == (pending or writing or offset) and not delayError then return end
    if M.preview and M.preview:isRunning() then M.preview:setInput(tostring(math.floor(ms)) .. "\n") end
    pending, delayError = math.floor(ms), false
    -- One write in flight at a time. New pointer positions replace the queued value.
    writeDelay()
end
local function change(which, value, uid, s)
    local ok
    if which == "volume" then
        if type(value) ~= "number" or value ~= value or value < 0 or value > 100 then return end
        ok = mixer.volume(s, value, uid)
    else ok = mixer.mute(s, uid) end
    if not ok then log("WARN", "write=failed action=" .. which) end
    render()
end
function M.hide()
    stopPreview()
    visible, opening = false, false
    if openTimer then openTimer:stop(); openTimer = nil end
    if M.dismiss then M.dismiss:stop() end
    if M.firstUpdate then M.firstUpdate:stop(); M.firstUpdate = nil end
    if meterTimer then meterTimer:stop(); meterTimer = nil end
    if view then
        view:hide()
        if ready then view:evaluateJavaScript("window.closePicker()") end
    end
end
local present
local function handle(b)
    if stopped or type(b) ~= "table" then return end
    local action = b.action
    if action == "ready" then
        ready = true
        if opening and not visible then
            openTimer:stop()
            present()
        else
            view:evaluateJavaScript(panelScript)
        end
        return
    end
    if not visible and action ~= "size" then return end
    if action == "close" then M.hide(); return end
    if action == "size" then
        if type(b.value)=="number" then
            local f = view:frame()
            f.h = math.max(160, math.min(620,b.value)); view:frame(f)
        end
        return
    end
    if action == "settings" or action == "midi" then
        M.hide()
        if action == "midi" then hs.application.launchOrFocusByBundleID("com.apple.audio.AudioMIDISetup")
        else
            M.settingsTask = hs.task.new("/usr/bin/open", function(code)
                M.settingsTask = nil
                if code ~= 0 then log("ERROR", "settings=open_failed") end
            end, {"x-apple.systempreferences:com.apple.Sound-Settings.extension"})
            M.settingsTask:start()
        end
        return
    end
    if action == "preview" then togglePreview(); return end
    if action == "delay" then setDelay(b.value); return end
    if action == "keep" then
        keep = not keep; hs.settings.set(key .. "keep",keep)
        if keep then pulse() else stopPulse() end
    else
        local uid = lookup[b.id]
        if b.id and not uid then return end
        local dev = find(uid)
        if action == "input" and dev then dev:setDefaultInputDevice()
        elseif action == "output" and dev then
            if dev:setDefaultOutputDevice() then rememberedGroup = uid == groupUID end
        elseif action == "mute" or action == "volume" then
            local s = state()
            if s.uid == target then change(action,b.value,uid,s) end
            return
        end
    end
    render()
end
local function preloadView()
    port = hs.webview.usercontent.new("desktopAudio"):setCallback(function(m) handle(m.body or m) end)
    view = hs.webview.new({x=0,y=0,w=330,h=380},{javaScriptCanOpenWindowsAutomatically=false},port)
        :windowStyle({"borderless"}):allowTextEntry(true):allowNewWindows(false)
        :behaviorAsLabels({"canJoinAllSpaces","fullScreenAuxiliary"})
        :transparent(true):shadow(true):level(hs.drawing.windowLevels.floating):windowTitle("桌面声音")
        :windowCallback(function(event,_,focus)
            if event == "focusChange" and not focus and visible and not opening then M.hide() end
        end)
    view:html(html)
end
present = function()
    openTimer = timer.doAfter(0.25, function() opening = false end)
    local screen,anchor = hs.mouse.getCurrentScreen():frame(),menu:frame()
    local f = view:frame()
    local x = anchor and anchor.x+anchor.w/2 or hs.mouse.absolutePosition().x
    f.x = math.floor(math.max(screen.x+6,math.min(x-f.w/2,screen.x+screen.w-f.w-6)))
    f.y = screen.y+4
    view:frame(f)
    visible = true
    view:evaluateJavaScript(panelScript)
    view:show():bringToFront()
    -- Activate AppKit directly instead of synchronously querying our own window via AX.
    hs.focus()
    local function updatePanel()
        local s = state()
        if offset and bufferedDelay ~= offset and not M.preview and s.grouped then
            writeDelay(true)
        end
        render(s)
    end
    bufferedDelay = nil
    -- Let the cached frame reach WebKit before reading live levels or launching the delay tool.
    M.firstUpdate = timer.doAfter(0.05, updatePanel)
    meterTimer = timer.doEvery(0.75,updatePanel)
end
function M.show()
    if stopped or opening or visible then return end
    opening = true
    M.dismiss:start()
    if ready then return present() end
    -- While WebKit loads, keep one pending request, cancellable by Escape or an outside click.
    openTimer = timer.doAfter(5, function()
        M.hide()
        log("WARN", "panel=ready_timeout")
        view:html(html)
    end)
end
function M.toggle()
    if opening then return end
    if visible then M.hide() else M.show() end
end
function M.status()
    local s = state()
    return { output=s.uid and pretty(s.uid), members=#s.rows, volume=s.level, muted=s.muted,
        keepalive=keepState(), lastPulse=lastPulse, mediaKeys=M.keys:isEnabled() }
end
local paletteWatchers, ownsAudioWatcher = {}, false
local deviceRefresh = timer.delayed.new(0.15, function()
    if stopped or sleeping then return end
    refreshGroup(false)
    render()
end)
local paletteRefresh = timer.delayed.new(0.15, function()
    if stopped or sleeping then return end
    refreshPalette()
    render()
end)
local previousShutdown = hs.shutdownCallback
local function shutdown()
    M.stop()
    if previousShutdown then previousShutdown() end
end
function M.stop()
    if stopped then return end
    stopped=true
    M.hide()
    stopPulse()
    if ownsAudioWatcher then audio.watcher.setCallback(nil) end
    for _, watcher in ipairs(paletteWatchers) do watcher:stop() end
    for _, t in pairs({M.keys,M.power,M.tick,deviceRefresh,paletteRefresh,wakeTimer,keyTimer}) do t:stop() end
    if view then view:delete(); view=nil end
    if menu then menu:delete(); menu=nil end
    if hs.shutdownCallback == shutdown then hs.shutdownCallback=previousShutdown end
end
menu = assert(hs.menubar.new(true,"desktopAudio"))
menu:setClickCallback(M.toggle)
refreshGroup(true)
refreshPalette()
-- Hammerspoon exposes a single global Core Audio callback. Don't displace another module.
if not audio.watcher.isRunning() then
    audio.watcher.setCallback(function() deviceRefresh:start() end)
    audio.watcher.start()
    ownsAudioWatcher = true
end
for _, name in ipairs({"AppleInterfaceThemeChangedNotification", "AppleColorPreferencesChangedNotification",
    "AppleAquaColorVariantChanged"}) do
    paletteWatchers[#paletteWatchers + 1] = hs.distributednotifications.new(function()
        paletteRefresh:start()
    end, name):start()
end
local event = hs.eventtap.event
-- A borderless popover may never become key when opened over a full-screen app.
local function inside(p,r)
    return r and p.x>=r.x and p.y>=r.y and p.x<r.x+r.w and p.y<r.y+r.h
end
M.dismiss = hs.eventtap.new({event.types.leftMouseDown,event.types.rightMouseDown,
    event.types.otherMouseDown,event.types.keyDown},function(e)
    if not (visible or opening) or not view then return false end
    if e:getType() == event.types.keyDown then
        if e:getKeyCode()==53 then
            if ready then view:evaluateJavaScript("window.escapeAudio()") else M.hide() end
            return true
        end
    else
        local p=e:location()
        if not inside(p,menu:frame()) and not (visible and inside(p,view:frame())) then M.hide() end
    end
    return false
end)
M.keys = hs.eventtap.new({event.types.systemDefined},function(e)
    local k=e:systemKey()
    if stopped or not k or (k.key~="SOUND_UP" and k.key~="SOUND_DOWN" and k.key~="MUTE") then return false end
    local s = state()
    if not s.grouped or not s.writable or (k.key=="MUTE" and not s.mutable) then return false end
    if k.down then
        if k.key=="MUTE" then
            if not k["repeat"] then change("mute",nil,nil,s) end
        else
            local direction = k.key=="SOUND_UP" and 1 or -1
            if s.profile and k["repeat"] and M.stepAt and timer.secondsSinceEpoch()-M.stepAt < 0.18 then
                return true
            end
            M.stepAt = timer.secondsSinceEpoch()
            change("volume",mixer.nextLevel(s,direction,e:getFlags().shift),nil,s)
        end
        if not visible then
            local current = state()
            local text = current.muted and "静音" or (math.floor(current.level + 0.5) .. "%")
            menu:setTitle(text)
            if keyTimer then keyTimer:stop() end
            keyTimer = timer.doAfter(1.2,function() if menu then menu:setTitle("") end end)
        end
    end
    return true
end):start()
local power=hs.caffeinate.watcher
M.power=power.new(function(kind)
    if kind==power.systemWillSleep then sleeping=true; stopPulse(); M.hide()
    elseif kind==power.systemDidWake then
        if wakeTimer then wakeTimer:stop() end
        wakeTimer=timer.doAfter(3,function()
            sleeping=false
            refreshGroup(false); refreshPalette(); pulse(); render()
        end)
    end
end):start()
M.tick=timer.doEvery(5,function()
    if sleeping then return end
    if hs.fs.attributes(accessibilityPrefs, "modification") ~= accessibilityMtime then refreshPalette() end
    -- Audio MIDI Setup edits and some Bluetooth reconnects don't emit a device event.
    if hs.fs.attributes(plist, "modification") ~= plistMtime or timer.secondsSinceEpoch() - lastScan >= 30 then
        refreshGroup(false)
    end
    pulse(); render()
end)
hs.shutdownCallback=shutdown
pulse(); render()
preloadView()
log("INFO","started members=" .. #members)
return M
