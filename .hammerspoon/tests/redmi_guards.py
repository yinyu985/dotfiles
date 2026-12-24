"""Run the actual 109 firmware command strings against fake Android services. No ADB."""
from pathlib import Path
import subprocess

source = (Path(__file__).resolve().parents[1] / 'redmi_wake.lua').read_text()
program = source[source.index('local function panelCommands'):source.index('local function installWake')]
commands = subprocess.check_output(['lua', '-'], text=True, input='local CHECK_BUILD=""\n' + program + r'''
local wake,sleep,probe,hdmi,dark,video=panelCommands('test')
local k='android.os.Binder@abc:15'
for _,cmd in ipairs({wake(),wake('id:30'),sleep,probe,hdmi(),hdmi(k),dark,video('101'),hdmi(k,2),hdmi(k,1)}) do
    io.write(cmd,'\0')
end
''').split('\0')
wake, paired, sleep, probe, sample, confirm, dark, video, switch, retune, _ = commands
for cmd in commands:
    subprocess.run(['/bin/sh', '-n'], input=cmd, text=True, check=True)
    assert all(x not in cmd for x in ['keyevent', 'force-stop', 'settings put', 'i32 9 '])

# Action stubs exit with unique nonzero statuses. A stub must not return to a command that polls power.
mock = r'''
getprop() { case "$1" in persist.sys.system_str) echo "$str";; *) echo test;; esac; }
sha256sum() { echo "$pin -"; }
cat() { echo id; }
settings() {
    case "$3" in
        current_source_for_tvplayer) echo "$source";;
        mitv.tvplayer.hdmi.last.source) echo "$last";;
        mitv_power_state) echo "$mode";;
        power_picture_off) echo "$picture";;
    esac
}
dumpsys() {
    case "$1 $2" in
        'tv_input ')
            if [ "$hw" = none ]; then echo ' mainSessionToken: null'; return; fi
            [ "$hw" != fail ] || return 1
            if [ "$flip" = 1 ] && [ -n "$last_wake" ]; then hw=HW5; fi
            echo " inputId: com.mediatek.tvinput/.hdmi.HDMIInputService/$hw"
            if [ "$multi" = 1 ]; then echo ' inputId: other'; fi
            echo " sessionToken: android.os.Binder@$token_id"
            echo " mainSessionToken: android.os.Binder@$main_id";;
        'activity activities') echo " topResumedActivity=ActivityRecord{abc u0 $app t4}";;
        'activity com.xiaomi.mitv.tvplayer/.ExternalSourceActivity')
            if [ "$recover" = 1 ] && [ -n "$last_wake" ]; then view=G; fi
            echo " com.xiaomi.mitv.tvplayer.widget.views.SearchingView{abc $view.E..... ... app:id/source_tv_searching}";;
        'window ') echo " mCurrentFocus=Window{abc u0 com.xiaomi.mitv.tvplayer/com.xiaomi.mitv.tvplayer.$focus}";;
        'display ') echo " mScreenState=$panel";;
        'power ')
            echo " mWakefulness=$power_state"
            echo " mLastWakeTime=$stamp (1000 ms ago)"
            echo " mLastSleepTime=30 (985 ms ago)"
            echo " mLastSleepReason=$reason";;
    esac
}
logcat() { case "$*" in *' -t 101.000 '*) printf '%b\n' "$lock";; esac; }
service() {
    case "$*" in
        'call power 12 i64 1015 i32 8 s16 Redmi27U:HDMI1 s16 com.android.shell') exit 71;;
        'call power 13 i64 1015 i32 6 i32 0') exit 72;;
        *) exit 99;;
    esac
}
am() {
    [ "$*" = 'start -a com.xiaomi.mitv.tvplayer.EXTSRC_PLAY -n com.xiaomi.mitv.tvplayer/.ExternalSourceActivity --ei input 23 -f 0x30000000' ] || exit 98
    exit 73
}
pin=test str=0 hw=HW5 source=23 last=23 view=G panel=ON picture=1 mode=usermode power_state=Awake
reason=sleep_button stamp=15 token_id=abc main_id=abc focus=ExternalSourceActivity
app=com.xiaomi.mitv.tvplayer/.ExternalSourceActivity lock='onSourceSignalStable 23, true'
'''
count = 0

def check(cmd, state, expected):
    global count
    run = subprocess.run(['/bin/sh', '-c', mock + state + '\n' + cmd], text=True, capture_output=True)
    actual = {71: 'wake', 72: 'sleep', 73: 'route', 65: 'wrong_pin', 0: run.stdout.strip()}.get(run.returncode)
    assert actual == expected, (state, expected, actual, run.returncode, run.stderr)
    count += 1

second = 'hw=HW6 source=24 last=24 '
asleep = 'hw=none power_state=Asleep '
for cmd in commands[:-1]:
    check(cmd, 'pin=wrong', 'wrong_pin')
for cmd in [paired, wake]:
    check(cmd, '', 'awake')
    check(cmd, asleep, 'wake')
    check(cmd, asleep + 'str=1', 'standby')
    check(cmd, asleep + 'mode=strmode', 'other_mode')
    check(cmd, asleep + 'mode=xiaoai_mode reason=force_suspend', 'wake')
    check(cmd, asleep + 'mode=xiaoai_mode source=24 last=24', 'wake')
    check(cmd, asleep + 'mode=xiaoai_mode source=24', 'other_input')
check(wake, asleep + 'reason=force_suspend', 'other_mode')
check(wake, asleep + 'source=24', 'other_input')
check(paired, asleep + 'reason=other', 'sleep_changed')
check(dark, '', 'sleep')
check(dark, second, 'hdmi_two')
check(sleep, '', 'video')
check(sleep, 'view=V', 'sleep')
check(probe, 'view=V', 'searching')
check(sample, second + 'view=V', 'searching android.os.Binder@abc:15')
for cmd, base, action in [(confirm, second, 'sleep'), (switch, second, 'route'), (retune, '', 'route')]:
    for state, result in [('', action), ('recover=1', 'video'), ('view=G', 'video'), ('view=X', 'view_unknown'),
                          ('hw=fail', 'tv_unknown'), ('multi=1', 'tv_unknown'), ('main_id=fff', 'switching'),
                          ('main_id=fff token_id=fff', 'switching'), ('stamp=16', 'switching'), ('focus=Menu', 'other_focus'),
                          ('app=other', 'other_app'), ('mode=strmode', 'other_mode'), ('power_state=Asleep', 'not_awake')]:
        check(cmd, base + 'view=V ' + state, result)
check(switch, second + 'view=V flip=1', 'hdmi_one')
check(switch, 'view=V', 'hdmi_one')
check(video, '', 'stable')
check(video, 'lock=', 'mac_selected')
check(video, "lock='onSourceSignalStable 23, true\\nonSourceSignalStable 23, false'", 'mac_selected')
check(video, 'picture=0', 'panel_dark')
check(video, 'panel=OFF', 'panel_dark')
check(video, 'view=V', 'mac_search android.os.Binder@abc:15')
check(video, second, 'other_video')
check(video, second + 'view=V', 'searching android.os.Binder@abc:15')
print(f'{count} Android guard checks passed')
