-- nodelane.todo/1 与本机 MCP 复用同一份查询、校验和写入路径。
local services, json = require "island.services", require "island.json"
local plan, bit, mcp = require "plan", require "bit", island.mcp
local M = {}
local store, registration
local revision = 0

function M.changed()
  if not registration then return end
  revision = revision + 1
  local accepted, dropped = registration:notify("changed", ('{"revision":%d}'):format(revision))
  if not accepted or dropped > 0 then island.log.warn("待办通知未全部投递", dropped) end
end

-- 只导出首行，并为转义、ID、每周规则等留出空间，48 条的答复也不会超过 64 KiB。
local function title(item)
  local text = store.title(item)
  if #text <= 160 then return text end
  local i = 161
  while text:byte(i) >= 128 and text:byte(i) < 192 do i = i - 1 end
  return text:sub(1, i - 1) .. "…"
end

local function recurring(item)
  return item.alarm and item.alarm.days ~= 0
end

local function current(r)
  if r.previous > 0 and (r.checked or plan.date(r.previous) == plan.date()) then return r.previous end
  return r.due
end

local function summary(item, occurrence)
  local r = item.alarm
  local row = { id = ("%.0f"):format(item.id), title = title(item), done = item.done > 0 }
  if not r or row.done then return row end
  local at = occurrence or r.due
  if recurring(item) then
    if not occurrence then
      at = current(r)
      row.done = r.checked == true
      row.weekdays = mcp.array()
      for i = 1, 7 do
        if bit.band(r.days, 2^(i-1)) ~= 0 then row.weekdays[#row.weekdays + 1] = i end
      end
    end
    row.occurrence_id = tostring(at)
  end
  row.date, row.time = plan.date(at), os.date("%H:%M", at)
  if not occurrence then row.remind_at = os.date("%Y-%m-%dT%H:%M", r.due) end
  return row
end

-- 已响铃但尚未勾选的本次仍留在当天。后续从实际待响的时刻开始，保留本次稍后提醒。
local function weekly(item, args, add)
  local r = item.alarm
  if not r.checked and r.previous > 0 and current(r) == r.previous then
    local date = plan.date(r.previous)
    if date >= args.from and date < args.to and not add(summary(item, r.previous)) then return false end
  end
  local due = r.due
  if plan.date(due) < args.from then
    due = plan.next_time(r, due, args.from)
  end
  while plan.date(due) < args.to do
    if not add(summary(item, due)) then return false end
    due = plan.next_time(r, due)
  end
  return true
end

local function query(items, agenda, args)
  if agenda and not plan.range(args.from, args.to) then return nil, "invalid_arguments" end
  if args.done ~= nil and type(args.done) ~= "boolean" then return nil, "invalid_arguments" end
  local start, skip = 1, 0
  if args.cursor ~= nil then
    if type(args.cursor) ~= "string" then return nil, "invalid_arguments" end
    local rev, id, offset = args.cursor:match("^(%d+):(%d+):(%d+)$")
    if not rev then return nil, "invalid_arguments" end
    if tonumber(rev) ~= revision then return nil, "stale_cursor" end
    -- 普通便签的增删不改变待办修订号，游标不能依赖混合列表中的下标。
    local target = tonumber(id)
    while items[start] and items[start].id > target do start = start + 1 end
    skip = tonumber(offset)
    if not items[start] or not items[start].todo or items[start].id ~= target or skip > 62 then
      return nil, "invalid_arguments"
    end
  end
  local page = { revision = revision, items = mcp.array() }
  for i = start, #items do
    local item, offset = items[i], 0
    local function add(row)
      if offset >= skip then
        if #page.items == 48 then
          page.next_cursor = ("%d:%.0f:%d"):format(revision, item.id, offset)
          return false
        end
        page.items[#page.items + 1] = row
      end
      offset = offset + 1
      return true
    end
    if item.todo then
      if not agenda then
        local row = summary(item)
        if (args.done == nil or args.done == row.done) and not add(row) then break end
      elseif item.done == 0 and item.alarm then
        if recurring(item) then
          if not weekly(item, args, add) then break end
        else
          local due = item.alarm.due
          local date = plan.date(due)
          if date >= args.from and date < args.to and not add(summary(item, due)) then break end
        end
      end
    end
    skip = 0
  end
  return page
end

local function edit(item, args)
  if args.text == nil and args.remind_at == nil then return false end
  if args.text ~= nil then
    if type(args.text) ~= "string" then return false end
    item.text = store.normalize(args.text)
    if not item.text:gsub("　", " "):find("%S")
        or not pcall(island.ui.text_editor, item.text, { key = "validate", on_commit = function() end }) then
      return false
    end
  end
  if args.remind_at ~= nil and args.remind_at ~= "" then
    local alarm = plan.alarm(args.remind_at, args.weekdays)
    if not alarm or item.done > 0 then return false end
    item.alarm = alarm
  elseif args.weekdays ~= nil then
    return false
  elseif args.remind_at == "" then
    item.alarm = nil
  end
  return true
end

local function result(item)
  return { revision = revision, item = summary(item) }
end

local function write(items, op, args)
  local old, item
  if op == "create" then
    if args.text == nil or args.remind_at == "" then return nil, "invalid_arguments" end
    item = store.draft(true)
  else
    if type(args.id) ~= "string" or args.id == "" then return nil, "invalid_arguments" end
    for _, row in ipairs(items) do
      if row.todo and ("%.0f"):format(row.id) == args.id then old = row; break end
    end
    if not old then return nil, "not_found" end
    item = { id = old.id, text = old.text, todo = true,
      done = old.done, pin = old.pin, recent = old.recent, held = old.held }
    if old.alarm then
      item.alarm = {}
      for k, v in pairs(old.alarm) do item.alarm[k] = v end
    end
  end
  if op == "set_done" then
    if type(args.done) ~= "boolean" then return nil, "invalid_arguments" end
    local row = summary(item)
    if row.occurrence_id ~= args.occurrence_id then return nil, "conflict" end
    if row.done == args.done then return result(item) end
    -- 单次完成可直接归档。每周待办沿用编辑器的提前完成语义。
    store.change_done(item, not recurring(item))
  elseif not edit(item, args) then
    return nil, "invalid_arguments"
  end
  local err = store.commit(item, old)
  if err then return nil, err end
  return result(item)
end

local fields = {
  list = { done = true, cursor = true },
  agenda = { from = true, to = true, cursor = true },
  create = { text = true, remind_at = true, weekdays = true },
  update = { id = true, text = true, remind_at = true, weekdays = true },
  set_done = { id = true, done = true, occurrence_id = true },
}

local function dispatch(op, args)
  if not fields[op] then return nil, "unsupported_operation" end
  if type(args) ~= "table" then return nil, "invalid_arguments" end
  for k in pairs(args) do
    if not fields[op][k] then return nil, "invalid_arguments" end
  end
  local items = store.items()
  if not items then return nil, "unavailable" end
  if op == "list" or op == "agenda" then return query(items, op == "agenda", args) end
  return write(items, op, args)
end

-- 只编码上面构造的答复。字符串交给随包模块做 JSON 转义，空数组与对象分开。
local function encode(value)
  if type(value) == "string" then return assert(json.quote(value)) end
  if type(value) ~= "table" then return tostring(value) end
  local parts = {}
  if mcp.is_array(value) then
    for i, v in ipairs(value) do parts[i] = encode(v) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  for k, v in pairs(value) do parts[#parts + 1] = '"' .. k .. '":' .. encode(v) end
  return "{" .. table.concat(parts, ",") .. "}"
end

local errors = {
  invalid_arguments = "请检查正文、未来的提醒时间和重复规则。",
  not_found = "待办不存在。",
  unavailable = "随手记暂时无法读写，请稍后重试。",
  conflict = "该待办正在编辑或本次安排已改变，请重新查询。",
  stale_cursor = "待办已变化，请从第一页重新查询。",
}

function M.register(callbacks)
  store = callbacks
  registration = services.register({ entry = "todo" }, function(req)
    local args = req.payload:match("^%s*{") and json.decode(req.payload)
    local data, err = dispatch(req.operation, args)
    return encode(data or { error = err })
  end)
  for op in pairs(fields) do
    mcp.register("todo_" .. op, function(req)
      local data, err = dispatch(op, req.arguments)
      if not data then return { kind = "rejected", text = errors[err] } end
      local text = data.items and ("本页 %d 项待办"):format(#data.items) or "待办已保存"
      return { kind = "tool", text = text, structured = data }
    end)
  end
end

return M
