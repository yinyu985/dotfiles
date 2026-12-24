if hs.hotkey and hs.hotkey.setLogLevel then
    pcall(hs.hotkey.setLogLevel, "warning")
end

require("ocr.apple")
require("ocr.remote")
require("process_monitor")
require("agent_done")

-- 全机唯一的 ADB 服务端。由 Hammerspoon 持有本地网络权限，其它进程只连它的套接字。
adbServer = require("adb_server")
hs.shutdownCallback = function()
    adbServer.stop()
end

if hs.host.localizedName() == "yy的Mac mini" then
    -- 音量由桌面音响接管，红米只做电源和输入源联动。
    redmiWake = require("redmi_wake")
    if hs.fs.attributes(os.getenv("HOME") .. "/Library/Application Support/Redmi27U/hdmi/bridge") then
        hideRedmiAudio = require("hide_redmi_audio")
    end
    desktopAudio = require("desktop_audio")
else
    if _G.redmiVolume then _G.redmiVolume.stop() end
    if _G.redmiWake then _G.redmiWake.stop() end
end

wetype = require("wetype")
