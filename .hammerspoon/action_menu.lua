local appleOCR = require("ocr.apple")
local event = hs.eventtap.event
local masks = event.rawFlagMasks
local rightControl = masks.control | masks.deviceRightControl

-- Use the same physical modifier transitions as GestureKeys, including key releases.
local function modifier(key, down, flags)
    event.newKeyEvent(key, down):setType(event.types.flagsChanged):rawFlags(flags):post()
end

local function voiceInput()
    -- WeType listens for the physical modifier sequence at the HID event tap.
    local ok = hs.osascript.javascript([[
        ObjC.import("CoreGraphics")
        ObjC.import("Foundation")
        const source = $.CGEventSourceCreate($.kCGEventSourceStatePrivate)
        const leftOption = $.kCGEventFlagMaskAlternate | 0x20
        const leftCommand = $.kCGEventFlagMaskCommand | 0x08
        function modifier(code, down, flags) {
            const ev = $.CGEventCreateKeyboardEvent(source, code, down)
            $.CGEventSetType(ev, $.kCGEventFlagsChanged)
            $.CGEventSetFlags(ev, flags)
            $.CGEventPost($.kCGHIDEventTap, ev)
        }
        modifier(58, true, leftOption)
        $.NSThread.sleepForTimeInterval(0.038)
        modifier(55, true, leftOption | leftCommand)
        $.NSThread.sleepForTimeInterval(0.038)
        modifier(55, false, leftOption)
        $.NSThread.sleepForTimeInterval(0.038)
        modifier(58, false, 0)
    ]])
    if not ok then hs.alert.show("微信语音快捷键发送失败") end
end

local function screenshot()
    modifier(62, true, rightControl)
    hs.timer.usleep(38000)
    event.newKeyEvent("q", true):rawFlags(rightControl):post()
    hs.timer.usleep(38000)
    event.newKeyEvent("q", false):rawFlags(rightControl):post()
    hs.timer.usleep(38000)
    modifier(62, false, 0)
end

local function action(title, callback)
    return {title = title, fn = function()
        -- Let the menu dismiss before sending input or entering region selection.
        hs.timer.doAfter(0.15, callback)
    end}
end

local menu = hs.menubar.new(true, "remote_action_menu")
if not menu then
    hs.alert.show("无法创建常用操作菜单")
    return
end

menu:setTitle("⌘")
menu:setTooltip("常用操作")
menu:setMenu({
    action("微信语音输入", voiceInput),
    action("截图", screenshot),
    action("框选 OCR", appleOCR.captureSelectionAndRecognize),
    {title = "-"},
    action("关闭当前标签页（⌘W）", function() hs.eventtap.keyStroke({"cmd"}, "w") end),
    action("复制", function() hs.eventtap.keyStroke({"cmd"}, "c") end),
    action("粘贴", function() hs.eventtap.keyStroke({"cmd"}, "v") end),
})

return menu
