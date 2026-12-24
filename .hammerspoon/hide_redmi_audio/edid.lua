-- Binary EDID in, same video capabilities without CTA audio out.
local function sum(s)
    local n = 0
    for i = 1, #s do n = (n + s:byte(i)) % 256 end
    return n
end

local function strip(block)
    if block:byte(1) ~= 2 then return block end
    local endOffset = block:byte(3)
    assert(endOffset >= 4 and endOffset <= 127, "bad CTA offset")
    local keep, pos = {}, 5
    while pos <= endOffset do
        local h = block:byte(pos)
        local last = pos + (h & 31)
        assert(last <= endOffset, "truncated CTA data")
        local tag = h >> 5
        local ext = tag == 7 and last > pos and block:byte(pos + 1) or 0
        if tag ~= 1 and tag ~= 4 and not (ext >= 0x11 and ext <= 0x14) then
            keep[#keep + 1] = block:sub(pos, last)
        end
        pos = last + 1
    end
    local data = table.concat(keep)
    local body = block:sub(1, 2) .. string.char(4 + #data, block:byte(4) & 0xbf)
        .. data .. block:sub(endOffset + 1, 127)
    return body .. string.rep("\0", 127 - #body) .. string.char((-sum(body)) % 256)
end

return function(raw)
    assert(#raw >= 128 and raw:sub(1, 8) == "\0" .. ("\xff"):rep(6) .. "\0", "bad EDID")
    local count = raw:byte(127)
    -- HDMI Forum EEODB in the first CTA can supersede the base extension count.
    if count == 1 and #raw >= 256 and raw:byte(129) == 2 and raw:byte(130) >= 3
        and raw:byte(131) >= 7 and raw:sub(133, 134) == "\xe2\x78" then
        count = raw:byte(135)
        assert(count > 0, "bad EEODB")
    end
    assert(#raw == (count + 1) * 128, "incomplete EDID")
    local blocks = {}
    for i = 0, count do
        local b = raw:sub(i * 128 + 1, i * 128 + 128)
        assert(sum(b) == 0, "invalid checksum")
        blocks[i + 1] = i == 0 and b or strip(b)
    end
    return table.concat(blocks)
end
