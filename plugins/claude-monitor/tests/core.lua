-- 用内存文件回放会话状态，不读取本机的 Claude 数据。
local core = require "cm_core"
local function eq(a, b, m) if a ~= b then error((m or "") .. " expected " .. tostring(b) .. " got " .. tostring(a), 2) end end
eq(core.decode('{"a":[1,{"b":"\\u4e2d\\ud83d\\ude00\\n"}],"c":null,"d":true}').a[2].b, "中😀\n")
eq(core.decode('{"a":'), nil)
eq(core.epoch "2026-12-30T08:21:12.985Z", 1798618872)
eq(core.epoch "2024-02-29T00:00:00Z", 1709164800)
eq(core.slug "C:\\my project_1", "C--my-project-1")
eq(core.clean("中文中文", 7), "中文…")
local files, alive = {}, true
local fs = { list = function(p) return p:find "sessions" and { "7.json", "x.json" } or { "other" } end,
  exists = function(p) return files[p] ~= nil end, alive = function() return alive end,
  read = function(p, o, max) local d = files[p]; if not d then return end
    if o < 0 then o = math.max(0, #d + o) end; return d:sub(o + 1, o + max), #d, o end }
local log = "R\\projects\\D--a\\s.jsonl"
local function status(s) files["R\\sessions\\7.json"] = '{"sessionId":"s","cwd":"D:\\\\a","name":"n","status":"' .. s .. '","statusUpdatedAt":1000}' end
local poll, read = core.monitor(fs, "R")
local function state() local r = poll(100)[1]; return r and r.state, r end
status "idle"; eq(state(), "idle")
status "busy"; files[log] = ""; eq(state(), "request")
local function put(l) files[log] = files[log] .. l end
put '{"type":"api-request","timestamp":"2026-12-30T08:21:12.985Z","querySource":"repl_main_thread","params":{"model":"m"}}\n'
eq(state(), "request")
put '{"message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{"file_path":"D:\\\\x\\\\y.lua"}}]},"timestamp":"2026-12-30T08:21:13Z"}\n'
local s, r = state(); eq(s, "run"); eq(r.tool, "Read"); eq(r.detail, "y.lua")
put '{"type":"call-started","timestamp":"2026-12-30T08:21:14Z","toolUseId":"t2","name":"Bash","input":{"command":"ls","description":"List"}}\n'
s, r = state(); eq(r.count, 2)
put '{"message":{"role":"user","content":[{"tool_use_id":"t1","type":"tool_result","content":"\\"tool_use_id\\":\\"t2\\""}]}}\n'
s, r = state(); eq(r.tool, "Bash"); eq(r.count, 1)
put '{"message":{"role":"user","content":[{"tool_use_id":"t2",'; eq(state(), "run", "partial line")
put '"type":"tool_result"}]}}\n'; eq(state(), "request")
put '{"type":"call-started","timestamp":"2026-12-30T08:21:14Z","toolUseId":"t3","name":"AskUserQuestion","input":{}}\n'
eq(state(), "wait")
status "waiting"; eq(state(), "wait"); status "shell"; eq(state(), "shell")
status "idle"; eq(state(), "done"); eq(state(), "done"); read "7:s"; eq(state(), "idle")
status "busy"; state(); status "idle"; eq(state(), "done"); status "busy"; eq(state(), "wait"); read "7:s"; status "shell"; eq(state(), "shell")
files["R\\sessions\\7.json"] = '{"sess'; eq(state(), "shell", "half-written file")
alive = false; eq(state(), nil)
