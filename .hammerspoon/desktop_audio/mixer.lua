-- Use calibrated levels for a matched pair, proportional mixing for other outputs.
local M = {}
local weights, unmute, previous = {}, {}, {}
local function clamp(n) return math.max(0, math.min(100, n)) end

-- Each entry is {master, wired, Bluetooth}. Use measured pairs rather than
-- interpolating across hardware gain steps that occur at different positions.
local lastPosition
local function readPair(s, profile)
    if not profile or #s.rows ~= 2 then return end
    local rows = {}
    for _, row in ipairs(s.rows) do
        if row.value == nil then return end
        rows[row.device:uid()] = row.value
    end
    local a, b = rows[profile.speaker], rows[profile.peer]
    if not a or not b then return end
    local pos, score = 1, math.huge
    for i, pair in ipairs(profile.levels) do
        local distance = (a-pair[2])^2 + (b-pair[3])^2
        if distance < score then pos, score = i, distance end
    end
    -- Preserve the master during individual trim edits and hardware readback lag.
    if lastPosition and score > 2 then pos = lastPosition end
    if score <= 2 then lastPosition = pos end
    s.profile, s.position, s.level = profile, pos, profile.levels[pos][1]
end

function M.nextLevel(s, direction, fine)
    if s.profile then
        local levels = s.profile.levels
        return levels[math.max(1,math.min(#levels,s.position+direction))][1]
    end
    return clamp(s.level + direction*(fine and 1 or 4))
end

local function pairedVolume(s, target)
    local pos = 1
    for i, level in ipairs(s.profile.levels) do
        if target > (s.profile.levels[pos][1]+level[1])/2 then pos = i end
    end
    if target > 0 then pos = math.max(2,pos) end
    local pair = s.profile.levels[pos]
    local ok = true
    for _, row in ipairs(s.rows) do
        local d = row.device
        local v = pair[d:uid() == s.profile.speaker and 2 or 3]
        if not d:setOutputVolume(v) then
            ok = false
        elseif v > 0 and row.muted and s.muted and not unmute[d:uid()] then
            if not d:setOutputMuted(false) then ok = false end
        end
    end
    lastPosition = ok and pos or nil
    return ok
end

function M.read(devices, profile)
    local state = { level = 0, rows = {}, muted = true, mutable = false, writable = false }
    for _, d in ipairs(devices) do
        local v, m = d:outputVolume(), d:outputMuted()
        if v then
            state.level = math.max(state.level, v)
            state.writable = true
        end
        if m ~= nil then state.mutable = true end
        if not m then state.muted = false end
        state.rows[#state.rows + 1] = { value = v, muted = m, device = d }
    end
    if not state.mutable then state.muted = false end
    readPair(state, profile)
    return state
end

function M.volume(state, target, single)
    if state.profile and not single then return pairedVolume(state, target) end
    if state.profile and single then lastPosition = state.position end
    local failures = 0
    -- Avoid accumulating the hardware's rounding error on every slider tick.
    local changed = single ~= nil
    for _, row in ipairs(state.rows) do
        local old = previous[row.device:uid()]
        if row.value and (not old or math.abs(row.value - old) > 1) then changed = true end
    end
    previous = {}
    for _, row in ipairs(state.rows) do
        local d, v = row.device, row.value
        if v and (not single or single == d:uid()) then
            local ratio = 1
            if not single then
                if changed and state.level > 0.01 then weights[d:uid()] = v / state.level end
                ratio = weights[d:uid()] or 1
            end
            local nextValue = clamp(target) * ratio
            if not single then previous[d:uid()] = nextValue end
            if not d:setOutputVolume(nextValue) then
                failures = failures + 1
            elseif nextValue > 0 and row.muted and (single or (state.muted and not unmute[d:uid()])) then
                if not d:setOutputMuted(false) then failures = failures + 1 end
            end
        end
    end
    return failures == 0
end

function M.mute(state, single)
    local failures = 0
    local remembered = false
    for _, r in ipairs(state.rows) do
        if unmute[r.device:uid()] == false then remembered = true end
    end
    if not single and not state.muted then unmute = {} end
    for _, r in ipairs(state.rows) do
        local d, uid = r.device, r.device:uid()
        if r.muted ~= nil and (not single or uid == single) then
            local desired
            if single then
                desired = not r.muted
                unmute[uid] = nil
            elseif not state.muted then
                unmute[uid] = r.muted
                desired = true
            else
                desired = remembered and unmute[uid] == true
            end
            if desired ~= r.muted and not d:setOutputMuted(desired) then failures = failures + 1 end
        end
    end
    if state.muted and not single then unmute = {} end
    return failures == 0
end
return M
