-- 豆包接入位：凭据只保存为 Windows 凭据槽引用，读数走豆包网页端同一组订阅接口。
-- 没有凭据时不发请求，界面显示未接入，桥本身的收发不受影响。
local http = require "island.http"
local json = require "island.json"

local M = {}

local summary_url = "https://www.doubao.com/alice/commerce/sale/subscription/quota/summary/?aid=1044603"
local agent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) " ..
    "Chrome/147.0.0.0 Safari/537.36"
local windows_by_kind = { [1] = "5 小时", [2] = "周限额" }
local MIN_INTERVAL = 120

local snapshot = { linked = false, read_at = 0 }
local reading, cancel
local last_attempt = 0

local function object(value)
    if type(value) == "table" then return value end
    return {}
end

local function each(list)
    local out, count = {}, 0
    if type(list) ~= "table" then return out end
    for key in pairs(list) do
        if type(key) == "number" and key > count and key == math.floor(key) then count = key end
    end
    for index = 1, count do out[index] = list[index] end
    return out
end

local function percent(value)
    local number = tonumber(value)
    if not number or number < 0 or number > 100 then return nil end
    return 1 - number / 100
end

local function epoch(value)
    local number = tonumber(value)
    if not number or number <= 0 then return nil end
    return math.floor(number)
end

-- 允许粘贴整段 Cookie 请求头，也兼容只填 sessionid=…；缺 sessionid 的串不发起请求。
local function cookie(value)
    if type(value) ~= "string" then return nil end
    local text = value:gsub("^%s*[Cc][Oo][Oo][Kk][Ii][Ee]%s*:%s*", "")
    text = text:gsub("[\r\n]+", "; "):match("^%s*(.-)%s*$")
    if text == "" or #text > 2560 or text:find("%c") then return nil end
    if not text:find("sessionid=", 1, true) then return nil end
    return text
end

local function headers(cookie_text)
    return {
        Cookie = cookie_text, ["Content-Type"] = "application/json",
        ["User-Agent"] = agent, ["Accept-Language"] = "zh-CN,zh;q=0.9",
        Origin = "https://www.doubao.com", Referer = "https://www.doubao.com/chat/",
        ["sec-ch-ua"] = '"Google Chrome";v="147", "Chromium";v="147", "Not_A Brand";v="24"',
        ["sec-ch-ua-mobile"] = "?0", ["sec-ch-ua-platform"] = '"Windows"',
    }
end

-- 只取套餐名和两个滚动窗口的剩余比例；赠额与分项明细留在额度插件里，桥只做接入状态展示。
function M.parse(body)
    local ok, reply = pcall(json.decode, body)
    if not ok or type(reply) ~= "table" then return nil, "读数无效" end
    local code = tonumber(reply.code)
    if code == nil then return nil, "读数无效" end
    if code == 710012001 then return nil, "登录已失效，请重新粘贴 Cookie" end
    if code == 710022004 then return nil, "需要在豆包完成验证后重试" end
    if code ~= 0 then return nil, "平台返回 " .. tostring(code) end
    local data = object(reply.data)
    local display = object(object(data.current_subscription).display)
    local plan = display.short_name or display.product_name
    if type(plan) ~= "string" or plan == "" then plan = nil end
    local windows = {}
    for _, key in ipairs({ "window_limit_section", "enterprise_window_limit_section" }) do
        local section = object(data[key])
        for _, group in ipairs(each(section.window_limit_groups)) do
            for _, item in ipairs(each(object(group).window_limits)) do
                local window = object(item)
                local label = windows_by_kind[tonumber(window.window_type)]
                local left = label and percent(window.used_percent or window.total_used_percent)
                if left then
                    windows[#windows + 1] = { label = label, left = left, reset = epoch(window.end_time) }
                end
            end
        end
    end
    if not plan and #windows == 0 then return nil, "暂无读数" end
    return { plan = plan, windows = windows }
end

function M.snapshot()
    local out = { linked = snapshot.linked, read_at = snapshot.read_at }
    out.plan, out.note, out.error = snapshot.plan, snapshot.note, snapshot.error
    if snapshot.windows then
        out.windows = {}
        for index, window in ipairs(snapshot.windows) do
            out.windows[index] = { label = window.label, left = window.left, reset = window.reset }
        end
    end
    return out
end

function M.cookie()
    local slot = island.settings.doubao.cookie
    if slot then return cookie(island.secrets.get(slot)) end
end

function M.linked()
    return snapshot.linked
end

-- force 用作「刷新」按钮；自动刷新按 MIN_INTERVAL 限频，并且同一时刻只发一个请求。
function M.read(force, onChange)
    if reading then return false end
    local now = os.time()
    if not force and now - last_attempt < MIN_INTERVAL then return false end
    local cookie_text = M.cookie()
    if not cookie_text then
        snapshot = { linked = false, read_at = snapshot.read_at, error = "未接入豆包 Cookie" }
        if onChange then onChange() end
        return false
    end
    reading, last_attempt = true, now
    cancel = http.request_async({
        url = summary_url, method = "POST", body = '{"product_line":"membership"}',
        headers = headers(cookie_text), timeout_ms = 8000, follow_redirects = false,
    }, function(reply, err)
        reading, cancel = false, nil
        if not reply then
            snapshot.linked = false
            snapshot.error = err == "timeout" and "豆包读取超时" or "豆包读取失败"
        elseif reply.status == 401 or reply.status == 403 then
            snapshot.linked = false
            snapshot.error = "登录已失效，请重新粘贴 Cookie"
        else
            local data, reason = M.parse(reply.body)
            if data then
                snapshot = { linked = true, read_at = os.time(), plan = data.plan, windows = data.windows }
            else
                snapshot.linked = false
                snapshot.error = reason
            end
        end
        if onChange then onChange() end
    end)
    if cancel == nil then
        reading, cancel = false, nil
        snapshot.linked = false
        snapshot.error = "请求未能发出"
        if onChange then onChange() end
        return false
    end
    return true
end

function M.stop()
    if cancel then
        cancel()
        cancel, reading = nil, false
    end
end

-- 表单的「测试连接」：只读本次草稿里的凭据，不写入设置。
function M.test(_, secret, done)
    local cookie_text = cookie(secret("cookie"))
    if not cookie_text then
        done(false)
        return false
    end
    local active = http.request_async({
        url = summary_url, method = "POST", body = '{"product_line":"membership"}',
        headers = headers(cookie_text), timeout_ms = 8000, follow_redirects = false,
    }, function(reply)
        done(reply ~= nil and reply.status == 200 and M.parse(reply.body) ~= nil)
    end)
    return active or false
end

return M
