--[[
==IslandPlugin==
@id          ai-bridge
@name        AI 工作桥
@description 本机 AI 通过 127.0.0.1 上的 HTTP 把任务、进度和待确认推到岛上，同时展示豆包接入状态与额度。
@version     0.1.0
@author      NodeLane
@api         1
@min_host    0.4.16
@icon        ai-bridge.store/icon.png
@tags        效率 AI 开发
==/IslandPlugin==

==Settings==
[port]
type = "number"
label = "桥接端口"
description = "默认只在 127.0.0.1 上监听，改端口后本机 AI 的推送地址要同步修改。"
default = 4571
min = 1024
max = 65535
step = 1

[allow_lan]
type = "toggle"
label = "允许局域网访问"
description = "先设置访问令牌。开启后监听所有 IPv4 接口，请仅在可信网络使用。"
default = false

[keep_done]
type = "slider"
label = "已结束工作项保留"
description = "完成或失败的工作项在岛上保留的时长，待确认事项按各自有效期落定。"
default = 10
min = 1
max = 120
step = 1
unit = "分钟"

[bridge]
type = "custom"
label = "桥接凭据"
default = {}

[doubao]
type = "custom"
label = "豆包接入"
default = {}
==/Settings==

==Channels==
[work]
label = "AI 工作"
description = "本机 AI 的任务进度与待确认事项。"
kind     = "activity"
resident = "always"

[ask]
label = "AI 待确认"
description = "AI 需要批准或拒绝时提醒。"
kind  = "alert"
level = "banner"

[notice]
label = "AI 通知"
description = "AI 推过来的短提示。"
kind  = "alert"
level = "peek"
==/Channels==
]]

local json = require "island.json"
local net = require "net"
local proto = require "proto"
local work = require "work"
local views = require "views"
local doubao = require "doubao"
local prefs = require "prefs"

local VERSION = "0.1.0"
-- 宿主没有可等待的套接字句柄，桥只能按固定间隔做非阻塞轮询；每次 tick 只处理少量连接并立刻返回，
-- 200 ms 间隔在可接受延迟内把唤醒次数压到最低。
local POLL_MS = 200
local MAX_FAILURES = 5

local settings = island.settings

local function integer(value, fallback, min, max)
    local number = tonumber(value)
    if not number or number ~= number then return fallback end
    number = math.floor(number)
    if number < min or number > max then return fallback end
    return number
end

local port = integer(settings.port, 4571, 1024, 65535)
local keep = integer(settings.keep_done, 10, 1, 120) * 60

local slot = settings.bridge.token
local token = slot and island.secrets.get(slot)

local state = work.new(os.time())
local asked = {}
local page = 1
local clock = 0
local last_prune = 0
local last_notice = 0
local failures = 0
local act, server, reason, timer

local actions = {}

function actions.open_settings()
    island.open_settings()
end

local function publish()
    local now = os.time()
    for id, handle in pairs(asked) do
        local ask = work.get_ask(state, id, now)
        if not ask or ask.state ~= "pending" then
            asked[id] = nil
            handle:dismiss()
        end
    end
    act:set {
        tasks = work.list(state),
        asks = work.pending(state, now),
        doubao = doubao.snapshot(),
        bridge = server and (server.host .. ":" .. server.port) or ("未监听 · " .. tostring(reason)),
        page = page,
    }
end

function actions.set_page(value)
    page = value
    act:set { page = page }
end

function actions.refresh_doubao()
    doubao.read(true, publish)
end

function actions.decide(id, decision)
    local ask, err = work.decide(state, id, decision, os.time())
    if not ask then
        island.log.warn("AI 工作桥无法落定待确认", tostring(id), tostring(err))
    end
    publish()
end

local function raise_ask(ask)
    local handle
    handle = island.alert {
        id = "ask:" .. ask.id,
        channel = "ask",
        view = views.ask_alert(ask),
        on_click = function()
            page = 2
            act:set { page = page, selected = ask.id }
            island.expand(act)
        end,
        on_end = function()
            if asked[ask.id] == handle then asked[ask.id] = nil end
        end,
    }
    asked[ask.id] = handle
end

local function push_notice(title, detail)
    local now = os.time()
    if now - last_notice < 2 then return nil, "too_frequent" end
    last_notice = now
    island.alert {
        id = "notice:" .. string.format("%d", now),
        channel = "notice",
        view = views.notice_alert(title, detail),
    }
    return true
end

local function serve(request)
    local status, body, ask = proto.route({
        json = json, work = state, doubao = doubao, token = token,
        notify = push_notice, version = VERSION,
        now = function() return os.time() end,
    }, request)
    -- 只在写入时更新，不让客户端轮询重新弹出已经关闭的横幅。
    if status == 200 and request.method ~= "GET" and request.path ~= "/v1/notify" then
        if ask then raise_ask(ask) end
        publish()
    end
    return status, body
end

island.preferences { mount = prefs.mount }
island.preview(views.preview)
act = island.activity {
    id = "work",
    channel = "work",
    state = {},
    accent = island.ui.color.accent,
    view = function(s) return views.build(s, actions) end,
}

-- 展开时顺手刷一次豆包读数；限频和去重都在 doubao 里，展开本身不会连发请求。
island.on("presentation", function(id, presentation)
    if id == "work" and presentation == "expanded" then doubao.read(false, publish) end
end)

local function stop()
    if server then server:close(); server = nil end
    if timer then timer:cancel(); timer = nil end
end

island.on("unload", function()
    stop()
    doubao.stop()
end)

if (settings.allow_lan or slot) and (not token or token == "") then
    reason = "请在桥接设置中配置访问令牌"
else
    server, reason = net.start {
        host = settings.allow_lan and "0.0.0.0" or "127.0.0.1",
        port = port,
        route = serve,
        parse = proto.parse,
        on_error = function(message) island.log.warn("AI 工作桥请求失败", message) end,
    }
    if reason == "bind" then reason = "端口被占用" end
end
if not server then island.log.warn("AI 工作桥未监听端口", port, reason) end
publish()
if not server then return end

timer = island.every(POLL_MS, function()
    clock = clock + POLL_MS
    local now = os.time()
    if now ~= last_prune then
        last_prune = now
        if work.prune(state, now, keep) then publish() end
    end
    local ok, err = pcall(function() server:tick(clock) end)
    if ok then
        failures = 0
        return
    end
    failures = failures + 1
    island.log.warn("AI 工作桥轮询失败", tostring(err))
    if failures == MAX_FAILURES then
        stop()
        reason = "轮询失败"
        publish()
    end
end)
