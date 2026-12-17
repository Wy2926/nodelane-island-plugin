--[[
==IslandPlugin==
@id          quota
@name        AI 额度
@description 订阅、积分与余额，可选读取本机 Magpie 缓存，按平台和账号控制同步
@version     0.3.2
@author      NodeLane
@api         1
@min_host    0.4.4
@icon        quota.store/icon.png
==/IslandPlugin==

==Settings==
sync = { type = "toggle", label = "启用额度同步", default = true }
automatic = { type = "toggle", label = "可见时自动刷新", default = true }
background_cli = { type = "toggle", label = "允许自动刷新启动 CLI（Antigravity、Codex 回退）", default = true }
magpie = { type = "toggle", label = "同步 Magpie 额度", default = false }
port = { type = "number", label = "127.0.0.1 端口", default = 3425, min = 1, max = 65535, step = 1 }
linked = { type = "custom", label = "缓存账号", default = [] }
muted = { type = "custom", label = "暂停的缓存平台", default = [] }
env_deepseek = { type = "toggle", label = "DeepSeek", default = true }
env_kimi = { type = "toggle", label = "Kimi", default = true }
env_stepfun = { type = "toggle", label = "阶跃星辰", default = true }
env_mimo = { type = "toggle", label = "小米 MiMo", default = true }
codex = { type = "toggle", label = "Codex", default = true }
claude = { type = "toggle", label = "Claude Code", default = true }
agy = { type = "toggle", label = "Antigravity", default = true }
environment = { type = "toggle", label = "自动识别环境变量中的平台密钥", default = true }
wallets = { type = "custom", label = "账户余额", default = [] }
==/Settings==

==Channels==
usage = { kind = "activity", label = "额度与余额", resident = "always", description = "点订阅卡看各周期、重置时间和本机 Token 用量，点金额查看余额。自动刷新可关闭，Magpie 只重读缓存。" }
==/Channels==
]]
local http, json, quota = require "island.http", require "island.json", require "island.quota"
local ui, p, f, prefs = island.ui, require "island.presentation", require "island.forms", island.prefs
local color = p.color
local pink, lime, aqua = "#FF376B", "#ACF538", "#35DFF6"
local native = { "codex", "claude", "agy" }
local plans = { unpack(native) }
local wallets = { "deepseek", "kimi", "stepfun", "mimo" }
local sources = {
    mimoplan = { name = "MiMo 套餐", direct = true, tint = "#FF8537", logo = "mimo",
        url = "https://token-plan-cn.xiaomimimo.com/v1/platform/token_plan" },
    glm = { name = "GLM 套餐", direct = true, tint = "#507BFF",
        url = "https://open.bigmodel.cn/api/monitor/usage/quota/limit" },
    minimax = { name = "MiniMax", direct = true, tint = pink,
        url = "https://api.minimax.cn/v1/token_plan/remains" },
    codex = { name = "Codex", tint = pink, url = "https://chatgpt.com/backend-api/wham/usage" },
    claude = { name = "Claude", tint = lime, url = "https://api.anthropic.com/api/oauth/usage" },
    agy = { name = "Antigravity", tint = aqua },
    deepseek = { name = "DeepSeek", tint = "#507BFF", env = "DEEPSEEK_API_KEY",
        url = "https://api.deepseek.com/user/balance" },
    kimi = { name = "Kimi", tint = "#238AFF", env = "MOONSHOT_API_KEY",
        url = "https://api.moonshot.cn/v1/users/me/balance" },
    stepfun = { name = "阶跃星辰", tint = "#00A8FF", env = "STEPFUN_API_KEY",
        url = "https://api.stepfun.com/v1/accounts" },
    mimo = { name = "小米 MiMo", tint = "#FF8537", env = "MIMO_API_KEY",
        url = "https://api.xiaomimimo.com/v1/platform/balance" },
}

local function object(v)
    return type(v) == "table" and v or {}
end

local function number(v)
    if type(v) == "string" and v:match("^%-?%d+%.?%d*$") then v = tonumber(v) end
    if type(v) == "number" and math.abs(v) < 2^53 then return v end
end

-- os.time 会把无效日期顺延到下个月，统计截止日和重置日期都要回读校验。
local function date(value)
    if type(value) ~= "string" then return end
    local y, m, d = value:match("^(20%d%d)%-(%d%d)%-(%d%d)$")
    if not y or m < "01" or m > "12" or d < "01" or d > "31" then return end
    local fields = { year = y, month = m, day = d, hour = 12 }
    local t = os.time(fields)
    if t and os.date("%Y-%m-%d", t) == value then return fields end
end

-- Codex 用 Unix 秒；ISO 时间按标准时反推 UTC 偏移，避免跨夏令时边界时错一小时。
local function timestamp(value)
    if type(value) == "string" then
        local day, h, min, sec, zone = value:match("^([^T]+)T(%d%d):(%d%d):(%d%d)%.?%d*(.*)$")
        local fields = date(day)
        if not fields or h > "23" or min > "59" or sec > "59" then return end
        local sign, zh, zm = zone:match("^([+-])(%d%d):(%d%d)$")
        if zone ~= "Z" and (not sign or zh > "23" or zm > "59") then return end
        local offset = sign and (zh * 60 + tonumber(zm)) * (sign == "+" and 60 or -60) or 0
        fields.hour, fields.min, fields.sec, fields.isdst = h, min, sec, false
        local t = os.time(fields)
        if not t then return end
        local utc = os.date("!*t", t)
        utc.isdst = false
        value = t + (t - os.time(utc)) - offset
    end
    if number(value) and value > 0 and value < 4102444800 then return math.floor(value) end
end

local function plan_name(value)
    if type(value) ~= "string" or #value > 48 or not value:find("%S") or value:find("%c") then return end
    return ({ plus = "Plus", pro = "Pro", free = "Free", team = "Team", business = "Business",
        enterprise = "Enterprise", edu = "Edu", max = "Max", go = "Go" })[value] or value
end

local function remaining(used)
    used = number(used)
    return used and (100 - used) / 100
end

