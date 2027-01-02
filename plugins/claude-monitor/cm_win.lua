-- 只读文件与进程访问。路径统一用 UTF-8 传入，内部转宽字符，兼容中文目录。
local ffi = require "ffi"
local bit = require "bit"

ffi.cdef [[
  typedef struct { uint32_t lo, hi; } CM_FILETIME;
  typedef struct {
    uint32_t attributes; CM_FILETIME created, accessed, written;
    uint32_t size_hi, size_lo, reserved0, reserved1;
    uint16_t name[260]; uint16_t short_name[14];
  } CM_FIND_DATA;
  int __stdcall MultiByteToWideChar(uint32_t, uint32_t, const char *, int, uint16_t *, int);
  int __stdcall WideCharToMultiByte(uint32_t, uint32_t, const uint16_t *, int, char *, int, const char *, int *);
  uint32_t __stdcall GetEnvironmentVariableW(const uint16_t *, uint16_t *, uint32_t);
  void *__stdcall FindFirstFileW(const uint16_t *, CM_FIND_DATA *);
  int __stdcall FindNextFileW(void *, CM_FIND_DATA *);
  int __stdcall FindClose(void *);
  void *__stdcall CreateFileW(const uint16_t *, uint32_t, uint32_t, void *, uint32_t, uint32_t, void *);
  int __stdcall ReadFile(void *, void *, uint32_t, uint32_t *, void *);
  int __stdcall SetFilePointerEx(void *, int64_t, int64_t *, uint32_t);
  int __stdcall GetFileSizeEx(void *, int64_t *);
  void *__stdcall OpenProcess(uint32_t, int, uint32_t);
  int __stdcall GetProcessTimes(void *, CM_FILETIME *, CM_FILETIME *, CM_FILETIME *, CM_FILETIME *);
  int __stdcall GetExitCodeProcess(void *, uint32_t *);
  uint32_t __stdcall GetLastError(void);
  int __stdcall CloseHandle(void *);
  typedef struct {
    uint32_t cb; void *reserved, *desktop, *title;
    uint32_t x, y, w, h, cols, rows, fill, flags;
    uint16_t show, reserved_size; void *reserved2, *input, *output, *error;
  } CM_STARTUP;
  typedef struct { void *process, *thread; uint32_t pid, tid; } CM_PROCESS;
  int __stdcall CreateProcessW(const uint16_t *, uint16_t *, void *, void *, int, uint32_t, void *,
                               const uint16_t *, CM_STARTUP *, CM_PROCESS *);
  int __stdcall AllowSetForegroundWindow(uint32_t);
  void *__stdcall GetForegroundWindow(void);
  int __stdcall GetClassNameW(void *, uint16_t *, int);
  int __stdcall GetWindowTextW(void *, uint16_t *, int);
  typedef struct { uint32_t size, tick; } CM_LASTINPUT;
  int __stdcall GetLastInputInfo(CM_LASTINPUT *);
  uint32_t __stdcall GetTickCount(void);
]]

local k, user = ffi.load "kernel32", ffi.load "user32"
local INVALID = ffi.cast("void *", ffi.cast("intptr_t", -1))
local M = {}

