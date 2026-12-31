-- HTTP/1.1 的请求解析与路由。与套接字、宿主解耦：测试可注入 json 编解码和时间源。
local work = require "work"

local M = {}

M.MAX_HEAD = 8192
M.MAX_BODY = 65536

local function split_array(list)
    local out, count = {}, 0
    if type(list) ~= "table" then return out end
    for key in pairs(list) do
        if type(key) == "number" and key > count and key == math.floor(key) then count = key end
    end
    for index = 1, count do out[index] = list[index] end
    return out
end

-- 单行文本：去掉首尾空白，拒绝控制字符和超长输入。返回 nil, 原因 时由调用方回 400。
local function text(value, limit)
    if type(value) ~= "string" then return nil, "invalid" end
    local cleaned = value:match("^%s*(.-)%s*$")
    if cleaned == "" then return nil, "empty" end
    if #cleaned > limit then return nil, "too_long" end
    if cleaned:find("%c") then return nil, "invalid" end
    return cleaned
end

local function number(value, min, max)
    if type(value) ~= "number" or value ~= value or value < min or value > max then return nil end
    return value
end

function M.parse(buf)
    if type(buf) ~= "string" or buf == "" then return nil, "incomplete" end
    local head_end = buf:find("\r\n\r\n", 1, true)
    if not head_end then
        if #buf > M.MAX_HEAD then return nil, "too_large" end
        return nil, "incomplete"
    end
    if head_end - 1 > M.MAX_HEAD then return nil, "too_large" end
    local head = buf:sub(1, head_end - 1)
    local rest = buf:sub(head_end + 4)
    local line_end = head:find("\r\n", 1, true)
    local request_line = line_end and head:sub(1, line_end - 1) or head
    local method, target, version = request_line:match("^(%u+) (%S+) HTTP/(%d+%.%d+)$")
    if not method then return nil, "bad_request" end
    local headers = {}
    local block = line_end and head:sub(line_end + 2) or ""
    for line in (block .. "\r\n"):gmatch("([^\r\n]*)\r\n") do
        if line == "" then break end
        -- 续行、无冒号的行和超长头部一律按坏请求处理，避免绕过大小上限。
        if line:sub(1, 1) == " " or line:sub(1, 1) == "\t" then return nil, "bad_request" end
        local name, value = line:match("^([%w%-_%.]+):[ \t]*(.-)[ \t\r]*$")
        if not name then return nil, "bad_request" end
        local key = name:lower()
        if headers[key] == nil then headers[key] = value end
    end
    if headers["transfer-encoding"] then return nil, "unsupported" end
    local length = 0
    if headers["content-length"] then
        length = tonumber(headers["content-length"])
        if not length or length < 0 or length ~= math.floor(length) then return nil, "bad_request" end
        if length > M.MAX_BODY then return nil, "too_large" end
    end
    if #rest < length then return nil, "incomplete" end
    local path, query = target:match("^([^?]*)%??(.*)$")
    return {
        method = method, target = target, path = path or target, query = query or "",
        version = version, headers = headers, body = rest:sub(1, length),
    }
end