local function subscription(id, data, plan)
    local windows, main, by_period = {}, {}, {}
    local low
    local function add(label, left, reset, model)
        if not left or left < 0 or left > 1 then return end
        local w = { label = label, left = left, reset = timestamp(reset), model = model }
        windows[#windows + 1] = w
        -- Antigravity 的卡片和胶囊只看 Gemini；其他模型仅列入详情，不补齐缺失的周期。
        if id == "agy" and model ~= "Gemini" then return end
        if not low or left < low.left then low = w end
        local i = by_period[label] or (#main + 1)
        by_period[label] = i
        -- Claude 单独限制某个模型时，周环仍表示全模型周限额；缺少总周窗才用模型窗。
        local current = main[i]
        if not current or (not model or current.model) and left < current.left then main[i] = w end
    end
    if id == "codex" then
        -- 官方用量接口以秒描述窗口，app-server 用分钟；两者共用同一套周期和剩余量校验。
        local limits = object(object(data.rateLimitsByLimitId).codex or data.rateLimits or data.rate_limit)
        plan = limits.planType or object(data.rateLimits).planType or data.plan_type
        for _, key in ipairs({ "primary", "secondary" }) do
            local w = object(limits[key] or limits[key .. "_window"])
            local minutes = number(w.windowDurationMins) or (number(w.limit_window_seconds) or 0) / 60
            -- 免费套餐可能只返回周窗，主窗口不一定是 5 小时。
            local label = key == "primary" and "主周期" or "次周期"
            if minutes > 0 then
                if minutes == 10080 then label = "周限额"
                elseif minutes % 1440 == 0 then label = minutes / 1440 .. " 天"
                elseif minutes % 60 == 0 then label = minutes / 60 .. " 小时"
                else label = minutes .. " 分钟" end
            end
            add(label, remaining(w.usedPercent or w.used_percent), w.resetsAt or w.reset_at)
        end
    elseif id == "claude" then
        local pools = { seven_day_opus = "Opus", seven_day_sonnet = "Sonnet", seven_day_oauth_apps = "应用" }
        for i, key in ipairs({ "five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "seven_day_oauth_apps" }) do
            local w = object(data[key])
            add(i == 1 and "5 小时" or "周限额", remaining(w.utilization), w.resets_at, pools[key])
        end
    else
        if data.status and data.status ~= "SUCCESS" then return end
        local groups = object(object(data.command).data).groups or data.groups
        if type(groups) ~= "table" then return end
        for i, group in ipairs(groups) do
            for _, item in ipairs(object(object(group).buckets)) do
                local b = object(item)
                local period = ({ ["5h"] = "5 小时", weekly = "周限额" })[b.window]
                if period and not b.disabled then
                    local family = type(b.id) == "string" and b.id:match("^([%w]+)%-")
                    local model = ({ gemini = "Gemini", ["3p"] = "Claude/GPT" })[family] or "模型组 " .. i
                    add(period, number(b.remaining_fraction or b.remainingFraction), b.reset_time or b.resetTime, model)
                end
            end
        end
    end
    -- 成功查询后若 Gemini 窗口已消失，移除旧卡而非沿用上次的读数。
    if not low then return nil, id == "agy" and "missing" or nil end
    if main[2] and main[2].label == "5 小时" then main[1], main[2] = main[2], main[1] end
    local until_at = timestamp(data.subscriptionExpiresAt)
    return { windows = windows, main = main, low = low, plan = plan_name(plan),
        expiry = until_at and os.date("%Y-%m-%d %H:%M", until_at) }
end

local function money(value, currency)
    local n = number(value)
    local symbol = ({ USD = "$", CNY = "¥" })[currency]
    if symbol and n then return symbol .. string.format("%.2f", n) end
end

local function balance(id, data)
    if data.error or data.status == false or data.success == false then return end
    local amounts = {}
    local function add(currency, total, cash, gift, credit, frozen)
        local value = money(total, currency)
        if not value then return end
        local parts = {}
        local function part(label, n)
            local text = money(n, currency)
            if text then parts[#parts + 1] = label .. " " .. text end
        end
        part("现金", cash)
        part("赠金", gift)
        if credit and credit ~= 0 then part("授信", credit) end
        if frozen and frozen ~= 0 then part("冻结", frozen) end
        amounts[#amounts + 1] = { value = value, detail = table.concat(parts, "   ") }
    end
    if id == "kimi" then
        if data.code and data.code ~= 0 then return end
        local d = object(data.data)
        add(d.currency or "CNY", d.available_balance, d.cash_balance, d.voucher_balance)
    elseif id == "stepfun" then
        -- 阶跃的 total_* 是累计充值/赠送，不能拿来拆分当前余额。
        add("CNY", data.balance)
    else
        for _, entry in ipairs(object(data.balance_infos)) do
            local d = object(entry)
            if id == "deepseek" then
                add(d.currency, d.total_balance, d.topped_up_balance, d.granted_balance)
            else
                -- MiMo 的 total_available 已加回冻结款，与实际可用余额相差 frozen_balance。
                local total = number(d.total_available)
                local frozen = d.frozen_balance == nil and 0 or number(d.frozen_balance)
                if total and frozen then
                    add(d.currency, total - frozen, d.cash_balance, d.gift_balance, number(d.credit_available), frozen)
                end
            end
        end
    end
    -- 余额为零仍是有效读数；不同币种分别显示。
    if #amounts > 0 then return amounts end
end

-- 独立套餐与按量钱包分开。仅用有效的剩余比例画环，明细保留各自单位。
local function allowance()
    return { main = {}, windows = {} }
end

local function append(data, w, aside)
    if not w.left or w.left < 0 or w.left > 1 then return end
    w.external = true
    table.insert(data.windows, w)
    if aside then return end
    if #data.main < 2 then table.insert(data.main, w) end
    if not data.low or w.left < data.low.left then data.low = w end
end

local function epoch(v)
    local t = number(v)
    if t and t > 1e12 then t = t / 1000 end
    return timestamp(t or v)
end

local function direct_plan(id, body)
    local data = allowance()
    if id == "mimoplan" then
        local q, finish = object(body.quota), object(body.period).end_at
        local total, left = number(q.total_credits), number(q.remaining_credits)
        if body.object == "token_plan" and total and total > 0 and left then
            if type(finish) == "string" and finish:find(" ") then finish = finish:gsub(" ", "T") .. "Z" end
            append(data, { label = "积分", points = left, left = left / total, reset = epoch(finish) })
        end
    elseif id == "glm" and body.success ~= false then
        for _, entry in ipairs(object(object(body.data).limits)) do
            local w = object(entry)
            local label = ({ TOKENS_LIMIT = "Token", TIME_LIMIT = "工具" })[w.type]
            if label then
                append(data, { label = label, left = remaining(w.percentage), reset = epoch(w.nextResetTime) })
            end
        end
    elseif id == "minimax" and (object(body.base_resp).status_code or 0) == 0 then
        for _, entry in ipairs(object(body.model_remains)) do
            local w = object(entry)
            local function period(key, label, reset)
                local prefix = "current_" .. key
                local pct = number(w[prefix .. "_remaining_percent"])
                local total, count = number(w[prefix .. "_total_count"]), number(w[prefix .. "_usage_count"])
                -- 旧版 usage_count 表示剩余次数。新版优先采用明确的剩余百分比。
                local fraction = pct and pct / 100 or (total and total > 0 and count and count / total)
                if total ~= 0 then
                    append(data, { label = label, model = plan_name(w.model_name), left = fraction, reset = epoch(reset) })
                end
            end
            period("interval", "当前周期", w.end_time)
            period("weekly", "周限额", w.weekly_end_time)
        end
    end
    if data.low then return data end
end

local labels = { ["Credits"] = "积分", ["Extra credits"] = "额外积分", ["Total credits"] = "总积分",
    ["5 hours"] = "5 小时", ["7 days"] = "周限额", ["Add-on credits"] = "加量积分" }

local function cached(a)
    if not a then return nil, "缓存中未找到" end
    local data, waiting = allowance()
    data.read = timestamp(a.asOf) or timestamp(a.readAt)
    local problem = a.error and "平台异常" or a.readError and "读取失败" or a.asOf and "上次读数" or nil
    local total
    for _, v in ipairs(object(a.windows)) do
        if object(v).name == "Total credits" then total = true end
    end
    for _, v in ipairs(object(a.windows)) do
        local w = object(v)
        local pct = number(w.remaining)
        if w.notReadSince then
            waiting = true
        elseif pct and not w.text and not w.unlimited and w.balance == nil then
            local item = { label = labels[w.name] or plan_name(w.name) or "额度", left = pct / 100,
                reset = timestamp(w.resetsAt), expires = timestamp(w.runsOutAt),
                expiring = number(w.runsOut), kept = number(w.outlasts) }
            local limit, used = number(w.limit), number(w.amount)
            if w.unit == "credits" and limit and used and used >= 0 and limit >= used then
                item.points = limit - used
            end
            local aside = w.aside
            if a.provider == "workbuddy" then
                aside = total and w.name ~= "Total credits" or not total and w.name ~= "Credits"
            end
            append(data, item, aside)
        end
    end
    if waiting then problem = "重置后未读取" end
    if type(a.balance) == "string" and #a.balance <= 32 and not a.balance:find("%c") and a.balance:find("%d") then
        data.balance = a.balance
    end
    if data.low or data.balance then return data, problem end
    return nil, problem or "暂无缓存读数"
end

-- 同一 pin 可分别返回套餐和钱包记录。按账号挑选可读窗口，保留独立余额，
-- 不让一条失败记录覆盖另一条有效记录，也不依赖网关的返回顺序。
local function account_reading(items, provider, pin)
    local best, problem, balance_text
    if not pin then return nil, "请重新关联" end
    for _, item in ipairs(items or {}) do
        if object(item).pin == pin and item.provider == provider then
            local data, err = cached(item)
            if data and not err and data.balance then balance_text = data.balance end
            if not best or (data and ((problem and not err) or (not err and data.low and not best.low))) then
                best, problem = data, err
            end
        end
    end
    if best then
        best.balance = balance_text or best.balance
        return best, problem
    end
    return nil, problem or "缓存中未找到"
end

local function read_cache(done)
    local port = number(island.settings.port)
    if not port or port % 1 ~= 0 or port < 1 or port > 65535 then return done(nil, "请检查端口") end
    local ok, cancel = pcall(http.request_async, {
        url = "http://127.0.0.1:" .. port .. "/v1/magpie/quotas?kept=1&holds=0",
        proxy = "", follow_redirects = false, timeout_ms = 2500, connect_timeout_ms = 800,
    }, function(r)
        if not r or r.status ~= 200 then return done(nil, "Magpie 离线") end
        local body = object(json.decode(r.body))
        if body.object ~= "list" or type(body.data) ~= "table" then return done(nil, "缓存格式异常") end
        done(body.data)
    end)
    if ok and cancel then return cancel end
    done(nil, "无法连接 Magpie")
end

local function request(id, key, done, login)
    if type(key) ~= "string" or not key:match("^[!-~]+$") then return done(nil, "请检查密钥") end
    local headers = { Authorization = "Bearer " .. key, Accept = "application/json" }
    if id == "mimoplan" and not key:match("^tp%-") then return done(nil, "请使用 tp- 套餐密钥") end
    if id == "glm" then headers.Authorization = key end
    if id == "codex" then headers["ChatGPT-Account-Id"] = login.account end
    if id == "claude" then headers["anthropic-beta"] = "oauth-2025-04-20" end
    -- 密钥只发给选中平台的固定官方地址，不跟随跳转，也不回显服务端错误正文。
    local ok, cancel = pcall(http.request_async, {
        url = sources[id].url, headers = headers, follow_redirects = false,
        timeout_ms = 10000, connect_timeout_ms = 4000, accept_encoding = "",
    }, function(r, err)
        if not r then return done(nil, err == "timeout" and "查询超时" or "连接失败") end
        if r.status == 401 or r.status == 403 then
            return done(nil, login and "请重新登录" or "密钥无效")
        end
        if r.status == 429 then return done(nil, "请求过于频繁", 429) end
        if r.status ~= 200 then return done(nil, "查询失败") end
        local data = object(json.decode(r.body))
        if sources[id].direct then return done(direct_plan(id, data)) end
        if not login then return done(balance(id, data)) end
        if id == "codex" then
            if data.account_id ~= login.account then return done(nil, "无法确认当前账号") end
            data.subscriptionExpiresAt = data.plan_type == login.plan and login.expiry or nil
        end
        done(subscription(id, data, login.plan))
    end)
    if ok and cancel then return cancel end
    done(nil, "连接失败")
end

local function poll_job(job, done)
    local poll
    poll = island.every(200, function()
        local body, failure = job:poll()
        if not body and not failure then return end
        poll:cancel()
        done(body and object(json.decode(body)), failure)
    end)
    return function() poll:cancel(); job:cancel() end
end

local function cli(id, done)
    local job, err = quota.start(id)
    if not job then return done(nil, err == "missing" and "missing" or "启动失败") end
    return poll_job(job, function(data, failure)
        if data then return done(subscription(id, data)) end
        done(nil, failure == "timeout" and "查询超时" or "请检查 CLI 登录")
    end)
end

local function query(id, account, done, allow_cli)
    if account then
        local ok, key = pcall(island.secrets.get, account.key)
        return request(id, ok and key, done)
    elseif sources[id].env then
        local key = os.getenv(sources[id].env)
        if not key or key == "" then return done(nil, "missing") end
        return request(id, key, done)
    elseif id == "claude" then
        local token, plan = quota.claude_token()
        if not token then return done(nil, plan == "missing" and "missing" or "请重新登录") end
        return request(id, token, done, { plan = plan })
    elseif id == "agy" then
        return cli(id, done)
    end
    -- 桌面端能读到 ChatGPT 登录时不依赖 CLI。凭据由系统托管或需要续期时交给 app-server。
    local token, account_id, plan, expiry = quota.codex_token()
    if not token then
        if allow_cli then return cli(id, done) end
        return done(nil, "需手动刷新")
    end
    local fallback, cancelled
    local cancel = request(id, token, function(data, err, status)
        if cancelled then return end
        local function finish(result)
            if result then return done(result) end
            -- 登录已识别，首次查询失败也显示 Logo 和原因，不伪造额度环。
            done({ main = {}, windows = {} }, err or "暂无读数")
        end
        if data or status == 429 or not allow_cli then return finish(data) end
        fallback = cli(id, finish)
    end, { account = account_id, plan = plan, expiry = expiry })
    return function()
        cancelled = true
        if fallback then fallback() elseif cancel then cancel() end
    end
end

-- 图标与采集来源分开。网关返回的 provider 和用户别名都不能直接拼成文件路径。
local brands = {}
local function brand(icon, name, tint, aliases)
    local b = { icon = icon, name = name, tint = tint }
    brands[icon] = b
    for _, id in ipairs(aliases or {}) do brands[id] = b end
end
brand("workbuddy", "WorkBuddy", "#26DFA3", { "work-buddy" })
brand("trae", "TRAE", "#44ED91", { "trae-global" })
brand("qoder", "Qoder", "#44DE87", { "qoder-cn", "qoder-global" })
brand("minimax", "MiniMax", "#FF6086", { "minimax-code", "minimax-cn", "minimax-coding-plan" })
brand("mimo", "MiMo", "#FF984A", { "xiaomi", "xiaomimimo", "mimocode" })
brand("volcengine", "火山引擎", "#489CFF", { "ark", "volcengine-code" })
brand("stepfun", "阶跃星辰", "#42AEFF", { "stepfun-cn", "stepfun-global" })
brand("deepseek", "DeepSeek", "#588FFF", { "deepseek-cn" })
brand("modelscope", "魔搭社区", "#9384FF")
brand("kk", "KK API", "#DE76FD", { "kk-api" })
brand("apikey", "APIKEY.FUN", "#FF974C", { "apikey-fun" })
brand("aigcdesk", "AIGCDesk", aqua)
brand("glm", "智谱 GLM", "#7396FF", { "zhipu", "zhipu-code", "bigmodel", "glm-code" })
brand("zai", "Z.ai", aqua, { "zai-code" })
brand("kimi", "Kimi", "#489CFF", { "kimi-code", "moonshot", "kimi-cn" })
brand("bailian", "阿里云百炼", "#38DBE9", { "aliyun", "alibaba", "alibabacloud" })
brand("qwen", "通义千问", "#9282FE", { "qwen-code" })
brand("doubao", "豆包", "#609DFF")
brand("codebuddy", "CodeBuddy", "#9482FF", { "codebuddy-cn", "codebuddy-global" })
brand("hunyuan", "混元", "#47C1FF")
brand("siliconcloud", "硅基流动", "#A382FF", { "siliconflow" })
brand("agy", "Antigravity", aqua, { "antigravity" })
brand("gemini", "Gemini", "#78AAFF", { "google", "gemini-cli" })
brand("codex", "Codex", pink, { "openai-codex" })
brand("claude", "Claude", lime, { "anthropic", "claude-code" })
brand("openai", "OpenAI", aqua)
brand("cursor", "Cursor", aqua)
brand("githubcopilot", "GitHub Copilot", aqua, { "github-copilot", "copilot" })
brand("kiro", "Kiro", "#B389FF")
brand("openrouter", "OpenRouter", lime)
local function provider_name(id)
    if id == "trae-cn" then return "TRAE CN" end
    if id == "qoder-cn" then return "Qoder CN" end
    return brands[id] and brands[id].name or id
end
brands["trae-cn"] = brands.trae
local equivalent = { antigravity = "agy", agy = "agy", codex = "codex", claude = "claude",
    deepseek = "deepseek", xiaomi = "mimoplan", ["minimax-code"] = "minimax",
    ["stepfun-cn"] = "stepfun", glm = "glm", ["zhipu-code"] = "glm" }
local direct = { "mimoplan", "glm", "minimax" }
local function muted(settings, provider)
    for _, name in ipairs(object(settings.muted)) do if name == provider then return true end end
end

local function secret(slot)
    local ok, value = pcall(island.secrets.get, slot)
    if ok and type(value) == "string" and value ~= "" then return value end
end

local function masked_suffix(pin)
    local suffix = pin and #pin > 6 and pin:match("([%w][%w][%w])$")
    return suffix and " · ***" .. suffix or ""
end

-- pin 留在凭据库。卡片、作用域和分页键都只使用本机生成的随机 ID。
local function selected(settings)
    local links, blocked = {}, {}
    for _, a in ipairs(object(settings.linked)) do
        if type(a) == "table" and type(a.id) == "string" and type(a.provider) == "string" and a.enabled then
            -- 暂停缓存源或平台也不能静默恢复对应 CLI 和密钥请求。
            local peer = equivalent[a.provider]
            if peer then blocked[peer] = true end
            if settings.magpie and not muted(settings, a.provider) then table.insert(links, a) end
        end
    end
    return links, blocked
end

local function configure()
    for id, src in pairs(sources) do if src.cache then sources[id] = nil end end
    plans = { unpack(native) }
    for _, id in ipairs(direct) do table.insert(plans, id) end
    for _, a in ipairs(selected(island.settings)) do
        local id = "cache-" .. a.id
        local b = brands[a.provider]
        sources[id] = { name = plan_name(a.alias) or provider_name(a.provider),
            cache = true, tint = b and b.tint or aqua, logo = b and b.icon or "magpie" }
        if a.pinned then table.insert(plans, 1, id) else table.insert(plans, id) end
    end
end
configure()

local act, refresh, manual, publish, presentation, session
local preferred = quota.page() or "overview"
local logos = {}
local function logo(id, size, key)
    local icon = sources[id].logo or id
    local cache = icon .. ":" .. size .. ":" .. (key or "")
    if not logos[cache] then
        local file = "quota.store/logos/" .. icon .. ".png"
        logos[cache] = ui.image(file, {
            key = key, fit = "contain", size = size, corner = 0, fallback = "quota.store/icon.png",
        })
    end
    return logos[cache]
end

local function text(value, style, tint, key)
    return ui.text(value, { style = style, color = tint or color.primary, key = key,
        transition = key and "numeric" or "fade" })
end

local function percent(w)
    if w.left > 0 and w.left < 0.01 then return "<1%" end
    return math.floor(w.left * 100 + 0.5) .. "%"
end

local function ring(w, tint, size, width, key, center)
    return ui.ring(w.left, { key = key, frame = { w = size, h = size },
        width = width, color = tint, cap = "round", center = center })
end

local cancel_scan
local function stop_scan()
    if cancel_scan then cancel_scan(); cancel_scan = nil end
end

-- Token 统计不拖慢首次识别，只在查看此订阅的详情时读取。
local function scan(id, page)
    stop_scan()
    if not island.settings.sync or not act.state.rows[id] then return end
    local src = sources[id]
    local job
    if src and not src.cache and not src.direct then job = quota.tokens(id) end
    act:set { focus = id, offset = 1, first = page, scanning = job ~= nil, stats = false }
    if not job then return end
    cancel_scan = poll_job(job, function(stats)
        cancel_scan = nil
        if act.state.focus == id then act:set { stats = stats or false, scanning = false } end
    end)
end

local function countdown(w, now, key)
    local s = w.reset and w.reset - now
    -- 满额且没有启动重置窗口时，无需等待；已用过但缺少时间的窗口仍是未知。
    local label
    if not s then label = w.left == 1 and not w.external and "无需重置" or "重置时间未知"
    elseif s <= 0 then label = "等待重置"
    elseif s >= 86400 then
        label = string.format("%d天 %02d:%02d 后重置", s / 86400, s / 3600 % 24, s / 60 % 60)
    else
        label = string.format("%d:%02d:%02d 后重置", s / 3600, s / 60 % 60, s % 60)
    end
    return ui.text(label, { key = key, style = "caption", color = color.secondary, transition = "none" })
end

local function window_tint(row, w)
    if row.error then return color.tertiary end
    if w.label == "周限额" then return row.id == "agy" and lime or aqua end
    return sources[row.id].tint
end

local function right(width, v)
    return ui.hstack { frame = { w = width }, ui.spacer(0), v }
end

local function card(row, wide, page, now)
    local id, data = row.id, row.data
    local src = sources[id]
    local width, side = wide and 416 or 202, wide and 102 or 70
    local glass = ui.canvas(width, 136, function(g)
        g:rect(0, 0, width, 136, { corner = 23, color = g:linear_gradient(0, 0, width, 136,
            {{0, "#FFFFFF58"}, {0.6, "#FFFFFF13"}, {1, "#FFFFFF2B"}}) })
        g:rect(1, 1, width - 2, 134, { corner = 22, color = "#10141F" })
        g:rect(1, 1, width - 2, 134, { corner = 22, color = g:radial_gradient(5, 0, width,
            {{0, src.tint .. "36"}, {1, src.tint .. "03"}}) })
    end)
    local plan = data.plan
    local subtitle = row.error or (data.expiry and "到期 " .. data.expiry)
    if src.cache or src.direct then
        local main = data.main[1]
        subtitle = row.error or data.balance or (main and main.points and string.format("剩余 %g 积分", main.points))
            or (src.cache and "Magpie 缓存" or "套餐余量")
    end
    -- 并排卡没有到期日时，第二行放套餐或模型名，让两张卡的标题和圆环保持对齐。
    if not wide and not subtitle and data.main[1] then subtitle, plan = plan or data.main[1].model, nil end
    local title = ui.hstack { spacing = 7, text(src.name, "title"),
        plan and ui.text(plan, { style = "subtitle", color = color.secondary, frame = { w = "fill" } }) or ui.spacer(0),
        ui.symbol("ChevronRight", { size = 13, color = color.secondary }) }
    local meta = ui.vstack { align = "start", spacing = 1, title,
        subtitle and text(subtitle, "caption", row.error and color.warning or color.secondary) }
    local rings, periods = {}, { align = "start", spacing = wide and 8 or 4, frame = { w = "fill" } }
    for i, w in ipairs(data.main) do
        local key, tint = id .. ":" .. i, window_tint(row, w)
        rings[i] = ring(w, tint, side - (i - 1) * (wide and 24 or 18), wide and 10 or 7, key)
        -- 周期放在模型名前，长名称只占余宽，不能挤掉百分比和倒计时。
        local label = wide and w.model and w.label .. " · " .. w.model or w.label
        local line = { spacing = 6, ui.text(label, { style = "label", frame = { w = "fill" } }),
            text(percent(w), "metric", tint, "left:" .. key) }
        local reset = countdown(w, now, "reset:" .. key)
        if wide then
            line[3] = right(96, reset)
            periods[i] = ui.hstack(line)
        else
            periods[i] = ui.vstack { align = "start", spacing = 0, ui.hstack(line), reset }
        end
    end
    rings[#rings + 1] = logo(id, wide and 38 or 26)
    local dial = ui.zstack { frame = { w = side, h = side }, ui.zstack(rings) }
    local content = (wide or not data.low) and ui.hstack {
        padding = { x = 18 }, spacing = wide and 18 or 12, data.low and dial or logo(id, 40),
        ui.vstack { align = "start", spacing = 14, frame = { w = "fill" }, meta, data.low and ui.vstack(periods) },
    } or ui.vstack { align = "start", spacing = subtitle and 8 or 23, padding = { x = 14 }, meta,
        ui.hstack { spacing = 11, dial, ui.vstack(periods) } }
    return ui.button(ui.zstack { glass, content }, function() scan(id, page) end,
        { key = "show:" .. id, frame = { w = width, h = 136 }, accessible_name = "查看 " .. src.name .. " 详情" })
end

local units = { "", "K", "M", "B", "T", "P" }
local function token_count(n)
    -- 十进制保留至多两位小数，舍入后达到 1000 就升档。
    local i = 1
    while n >= 999.995 and i < #units do
        n, i = n / 1000, i + 1
    end
    return string.format("%.2f", n):gsub("%.?0+$", "") .. units[i]
end

local function tokens(s)
    local stats = object(s.stats)
    local total = number(stats.total)
    local value, note = s.scanning and "统计中…" or "暂无统计"
    if total then
        value = token_count(total)
        if number(stats.sessions) then
            note = stats.sessions .. " 个会话"
        elseif number(stats.input) and number(stats.output) then
            note = "输入 " .. token_count(stats.input) .. "  ·  输出 " .. token_count(stats.output)
        end
    end
    local label = date(stats.date) and "本机 Token 截至 " .. stats.date or "本机累计 Token"
    return ui.hstack { spacing = 9, text(label, "subtitle", color.secondary), text(value, "title", aqua),
        ui.spacer(0), note and text(note, "caption", color.secondary) }
end

local function detail(row, s)
    local data, src = row.data, sources[row.id]
    local back = ui.button(ui.symbol("ChevronLeft"), function()
        stop_scan()
        act:set { focus = false, stats = false, scanning = false }
    end, { key = "back:" .. row.id, accessible_name = "返回订阅", frame = { w = 38, h = 38 } })
    local center = ui.hstack { spacing = 10,
        logo(row.id, 32),
        p.titles(data.plan and src.name .. " · " .. data.plan or src.name, data.expiry and "到期 " .. data.expiry),
    }
    if src.cache or src.direct then
        local read = data.read and os.date("%m/%d %H:%M", data.read) or "时间未知"
        local caption = src.cache and "Magpie 缓存 · " .. read or "套餐直连"
        if data.balance then caption = caption .. " · " .. data.balance end
        if row.error then caption = caption .. " · " .. row.error end
        local lines = { spacing = 6, align = "start", text(caption, "caption", row.error and color.warning or color.secondary) }
        local start = s.offset or 1
        for i = start, math.min(start + 2, #data.windows) do
            local w = data.windows[i]
            local name = w.model and w.model .. " · " .. w.label or w.label
            local value = w.points and string.format("%g 积分 · %s", w.points, percent(w)) or percent(w)
            local reset = w.reset and os.date("%m/%d %H:%M", w.reset) .. " 重置" or "重置时间未知"
            lines[#lines + 1] = ui.hstack { spacing = 8,
                ui.text(name, { style = "label", frame = { w = "fill" } }),
                text(value, "subtitle", window_tint(row, w)), text(reset, "caption", color.secondary) }
        end
        if #data.windows > 3 then
            lines[#lines + 1] = ui.button(text("查看更多周期", "caption"), function()
                act:set { offset = start + 3 <= #data.windows and start + 3 or 1 }
            end, { key = "more:" .. row.id })
        elseif src.cache and data.main[1] and data.main[1].points then
            local w = data.main[1]
            local expiry = w.expires and os.date("%m/%d %H:%M", w.expires) or "未知"
            lines[#lines + 1] = text("最近到期 " .. (w.expiring or "未知") .. " · " .. expiry ..
                "    跨周期保留 " .. (w.kept or "未知"), "caption", color.secondary)
        end
        return back, center, ui.vstack(lines)
    end
    local count = #data.windows
    local lines = { spacing = count <= 3 and 10 or row.error and 2 or 5, align = "start", tokens(s) }
    if row.error then
        lines[2] = text(row.error, "subtitle", color.warning)
    elseif count <= 3 then
        lines[2] = ui.hstack { spacing = 8, text("周期", "caption", color.secondary), ui.spacer(0),
            text("剩余额度", "caption", color.secondary),
            right(100, text("重置倒计时", "caption", color.secondary)),
            right(66, text("重置时间", "caption", color.secondary)) }
    end
    for i, w in ipairs(data.windows) do
        local tint = window_tint(row, w)
        local label = w.model and w.model .. " · " .. w.label or w.label
        lines[#lines + 1] = ui.hstack { spacing = 8,
            ui.text(label, { style = "label", frame = { w = "fill" } }),
            ui.progress(w.left, { color = tint, frame = { w = 54, h = 6 } }),
            right(36, text(percent(w), "metric", tint)),
            right(100, countdown(w, s.now, "detail:" .. i)),
            right(66, text(w.reset and os.date("%m/%d %H:%M", w.reset) or "—", "caption", color.secondary)),
        }
    end
    return back, center, ui.vstack(lines)
end

-- 余额没有固定上限。多平台在同一张钱包卡内按行对照，不按平台拆页。
local function wallet(rows)
    local single = #rows == 1
    local tint = single and sources[rows[1].id].tint or "#384A83"
    local card = ui.canvas(416, 136, function(g)
        g:rect(0, 0, 416, 136, { corner = 24, color = g:linear_gradient(0, 0, 120, 132,
            {{0, "#FFFFFF66"}, {1, "#FFFFFF13"}}) })
        g:rect(1, 1, 414, 134, { corner = 23, color = g:radial_gradient(380, 118, 390,
            {{0, tint .. "D6"}, {0.55, tint .. "68"}, {1, "#10141F"}}) })
        for i = 0, 3 do
            g:arc(410, 184, 105 + i * 20, 199, 72, { width = 1, color = "#FFFFFF20" })
        end
    end)
    local lines = { align = "start", spacing = single and 6 or 9, frame = { w = "fill" }, padding = { x = 20 } }
    for i, row in ipairs(rows) do
        local id, data = row.id, row.data
        local caption = row.error or (single and "可用余额")
        local title = sources[id].name .. (caption and " · " .. caption or "")
        local line = { spacing = 8, logo(id, single and 24 or 21), text(title, "title", row.error and color.warning) }
        local totals = { spacing = 12 }
        for j, item in ipairs(data or {}) do
            totals[j] = text(item.value, single and "kpi" or "title", row.error and color.secondary, id .. ":total:" .. j)
        end
        if data and single then
            lines[2] = ui.hstack(totals)
            if #data == 1 and data[1].detail ~= "" then lines[3] = text(data[1].detail, "subtitle", color.secondary) end
        elseif data then
            line[3], line[4] = ui.spacer(0), ui.hstack(totals)
        end
        lines[i] = ui.hstack(line)
    end
    return ui.zstack { key = "wallets", card, ui.vstack(lines) }
end

local background = ui.canvas(480, 260, function(g)
    g:rect(0, 0, 480, 260, { color = g:linear_gradient(0, 0, 152, 220,
        {{0, "#252534"}, {0.45, "#10111A"}, {1, "#04050A"}}) })
    g:rect(0, 0, 480, 260, { color = g:radial_gradient(440, -52, 255,
        {{0, "#8ACDFF4A"}, {1, "#8ACDFF00"}}) })
end)

local function page_changed(_, key)
    preferred = key
    if key == "overview" or key == "agy" or key == "wallets" then quota.page(key) end
    -- 宿主异步送达翻页事件，收起后才收到时也要更新下一次首显。
    if presentation ~= "expanded" then publish() end
end

local function view(s)
    local summary, cash, problem = {}, {}
    for _, id in ipairs(plans) do
        -- 只安装了 CLI 不能证明已登录。
        local row = s.rows[id]
        if row and row.data then summary[#summary + 1] = row
        elseif row then problem = problem or (sources[id].name .. " · " .. row.error) end
    end
    for _, id in ipairs(wallets) do
        if s.rows[id] then cash[#cash + 1] = s.rows[id] end
    end
    local open, icons, pages = {}, { spacing = 6, frame = { w = "fit" } }, {}
    local focus = s.rows[s.focus]
    -- 每组最多六张订阅卡，避免超出宿主分页和胶囊空间。
    local groups = math.ceil(#summary / 6)
    local group = math.min(s.group or 1, math.max(1, groups))
    local first = (group - 1) * 6 + 1
    local function add(key, page)
        if key == s.first then table.insert(pages, 1, page) else pages[#pages + 1] = page end
    end
    for j = first, math.min(first + 5, #summary) do
        local i, row = j - first + 1, summary[j]
        local id, page = row.id, j <= 2 and "overview" or summary[j - (i - 1) % 2].id
        local key = "compact:" .. id
        open[key], open[key .. ":logo"] = page, page
        local low = row.data.low
        icons[i] = low and ring(low, row.error and color.tertiary or sources[id].tint,
            22, 2, key, logo(id, 13, key .. ":logo")) or logo(id, 20, key)
        if not focus and i % 2 == 1 then
            local second = summary[j + 1]
            add(page, ui.hstack { key = page, spacing = 12, card(row, not second, page, s.now),
                second and card(second, false, page, s.now) })
        end
    end
    local selected, trailing, money_icon = cash[1]
    if selected then
        local id, item = selected.id, selected.data and selected.data[1]
        money_icon = logo(id, 20, "coin:" .. id)
        open["coin:" .. id], open.amount = "wallets", "wallets"
        trailing = ui.hstack { spacing = 5, frame = { w = "fit" }, money_icon,
            text(item and item.value or "—", "label", selected.error and color.tertiary, "amount") }
        if not focus then add("wallets", wallet(cash)) end
    end
    local leading, center, bottom
    if focus then
        leading, center, bottom = detail(focus, s)
    elseif #pages > 1 then
        pages.key, pages.open_from, pages.on_change = "quota", open, page_changed
        bottom = ui.pager(pages)
    elseif #pages == 1 then
        bottom = pages[1]
    else
        icons[1] = s.loading and ui.spinner {} or ui.symbol("Settings")
        bottom = ui.vstack { key = "empty", spacing = 10,
            text(not island.settings.sync and "额度同步已暂停" or s.loading and "正在识别订阅…"
                or problem or not island.settings.automatic and "点击刷新读取额度" or "尚未检测到订阅", "title"),
            text("登录本机客户端，或在设置中添加平台 API Key", "subtitle", color.secondary) }
    end
    local vertical = { spacing = 5, unpack(icons) }
    if money_icon then vertical[#vertical + 1] = money_icon end
    local stamp = s.loading and "刷新中…" or s.stamp and (s.stamp .. " 读取")
    if not leading and stamp then leading = text(stamp, "subtitle", color.secondary) end
    if groups > 1 and not focus then
        leading = ui.button(text(group .. "/" .. groups .. " ›", "subtitle"), function()
            act:set { group = group % groups + 1 }
        end, { key = "group", accessible_name = "下一组账号" })
    end
    return {
        compact = { leading = #icons > 0 and ui.hstack(icons) or trailing,
            trailing = #icons > 0 and trailing or nil, vertical = ui.vstack(vertical) },
        minimal = icons[1] or money_icon,
        expanded = {
            size = "xl", background = background,
            -- 宿主默认居中左栏，右侧弹性留白让返回按钮和更新时间与正文左对齐。
            leading = leading and ui.hstack { spacing = 0, leading, ui.spacer(0) }, center = center,
            trailing = ui.hstack { spacing = 9,
                ui.button(ui.symbol("Refresh"), manual, { key = "refresh", loading = s.loading,
                    accessible_name = "刷新额度与余额", frame = { w = 38, h = 38 } }),
                ui.button(ui.symbol("Settings"), island.open_settings, { key = "settings",
                    accessible_name = "打开 AI 额度设置", frame = { w = 38, h = 38 } }),
            },
            bottom = bottom,
        },
    }
end

local rows, batch, timer, stamp, tick = {}

publish = function()
    local expanded = presentation == "expanded"
    local focus = expanded and rows[act.state.focus] and act.state.focus or false
    if not focus then stop_scan() end
    -- 只有展开且有重置时刻时才走秒钟；每次按绝对时间计算，休眠回来不会累积漂移。
    if tick then tick:cancel(); tick = nil end
    local next_reset
    if expanded then
        for _, row in pairs(rows) do
            for _, w in ipairs(row.data and row.data.windows or {}) do
                if w.reset and w.reset > (stamp or os.time()) and (not next_reset or w.reset < next_reset) then
                    next_reset = w.reset
                end
            end
        end
    end
    if next_reset then
        tick = island.every(1000, function()
            local now = os.time()
            if now >= next_reset and not batch then
                if island.settings.automatic then return refresh(true) end
                return publish()
            end
            act:set { now = now }
        end)
    end
    -- 首次加载可能在已展开时结束；之后宿主按页根 Key 保持位置。
    local opening = not expanded or not next(act.state.rows)
    act:set { rows = rows, loading = batch ~= nil, stamp = stamp and os.date("%H:%M", stamp) or false,
        focus = focus, now = os.time(), first = focus and act.state.first or opening and preferred or false }
    if session and session:is_open() then session:set {} end
end

local function stop()
    stop_scan()
    if tick then tick:cancel(); tick = nil end
    if timer then timer:cancel(); timer = nil end
    local old = batch
    batch = nil
    for _, cancel in ipairs(old or {}) do cancel() end
end

local discover, collect_candidates, clear_discovery
local discovery, candidates, notice

local function schedule()
    local s = island.settings
    if batch or timer or not s.sync or not s.automatic or not (presentation or session) then return end
    local wait = (stamp and stamp + 300 or 0) - os.time()
    if wait <= 0 or wait > 300 then return refresh(true) end
    timer = island.after(wait * 1000, function() timer = nil; refresh(true) end)
end

local function targets(settings)
    local links, blocked = selected(settings)
    local active, accounts = {}, {}
    for _, a in ipairs(object(settings.wallets)) do
        local src = sources[object(a).platform]
        if src and (src.env or src.direct) then accounts[a.platform] = a end
    end
    for _, id in ipairs(native) do
        if settings[id] and not blocked[id] then active[id] = true end
    end
    for _, id in ipairs(wallets) do
        local a = accounts[id]
        if not blocked[id] and (a and a.enabled ~= false or not a and settings.environment and settings["env_" .. id]) then
            active[id] = a or true
        end
    end
    for _, id in ipairs(direct) do
        local a = accounts[id]
        if a and a.enabled ~= false and not blocked[id] then active[id] = a end
    end
    return active, links
end

refresh = function(auto)
    local settings = island.settings
    if batch or not settings.sync or auto and (not settings.automatic or not (presentation or session)) then return end
    stop()
    local current, next_rows = {}, {}
    local active, links = targets(settings)
    local allow_cli = not auto or settings.background_cli
    batch = current
    publish()
    if act.state.focus then scan(act.state.focus) end
    -- 同步返回「未安装」不能提前结束整批。
    local pending = 1
    local function complete()
        pending = pending - 1
        if pending > 0 then return end
        batch, rows, stamp = nil, next_rows, os.time()
        publish()
        schedule()
    end
    local function save(id, data, err, environment)
        if err == "missing" then return end
        if not data then err = err or "暂无读数" end
        if err and rows[id] and err ~= "重置后未读取" and (not data or not data.low and not data.balance) then
            data = rows[id].data or data
        end
        if not data and (sources[id].cache or sources[id].direct) then data = allowance() end
        next_rows[id] = { id = id, data = data, error = err, environment = environment,
            port = settings.port, slot = type(active[id]) == "table" and active[id].key or nil }
    end
    for id, target in pairs(active) do
        local account = type(target) == "table" and target or nil
        if id == "agy" and not allow_cli then
            if rows[id] then save(id, rows[id].data, "上次手动读数") end
        else
            pending = pending + 1
            local cancel = query(id, account, function(data, err)
                if batch ~= current then return end
                save(id, data, err, sources[id].env and not account)
                complete()
            end, allow_cli)
            if cancel then current[#current + 1] = cancel end
        end
    end
    if #links > 0 then
        pending = pending + 1
        local cancel = read_cache(function(items, failure)
            if batch ~= current then return end
            if session and not discovery then collect_candidates(items, failure) end
            for _, a in ipairs(links) do
                local pin = secret(a.slot)
                local data, err = account_reading(items, a.provider, pin)
                save("cache-" .. a.id, data, failure or err)
                next_rows["cache-" .. a.id].suffix = masked_suffix(pin)
            end
            complete()
        end)
        if cancel then current[#current + 1] = cancel end
    end
    complete()
end

manual = function()
    refresh(false)
    if session and not next(object(island.settings.linked)) then discover() end
end

local function first_discovery()
    local s = island.settings
    if session and s.automatic and not next(object(s.linked)) then discover() end
end

local function apply_settings()
    clear_discovery()
    stop()
    configure()
    local settings = island.settings
    local active = targets(settings)
    -- 切为手动时保留可见读数，换密钥、换端口或关停后立即清除。
    for id, row in pairs(rows) do
        local src, account = sources[id], active[id]
        if not settings.sync or not src or (not src.cache and not account)
            or (src.cache and row.port ~= settings.port)
            or row.slot ~= (type(account) == "table" and account.key or nil) then
            rows[id] = nil
        end
    end
    stamp = nil
    publish()
    schedule()
    first_discovery()
end

local function status(id)
    local row = rows[id]
    if not row then return batch and "正在识别…" or stamp and "未检测到" or "等待识别" end
    if row.error then return row.error end
    if row.data.low then return "剩余 " .. percent(row.data.low) end
    return row.data.balance or row.data[1] and row.data[1].value or "暂无读数"
end

local choices = {}
for i, id in ipairs(wallets) do choices[i] = { value = id, label = sources[id].name } end
for _, id in ipairs(direct) do choices[#choices + 1] = { value = id, label = sources[id].name } end
local accounts = f.entities {
    key = "wallets", title = "账户余额与套餐直连", add_label = "添加平台", toggleable = true,
    editor = f.form {
        title = "平台余额与套餐",
        fields = {
            -- 已保存的密钥绑定原平台，防止改选平台后把旧密钥发到别处。
            f.select("platform", "平台", { options = choices, default = "deepseek",
                disabled_when = function(v) return v.key ~= nil end }),
            f.secret("key", "API Key", { required = true, placeholder = "粘贴平台 API Key" }),
        },
        validate = function(v)
            for _, a in ipairs(island.settings.wallets) do
                if a.id == v.id and a.platform ~= v.platform then return "请单独添加新平台" end
                if a.id ~= v.id and a.platform == v.platform then return "已添加该平台，请直接编辑密钥" end
            end
        end,
    },
    item = function(v)
        local src = sources[v.platform]
        local _, blocked = selected(island.settings)
        return { title = src and src.name or "未知平台", subtitle = v.enabled == false and "已停用"
            or blocked[v.platform] and "缓存优先" or status(v.platform) }
    end,
}

-- 发现结果只在设置会话内有效。只提交用户选中的账号，页面没有原始 pin。
clear_discovery = function()
    local old = discovery
    discovery, candidates, notice = nil, nil, nil
    if old and old.cancel then old.cancel() end
end

local function preview_value(data, err)
    if err then return err end
    local w = data.low
    if w and w.points then return string.format("剩余 %g 积分 · %s", w.points, percent(w)) end
    return w and "剩余 " .. percent(w) or data.balance
end

collect_candidates = function(items, failure)
    local settings = island.settings
    candidates = {}
    local seen, missing, counts, usable = {}, 0, {}, 0
    for _, a in ipairs(object(settings.linked)) do
        local pin = secret(object(a).slot)
        if pin then seen[pin] = true end
    end
    for _, item in ipairs(items or {}) do
        local provider, pin = object(item).provider, object(item).pin
        if type(provider) == "string" and provider:match("^[%w_%-]+$") and #provider <= 40 then
            counts[provider] = (counts[provider] or 0) + 1
            if type(pin) ~= "string" or pin == "" or #pin > 1024 then
                missing = missing + 1
            elseif not seen[pin] and not muted(settings, provider) then
                seen[pin] = true
                local name = provider_name(provider) .. " " .. counts[provider]
                local data, err = account_reading(items, provider, pin)
                local ready = data ~= nil and not err
                if ready then usable = usable + 1 end
                candidates[#candidates + 1] = { pin = pin, provider = provider, alias = name,
                    label = name .. masked_suffix(pin), ready = ready,
                    value = preview_value(data, err) }
            end
        end
    end
    notice = failure or ("已发现 " .. #candidates .. " 个未关联账号，" .. usable .. " 个有可用额度" ..
        (missing > 0 and "，跳过 " .. missing .. " 个无稳定标识的账号" or ""))
end

discover = function()
    local settings = island.settings
    if discovery or not session or not settings.sync or not settings.magpie then return end
    local task = {}
    discovery = task
    task.cancel = read_cache(function(items, failure)
        if discovery ~= task then return end
        discovery = nil
        collect_candidates(items, failure)
        if session then session:set {} end
    end)
end

-- 页面仅保留导航状态，账号开关、别名和置顶始终从宿主生效设置读取。
local panel, editing, feedback
local function cache_settings(ctx)
    local s = ctx.settings
    local links = object(s.linked)
    local online = s.sync and s.magpie
    local function show(next_panel, id)
        panel, editing, feedback = next_panel, id, nil
        ctx.session:set {}
    end
    local function back()
        return prefs.action { label = "返回账号", icon = "ChevronLeft", on_click = function() show(nil) end }
    end
    local function save(changes, secrets, done)
        local ok = pcall(ctx.config.commit, { settings = { linked = changes }, secrets = secrets })
        if ok then
            feedback = nil
            if done then panel, editing = nil, nil end
        else
            feedback = "保存失败，原设置已保留。请重试或检查 Windows 凭据管理器。"
        end
        ctx.session:set {}
    end
    local function update(id, field, value)
        local changes, secrets, found = {}, {}
        for _, a in ipairs(object(ctx.settings.linked)) do
            if a.id ~= id then
                changes[#changes + 1] = a
            else
                found = true
                if field then
                    local copy = {}
                    for k, v in pairs(a) do copy[k] = v end
                    copy[field] = value
                    changes[#changes + 1] = copy
                else
                    secrets[a.slot] = false
                end
            end
        end
        if found then save(changes, secrets, not field) end
    end
    local function connect(chosen)
        if not island.settings.sync or not island.settings.magpie then return end
        local changes, secrets, seen = {}, {}, {}
        for _, a in ipairs(object(ctx.settings.linked)) do
            local pin = secret(a.slot)
            if pin then seen[pin] = true end
            changes[#changes + 1] = a
        end
        for _, a in ipairs(chosen) do
            if not seen[a.pin] and not muted(ctx.settings, a.provider) then
                local id = ctx.new_id()
                local slot = "magpie." .. id
                changes[#changes + 1] = { id = id, slot = slot, provider = a.provider, alias = a.alias, enabled = true }
                secrets[slot], seen[a.pin] = a.pin, true
            end
        end
        if next(secrets) then save(changes, secrets, true) end
    end
    local function platform_toggle(provider)
        return prefs.toggle { label = provider_name(provider), value = not muted(s, provider),
            on_change = function(on)
                local paused = {}
                for _, v in ipairs(object(ctx.settings.muted)) do
                    if v ~= provider then paused[#paused + 1] = v end
                end
                if not on then paused[#paused + 1] = provider end
                ctx.config.set("muted", paused)
            end }
    end
    local function section(title, description, actions, children)
        if feedback then table.insert(children, 1, prefs.callout { title = feedback, tone = "warning" }) end
        return prefs.section { title = title, description = description, actions = actions, children = children }
    end

    if panel == "manage" then
        local platforms, seen = {}, {}
        for _, a in ipairs(links) do
            local provider = object(a).provider
            if type(provider) == "string" and not seen[provider] then
                seen[provider] = true
                platforms[#platforms + 1] = platform_toggle(provider)
            end
        end
        local children = { prefs.setting { key = "port" } }
        if #platforms > 0 then
            children[#children + 1] = prefs.section { title = "平台开关",
                description = "暂停整个平台会保留各账号的选择。", children = platforms }
        end
        return section("连接与平台", "仅访问本机 127.0.0.1，默认端口 3425。", { back() }, children)
    end
    local items, counts, enabled, paused = {}, {}, 0, 0
    for _, a in ipairs(links) do
        local provider = object(a).provider
        if type(provider) == "string" then counts[provider] = (counts[provider] or 0) + 1 end
    end
    for _, a in ipairs(links) do
        local provider, id = object(a).provider, object(a).id
        if type(provider) == "string" and type(id) == "string" then
            local name = plan_name(a.alias) or provider_name(provider)
            local off = muted(s, provider)
            if panel == "edit" and editing == id then
                return section(name, provider_name(provider) .. " · 修改后自动保存", { back() }, {
                    prefs.text { id = "alias-" .. id, label = "显示名称", value = name,
                        on_change = function(v)
                            if plan_name(v) then update(id, "alias", v)
                            else feedback = "名称不能为空或过长，请换一个短名称。"; ctx.session:set {} end
                        end },
                    prefs.toggle { label = "置顶显示", value = a.pinned == true,
                        on_change = function(on) update(id, "pinned", on) end },
                    prefs.confirm { label = "解除关联", title = "解除 " .. name .. " 的关联？",
                        message = "将从灵动岛移除这个账号，Magpie 中的登录不受影响。",
                        on_click = function() update(id) end },
                })
            end
            if off then paused = paused + 1 end
            local active = online and not off and a.enabled
            if active then enabled = enabled + 1 end
            local row = rows["cache-" .. id]
            local suffix = counts[provider] > 1 and row and row.suffix or ""
            local value = not online and "同步已暂停" or off and "平台已暂停" or not a.enabled and "已隐藏"
                or row and preview_value(row.data, row.error) or batch and "读取中…" or "等待读取"
            local badges = {}
            if a.pinned then badges[1] = prefs.badge { text = "置顶", tone = "accent" } end
            items[#items + 1] = prefs.entity_item { id = id, title = name .. suffix, subtitle = value, badges = badges,
                status_tone = active and row and row.error and "warning" or "neutral",
                enabled = a.enabled == true, on_edit = function() show("edit", id) end,
                on_toggle = function(on) update(id, "enabled", on) end }
        end
    end

    local function find()
        if discovery or not online then return end
        panel, feedback = "add", nil
        discover()
        ctx.session:set {}
    end
    local manage = prefs.action { label = "连接与平台", on_click = function() show("manage") end }
    local list = { prefs.setting { key = "magpie" } }
    if not online then
        return section("Magpie 账号", not s.sync and "请先在 AI 额度页启用同步。" or "开启后从本机读取额度，已关联账号会保留。",
            { manage }, list)
    end
    if #items > 0 and panel ~= "add" then
        local hint = "已开启同步 " .. enabled .. " / " .. #items .. " 个账号"
        if paused > 0 then hint = hint .. "    " .. paused .. " 个账号随平台暂停" end
        if not s.automatic then hint = hint .. "    请在 AI 额度页手动刷新" end
        list[#list + 1] = prefs.collection { id = "linked", items = items }
        return section("Magpie 账号", hint, {
            prefs.action { label = "添加账号", on_click = find, disabled = batch ~= nil }, manage,
        }, list)
    end

    local ready, available, other = {}, {}, {}
    for i, a in ipairs(candidates or {}) do
        local target = a.ready and available or other
        if a.ready then ready[#ready + 1] = a end
        target[#target + 1] = prefs.entity_item { id = "found-" .. i, title = a.label, subtitle = a.value,
            enabled = false, on_toggle = function(on) if on then connect({ a }) end end }
    end
    if #items > 0 then list = {} end
    local actions = { #items > 0 and back() or manage,
        prefs.action { label = "读取账号", on_click = find, loading = discovery ~= nil, disabled = batch ~= nil } }
    if #ready > 0 then
        list[#list + 1] = prefs.action { label = "一键显示可用账号（" .. #ready .. "）", style = "primary",
            on_click = function() connect(ready) end }
        list[#list + 1] = prefs.collection { id = "available", items = available }
    end
    if #other > 0 then
        list[#list + 1] = prefs.section { title = "暂时没有新读数",
            children = { prefs.collection { id = "unavailable", items = other } } }
    end
    local hint = discovery and "正在读取本机账号…" or notice or "点读取账号查看本机缓存，选择要显示的账号。"
    if notice == "Magpie 离线" then hint = "无法连接 Magpie，请检查运行状态及端口后重新读取。" end
    return section("添加 Magpie 账号", hint, actions, list)
end

local mount = f.page {
    close = function()
        clear_discovery()
        panel, editing, feedback = nil, nil, nil
        session = nil
        if not presentation then stop(); publish() end
    end,
    tabs = { { id = "quota", title = "AI 额度", children = {
        function(ctx)
            local items, found = { prefs.setting { key = "sync" }, prefs.setting { key = "automatic" },
                prefs.setting { key = "background_cli" } }, {}
            local _, blocked = selected(ctx.settings)
            for _, id in ipairs(native) do
                items[#items + 1] = prefs.setting { key = id }
                if ctx.settings[id] then found[#found + 1] = sources[id].name .. " " .. (blocked[id] and "缓存优先" or status(id)) end
            end
            return prefs.section { title = "同步与本机订阅", description = table.concat(found, "   "),
                actions = { prefs.action { label = "刷新", icon = "Refresh", loading = batch ~= nil,
                    disabled = not ctx.settings.sync, on_click = manual } },
                children = items }
        end,
        accounts,
        function()
            local list = { prefs.setting { key = "environment" } }
            for _, id in ipairs(wallets) do
                if island.settings.environment then list[#list + 1] = prefs.setting { key = "env_" .. id } end
                if rows[id] and rows[id].environment then
                    list[#list + 1] = prefs.key_value { label = sources[id].name, value = status(id) }
                end
            end
            return prefs.section { title = "环境变量", children = list }
        end,
    } }, { id = "cache", title = "Magpie", children = { cache_settings } } },
}

island.preferences { mount = function(ctx)
    -- 从托盘直接打开设置时可能还没有呈现过胶囊。
    session = ctx.session
    schedule()
    first_discovery()
    -- 只替换密钥时槽名不变，宿主会合并相同的 settings。提交成功后立即清掉旧账号的余额。
    local commit = ctx.config.commit
    ctx.config.commit = function(draft)
        local before = ctx.settings.wallets
        for _, a in ipairs(object(draft.settings.wallets)) do
            if object(sources[a.platform]).direct then
                local existing = false
                for _, old in ipairs(before) do if a.id == old.id then existing = true end end
                if not existing then a.enabled = false end
            end
        end
        commit(draft)
        for _, a in ipairs(before) do
            if draft.secrets and draft.secrets[a.key] then
                rows[a.platform] = nil
                return apply_settings()
            end
        end
    end
    return mount(ctx)
end }

island.preview(function(request)
    if request.kind ~= "activity" or request.channel ~= "usage" then return end
    local now = os.time { year = 2026, month = 12, day = 16, hour = 14, min = 32, sec = 0 }
    local function sample_plan(id, plan, expiry, short, weekly, model)
        local a = { label = "5 小时", left = short, reset = now + (id == "codex" and 7052 or 12780), model = model }
        local b = { label = "周限额", left = weekly, reset = now + (id == "codex" and 201600 or 398580), model = model }
        return { id = id, data = { plan = plan, expiry = expiry, main = {a,b}, windows = {a,b}, low = a.left < b.left and a or b } }
    end
    local sample = {
        codex = sample_plan("codex", "Plus", "2027-01-09 16:00", 0.76, 0.53),
        claude = sample_plan("claude", "Max 5x", nil, 0.56, 0.82),
        agy = sample_plan("agy", nil, nil, 0.31, 0.74, "Gemini"),
        deepseek = { id = "deepseek", data = { { value = "¥128.36", detail = "现金 ¥100.00   赠金 ¥28.36" } } },
    }
    return { view = view { rows = sample, now = now, stamp = "14:32" }, accent = aqua }
end)

act = island.activity { id = "usage", channel = "usage", accent = aqua, view = view, state = { rows = rows } }
island.on("presentation", function(id, mode)
    if id ~= "usage" or mode == presentation then return end
    local expanded = presentation == "expanded"
    presentation = mode
    if not mode and not session then stop() end
    if expanded or mode == "expanded" or not mode then publish() end
    if mode then schedule() end
end)
island.on("settings", apply_settings)
island.on("unload", function() clear_discovery(); stop() end)