local function wide(s)
  local buf = ffi.new("uint16_t[?]", #s + 1)
  buf[k.MultiByteToWideChar(65001, 0, s, #s, buf, #s)] = 0
  return buf
end

local function utf8(buf, n)
  if n == 0 then return "" end
  local out = ffi.new("char[?]", n * 3)
  return ffi.string(out, k.WideCharToMultiByte(65001, 0, buf, n, out, n * 3, nil, nil))
end

function M.env(name)
  local buf = ffi.new "uint16_t[32768]"
  local n = k.GetEnvironmentVariableW(wide(name), buf, 32768)
  if n > 0 and n < 32768 then return utf8(buf, n) end
end

-- 列出匹配项的文件名。
function M.list(pattern)
  local names, data = {}, ffi.new "CM_FIND_DATA"
  local h = k.FindFirstFileW(wide(pattern), data)
  if h == INVALID then return names end
  repeat
    local n = 0
    while n < 260 and data.name[n] ~= 0 do n = n + 1 end
    local name = utf8(data.name, n)
    if name ~= "." and name ~= ".." then names[#names + 1] = name end
  until k.FindNextFileW(h, data) == 0
  k.FindClose(h)
  return names
end

-- 共享读、写、删除，不妨碍 Claude 追加或替换文件。
local function open(path)
  local h = k.CreateFileW(wide(path), 0x80000000, 7, nil, 3, 0x80, nil)
  if h ~= INVALID then return h end
end

function M.exists(path)
  local h = open(path)
  if h then k.CloseHandle(h) end
  return h ~= nil
end

-- 从 offset 起最多读 max 字节，返回内容和文件总长。offset 为负时从尾部倒数。
function M.read(path, offset, max)
  local h = open(path)
  if not h then return end
  local size = ffi.new "int64_t[1]"
  k.GetFileSizeEx(h, size)
  local total = tonumber(size[0])
  if offset < 0 then offset = math.max(0, total + offset) end
  local want = math.min(max, total - offset)
  if want <= 0 then
    k.CloseHandle(h)
    return "", total, offset
  end
  local buf, got = ffi.new("uint8_t[?]", want), ffi.new "uint32_t[1]"
  k.SetFilePointerEx(h, offset, nil, 0)
  local ok = k.ReadFile(h, buf, want, got, nil) ~= 0
  k.CloseHandle(h)
  if ok then return ffi.string(buf, got[0]), total, offset end
end

-- 核对 PID 和启动时间，避免 PID 复用把已退出的会话当成在线。
function M.alive(pid, started)
  local h = k.OpenProcess(0x1000, 0, pid)
  if h == nil then return k.GetLastError() == 5 end
  local t, code = ffi.new "CM_FILETIME[4]", ffi.new "uint32_t[1]"
  local ok = k.GetProcessTimes(h, t, t + 1, t + 2, t + 3) ~= 0
  k.GetExitCodeProcess(h, code)
  k.CloseHandle(h)
  if code[0] ~= 259 then return false end
  if not ok or not started or not started:match "^%d+$" then return true end
  local born = bit.bor(bit.lshift(ffi.cast("uint64_t", t[0].hi), 32), ffi.cast("uint64_t", t[0].lo))
  return tostring(born):match "^%d+" == started
end

-- 启动定位程序。foreground 为真时把点击带来的前台权限转交给它。返回进程句柄，用完须 close。
function M.helper(args, foreground)
  local exe = assert(package.path:match "^(.-)%?%.lua") .. "helpers\\cm_focus.exe"
  local si, pi = ffi.new "CM_STARTUP", ffi.new "CM_PROCESS"
  si.cb = ffi.sizeof(si)
  if k.CreateProcessW(wide(exe), wide('"cm_focus.exe" ' .. args), nil, nil, 0, 0, nil, nil, si, pi) == 0 then
    return nil, k.GetLastError()
  end
  if foreground then user.AllowSetForegroundWindow(pi.pid) end
  k.CloseHandle(pi.thread)
  return pi.process
end

-- 前台是终端窗口时返回能代表「当前窗口 + 当前标签」的字符串，否则返回 nil。
local text = ffi.new "uint16_t[512]"
function M.terminal()
  local h = user.GetForegroundWindow()
  if h == nil then return end
  local class = utf8(text, user.GetClassNameW(h, text, 512))
  if class ~= "CASCADIA_HOSTING_WINDOW_CLASS" and class ~= "ConsoleWindowClass" then return end
  -- 标题开头的状态符号一直在变，去掉它。
  local title = utf8(text, user.GetWindowTextW(h, text, 512)):gsub("^\226..%s", "")
  return tostring(M.number(h)) .. ":" .. title
end

-- 距离上次键鼠操作的毫秒数。
function M.idle_ms()
  local info = ffi.new "CM_LASTINPUT"
  info.size = 8
  if user.GetLastInputInfo(info) == 0 then return 0 end
  return (k.GetTickCount() - info.tick) % 4294967296
end

function M.exit_code(process)
  local code = ffi.new "uint32_t[1]"
  k.GetExitCodeProcess(process, code)
  return code[0]
end

function M.close(process) k.CloseHandle(process) end

function M.number(handle) return tonumber(ffi.cast("intptr_t", handle)) end

return M
