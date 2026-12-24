-- Run with lua ocr/apple/tests/layout.lua; no Hammerspoon or screen access.
local layout = dofile((arg[0]:match("^.*/") or "") .. "../layout.lua")
local failures, checks = {}, 0
local function check(name, rows, expected, options)
    local items = {}
    for row, cells in ipairs(rows) do
        if type(cells) == "string" then cells = {{cells}} end
        for _, cell in ipairs(cells) do
            local width = 0
            for _, cp in utf8.codes(cell[1]) do width = width + (cp > 127 and 0.016 or 0.008) end
            items[#items + 1] = { text = cell[1], x = cell[2] or 0.06, width = cell[3] or width,
                height = cell[4] or 0.032, y = cell[5] or 0.90 - row * 0.044, confidence = 0.95 }
        end
    end
    checks = checks + 1
    local actual, stats = layout.format(items, options)
    if actual ~= expected then
        failures[#failures + 1] = ("%s: expected %q, got %q"):format(name, expected, actual)
    end
    assert(stats.rows == select(2, actual:gsub("\n", "")) + 1, name .. ": incorrect row count")
    if options and options.preserveLines then assert(stats.merged == 0, name) end
end

local function separate(name, lines)
    check(name, lines, table.concat(lines, "\n"))
end

local chinese = {"这是一段因为屏幕宽度有限而被", "自动折行的正文"}
check("cropped, no period", chinese, table.concat(chinese))
check("preserve visual rows", chinese, table.concat(chinese, "\n"), {preserveLines = true})
check("cropped short ending", {"感谢你阅读这段没有句号的简短", "说明文字"},
    "感谢你阅读这段没有句号的简短说明文字")
check("narrow column without punctuation", {"苹果视觉识别会把每", "一条视觉行单独返", "回"},
    "苹果视觉识别会把每一条视觉行单独返回")
check("narrow column", {"因为屏幕太窄", "所以换行了。"}, "因为屏幕太窄所以换行了。")
check("comma", {"前半段正文，", "后半段。"}, "前半段正文，后半段。")
check("english", {"This paragraph was wrapped", "in a narrow column."},
    "This paragraph was wrapped in a narrow column.")
check("literal hyphen", {"This is a well-", "known fact."}, "This is a well-known fact.")
check("url", {"Read https://example.org/user-", "guide for help."},
    "Read https://example.org/user-guide for help.")
check("three lines", {"把同一段被自动折行的文字拼回", "一段，并且保留行内的标点符号", "和数字。"},
    "把同一段被自动折行的文字拼回一段，并且保留行内的标点符号和数字。")
check("word fragments", {{{"This paragraph", 0.06, 0.11}, {"was wrapped", 0.18, 0.09}}, "in a column."},
    "This paragraph was wrapped in a column.")
check("left description", {{{"标配网络连接，支持最高 2.5Gb 链"}, {"已含", 0.62}}, "路速度。"},
    "标配网络连接，支持最高 2.5Gb 链路速度。\t已含")
check("two prose columns", {
    {{"This is the left column of"}, {"This is the right column of", 0.56}},
    {{"a very short note."}, {"a separate note.", 0.56}},
}, "This is the left column of a very short note.\nThis is the right column of a separate note.")
check("two fields", {{{"操作系统版本号"}, {"macOS", 0.56}}, {{"应用程序版本号"}, {"1.2.3", 0.56}}},
    "操作系统版本号\tmacOS\n应用程序版本号\t1.2.3")
check("table", {
    {{"项目"}, {"价格", 0.36}, {"数量", 0.66}}, {{"苹果"}, {"18", 0.36}, {"2", 0.66}},
    {{"香蕉"}, {"15", 0.36}, {"1", 0.66}},
}, "项目\t价格\t数量\n苹果\t18\t2\n香蕉\t15\t1")
check("large gap", {chinese[1], {{chinese[2], 0.06, nil, nil, 0.68}}}, table.concat(chinese, "\n"))
check("paragraph indent", {chinese[1], {{chinese[2], 0.095}}}, table.concat(chinese, "\n"))
check("large heading", {{{"一个和正文同样宽的标题", 0.06, 0.38, 0.056}}, "the first line of text."},
    "一个和正文同样宽的标题\nthe first line of text.")
separate("same size heading", {"如何在电脑上配置文字识别", "打开设置。"})
separate("quoted ending", {"他回答：“我已经收到消息了。”", "接下来是新的段落。"})
separate("labels", {"苹果手机数据线", "华为手机数据线。", "小米手机数据线", "三星手机数据线。"})
separate("similar field names", {"管理员访问权限设置", "普通用户权限设置", "访客访问权限设置"})
separate("shell", {"git status --short", "git add ."})
separate("shell without flags", {"git clone https://example.org/code", "cd code"})
separate("short commands", {"mkdir project", "touch file", "chmod +x file"})
separate("code", {'const message = "hello"', 'const retries = 3;'})
separate("code without semicolons", {"local message = getMessage()", "return message"})
separate("settings", {"服务地址：http://127.0.0.1:8787", "超时时间：30 秒", "重试次数：3 次"})
for _, mark in ipairs({"（2）", "(2)", "2.", "2、", "二、", "（十二）", "２．", "②", "•", "- ", "[2]", "# "}) do
    separate("marker " .. mark, {"第一项内容已经占据了整个行宽", mark .. "重启电脑。"})
end
local caption = {text = "C++", x = 0.1, y = 0.2, width = 0.1, height = 0.04, confidence = 0.2}
assert(layout.format({caption}) == "C++", "a low-confidence caption is not an icon")
assert(#failures == 0, table.concat(failures, "\n"))
return checks + 1