-- 路径参数只取一层，避免把查询串或更长路径拼进 ID。
local function path_id(path, prefix)
    if path:sub(1, #prefix) ~= prefix then return nil end
    local rest = path:sub(#prefix + 1)
    if rest == "" or rest:find("/", 1, true) then return nil end
    return rest
end

local function quote(json, value)
    if value == nil then return "null" end
    return assert(json.quote(value))
end

local function field(json, name, value)
    return ',"' .. name .. '":' .. quote(json, value)
end

local function task_json(json, task)
    local parts = {
        '{"id":' .. quote(json, task.id),
        field(json, "source", task.source or "local"),
        field(json, "state", task.state or "running"),
        field(json, "title", task.title or ""),
    }
    if task.detail then parts[#parts + 1] = field(json, "detail", task.detail) end
    if task.progress then parts[#parts + 1] = ',"progress":' .. string.format("%.3f", task.progress) end
    parts[#parts + 1] = ',"updated":' .. string.format("%d", task.updated or 0)
    parts[#parts + 1] = "}"
    return table.concat(parts)
end

local function ask_json(json, ask)
    local parts = {
        '{"id":' .. quote(json, ask.id),
        field(json, "state", ask.state),
        field(json, "title", ask.title or ""),
    }
    if ask.detail then parts[#parts + 1] = field(json, "detail", ask.detail) end
    if ask.source then parts[#parts + 1] = field(json, "source", ask.source) end
    if ask.options then
        local rendered = {}
        for index, option in ipairs(ask.options) do
            rendered[index] = '{"key":' .. quote(json, option.key) .. ',"label":' .. quote(json, option.label) .. "}"
        end
        parts[#parts + 1] = ',"options":[' .. table.concat(rendered, ",") .. "]"
    end
    if ask.decision then parts[#parts + 1] = field(json, "decision", ask.decision) end
    if ask.choice then parts[#parts + 1] = field(json, "choice", ask.choice) end
    parts[#parts + 1] = ',"expires":' .. string.format("%d", ask.expires or 0)
    if ask.decided_at then parts[#parts + 1] = ',"decided_at":' .. string.format("%d", ask.decided_at) end
    parts[#parts + 1] = "}"
    return table.concat(parts)
end

local function list_json(json, items, render)
    local out = {}
    for index, item in ipairs(items) do out[index] = render(json, item) end
    return "[" .. table.concat(out, ",") .. "]"
end

local function fail(json, status, code, extra)
    local body = '{"error":' .. quote(json, code)
    if extra then body = body .. field(json, "message", extra) end
    return status, body .. "}"
end

local function decode(json, req)
    local ok, data = pcall(json.decode, req.body)
    if not ok or type(data) ~= "table" then return nil end
    if next(data) == nil then return nil end
    return data
end

local function read_task(st, data, now, json)
    local title, reason = text(data.title, 120)
    if not title then return nil, '任务标题无效（' .. tostring(reason) .. "）" end
    local source = data.source
    if source ~= nil then
        source = text(source, 32)
        if not source then return nil, "来源名称无效" end
    end
    local state = data.state
    if state ~= nil then
        if type(state) ~= "string" or not work.STATES[state] then return nil, "状态只有 running、waiting、done、failed" end
    end
    local detail
    if data.detail ~= nil then
        if type(data.detail) ~= "string" or #data.detail > 4000 then return nil, "说明过长" end
        detail = data.detail
    end
    local progress
    if data.progress ~= nil then
        progress = number(data.progress, 0, 1)
        if not progress then return nil, "进度须为 0 到 1 之间的数字" end
    end
    local id
    if data.id ~= nil then
        id = text(data.id, 64)
        if not id then return nil, "任务 ID 无效" end
    end
    return work.upsert(st, {
        id = id, title = title, source = source, state = state, detail = detail, progress = progress,
    }, now)
end

local function read_ask(st, data, now)
    local title, reason = text(data.title, 120)
    if not title then return nil, '待确认标题无效（' .. tostring(reason) .. "）" end
    local detail
    if data.detail ~= nil then
        if type(data.detail) ~= "string" or #data.detail > 4000 then return nil, "说明过长" end
        detail = data.detail
    end
    local options, count = nil, 0
    if data.options ~= nil then
        if type(data.options) ~= "table" then return nil, "选项须为数组" end
        options = {}
        for _, raw in ipairs(split_array(data.options)) do
            local value = type(raw) == "table" and raw or { label = raw }
            local label = text(value.label, 48)
            if not label then return nil, "选项名称无效" end
            count = count + 1
            if count > 4 then return nil, "选项最多 4 个" end
            options[count] = { key = tostring(count), label = label }
        end
    end
    local ttl = 3600
    if data.ttl ~= nil then
        ttl = number(data.ttl, 30, 86400)
        if not ttl then return nil, "有效期须为 30 到 86400 秒" end
    end
    local source, id
    if data.source ~= nil then
        source = text(data.source, 32)
        if not source then return nil, "来源名称无效" end
    end
    if data.id ~= nil then
        id = text(data.id, 64)
        if not id then return nil, "待确认 ID 无效" end
    end
    return work.add_ask(st, { id = id, title = title, detail = detail, options = options, ttl = ttl, source = source }, now)
end

-- 路由只做校验和组装响应；界面刷新、提醒和豆包读数由调用方在返回后决定。
function M.route(ctx, req)
    local json, now = ctx.json, ctx.now and ctx.now() or os.time()
    local function pause(code, message) return fail(json, code, message) end
    if ctx.token and ctx.token ~= "" and req.headers["x-island-token"] ~= ctx.token then
        return fail(json, 401, "unauthorized")
    end
    local st, path, method = ctx.work, req.path, req.method

    if path == "/v1/health" then
        if method ~= "GET" then return fail(json, 405, "method_not_allowed") end
        local counts = work.counts(st, now)
        local doubao = ctx.doubao and ctx.doubao.snapshot() or { linked = false }
        return 200, table.concat({
            '{"ok":true',
            field(json, "name", "AI 工作桥"),
            field(json, "version", ctx.version or "0.1.0"),
            ',"tasks":' .. counts.tasks,
            ',"running":' .. counts.running,
            ',"failed":' .. counts.failed,
            ',"asks":' .. counts.asks,
            field(json, "doubao", doubao.linked and "linked" or "unlinked"),
            ',"uptime":' .. string.format("%d", now - (st.started or now)),
            "}",
        })
    end

    if path == "/v1/work" then
        if method == "GET" then
            return 200, '{"items":' .. list_json(json, work.list(st), task_json) .. "}"
        elseif method == "POST" then
            local data = decode(json, req)
            if not data then return pause(400, "body 须为 JSON 对象") end
            local task, reason = read_task(st, data, now, json)
            if not task then return pause(400, reason) end
            return 200, '{"item":' .. task_json(json, task) .. "}"
        end
        return fail(json, 405, "method_not_allowed")
    end

    local work_id = path_id(path, "/v1/work/")
    if work_id then
        if method ~= "DELETE" then return fail(json, 405, "method_not_allowed") end
        if not work.remove(st, work_id) then return pause(404, "missing") end
        return 200, '{"ok":true}'
    end

    if path == "/v1/asks" then
        if method == "GET" then
            return 200, '{"items":' .. list_json(json, work.pending(st, now), ask_json) .. "}"
        elseif method == "POST" then
            local data = decode(json, req)
            if not data then return pause(400, "body 须为 JSON 对象") end
            local ask, reason = read_ask(st, data, now)
            if reason == "duplicate" then return pause(409, reason) end
            if not ask then return pause(400, reason) end
            return 200, '{"ask":' .. ask_json(json, ask) .. "}", ask
        end
        return fail(json, 405, "method_not_allowed")
    end

    local ask_id = path_id(path, "/v1/asks/")
    if ask_id then
        if method ~= "GET" then return fail(json, 405, "method_not_allowed") end
        local ask = work.get_ask(st, ask_id, now)
        if not ask then return pause(404, "missing") end
        return 200, '{"ask":' .. ask_json(json, ask) .. "}"
    end

    if path == "/v1/notify" then
        if method ~= "POST" then return fail(json, 405, "method_not_allowed") end
        local data = decode(json, req)
        if not data then return pause(400, "body 须为 JSON 对象") end
        local title, reason = text(data.title, 120)
        if not title then return pause(400, "标题无效（" .. tostring(reason) .. "）") end
        local detail
        if data.detail ~= nil then
            if type(data.detail) ~= "string" or #data.detail > 4000 then return pause(400, "说明过长") end
            detail = data.detail
        end
        if not ctx.notify then return pause(503, "unavailable") end
        local ok, reason2 = ctx.notify(title, detail)
        if not ok then return pause(429, reason2 or "busy") end
        return 200, '{"ok":true}'
    end

    if path == "/v1/doubao" then
        if method ~= "GET" then return fail(json, 405, "method_not_allowed") end
        if not ctx.doubao then return pause(503, "unavailable") end
        local snapshot = ctx.doubao.snapshot()
        local parts = {
            '{"linked":' .. (snapshot.linked and "true" or "false"),
            ',"read_at":' .. string.format("%d", snapshot.read_at or 0),
        }
        if snapshot.plan then parts[#parts + 1] = field(json, "plan", snapshot.plan) end
        if snapshot.windows then
            local windows = {}
            for index, window in ipairs(snapshot.windows) do
                windows[index] = table.concat({
                    '{"label":' .. quote(json, window.label),
                    ',"left":' .. string.format("%.3f", window.left),
                    window.reset and (',"reset":' .. string.format("%d", window.reset)) or "",
                    "}",
                })
            end
            parts[#parts + 1] = ',"windows":[' .. table.concat(windows, ",") .. "]"
        end
        if snapshot.note then parts[#parts + 1] = field(json, "note", snapshot.note) end
        if snapshot.error then parts[#parts + 1] = field(json, "error", snapshot.error) end
        return 200, table.concat(parts) .. "}"
    end

    return pause(404, "not_found")
end

return M
