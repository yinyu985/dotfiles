local function log(level, message)
    print(string.format("-- [agent_done] %-5s %s", level, message))
end

local sound = hs.sound.getByName("Glass")
local last = 0

local highlightColor = { list = "System", name = "selectedTextBackgroundColor" }
local active

local function clear(batch)
    if active ~= batch then return end
    for i, overlay in pairs(batch.overlays) do
        pcall(overlay.hide, overlay)
        if pcall(overlay.delete, overlay) then
            batch.overlays[i] = nil
        else
            log("WARN", "delete failed screen=" .. i)
        end
    end
    if next(batch.overlays) then return end
    active = nil
    if batch.timer then batch.timer:stop() end
    if batch.backup then batch.backup:stop() end
end

local function show(batch)
    local color = hs.drawing.color.asRGB(highlightColor)
    color.alpha = 1
    for _, screen in ipairs(hs.screen.allScreens()) do
        local overlay = hs.canvas.new(screen:fullFrame())
        table.insert(batch.overlays, overlay)
        overlay[1] = {
            type = "rectangle", action = "fill",
            fillColor = color,
        }
        overlay:level("overlay"):behavior({"canJoinAllSpaces", "fullScreenAuxiliary"})
        overlay:clickActivating(false)
    end

    -- Hammerspoon stops timers on garbage collection. Keep both until cleanup.
    batch.backup = hs.timer.doAfter(0.5, function()
        if active ~= batch then return end
        log("WARN", "retrying overlay cleanup")
        clear(batch)
    end)
    batch.timer = hs.timer.doAfter(0.12, function() clear(batch) end)
    for _, overlay in ipairs(batch.overlays) do overlay:show() end
end

local function flash(source)
    local now = hs.timer.absoluteTime()
    if now - last < 1000000000 then return end
    last = now
    if active then clear(active) end
    if sound then sound:play() else hs.sound.beep() end
    if active then return end
    local batch = { overlays = {} }
    active = batch
    local ok, err = pcall(show, batch)
    if not ok then
        clear(batch)
        log("ERROR", "flash failed error=" .. tostring(err):gsub("%s+", " "):sub(1, 55))
        return
    end
    log("INFO", "done source=" .. source)
end

local server = hs.httpserver.new(false, false)
server:setInterface("127.0.0.1"):setPort(18763)
server:setCallback(function(method, path, headers)
    local source = path:match("^/done/(%a+)$")
    if method ~= "POST" or (source ~= "codex" and source ~= "pi") then
        return "", 404, {}
    end
    for key, value in pairs(headers) do
        if key:lower() == "x-agent-done" and value == "1" then
            flash(source)
            return "ok", 200, {}
        end
    end
    return "", 403, {}
end)
server:start()
return server
