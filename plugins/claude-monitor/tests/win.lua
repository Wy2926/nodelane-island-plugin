-- 替换 cm_win.lua：会话来自内存，不访问本机进程、窗口和 Claude 数据。
local ffi = require "ffi"
ffi.cdef [[
  void *__stdcall CreateEventW(void *, int, int, const uint16_t *);
  int __stdcall CloseHandle(void *);
]]
local M, code, seen, open = {}, 0, 0x40000000, {}
local status = { [101] = "busy", [102] = "idle" }

-- 联测发来 "101 idle"、"code 2" 或 "seen 1"。
island.on("step", function(input)
  local key, value = input:match "^(%w+) (%w+)$"
  if key == "code" then
    code = tonumber(value)
  elseif key == "seen" then
    seen = 0x40000000 + tonumber(value)
  else
    status[tonumber(key)] = value
  end
end)

function M.env() return "C:\\fixture" end
function M.exists() return false end
function M.alive() return true end
function M.list(pattern)
  return pattern:find("sessions", 1, true) and { "101.json", "102.json" } or {}
end
function M.read(path)
  local pid = tonumber(path:match "(%d+)%.json$")
  if not pid then return end
  local text = ('{"sessionId":"s%d","cwd":"C:\\\\demo","name":"会话 %d","status":"%s","startedAt":%d,"statusUpdatedAt":1000}')
    :format(pid, pid, status[pid], pid)
  return text, #text, 0
end

-- 手动复位的已触发事件会让 island.wait 反复回调，与 0.5.0 及更早宿主等待进程退出时相同。
function M.helper(args)
  local h = ffi.C.CreateEventW(nil, 1, 1, nil)
  open[M.number(h)] = tostring(args):find("--seen", 1, true) and seen or code
  return h
end
function M.exit_code(h) return assert(open[M.number(h)], "句柄已关闭") end
function M.close(h)
  assert(open[M.number(h)], "重复关闭句柄")
  open[M.number(h)] = nil
  ffi.C.CloseHandle(h)
end
function M.number(h) return tonumber(ffi.cast("intptr_t", h)) end
function M.terminal() return seen ~= 0x40000000 and "tab" or nil end
function M.idle_ms() return 0 end

return M
