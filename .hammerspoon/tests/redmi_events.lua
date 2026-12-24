-- lua tests/redmi_events.lua; no Hammerspoon, filesystem state or ADB connection required.
local path = (arg[0]:match('^(.*)/') or '.') .. '/../redmi_wake.lua'
local endpoint = '192.0.2.1:5555'
local id = '00000000-0000-0000-0000-000000000000:5000'
local search = 'searching android.os.Binder@af:123'
local now, screen, idle, observe = 100, 'lit', 0
local jobs, timers, periods = {}, {}, {}
local function timer(delay, fn)
    local t = {delay=delay, fn=fn, active=true}
    function t:stop() self.active=false end
    timers[#timers+1] = t
    return t
end
local function tick(delay)
    for _,t in ipairs(timers) do
        if t.active and t.delay == delay then
            now = now + delay
            t:stop(); t.fn(); return
        end
    end
    error('missing timer '..delay)
end
local function task(bin, callback, args)
    local t = {args=args, done=callback}
    function t:environment() return {} end
    function t:setEnvironment() return true end
    function t:isRunning() return self.active end
    function t:terminate() self.active=false end
    function t:start()
        self.active=true
        if bin:match('/adb$') then jobs[#jobs+1]=self end
        return true
    end
    return t
end
local function take(needle)
    local t = table.remove(jobs,1)
    assert(t and t.active, 'expected '..needle)
    local cmd = table.concat(t.args, ' ')
    assert(cmd:find(endpoint,1,true) and cmd:find(needle,1,true), 'unexpected command, expected '..needle)
    return t
end
local function done(needle, reply, code)
    local t=take(needle)
    t.active=false; t.done(code or 0, reply, '')
end
local events={screensDidSleep=1,screensDidWake=2,systemWillSleep=3,systemDidWake=4}
function events.new(fn)
    observe=fn
    return {start=function() end,stop=function() observe=nil end}
end
local fs = {open=function(name)
    local value = name:match('adb%-host$') and '192.0.2.1' or name:match('adb%-device.sha256$') and ('a'):rep(64)
    if value then return {read=function() return value end,close=function() end} end
end}
local yes=function() return true end
local env=setmetatable({io=fs,adbServer={env=function(e) return e end,ensure=yes,ready=yes,running=yes},hs={
    printf=function() end, caffeinate={watcher=events}, task={new=task},
    timer={secondsSinceEpoch=function() return now end,doAfter=timer,
        doEvery=function(d,f) periods[d]=f; return timer(d,f) end},
    host={idleTime=function() return idle end}, osascript={javascript=function() return true,screen end}
}}, {__index=_G})
env._G=env
local m=assert(loadfile(path,'t',env))()
assert(m.status().wakeEnabled)
done('connect','connected to '..endpoint)
local function off()
    screen='dark'; observe(1); tick(6)
end
local function on()
    screen='lit'; observe(2)
end
local function hid()
    now=now+7; idle=7; periods[0.5](); idle=0; periods[0.5]()
end
local function ready()
    tick(0.35); done('logcat','stable'); assert(m.status().lastVideo=='stable')
end
-- Overnight wake, transient disconnect, late HDMI 2 search, verified route back to Mac.
off(); done('power 13','asleep '..id); now=now+43200; on()
done(id,'device offline',1); tick(0); done('connect','already connected to '..endpoint)
done(id,'woke 123'); tick(0.35); done('since=123','other_video')
now=now+15; tick(0.4); done('logcat',search); tick(0.9)
done('am start','requested 140'); tick(0.4); done('since=140','stable')
assert(m.status().lastWake=='woke' and m.status().lastVideo=='stable')
-- Even with stale HID idle time, no immediate return to sleep after wake.
idle=100
for i=1,3 do
    now=now+12; periods[12](); local t=take('want_source=24')
    assert(not t.args[4]:find('service call',1,true)); t.done(0,search,'')
end
-- A Mac sleep during route confirmation cancels it, and the next wake waits for in-flight sleep.
hid(); done('power 12','woke 150'); tick(0.35); done('logcat',search)
off(); on(); assert(#jobs==1); done('power 13','asleep '..id); done(id,'woke 155'); ready()
for _,t in ipairs(timers) do assert(not (t.active and t.delay==0.9)) end
-- A live Switch is not a reason to sleep or switch. An ambiguous wake timeout is safely rechecked.
off(); done('power 13','hdmi_two'); on(); local stale=take('power 12'); tick(2.5)
assert(not stale.active); stale.done(0,'woke 120',''); tick(0)
done('connect','connected to '..endpoint); done('power 12','awake'); tick(0.35); done('logcat','other_video')
now=now+24; tick(0.4); done('logcat','other_video'); assert(m.status().lastVideo=='other_video')
-- With Mac already lit, HID alone may wake a manually dark panel. Unknown signals are not success.
hid(); done('power 12','woke 190'); tick(0.35); done('logcat','mac_selected')
for _,d in ipairs({0.4,0.4,0.4,2}) do tick(d); done('logcat','mac_selected') end
assert(m.status().lastVideo=='mac_selected')
-- A failed ADB connection gets another chance while the Mac is still lit.
off(); done('power 13','asleep '..id); on(); done(id,'device offline',1)
now=now+14; tick(0); assert(m.status().lastWake=='expired'); periods[12](); done(id,'woke 220'); ready()
assert(#jobs==0); m.stop(); assert(not observe and not m.status().wakeEnabled)
for _,t in ipairs(timers) do assert(not t.active, 'timer not cancelled '..t.delay) end
io.write('Redmi wake event replay passed\n')
