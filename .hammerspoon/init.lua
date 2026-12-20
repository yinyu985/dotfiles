if hs.hotkey and hs.hotkey.setLogLevel then
    pcall(hs.hotkey.setLogLevel, "warning")
end

require("ocr.apple")
require("ocr.remote")
require("process_monitor")
require("agent_done")

if hs.host.localizedName() == "yy的Mac mini" then
    require("mi_dial")
    if hs.fs.attributes(os.getenv("HOME") .. "/Library/Application Support/Redmi27U/hdmi/bridge") then
        hdmiAudio = require("hdmi_audio")
    end
    desktopAudio = require("desktop_audio")
elseif _G.miDial then
    _G.miDial.stop()
end
