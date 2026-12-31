-- 请求解析与路由均为模拟输入。验证鉴权、字段校验、待确认落定和错误的路径与谓词。
package.path = "plugins/ai-bridge/?.lua;" .. package.path
local work = require "work"

local payloads = {}
local json = {
    quote = function(value) return '"' .. tostring(value):gsub('"', '\\"') .. '"' end,
    decode = function(bytes)
        local value = payloads[bytes]
        if value == nil then error("bad json", 0) end
        return value
    end,
}
local proto = require "proto"

local function parse(text) return proto.parse(text) end

local request = parse("POST /v1/work?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 2\r\n\r\n{}")
assert(request and request.method == "POST" and request.path == "/v1/work")
assert(request.query == "x=1" and request.body == "{}" and request.headers.host == "a")
local broken, why = parse("POST /v1/work HTTP/1.1\r\nContent-Length: 4\r\n\r\n{}")
assert(broken == nil and why == "incomplete")
local bad, bad_why = parse("GET /v1/work\r\n\r\n")
assert(bad == nil and bad_why == "bad_request")
local big, big_why = parse("POST /v1/work HTTP/1.1\r\nContent-Length: 70000\r\n\r\n")
assert(big == nil and big_why == "too_large")
local _, long_header = parse("GET /v1/work HTTP/1.1\r\nX-Test: " .. string.rep("a", 8192) .. "\r\n\r\n")
assert(long_header == "too_large")
local chunked, chunked_why = parse("POST /v1/work HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n")
assert(chunked == nil and chunked_why == "unsupported")

local state = work.new(1000)
local notified = {}
local context = {
    json = json, work = state, token = "s3cret", keep = 600,
    now = function() return 1000 end,
    notify = function(title, detail)
        if title == "太频繁" then return nil, "too_frequent" end
        notified[#notified + 1] = { title = title, detail = detail }
        return true
    end,
    doubao = { snapshot = function() return { linked = false } end },
}
local function call(method, path, body, headers)
    return proto.route(context, {
        method = method, path = path, query = "", headers = headers or {}, body = body or "",
    })
end

local status = call("GET", "/v1/health")
assert(status == 401)
assert(proto.route(context, parse("GET /v1/health?token=s3cret HTTP/1.1\r\n\r\n")) == 401)
status = call("GET", "/v1/health", nil, { ["x-island-token"] = "wrong" })
assert(status == 401)
local ok, body = call("GET", "/v1/health", nil, { ["x-island-token"] = "s3cret" })
assert(ok == 200 and body:find('"unlinked"', 1, true) and body:find('"asks":0', 1, true))

local auth = { ["x-island-token"] = "s3cret" }
payloads["{}"] = { marker = 1 }
local empty, empty_body = call("POST", "/v1/work", "{}", auth)
assert(empty == 400 and empty_body:find("标题", 1, true))

payloads['{"title":"整理发票","state":"running"}'] = { title = "整理发票", state = "running" }
local created, created_body = call("POST", "/v1/work", '{"title":"整理发票","state":"running"}', auth)
assert(created == 200 and created_body:find("整理发票", 1, true))
assert(#work.list(state) == 1)

payloads['{"title":"x","state":"paused"}'] = { title = "x", state = "paused" }
local wrong_state, wrong_body = call("POST", "/v1/work", '{"title":"x","state":"paused"}', auth)
assert(wrong_state == 400 and wrong_body:find("running", 1, true))

payloads['{"title":"x","progress":2}'] = { title = "x", progress = 2 }
assert(call("POST", "/v1/work", '{"title":"x","progress":2}', auth) == 400)

payloads['{"title":"要删吗","detail":"删除 3 个缓存文件"}'] = { title = "要删吗", detail = "删除 3 个缓存文件" }
local ask_ok, ask_body = call("POST", "/v1/asks", '{"title":"要删吗","detail":"删除 3 个缓存文件"}', auth)
assert(ask_ok == 200 and ask_body:find('"pending"', 1, true))
local ask_id = work.pending(state, 1000)[1].id
local got, got_body = call("GET", "/v1/asks/" .. ask_id, nil, auth)
assert(got == 200 and got_body:find('"pending"', 1, true))

-- 落定后再读：状态从工作项状态机来，路由只做投影。
work.decide(state, ask_id, "approved", 1001)
local settled, settled_body = call("GET", "/v1/asks/" .. ask_id, nil, auth)
assert(settled == 200 and settled_body:find('"approved"', 1, true) and settled_body:find('"decision"', 1, true))
payloads["duplicate"] = { id = ask_id, title = "重复的请求" }
assert(call("POST", "/v1/asks", "duplicate", auth) == 409)
assert(work.get_ask(state, ask_id, 1002).state == "approved")
assert(call("GET", "/v1/asks/../v1/work", nil, auth) == 404)
assert(call("GET", "/v1/asks", nil, auth) == 200 and select(2, call("GET", "/v1/asks", nil, auth)):find('"items":%[%]'))

local task_id = work.list(state)[1].id
assert(call("POST", "/v1/work/" .. task_id, nil, auth) == 405)
assert(call("DELETE", "/v1/work/" .. task_id, nil, auth) == 200)
assert(call("DELETE", "/v1/work/" .. task_id, nil, auth) == 404)

payloads['{"title":"跑完了"}'] = { title = "跑完了" }
assert(call("POST", "/v1/notify", '{"title":"跑完了"}', auth) == 200)
assert(#notified == 1 and notified[1].title == "跑完了")
payloads['{"title":"太频繁"}'] = { title = "太频繁" }
assert(call("POST", "/v1/notify", '{"title":"太频繁"}', auth) == 429)

assert(call("GET", "/v1/nothing", nil, auth) == 404)
assert(call("GET", "/v1/work", nil, auth) == 200)

context.token = ""
assert(select(1, call("GET", "/v1/health")) == 200)
