-- 把 Claude Code 的会话文件和对话记录还原成每个会话的实时状态。
-- 会话文件 sessions/<pid>.json 给出 busy / idle / waiting / shell；
-- 忙碌时再看对话记录：有未返回的工具调用是「执行中」，否则是「请求中」。
local M = {}

local ESC = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }

local function char(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64) end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
  end
  return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local value

local function text(s, i)
  local out = {}
  while true do
    local j = s:find('["\\]', i)
    if not j then error "json" end
    out[#out + 1] = s:sub(i, j - 1)
    if s:byte(j) == 34 then return table.concat(out), j + 1 end
    local c = s:sub(j + 1, j + 1)
    if c == "u" then
      local cp = tonumber(s:sub(j + 2, j + 5), 16) or error "json"
      i = j + 6
      if cp >= 0xD800 and cp < 0xDC00 then
        local low = tonumber(s:match("^\\u(%x%x%x%x)", i) or "", 16)
        if low and low >= 0xDC00 and low < 0xE000 then
          cp, i = 0x10000 + (cp - 0xD800) * 1024 + low - 0xDC00, i + 6
        else
          cp = 0xFFFD
        end
      elseif cp >= 0xDC00 and cp < 0xE000 then
        cp = 0xFFFD
      end
      out[#out + 1] = char(cp)
    else
      out[#out + 1] = ESC[c] or c
      i = j + 2
    end
  end
end

function value(s, i)
  i = s:find("%S", i) or error "json"
  local c = s:sub(i, i)
  if c == '"' then return text(s, i + 1) end
  if c == "{" or c == "[" then
    local out, close, n = {}, c == "{" and "}" or "]", 0
    i = s:find("%S", i + 1) or error "json"
    if s:sub(i, i) == close then return out, i + 1 end
    while true do
      local key
      if close == "}" then
        i = s:match('^%s*"()', i) or error "json"
        key, i = text(s, i)
        i = s:match("^%s*:()", i) or error "json"
      else
        n = n + 1
        key = n
      end
      out[key], i = value(s, i)
      local sep
      sep, i = s:match("^%s*([,%]}])()", i)
      if sep == close then return out, i end
      if sep ~= "," then error "json" end
    end
  end
  local word, stop = s:match("^([%w%.%+%-]+)()", i)
  if word == "true" then return true, stop end
  if word == "false" then return false, stop end
  if word == "null" then return nil, stop end
  return tonumber(word) or error "json", stop
end

function M.decode(s)
  local ok, out = pcall(value, s, 1)
  if ok and type(out) == "table" then return out end
end

-- "2026-12-30T08:21:12.985Z" → Unix 秒
function M.epoch(iso)
  local y, m, d, h, min, s = (iso or ""):match "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)"
  if not y then return end
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if m <= 2 then y, m = y - 1, m + 12 end
  local days = 365 * y + math.floor(y / 4) - math.floor(y / 100) + math.floor(y / 400)
    + math.floor((153 * (m - 3) + 2) / 5) + d - 719469
  return days * 86400 + h * 3600 + min * 60 + s
end

local function base(path) return path:match "([^/\\]+)[/\\]*$" or path end

-- 单行、限长，不截断多字节字符。
local function clean(s, max)
  s = s:gsub("[%z\1-\31\127]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  if #s > max then
    while (s:byte(max + 1) or 0) >= 128 and s:byte(max + 1) < 192 do max = max - 1 end
    s = s:sub(1, max) .. "…"
  end
  return s
end
M.clean = clean

local function describe(name, input)
  if type(input) ~= "table" then return end
  local path = input.file_path or input.notebook_path
  local s = input.description or (type(path) == "string" and base(path)) or input.pattern
    or input.query or input.url or input.skill or input.command
  if type(s) == "string" and s:find "%S" then return clean(s, 120) end
end

-- 对话记录的增量状态。pending 是已发出、尚未返回结果的工具调用。
function M.tracker()
  return { pending = {}, order = {}, offset = nil, rest = "" }
end

local function add(t, id, name, at, detail)
  local call = t.pending[id]
  if not call then
    call = { name = name, at = at }
    t.pending[id] = call
    t.order[#t.order + 1] = id
  end
  call.detail = detail or call.detail
end

function M.feed(t, line)
  if line:find('"isSidechain":true', 1, true) then return end
  local kind = line:match '^{"type":"([%w%-]+)"'
  if kind == "api-request" then
    if line:find('"querySource":"repl_main_thread', 1, true) or not line:find('"querySource"', 1, true) then
      t.pending, t.order = {}, {}
      t.request = M.epoch(line:match '"timestamp":"([^"]+)"')
      t.model = line:match '"model":"([^"]+)"' or t.model
    end
  elseif kind == "call-started" then
    local id, name = line:match '"toolUseId":"([^"]+)"', line:match '"name":"([^"]+)"'
    if id and name then
      local input = #line < 65536 and (M.decode(line) or {}).input
      add(t, id, name, M.epoch(line:match '"timestamp":"([^"]+)"'), describe(name, input))
    end
  elseif kind then
    return
  elseif line:find('"tool_use_id":"', 1, true) then
    for id in line:gmatch '"tool_use_id":"([^"]+)"' do t.pending[id] = nil end
  elseif line:find('"role":"assistant"', 1, true) then
    local record
    for id, name in line:gmatch '"type":"tool_use","id":"([^"]+)","name":"([^"]+)"' do
      record = record or (#line < 65536 and M.decode(line)) or {}
      local detail
      for _, block in ipairs((record.message or {}).content or {}) do
        if type(block) == "table" and block.id == id then detail = describe(name, block.input) end
      end
      add(t, id, name, M.epoch(record.timestamp), detail)
    end
  end
end

local TAIL = 1048576

-- 读取对话记录的新增部分。首次只看末尾 1 MiB。
function M.follow(t, fs, path)
  local fresh = not t.offset
  local data, total, from = fs.read(path, t.offset or -TAIL, TAIL * 4)
  if not data then return end
  if t.offset and total < t.offset then -- 文件被重写
    t.offset, t.rest, t.pending, t.order = nil, "", {}, {}
    return M.follow(t, fs, path)
  end
  t.offset = from + #data
  if fresh and from > 0 then data = data:match "\n(.*)" or "" end
  data = t.rest .. data
  local start = 1
  while true do
    local stop = data:find("\n", start, true)
    if not stop then break end
    M.feed(t, data:sub(start, stop - 1))
    start = stop + 1
  end
  t.rest = data:sub(start)
end

-- Claude 按工作目录命名项目目录：非字母数字逐个换成 "-"（按 UTF-16 计）。
function M.slug(cwd)
  return (cwd:gsub("[\240-\247][\128-\191]+", "--"):gsub("[\192-\239][\128-\191]+", "-"):gsub("[^%w%-]", "-"))
end

local function locate(fs, root, s)
  local direct = root .. "\\projects\\" .. M.slug(s.cwd or "") .. "\\" .. s.sessionId .. ".jsonl"
  if fs.exists(direct) then return direct end
  for _, dir in ipairs(fs.list(root .. "\\projects\\*")) do
    local path = root .. "\\projects\\" .. dir .. "\\" .. s.sessionId .. ".jsonl"
    if fs.exists(path) then return path end
  end
end

-- 这些工具本身就是在等人回答。
local ASKS = { AskUserQuestion = true, ExitPlanMode = true }

function M.monitor(fs, root)
  local seen = {}
  local function poll(now)
    local out, live = {}, {}
    for _, file in ipairs(fs.list(root .. "\\sessions\\*.json")) do
      local pid = tonumber(file:match "^(%d+)%.json$")
      local raw = pid and fs.read(root .. "\\sessions\\" .. file, 0, 65536)
      local s = raw and M.decode(raw)
      local key = s and type(s.sessionId) == "string" and pid .. ":" .. s.sessionId
      if raw and not s and seen[pid] then -- 恰好读到写了一半的文件，沿用上次结果
        key, s = seen[pid].key, seen[pid].session
      end
      if key and fs.alive(pid, s.procStart) then
        local e = seen[pid]
        if not e or e.key ~= key then e = { key = key, tracker = M.tracker(), retry = 0 } end
        e.session, live[pid] = s, e
        local row = {
          key = key, pid = pid, name = clean(s.name or "", 160), project = clean(base(s.cwd or "?"), 80),
          started = s.startedAt or 0, since = math.floor((s.statusUpdatedAt or s.updatedAt or 0) / 1000),
        }
        if row.name == "" then row.name = row.project end
        if s.status == "waiting" then
          row.state = "wait"
        elseif s.status == "shell" then
          row.state = "shell"
        elseif s.status == "busy" then
          if not e.path and now >= e.retry then
            e.path, e.retry = locate(fs, root, s), now + 10
          end
          local t = e.tracker
          if e.path then M.follow(t, fs, e.path) end
          local first, count = nil, 0
          for _, id in ipairs(t.order) do
            local call = t.pending[id]
            if call then first, count = first or call, count + 1 end
          end
          if first then
            row.state = ASKS[first.name] and "wait" or "run"
            row.tool, row.detail, row.count = first.name, first.detail, count
            row.since = first.at or row.since
          else
            row.state = "request"
            row.model = t.model
            row.since = math.max(row.since, t.request or 0)
          end
        else
          -- 亲眼看到它从忙碌变为空闲才算「刚完成」；插件启动前就空闲的不算。
          if e.working then e.unread = true end
          row.state = e.unread and "done" or "idle"
        end
        e.working = row.state ~= "idle" and row.state ~= "done"
        if e.working then e.unread = false end
        out[#out + 1] = row
      end
    end
    seen = live
    table.sort(out, function(a, b)
      if a.started ~= b.started then return a.started < b.started end
      return a.key < b.key
    end)
    return out
  end
  -- 标记为已看。
  local function read(key)
    for _, e in pairs(seen) do
      if e.key == key then e.unread = false end
    end
  end
  return poll, read
end

function M.elapsed(sec)
  sec = math.max(0, math.floor(sec))
  if sec < 60 then return sec .. " 秒" end
  if sec < 3600 then return math.floor(sec / 60) .. " 分" end
  if sec < 86400 then return math.floor(sec / 3600) .. " 小时" end
  return math.floor(sec / 86400) .. " 天"
end

return M
