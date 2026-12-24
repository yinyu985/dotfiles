-- Rebuild reading order from Apple Vision's normalized bounding boxes.
-- Reflow prose only after isolating tables and summaries.
local M = {}

local function median(values)
    if #values == 0 then return 0 end
    table.sort(values)
    local middle = math.floor((#values + 1) / 2)
    if #values % 2 == 1 then return values[middle] end
    return (values[middle] + values[middle + 1]) / 2
end

local function finiteNumber(value)
    local number = tonumber(value)
    if number and number == number and number ~= math.huge and number ~= -math.huge then
        return number
    end
end

local function textMetrics(text)
    if utf8 and utf8.codes then
        local ok, count, first, last = pcall(function()
            local length, head, tail = 0, nil, nil
            for _, codepoint in utf8.codes(text) do
                length = length + 1
                head, tail = head or codepoint, codepoint
            end
            return length, head, tail
        end)
        if ok then return count, first, last end
    end
    return #text, text:byte(1), text:byte(-1)
end

local function numericText(text)
    return text:gsub("[ \t,]", ""):gsub("−", "-"):gsub("％", "%%")
        :gsub("[%$]", ""):gsub("€", ""):gsub("¥", ""):gsub("£", "")
end

local function singleNumber(text)
    local normalized = numericText(text):gsub("^%((.*)%)$", "-%1")
    return normalized:match("^[+-]?%d+%.?%d*%%?$") or normalized:match("^[+-]?%.%d+%%?$")
end

-- Vision drops the space inside some small financial values, e.g. "1,0366.32%"
-- for "1,036 6.32%" or "-422.73-10.83%" for two adjacent cells. A single
-- number never contains a second sign, and a thousands group is exactly three
-- digits, so both cases are provably two numbers rather than one.
local function wellFormedNumber(text)
    if type(text) ~= "string" then return false end
    -- Keep the thousands separators: their grouping is the whole point here.
    local value = text:gsub("[ \t\r\n]", ""):gsub("−", "-"):gsub("％", "%%")
        :gsub("%$", ""):gsub("€", ""):gsub("¥", ""):gsub("£", "")
    if value == "" then return false end
    if value:match("^%([^%(%)]+%)$") then value = "-" .. value:sub(2, -2) end
    local rest = value:match("^[-+]?(.*)$")
    if rest:sub(-1) == "%" then rest = rest:sub(1, -2) end
    local integer = rest:match("^(%d[%d,]*)$")
    if not integer then
        local whole, fraction = rest:match("^(%d[%d,]*)%.(%d+)$")
        if not whole then
            return fraction ~= nil and whole == nil and rest:match("^%.%d+$") ~= nil
        end
        integer = whole
    end
    if integer:find(",") then
        -- Lua patterns cannot repeat a capture, so check the groups directly.
        local head, rest = integer:match("^(%d%d?%d?)(,.+)$")
        if not head then return false end
        for group in rest:gmatch(",([^,]+)") do
            if not group:match("^%d%d%d$") then return false end
        end
    end
    return true
end

local function splitNumberPair(text)
    if type(text) ~= "string" or not text:find("%%") then return nil end
    -- Only joined values need repair; a space already separates them.
    if text:find("[ \t]") then return nil end
    if wellFormedNumber(text) then return nil end
    for index = 2, #text - 1 do
        local left, right = text:sub(1, index - 1), text:sub(index)
        if wellFormedNumber(left) and wellFormedNumber(right) then
            return left, right
        end
    end
    return nil
end

-- Boundary between the two numbers, taken from Vision's character boxes. The
-- boxes are word-level for fonts this small, so this is only used to place the
-- split; the text itself never depends on the box.
local function characterBoundary(item, index)
    local characters = item.characters
    if type(characters) ~= "table" or #characters < index then return nil end
    local pieces, visible = {}, 0
    for _, character in ipairs(characters) do
        if type(character) ~= "table" or type(character.text) ~= "string" then return nil end
        pieces[#pieces + 1] = character.text
        if character.text ~= "" and not character.text:match("^[ \t\r\n]*$") then visible = visible + 1 end
    end
    if table.concat(pieces) ~= item.text or visible ~= #item.text then return nil end
    local boundary = finiteNumber(characters[index].x)
    if not boundary or characters[index].text:match("^[ \t\r\n]*$") then return nil end
    boundary = math.min(math.max(boundary, item.x), item.right)
    if boundary <= item.x or boundary >= item.right then return nil end
    return boundary
end

local function normalizedItems(items)
    local result = {}
    local keys = {}
    for key in pairs(type(items) == "table" and items or {}) do
        if type(key) == "number" and key >= 1 and key % 1 == 0 then keys[#keys + 1] = key end
    end
    table.sort(keys)
    local function append(raw, key, text, x, y, width, height)
        local length, first, last = textMetrics(text)
        result[#result + 1] = {
            sourceIndex = key,
            text = text,
            confidence = finiteNumber(raw.confidence) or 0,
            charWidth = width / math.max(length, 1),
            firstCodepoint = first,
            lastCodepoint = last,
            characters = type(raw.characters) == "table" and raw.characters or nil,
            x = x,
            y = y,
            width = width,
            height = height,
            right = x + width,
            top = y + height,
            centerX = x + width / 2,
            centerY = y + height / 2,
        }
    end
    for _, key in ipairs(keys) do
        local raw = type(items[key]) == "table" and items[key] or {}
        local text = type(raw.text) == "string" and raw.text:gsub("^%s+", ""):gsub("%s+$", "") or ""
        local x, y = finiteNumber(raw.x), finiteNumber(raw.y)
        local width, height = finiteNumber(raw.width), finiteNumber(raw.height)
        if text ~= "" and x and y and width and height and width >= 0 and height > 0 then
            local left, right = splitNumberPair(text)
            local boundary = left and characterBoundary({ text = text, x = x, right = x + width,
                characters = raw.characters }, #left)
            if left and boundary then
                -- Two values that Vision merged without a separator become two
                -- observations, so the table keeps its columns.
                append(raw, key, left, x, y, boundary - x, height)
                append(raw, key, right, boundary, y, x + width - boundary, height)
            elseif left then
                -- No reliable split point (the source has no visible gap):
                -- keep one cell and restore the missing space between values.
                append(raw, key, left .. " " .. right, x, y, width, height)
            else
                append(raw, key, text, x, y, width, height)
            end
        end
    end
    return result
end

-- Vision coordinates have their origin at bottom-left; larger Y reads first.
local function tieLess(a, b)
    if a.text ~= b.text then return a.text < b.text end
    if a.width ~= b.width then return a.width < b.width end
    if a.height ~= b.height then return a.height < b.height end
    return a.sourceIndex < b.sourceIndex
end

local function horizontalLess(a, b)
    if a.x ~= b.x then return a.x < b.x end
    if a.centerY ~= b.centerY then return a.centerY > b.centerY end
    return tieLess(a, b)
end

local function makeRows(items)
    local heights, maximumHeight = {}, 0
    for _, item in ipairs(items) do
        heights[#heights + 1] = item.height
        maximumHeight = math.max(maximumHeight, item.height)
    end
    local medianHeight = median(heights)

    table.sort(items, function(a, b)
        if a.centerY ~= b.centerY then return a.centerY > b.centerY end
        if a.x ~= b.x then return a.x < b.x end
        return tieLess(a, b)
    end)

    local rows, activeRows = {}, {}
    for _, item in ipairs(items) do
        local bestRow, bestScore, nearbyRows = nil, nil, {}
        for _, row in ipairs(activeRows) do
            local centerDelta = math.abs(item.centerY - row.centerY)
            -- Centers arrive top-to-bottom. Beyond this bound, no later item
            -- can join the row, even at the largest observed text height.
            if centerDelta <= maximumHeight * 0.72 then
                nearbyRows[#nearbyRows + 1] = row
                local overlap = math.max(0, math.min(item.top, row.top) - math.max(item.y, row.bottom))
                local overlapRatio = overlap / math.max(0.000001, math.min(item.height, row.height))
                -- A large title must not widen the tolerance for small body text.
                local closeCenters = centerDelta <= math.min(item.height, row.height) * 0.55
                local sameLine = closeCenters or (overlapRatio >= 0.35
                    and centerDelta <= math.max(item.height, row.height) * 0.72)
                if sameLine then
                    local score = overlapRatio - centerDelta
                    if not bestScore or score > bestScore then
                        bestRow, bestScore = row, score
                    end
                end
            end
        end
        activeRows = nearbyRows

        if not bestRow then
            local row = {
                items = { item },
                centerY = item.centerY,
                centers = { item.centerY },
                heights = { item.height },
                bottom = item.y,
                top = item.top,
                height = item.height,
            }
            rows[#rows + 1] = row
            activeRows[#activeRows + 1] = row
        else
            bestRow.items[#bestRow.items + 1] = item
            bestRow.centers[#bestRow.centers + 1] = item.centerY
            bestRow.heights[#bestRow.heights + 1] = item.height
            -- Representative bounds prevent a growing union box from swallowing
            -- the next line after a slightly offset fragment joins this one.
            bestRow.centerY = median(bestRow.centers)
            bestRow.height = median(bestRow.heights)
            bestRow.bottom = bestRow.centerY - bestRow.height / 2
            bestRow.top = bestRow.centerY + bestRow.height / 2
        end
    end

    table.sort(rows, function(a, b)
        if a.centerY ~= b.centerY then return a.centerY > b.centerY end
        return horizontalLess(a.items[1], b.items[1])
    end)
    for _, row in ipairs(rows) do
        table.sort(row.items, function(a, b)
            if a.x ~= b.x then return a.x < b.x end
            if a.centerY ~= b.centerY then return a.centerY > b.centerY end
            return tieLess(a, b)
        end)
    end
    return rows, medianHeight
end

local function boundariesFor(row)
    local boundaries = {}
    for i = 1, #row.items - 1 do
        local left, right = row.items[i], row.items[i + 1]
        -- A center midpoint can cut through a wide header and shift right-aligned
        -- values into the next column. Prefer the actual gap between headers.
        boundaries[i] = left.right <= right.x and (left.right + right.x) / 2
            or (left.centerX + right.centerX) / 2
    end
    return boundaries
end

local function columnFor(item, boundaries)
    for i, boundary in ipairs(boundaries) do
        if item.centerX < boundary then return i end
    end
    return #boundaries + 1
end

local function isCJK(codepoint)
    if not codepoint then return false end
    return (codepoint >= 0x3400 and codepoint <= 0x9FFF)
        or (codepoint >= 0xF900 and codepoint <= 0xFAFF)
        or (codepoint >= 0x20000 and codepoint <= 0x323AF)
        or (codepoint >= 0x3040 and codepoint <= 0x30FF)
end

local openingPunctuation = {
    [0x28] = true, [0x5B] = true, [0x7B] = true, -- ([{
    [0x2018] = true, [0x201C] = true, [0x3008] = true, [0x300A] = true,
    [0x300C] = true, [0x300E] = true, [0x3010] = true, [0xFF08] = true,
}
local closingPunctuation = {
    [0x29] = true, [0x5D] = true, [0x7D] = true, -- )]}
    [0x2C] = true, [0x2E] = true, [0x3A] = true, [0x3B] = true,
    [0x21] = true, [0x3F] = true, [0x25] = true,
    [0x2019] = true, [0x201D] = true, [0x3001] = true, [0x3002] = true,
    [0x3009] = true, [0x300B] = true, [0x300D] = true, [0x300F] = true,
    [0x3011] = true, [0xFF09] = true, [0xFF0C] = true, [0xFF0E] = true,
    [0xFF1A] = true, [0xFF1B] = true, [0xFF01] = true, [0xFF1F] = true,
}

local function isCJKBoundary(codepoint)
    return isCJK(codepoint) or (codepoint and codepoint >= 0x2000
        and (openingPunctuation[codepoint] or closingPunctuation[codepoint]))
end

local function adjacentSeparator(left, right)
    local gap = right.x - left.right
    local tightGap = math.max((left.charWidth + right.charWidth) * 0.4,
        math.min(left.height, right.height) * 0.5)
    if gap <= tightGap and (openingPunctuation[left.lastCodepoint]
        or closingPunctuation[right.firstCodepoint]
        or (isCJKBoundary(left.lastCodepoint) and isCJKBoundary(right.firstCodepoint))) then
        return ""
    end
    return " "
end

local function characterUnits(item, mode)
    local tokens, word, wordCount = {}, nil, 0
    for _, character in ipairs(item.characters) do
        if type(character) ~= "table" or type(character.text) ~= "string" then return nil end
        if character.text:match("^%s+$") then
            tokens[#tokens + 1], word = character, nil
        elseif character.text ~= "" then
            local x, y = finiteNumber(character.x), finiteNumber(character.y)
            local width, height = finiteNumber(character.width), finiteNumber(character.height)
            if not x or not y or not width or not height or width <= 0 or height <= 0 then return nil end
            if not word then
                word = { text = character.text, x = x, y = y, width = width, height = height }
                tokens[#tokens + 1], wordCount = word, wordCount + 1
            else
                local right, top = math.max(word.x + word.width, x + width), math.max(word.y + word.height, y + height)
                word.x, word.y = math.min(word.x, x), math.min(word.y, y)
                word.width, word.height = right - word.x, top - word.y
                word.text = word.text .. character.text
            end
        end
    end
    -- Whitespace separates whole words more reliably than the left/right edges
    -- of a differently aligned header. Keep unspaced header words intact.
    if wordCount > 1 then return tokens end
    if mode == "header" then return nil end
    -- Accurate Vision exposes word boxes, not reliable individual glyph boxes.
    -- Without explicit whitespace there is no safe internal split point.
    return nil
end

local function splitAcrossColumns(item, boundaries, mode)
    if not item.characters or columnFor({ centerX = item.x }, boundaries)
        == columnFor({ centerX = item.right }, boundaries) then return { item } end

    local units = characterUnits(item, mode)
    if not units then return { item } end
    local groups, current, whitespace, original = {}, nil, "", {}
    for _, character in ipairs(units) do
        if type(character) ~= "table" or type(character.text) ~= "string" then return { item } end
        local text = character.text
        original[#original + 1] = text
        if text:match("^%s+$") then
            whitespace = whitespace .. text
        elseif text ~= "" then
            local x, y = finiteNumber(character.x), finiteNumber(character.y)
            local width, height = finiteNumber(character.width), finiteNumber(character.height)
            if not x or not y or not width or not height or width <= 0 or height <= 0 then
                return { item }
            end
            local column = columnFor({ centerX = x + width / 2 }, boundaries)
            if current and column < current.column then return { item } end
            if not current or current.column ~= column then
                current = { text = text, x = x, y = y, right = x + width,
                    top = y + height, column = column, confidence = item.confidence }
                groups[#groups + 1] = current
            else
                current.text = current.text .. whitespace .. text
                current.x, current.y = math.min(current.x, x), math.min(current.y, y)
                current.right, current.top = math.max(current.right, x + width), math.max(current.top, y + height)
            end
            whitespace = ""
        end
    end
    -- If the helper could not supply every character, retain the original text.
    local reconstructed = table.concat(original):gsub("^%s+", ""):gsub("%s+$", "")
    if reconstructed ~= item.text or #groups <= 1 then return { item } end
    local originalColumn = columnFor(item, boundaries)
    local leadingLabel = groups[1].column == 1
    for index = 2, #groups do
        if not singleNumber(groups[index].text) then leadingLabel = false end
    end
    for _, group in ipairs(groups) do
        -- A natural-language sentence can legitimately extend across a learned
        -- boundary into an empty neighboring cell. Accept only complete numbers
        -- or a leading first-column label followed entirely by complete numbers.
        if mode == "body" and group.column ~= originalColumn
            and not singleNumber(group.text)
            and not (leadingLabel and group == groups[1]) then return { item } end
        group.width, group.height = group.right - group.x, group.top - group.y
    end
    return normalizedItems(groups)
end

local function cellText(items)
    if #items == 0 then return "" end
    if #items == 1 then return items[1].text end
    table.sort(items, function(a, b)
        if a.centerY ~= b.centerY then return a.centerY > b.centerY end
        return horizontalLess(a, b)
    end)
    local lines, line = {}, nil
    for _, item in ipairs(items) do
        if not line or line.centerY - item.centerY > math.min(line.height, item.height) * 0.45 then
            line = { items = {}, centerY = item.centerY, height = item.height }
            lines[#lines + 1] = line
        end
        line.items[#line.items + 1] = item
    end
    local parts, previous
    parts = {}
    for _, textLine in ipairs(lines) do
        table.sort(textLine.items, horizontalLess)
        for index, item in ipairs(textLine.items) do
            if previous then
                parts[#parts + 1] = index == 1 and
                    (isCJKBoundary(previous.lastCodepoint) and isCJKBoundary(item.firstCodepoint) and "" or " ")
                    or adjacentSeparator(previous, item)
            end
            parts[#parts + 1], previous = item.text, item
        end
    end
    return table.concat(parts)
end

-- Scoring candidate tables only needs counts. Build cell strings once, after
-- the boundaries have been chosen.
local function occupancy(row, boundaries)
    local counts, occupied = {}, 0
    for _, item in ipairs(row.items) do
        local column = columnFor(item, boundaries)
        if not counts[column] then occupied = occupied + 1 end
        counts[column] = (counts[column] or 0) + 1
    end
    return counts, occupied, #row.items - occupied
end

local function mappedRow(row, boundaries, columnCount, splitCharacters)
    local cells, contents = {}, {}
    local originalOccupancy = splitCharacters == "body" and occupancy(row, boundaries)
    for i = 1, columnCount do contents[i] = {} end
    for _, item in ipairs(row.items) do
        local fragments = splitAcrossColumns(item, boundaries, splitCharacters)
        if splitCharacters == "body" and #fragments > 1 then
            local originalColumn = columnFor(item, boundaries)
            for _, fragment in ipairs(fragments) do
                local column = columnFor(fragment, boundaries)
                if (originalOccupancy[column] or 0) > (column == originalColumn and 1 or 0) then
                    fragments = { item }
                    break
                end
            end
        end
        for _, fragment in ipairs(fragments) do
            local column = columnFor(fragment, boundaries)
            contents[column][#contents[column] + 1] = fragment
        end
    end
    for column, fragments in ipairs(contents) do cells[column] = cellText(fragments) end
    return cells
end

local function rowHasNumber(row)
    for _, item in ipairs(row.items) do
        if singleNumber(item.text) then return true end
    end
    return false
end

local function findTable(rows, medianHeight)
    local best
    for headerIndex, header in ipairs(rows) do
        local columnCount = #header.items
        -- Each remaining row can contribute at most one point per column.
        local upperBound = columnCount * (#rows - headerIndex + 1)
        if columnCount >= 3 and headerIndex < #rows and (not best or upperBound > best.score) then
            local boundaries = boundariesFor(header)
            local boundarySamples = {}
            for index, boundary in ipairs(boundaries) do boundarySamples[index] = { boundary } end
            local aligned, lastIndex, previousY = 0, headerIndex, header.centerY
            for rowIndex = headerIndex + 1, #rows do
                local row = rows[rowIndex]
                local gap = previousY - row.centerY
                if gap > math.max(medianHeight * 4.5, 0.035) then break end
                local _, occupied, collisions = occupancy(row, boundaries)
                local minimumOccupied = math.max(2, math.ceil(columnCount * 0.6))
                if occupied >= minimumOccupied and collisions <= math.max(1, math.floor(#row.items * 0.25)) then
                    aligned = aligned + 1
                    lastIndex = rowIndex
                    previousY = row.centerY
                    if #row.items == columnCount and collisions == 0 then
                        for index, boundary in ipairs(boundariesFor(row)) do
                            boundarySamples[index][#boundarySamples[index] + 1] = boundary
                        end
                    end
                else
                    break
                end
            end
            if aligned >= 2 then
                for index, samples in ipairs(boundarySamples) do boundaries[index] = median(samples) end
                -- Repeated body rows are stronger evidence than a header split
                -- into many OCR fragments. Penalize unused columns and collisions.
                local score = 0
                for rowIndex = headerIndex, lastIndex do
                    local _, occupied, collisions = occupancy(rows[rowIndex], boundaries)
                    score = score + occupied - (columnCount - occupied) - collisions * 2
                end
                if not best or score > best.score then
                    best = {
                        first = headerIndex,
                        bodyFirst = headerIndex,
                        last = lastIndex,
                        boundaries = boundaries,
                        columnCount = columnCount,
                        score = score,
                    }
                end
            end
        end
    end
    if best then
        -- Absorb nearby multi-line headers using the stable body columns. Stop
        -- before isolated titles and more distant toolbars or summary sections.
        while best.first > 1 do
            local previous, current = rows[best.first - 1], rows[best.first]
            if previous.centerY - current.centerY > math.max(medianHeight * 2.5, 0.015) then break end
            local _, occupied, collisions = occupancy(previous, best.boundaries)
            local numeric = rowHasNumber(previous)
            local minimumOccupied = numeric and math.max(2, math.ceil(best.columnCount * 0.6)) or 2
            if occupied < minimumOccupied or collisions > math.max(2, math.floor(#previous.items * 0.5)) then break end
            -- Sparse toolbars/titles must not bridge the gap to a wide table.
            if #previous.items < math.ceil(best.columnCount * 0.4) then break end
            best.first = best.first - 1
            if numeric then best.bodyFirst = best.first end
        end
        -- A tightly stacked leading label block can contain the same number of
        -- fragments as the body. Its shorter line spacing still distinguishes
        -- it from at least three regularly spaced body rows.
        if best.last - best.first >= 4 then
            local gaps = {}
            for index = best.first, best.last - 1 do
                gaps[#gaps + 1] = rows[index].centerY - rows[index + 1].centerY
            end
            local normalGap, headerEnd = median(gaps), best.first
            while headerEnd < best.last - 2
                and not rowHasNumber(rows[headerEnd]) and not rowHasNumber(rows[headerEnd + 1])
                and rows[headerEnd].centerY - rows[headerEnd + 1].centerY < normalGap * 0.7 do
                headerEnd = headerEnd + 1
            end
            local numericBodyRows = 0
            for index = headerEnd + 1, best.last do
                if rowHasNumber(rows[index]) then numericBodyRows = numericBodyRows + 1 end
            end
            if headerEnd > best.first and numericBodyRows >= 3 then
                best.bodyFirst = math.max(best.bodyFirst, headerEnd + 1)
            end
        end
    end
    return best
end

local function plainRow(row)
    if #row.items == 1 then return row.items[1].text end

    local charWidths = {}
    for _, item in ipairs(row.items) do
        charWidths[#charWidths + 1] = item.charWidth
    end
    local typicalCharWidth = median(charWidths)
    local parts = { row.items[1].text }
    for i = 2, #row.items do
        local gap = row.items[i].x - row.items[i - 1].right
        local separator = gap > math.max(typicalCharWidth * 2.5, 0.008) and "\t"
            or adjacentSeparator(row.items[i - 1], row.items[i])
        parts[#parts + 1] = separator
        parts[#parts + 1] = row.items[i].text
    end
    return table.concat(parts)
end

local function hasLetters(item)
    if item.text:find("%a") then return true end
    if utf8 and utf8.codes then
        local ok, found = pcall(function()
            for _, codepoint in utf8.codes(item.text) do
                if isCJK(codepoint) then return true end
            end
            return false
        end)
        return not ok or found
    end
    return item.text:find("[\128-\255]") ~= nil
end

local function findTables(rows, medianHeight, excluded)
    local regions = {}
    local function visit(first, last)
        local subset = {}
        for i = first, last do subset[#subset + 1] = rows[i] end
        local region = findTable(subset, medianHeight)
        if not region then return end
        region.first = region.first + first - 1
        region.last = region.last + first - 1
        region.bodyFirst = region.bodyFirst + first - 1
        visit(first, region.first - 1)
        regions[#regions + 1] = region
        visit(region.last + 1, last)
    end
    local first = 1
    for index = 1, #rows + 1 do
        if index > #rows or excluded[index] then
            if first < index then visit(first, index - 1) end
            first = index + 1
        end
    end
    return regions
end

local function summaryNumber(text)
    return singleNumber(text) or singleNumber(text:gsub("[KMBkmb]$", ""))
end

local function findSummaries(rows, medianHeight, tableRegions)
    local summaries, covered, maximumColumns = {}, {}, 0
    local function inTable(index)
        for _, region in ipairs(tableRegions) do
            if index >= region.first and index <= region.last then return true end
        end
        return false
    end
    for valueIndex, values in ipairs(rows) do
        local numeric = #values.items >= 2 and not inTable(valueIndex)
        for _, item in ipairs(values.items) do
            if not summaryNumber(item.text) then numeric = false end
        end
        -- Repeated all-numeric rows are a table, not a label/value summary.
        local nextRow = rows[valueIndex + 1]
        if numeric and nextRow and #nextRow.items >= 2 then
            local nextNumeric = true
            for _, item in ipairs(nextRow.items) do
                if not summaryNumber(item.text) then nextNumeric = false end
            end
            if nextNumeric then numeric = false end
        end
        if numeric then
            local labels, previousY = {}, values.centerY
            for labelIndex = valueIndex - 1, math.max(1, valueIndex - 2), -1 do
                local labelRow, textOnly = rows[labelIndex], true
                if inTable(labelIndex) or previousY - labelRow.centerY > 0
                    or labelRow.centerY - previousY > math.max(medianHeight, values.height) * 1.8 then break end
                for _, label in ipairs(labelRow.items) do
                    if label.text:find("%d") or not hasLetters(label) then textOnly = false end
                end
                if not textOnly then break end
                for _, label in ipairs(labelRow.items) do labels[#labels + 1] = label end
                previousY = labelRow.centerY
                table.sort(labels, horizontalLess)
                local grouped = {}
                for _, label in ipairs(labels) do
                    local previous = grouped[#grouped]
                    local parenthetical = label.text:match("^%(.+%)$") or label.text:match("^（.+）$")
                    local independentValue = false
                    if parenthetical then
                        for _, value in ipairs(values.items) do
                            if math.abs(value.x - label.x) <= math.min(value.height, label.height) * 0.4 then
                                independentValue = true
                            end
                        end
                    end
                    if previous and parenthetical and not independentValue
                        and math.abs(previous.centerY - label.centerY) < math.min(previous.height, label.height) * 0.4
                        and label.x - previous.right >= 0
                        and label.x - previous.right < math.min(previous.height, label.height) * 0.4 then
                        -- Copy: summary discovery must not mutate observations or table candidates.
                        local joined = {}
                        for key, value in pairs(previous) do joined[key] = value end
                        joined.text, joined.right = previous.text .. " " .. label.text, label.right
                        grouped[#grouped] = joined
                    else
                        grouped[#grouped + 1] = label
                    end
                end
                labels = grouped
                if #labels >= 2 then
                    local cells, valid = {}, true
                    for index, label in ipairs(labels) do
                        cells[index] = ""
                        if labels[index + 1] and label.right > labels[index + 1].x then valid = false end
                    end
                    local matchedCount = 0
                    for _, value in ipairs(values.items) do
                        local matched
                        for index, label in ipairs(labels) do
                            local tolerance = math.max(math.min(value.height, label.height) * 0.4, 0.002)
                            local anchored = math.abs(value.x - label.x) <= tolerance
                            local continuation = cells[index] ~= "" and value.x >= label.x
                                and value.right <= (labels[index + 1] and labels[index + 1].x or 1)
                            if anchored or continuation then
                                if matched
                                    or (labels[index + 1] and value.right > labels[index + 1].x) then
                                    valid = false
                                end
                                matched = index
                            end
                        end
                        if not matched then
                            valid = false
                        else
                            if cells[matched] == "" then matchedCount = matchedCount + 1 end
                            cells[matched] = cells[matched] == "" and value.text or cells[matched] .. " " .. value.text
                        end
                    end
                    if valid and matchedCount >= 2 then
                        local headings = {}
                        for index, label in ipairs(labels) do headings[index] = label.text end
                        summaries[labelIndex] = { headings = headings, cells = cells }
                        for index = labelIndex, valueIndex do covered[index] = true end
                        maximumColumns = math.max(maximumColumns, #labels)
                        break
                    end
                end
            end
        end
    end
    return summaries, covered, maximumColumns
end

-- Lua pattern classes operate on bytes, not Unicode characters.
local function marks(text)
    local set = {}
    for char in text:gmatch(utf8.charpattern) do set[char] = true end
    return set
end

local noiseGlyphs = marks("•·・®©◎⁃∙※★☆！!?？*+")
local function isNoise(item)
    if item.confidence >= 0.35 then return false end
    local length = utf8.len(item.text)
    if not length or length > 3 then return false end
    for char in item.text:gmatch(utf8.charpattern) do
        if not noiseGlyphs[char] then return false end
    end
    return true
end

local sentenceEnd = marks(".!?:;。．！？：；…｡")
local closingMarks = marks([=["')]}’”》〉」』】）］]=])
local bullets = marks("-*·•‣⁃■▪▸●○✓➤・#>$%")
local function endsSentence(text)
    local tail = text:match(utf8.charpattern .. "$")
    while closingMarks[tail] do
        text = text:sub(1, -1 - #tail)
        tail = text:match(utf8.charpattern .. "$")
    end
    return sentenceEnd[tail]
end

local numerals = marks("一二三四五六七八九十百０１２３４５６７８９")
local commands = { git = true, cd = true, ls = true, npm = true, npx = true, pip = true, brew = true,
    sudo = true, curl = true, docker = true, ssh = true, export = true, python = true, python3 = true, echo = true }
local function structured(text, first)
    if bullets[text:match("^" .. utf8.charpattern)] or (first >= 0x2460 and first <= 0x2473) then return true end
    -- Normalize only the marker for matching, never the text copied to the clipboard.
    local prefix = text:sub(1, 24):gsub("（", "("):gsub("）", ")"):gsub("、", ")"):gsub("．", ".")
        :gsub(utf8.charpattern, function(c) if numerals[c] then return "1" end end)
    if prefix:match("^%[%d+%]") or prefix:match("^%d+%)") or prefix:match("^%d+%.[^%d]")
        or prefix:match("^%(%d+%)") or prefix:match("^%a[.%)]%s") then return true end
    return commands[text:match("^(%w+)%s")] or text:find("\t", 1, true) or text:find("%s%-%-%a")
        or text:match("^%S+%s+%-%a") or text:match("^[%w_.]+%s*=") or text:find("%s=%s")
        or text:match("^[%a_][%w_.]*%(") or text:match("^```") or text:match("^%l+%s+[/~]")
        or text:match("^%S-：%S") or text:match("^[%w_]+:%s")
end

-- Assemble inline fragments before reflow. A tab separates cells, not words.
local function span(text, left, right)
    local length, first, last = textMetrics(text)
    local line = { text = text, first = first, last = last, length = length,
        x = left.x, right = right.right, charWidth = (right.right - left.x) / math.max(1, length),
        height = left.height, y = left.centerY, finished = endsSentence(text) }
    line.protected = structured(text, first) or not hasLetters(line)
    return line
end

local function proseRow(row)
    local items, text = row.items, plainRow(row)
    if #items == 2 and text:find("\t", 1, true) then
        local left = span(items[1].text, items[1], items[1])
        left.side = span(items[2].text, items[2], items[2])
        return left
    end
    return span(text, items[1], items[#items])
end

local function column(line)
    return { last = line, edge = line.right, parts = { line.text } }
end

local function wraps(col, nextLine, following)
    local prev = col.last
    if prev.protected or nextLine.protected then return false end
    -- Vision normalizes X and Y independently; use glyph widths only for X.
    local height = math.max(prev.height, nextLine.height)
    local step = prev.y - nextLine.y
    if height > math.min(prev.height, nextLine.height) * 1.5 or step > height * 1.75 or step < height * 0.7 then
        return false
    end
    local cw = prev.charWidth
    local indent = nextLine.x - prev.x
    if cw <= 0 or indent > cw or indent < -2.5 * cw then return false end
    -- A word may have wrapped as a unit; a Chinese line normally leaves only
    -- one glyph of slack. A noticeably shorter previous line ends a paragraph.
    local word = nextLine.text:match("^%a+")
    local slack = word and math.min(#word * 1.4 + 1, 12) or 1.5
    local remaining = (math.max(col.edge, nextLine.right) - prev.right) / cw
    if remaining > slack then return false end
    -- A full line may end at a period inside an established paragraph. A
    -- change of leading, an indent or room for the next word argues against it.
    if prev.finished then
        return col.step and following and not following.protected and not nextLine.finished
            and math.abs(nextLine.y - following.y - step) < step * 0.2
            and math.abs(col.step - step) <= col.step * 0.2 and math.abs(indent) < cw * 0.5
            and remaining <= 3 and (prev.last == 0x2E or prev.last == 0x3002)
    end
    if prev.text:match("%w%-$") or prev.text:match(",$") or prev.text:match("，$")
        or prev.text:match("、$") or openingPunctuation[prev.last] then return true end
    if #col.parts > 1 then return true end
    if isCJKBoundary(prev.last) or isCJKBoundary(nextLine.first) then
        if prev.text:find("，", 1, true) or prev.length >= 16 then return true end
        if prev.length >= 8 and (nextLine.length >= 6 or not nextLine.finished) then
            -- Repeated short field names often share a suffix (e.g. 权限设置).
            local suffix = prev.text:match(utf8.charpattern:rep(3) .. "$")
            return not suffix or nextLine.text:sub(-#suffix) ~= suffix
        end
        return prev.length >= 5 and nextLine.finished and prev.length == nextLine.length
            and math.abs(prev.right - nextLine.right) < cw * 0.8
    end
    return prev.text:find("%S%s+%S+%s+%S") and (nextLine.text:match("^%l") or prev.length >= 32)
end

local function appendLine(col, line)
    local prev = col.last
    -- A visible hyphen may be part of a word, URL or identifier. Never delete it.
    local tight = prev.text:match("%w%-$") or openingPunctuation[prev.last] or closingPunctuation[line.first]
        or (isCJKBoundary(prev.last) and isCJKBoundary(line.first))
    col.parts[#col.parts + 1] = tight and "" or " "
    col.parts[#col.parts + 1] = line.text
    col.step = prev.y - line.y
    col.edge, col.last = math.max(col.edge, line.right), line
end

local function reflowRows(buffer, lines)
    local merged, i = 0, 1
    while i <= #buffer do
        local left = column(buffer[i])
        local right = buffer[i].side and column(buffer[i].side)
        local paired = false
        i = i + 1
        while i <= #buffer do
            local row, following = buffer[i], buffer[i + 1]
            if row.side then
                -- Require independent evidence on both sides before changing
                -- row-major fields into two paragraphs in column order.
                if not right or not wraps(left, row) or not wraps(right, row.side) then break end
                appendLine(left, row)
                appendLine(right, row.side)
                paired, merged = true, merged + 2
            elseif wraps(left, row, following) then
                appendLine(left, row)
                merged = merged + 1
            elseif paired and wraps(right, row) then
                appendLine(right, row)
                merged = merged + 1
            else
                break
            end
            i = i + 1
        end
        local text = table.concat(left.parts)
        if right and not paired then text = text .. "\t" .. right.parts[1] end
        lines[#lines + 1] = text
        if paired then lines[#lines + 1] = table.concat(right.parts) end
    end
    return merged
end

function M.format(items, options)
    local normalized = normalizedItems(items)
    if #normalized == 0 then return "", { items = 0, rows = 0, columns = 0, regions = 0, merged = 0 } end

    local kept = {}
    for _, item in ipairs(normalized) do
        if not isNoise(item) then kept[#kept + 1] = item end
    end
    normalized = kept

    local rows, medianHeight = makeRows(normalized)
    local summaries, summaryRows, summaryColumns = findSummaries(rows, medianHeight, {})
    local tableRegions = findTables(rows, medianHeight, summaryRows)
    local maximumColumns = summaryColumns
    for _, region in ipairs(tableRegions) do maximumColumns = math.max(maximumColumns, region.columnCount) end
    local lines = {}
    local pending, mergedRows = {}, 0
    local function flushPending()
        if #pending > 0 then mergedRows = mergedRows + reflowRows(pending, lines) end
        pending = {}
    end
    for rowIndex, row in ipairs(rows) do
        local tableRegion
        for _, region in ipairs(tableRegions) do
            if rowIndex >= region.first and rowIndex <= region.last then tableRegion = region; break end
        end
        local summary = summaries[rowIndex]
        if summary then
            flushPending()
            lines[#lines + 1] = table.concat(summary.headings, "\t")
            lines[#lines + 1] = table.concat(summary.cells, "\t")
        elseif summaryRows[rowIndex] then
            -- Emitted with its aligned labels at the start of the summary block.
            flushPending()
        elseif tableRegion and rowIndex >= tableRegion.first and rowIndex <= tableRegion.last then
            flushPending()
            if rowIndex < tableRegion.bodyFirst then
                if rowIndex == tableRegion.first then
                    local header = { items = {} }
                    for index = tableRegion.first, tableRegion.bodyFirst - 1 do
                        for _, item in ipairs(rows[index].items) do header.items[#header.items + 1] = item end
                    end
                    local cells = mappedRow(header, tableRegion.boundaries, tableRegion.columnCount, "header")
                    lines[#lines + 1] = table.concat(cells, "\t")
                end
            else
                local cells = mappedRow(row, tableRegion.boundaries, tableRegion.columnCount, "body")
                lines[#lines + 1] = table.concat(cells, "\t")
            end
        elseif options and options.preserveLines then
            lines[#lines + 1] = plainRow(row)
        else
            pending[#pending + 1] = proseRow(row)
        end
    end
    flushPending()

    return table.concat(lines, "\n"), {
        items = #normalized,
        rows = #lines,
        columns = maximumColumns,
        regions = #tableRegions,
        merged = mergedRows,
    }
end

return M
