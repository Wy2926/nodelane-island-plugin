--[=[
==IslandPlugin==
@id          notes
@name        随手记
@description 写便签、设置待办提醒，将重要记录置顶。支持插件协作和本机 MCP 待办工具
@version     0.3.4
@author      NodeLane
@api         1
@min_host    0.5.1
@icon        notes.store/icon.png
@tags        效率 便签 待办 提醒
==/IslandPlugin==

==Services==
todo = { protocol = "nodelane.todo/1" }
==/Services==

==MCP==
[todo_list]
kind = "tool"
description = "分页列出待办摘要，含没有提醒的待办。可按完成状态筛选，续页时保留筛选条件。"
inputSchema = '{"type":"object","properties":{"done":{"type":"boolean"},"cursor":{"type":"string"}},"additionalProperties":false}'
outputSchema = '{"type":"object","properties":{"revision":{"type":"integer"},"items":{"type":"array","items":{"type":"object","required":["id","title","done"]}},"next_cursor":{"type":"string"}},"required":["revision","items"]}'
annotations = { readOnlyHint = true, openWorldHint = false }

[todo_agenda]
kind = "tool"
description = "按本地提醒时间查询未完成待办，包含每周各次提醒。from 含当日，to 不含当日，格式 YYYY-MM-DD，最多 62 天。"
inputSchema = '{"type":"object","properties":{"from":{"type":"string","format":"date"},"to":{"type":"string","format":"date"},"cursor":{"type":"string"}},"required":["from","to"],"additionalProperties":false}'
outputSchema = '{"type":"object","properties":{"revision":{"type":"integer"},"items":{"type":"array","items":{"type":"object","required":["id","title","date","done"]}},"next_cursor":{"type":"string"}},"required":["revision","items"]}'
annotations = { readOnlyHint = true, openWorldHint = false }

[todo_create]
kind = "tool"
description = "新建待办。设置未来本地时间 remind_at（YYYY-MM-DDTHH:MM）后显示在日历上。每周重复需给首个提醒及 weekdays（周一至周日为 1 至 7）。"
inputSchema = '{"type":"object","properties":{"text":{"type":"string","minLength":1,"maxLength":32767},"remind_at":{"type":"string"},"weekdays":{"type":"array","items":{"type":"integer","minimum":1,"maximum":7},"minItems":1,"maxItems":7,"uniqueItems":true}},"required":["text"],"additionalProperties":false}'
outputSchema = '{"type":"object","properties":{"revision":{"type":"integer"},"item":{"type":"object","required":["id","title","done"]}},"required":["revision","item"]}'
annotations = { readOnlyHint = false, destructiveHint = false, idempotentHint = false, openWorldHint = false }

[todo_update]
kind = "tool"
description = "修改待办。text 替换整篇正文，remind_at 为未来本地时间 YYYY-MM-DDTHH:MM。空字符串关闭提醒，省略则保留。更新提醒时重设每周规则，weekdays 中 1 至 7 代表周一至周日。"
inputSchema = '{"type":"object","properties":{"id":{"type":"string","minLength":1},"text":{"type":"string","minLength":1,"maxLength":32767},"remind_at":{"type":"string"},"weekdays":{"type":"array","items":{"type":"integer","minimum":1,"maximum":7},"minItems":1,"maxItems":7,"uniqueItems":true}},"required":["id"],"minProperties":2,"additionalProperties":false}'
outputSchema = '{"type":"object","properties":{"revision":{"type":"integer"},"item":{"type":"object","required":["id","title","done"]}},"required":["revision","item"]}'
annotations = { readOnlyHint = false, destructiveHint = true, openWorldHint = false }

[todo_set_done]
kind = "tool"
description = "设置待办完成状态。每周待办必须传入 todo_list 中当前这次的 occurrence_id，过期请重新查询。"
inputSchema = '{"type":"object","properties":{"id":{"type":"string","minLength":1},"done":{"type":"boolean"},"occurrence_id":{"type":"string"}},"required":["id","done"],"additionalProperties":false}'
outputSchema = '{"type":"object","properties":{"revision":{"type":"integer"},"item":{"type":"object","required":["id","title","done"]}},"required":["revision","item"]}'
annotations = { readOnlyHint = false, destructiveHint = false, idempotentHint = true, openWorldHint = false }
==/MCP==

==Settings==
[default_kind]
type = "select"
label = "默认新建"
default = "note"
options = [{ value = "note", label = "便签" }, { value = "todo", label = "待办" }]

[show_count]
type = "toggle"
label = "收起时显示数量"
description = "优先显示未完成待办数，没有待办时显示便签数。"
default = true

[show_pin]
type = "toggle"
label = "收起时显示置顶首行"
description = "关闭后仅显示图钉和数量。"
default = true

[show_pending]
type = "toggle"
label = "有未完成待办时自动常驻"
description = "渠道设为「按需」时生效。置顶内容始终自动常驻。"
default = true

[keep_days]
type = "select"
label = "已完成记录保留时间"
description = "启动和打开已完成列表时清理过期记录。"
default = 30
options = [{ value = 7, label = "7 天" }, { value = 30, label = "30 天" }, { value = 90, label = "90 天" }, { value = 0, label = "永久" }]
==/Settings==

==Channels==
[notes]
label = "便签与待办"
description = "点开记录或勾选，置顶一条到胶囊。"
kind = "activity"
resident = "always"

[due]
label = "到点提醒"
description = "显示记录首行，可完成本次或 10 分钟后再提醒。"
kind = "alert"
level = "banner"
==/Channels==
]=]
local ffi, bit = require "ffi", require "bit"
local plan, todo = require "plan", require "todo"
local ui, cfg = island.ui, island.settings
local p = require "island.presentation"
local color, yellow = p.color, ui.color.adaptive("#FFD60A")
local alarm_tint = ui.color.adaptive("#FFD60A66", { usage = "fill" })
-- 两代 Windows 图标字体都支持的斜图钉（空心 / 实心）和空心圆。
local pin_outline, pin_filled, circle = "\u{E840}", "\u{E842}", "\u{EA3A}"

-- 使用 Windows 自带的 SQLite；路径全程保留 UTF-16，正文单独绑定为 UTF-8。
ffi.cdef [[
  uint32_t __stdcall GetEnvironmentVariableW(const uint16_t *, uint16_t *, uint32_t);
  int __stdcall SHCreateDirectoryExW(void *, const uint16_t *, void *);
  typedef struct sqlite3 sqlite3;
  typedef struct sqlite3_stmt sqlite3_stmt;
  int sqlite3_open16(const void *, sqlite3 **);
  int sqlite3_close(sqlite3 *);
  int sqlite3_prepare_v2(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
  int sqlite3_bind_text(sqlite3_stmt *, int, const char *, int, void (*)(void *));
  int sqlite3_bind_int64(sqlite3_stmt *, int, int64_t);
  int sqlite3_step(sqlite3_stmt *);
  int sqlite3_finalize(sqlite3_stmt *);
  int64_t sqlite3_last_insert_rowid(sqlite3 *);
  int64_t sqlite3_column_int64(sqlite3_stmt *, int);
  const char *sqlite3_column_text(sqlite3_stmt *, int);
  int sqlite3_column_bytes(sqlite3_stmt *, int);
]]
local sql, shell = ffi.load("winsqlite3"), ffi.load("shell32")
local db

local function close()
  if db then sql.sqlite3_close(db); db = nil end
end

local function query(statement, ...)
  local out = ffi.new("sqlite3_stmt *[1]")
  if sql.sqlite3_prepare_v2(db, statement, -1, out, nil) ~= 0 then return end
  local stmt, rows = out[0], {}
  local rc = 0
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" then
      -- SQLITE_TRANSIENT：SQLite 在返回前复制正文，不借用 Lua 字符串。
      rc = sql.sqlite3_bind_text(stmt, i, value, #value, ffi.cast("void (*)(void *)", -1))
    else
      rc = sql.sqlite3_bind_int64(stmt, i, value)
    end
    if rc ~= 0 then break end
  end
  if rc == 0 then rc = sql.sqlite3_step(stmt) end
  local function number(column) return tonumber(sql.sqlite3_column_int64(stmt, column)) end
  while rc == 100 do -- SQLITE_ROW
    local id = number(0)
    local body = sql.sqlite3_column_text(stmt, 1)
    local len = sql.sqlite3_column_bytes(stmt, 1)
    if body == nil or len > 32767 * 3 or id < 1 or id >= 2^53 then break end
    local text = ffi.string(body, len)
    -- 复用宿主的 UTF-8、换行和长度校验，损坏的库不能当成空列表覆盖。
    if not pcall(ui.text_editor, text, { key = "validate", on_commit = function() end }) then break end
    local at, days, due, previous = number(5), number(6), number(7), number(8)
    -- Windows 的本地日历有上限；不把损坏的时间传给 os.date / os.time。
    if at < 0 or at >= 1440 or days < 0 or days > 127 or due < 0 or due >= 32503680000
        or previous < 0 or previous >= 32503680000 then break end
    rows[#rows + 1] = { id = id, key = tostring(id), text = text,
      todo = number(2) ~= 0, done = number(3), pin = number(4) ~= 0,
      alarm = due > 0 and { at = at, days = days, due = due, previous = previous, checked = number(9) ~= 0 } or nil }
    rc = sql.sqlite3_step(stmt)
  end
  if sql.sqlite3_finalize(stmt) == 0 and rc == 101 then return rows end -- SQLITE_DONE
end

local function append(buffer, at, literal)
  for i = 1, #literal do buffer[at + i - 1] = literal:byte(i) end
  buffer[at + #literal] = 0
  return at + #literal
end

local function open()
  local path, name = ffi.new("uint16_t[32768]"), ffi.new("uint16_t[13]")
  append(name, 0, "LOCALAPPDATA")
  local n = ffi.C.GetEnvironmentVariableW(name, path, 32768)
  -- 拒绝相对路径或截断的环境变量，避免把便签写到工作目录。
  if n < 3 or n > 32768 - 32 or not (path[1] == 58 and path[2] == 92 or path[0] == 92 and path[1] == 92) then return end
  n = append(path, n, "\\Island\\state")
  local err = shell.SHCreateDirectoryExW(nil, path, nil)
  if err ~= 0 and err ~= 183 then return end
  append(path, n, "\\notes.sqlite3")
  local out = ffi.new("sqlite3 *[1]")
  local rc = sql.sqlite3_open16(path, out)
  db = out[0]
  if rc ~= 0 then return end
  if not query([[CREATE TABLE IF NOT EXISTS notes (
      id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT NOT NULL, todo INTEGER NOT NULL,
      done INTEGER NOT NULL, pinned INTEGER NOT NULL)]]) then return end
  -- 0.1.0 的五列原地保留。建列失败时关闭连接回滚，不能留下半次升级。
  if not query("SELECT due FROM notes LIMIT 0") then
    if not query("BEGIN IMMEDIATE") then return end
    for _, column in ipairs { "remind_at", "weekdays", "due", "previous", "checked" } do
      if not query("ALTER TABLE notes ADD COLUMN " .. column .. " INTEGER NOT NULL DEFAULT 0") then return end
    end
    if not query("COMMIT") then return end
  end
  -- 新建和修改都用同一条 REPLACE，换钉和写正文在同一个事务里完成。
  if not query([[CREATE TRIGGER IF NOT EXISTS one_pin AFTER INSERT ON notes WHEN NEW.pinned = 1
      BEGIN UPDATE notes SET pinned = 0 WHERE pinned = 1 AND id <> NEW.id; END]]) then return end
  return query([[SELECT id, body, todo, done, pinned, remind_at, weekdays, due, previous, checked
      FROM notes ORDER BY id DESC]])
end

local act, items, edit, undo, undo_timer, retry, copy
local history, offset, page, serial = false, 0, 1, 0
local expanded = false
local refresh, picker, timer

local function dismiss(item)
  if item.alert then item.alert:dismiss(); item.alert = nil end
end

local function forget_undo()
  if undo_timer then undo_timer:cancel() end
  undo, undo_timer = nil, nil
end

local function home()
  picker = nil
  history, offset, page, edit = false, 0, 1, nil
  for _, item in ipairs(items) do item.recent, item.held = nil, nil end
  if undo then undo.recent, undo.held = nil, nil end
end

local function prune()
  if cfg.keep_days == 0 then return end
  local cutoff = os.time() - cfg.keep_days * 86400
  if not query("DELETE FROM notes WHERE done > 0 AND done <= ?", cutoff) then return end
  local before = #items
  for i = #items, 1, -1 do
    if items[i].done > 0 and items[i].done <= cutoff then table.remove(items, i) end
  end
  if #items ~= before then todo.changed() end
end

local function persist(item)
  local r = item.alarm or {}
  if not query([[REPLACE INTO notes (id, body, todo, done, pinned, remind_at, weekdays, due, previous, checked)
      VALUES (NULLIF(?,0),?,?,?,?,?,?,?,?,?)]],
      item.id or 0, item.text, item.todo and 1 or 0, item.done, item.pin and 1 or 0,
      r.at or 0, r.days or 0, r.due or 0, r.previous or 0, r.checked and 1 or 0) then
    return false
  end
  if not item.id then
    item.id = tonumber(sql.sqlite3_last_insert_rowid(db))
    table.insert(items, 1, item)
  end
  return true
end

local function save(item, saved, was_todo)
  dismiss(item)
  local function write()
    -- 卸载时无法再发布到点提示；保留数据库里未消费的时间，留给下次启动补发。
    if saved and not act then return end
    if not persist(item) then
      -- 保留原文，重试成功前不允许切换文档。
      retry = write
      return
    end
    if item.pin then
      for _, other in ipairs(items) do other.pin, other.held = other == item, nil end
    end
    retry = nil
    if item.todo or was_todo then todo.changed() end
    if saved then saved() end
  end
  write()
  refresh()
end

local function remove(item)
  dismiss(item)
  local function erase()
    if not query("DELETE FROM notes WHERE id = ?", item.id) then retry = erase; return end
    retry = nil
    forget_undo()
    for i, other in ipairs(items) do
      if other == item then table.remove(items, i); break end
    end
    if item.todo then todo.changed() end
    undo, edit = item, nil
    undo_timer = island.after(5000, function()
      undo, undo_timer = nil, nil
      refresh()
    end)
  end
  erase()
  refresh()
end

local function restore_delete()
  local item = undo
  forget_undo()
  if edit and not edit.id then edit = nil end
  -- 删除后新钉的内容优先，撤销只恢复原条目。
  for _, other in ipairs(items) do
    if other.pin or other.held then item.pin, item.held = false, nil; break end
  end
  local i = 1
  while items[i] and items[i].id > item.id do i = i + 1 end
  table.insert(items, i, item)
  save(item)
end

local function draft(todo)
  -- 每张空白便签也有独立身份；首次提交分配数据库 ID 后保留原编辑框和选区。
  serial = serial + 1
  return { key = "new:" .. serial, text = "", todo = todo, done = 0, pin = false }
end

local days = { "一", "二", "三", "四", "五", "六", "日" }

local function minute(time)
  local t = os.date("*t", time or os.time())
  return t.hour * 60 + t.min
end

local next_time = plan.next_time

local function same_day(a, b)
  return os.date("%Y%j", a) == os.date("%Y%j", b)
end

local function day_label(time)
  if same_day(time, os.time()) then return "今天" end
  local d, now = os.date("*t", time), os.date("*t", os.time())
  local tomorrow = os.time { year = now.year, month = now.month, day = now.day + 1, hour = 12 }
  if same_day(time, tomorrow) then return "明天" end
  return ("%d月%d日"):format(d.month, d.day)
end

local function calendar_day(time)
  local d = os.date("*t", time)
  local date = ("%d月%d日  周%s"):format(d.month, d.day, days[(d.wday + 5) % 7 + 1])
  return d.year == os.date("*t", os.time()).year and date or d.year .. "年" .. date
end

local function advance(r, now)
  r.previous = r.due
  r.due, r.checked = next_time(r, math.max(r.previous, now)), false
end

local function change_done(item, notified)
  local r, now = item.alarm, os.time()
  if r and r.days ~= 0 then
    -- 已提醒的本次只打勾；提前完成才跳过一轮。撤勾只补回尚未到点的那次。
    if r.checked then
      if r.previous > now then r.due, r.previous = r.previous, 0 end
      r.checked = false
    else
      if not notified and (r.previous == 0 or not same_day(r.previous, now)) then advance(r, now) end
      r.checked = true
    end
  elseif item.done == 0 then
    -- 勾选时暂留原位，避免下一行跑到鼠标下。收起时再归入已完成。
    item.recent, item.held = not notified, not notified and item.pin
    item.done, item.pin = now, false
  else
    -- 暂留期间撤勾也还原图钉；收起或换钉已清除 held，不抢回新位置。
    item.done, item.recent, item.pin, item.held = 0, nil, item.held or false, nil
    if r and r.due <= now then item.alarm = nil end
  end
end

local function toggle_done(item, notified)
  change_done(item, notified)
  if history then home() end
  save(item)
end

local function pin(item)
  item.pin = not item.pin
  if item.id then
    offset, page = 0, 1
    save(item)
  else
    -- 空白草稿只记住意图，不能抢走已有图钉。
    refresh()
  end
end

local function title(item)
  return item.text:match("%S[^\r\n]*") or "新记录"
end

-- 外部输入和旧库按编辑框的硬换行规则处理，摘要只取第一行。
local function normalize(text)
  return (text:gsub("\r\n?", "\n"):gsub("[\v\f]", "\n")
    :gsub("\u{85}", "\n"):gsub("\u{2028}", "\n"):gsub("\u{2029}", "\n"))
end

-- 胶囊随当前内容一同展开，避免在编辑框上方重复首行；编辑其他条目时仍能看到置顶。
local function group_key(item)
  return item and item.pin and item.id and "doc:" .. item.key or "notes"
end

local function icon(name, label, key, click, tint, accent)
  return ui.button(ui.symbol(name, { color = tint or color.secondary }), click, {
    key = key, accessible_name = label, accent = accent, frame = { w = 32, h = 32 }, shrink = false,
  })
end

-- 宿主顶栏的左槽默认居中，余宽留在按钮右侧，与正文左边缘对齐。
local function left_slot(child, width)
  return ui.hstack { frame = { w = width or "fill" }, child, ui.spacer() }
end

local function pin_button(item)
  local mark = ui.symbol(item.pin and pin_filled or pin_outline, {
    key = item.pin and item.id and "mark" or nil, color = item.pin and yellow or color.tertiary })
  return ui.button(mark, function() pin(item) end, {
    key = (item.pin and "unpin:" or "pin:") .. item.key,
    accessible_name = (item.pin and "取消置顶 " or "置顶 ") .. title(item),
    frame = { w = 32, h = 32 }, shrink = false, accent = item.pin and yellow or nil })
end

local function undo_button(item)
  return ui.button(ui.text("撤销", { color = yellow }), restore_delete,
    { key = "undo:" .. item.key, accessible_name = "撤销删除", accent = yellow, frame = { w = 48, h = 32 } })
end

local function show_history()
  home()
  prune()
  history = true
  refresh()
end

local function repeat_label(mask)
  if mask == 0 then return "仅下次" end
  if mask == 31 then return "周一至五" end
  if mask == 96 then return "每周末" end
  if mask == 127 then return "每天" end
  local parts = {}
  for i, label in ipairs(days) do
    if bit.band(mask, 2^(i-1)) ~= 0 then parts[#parts + 1] = label end
  end
  return "每周" .. table.concat(parts, "、")
end

local function due_view(item, r, time)
  local function later()
    if retry then return end
    local due = os.time() + 600
    -- 稍后提醒只移动本次，不能覆盖每周固定的时分。
    item.alarm = { at = r.days == 0 and minute(due) or r.at, days = r.days, due = due, previous = 0 }
    save(item)
  end
  local function acknowledge()
    if item.todo and not retry then toggle_done(item, true) end
  end
  return p.alert {
    size = "m", icon = "Bell", color = yellow, title = title(item),
    subtitle = os.date("%H:%M", time) .. "  ·  " .. repeat_label(r.days),
    status = ui.text("随手记"), trailing = icon("Dismiss", "关闭本次提示", "dismiss", function() end),
    bottom = p.actions {
      { key = "later", label = "10 分钟后再提醒", on_click = later },
      { key = "ack", label = item.todo and (r.days == 0 and "完成" or "完成本次") or "知道了",
        accent = yellow, on_click = acknowledge },
    },
  }
end

local function arm(first)
  if timer then timer:cancel(); timer = nil end
  if retry or not first then return end
  -- 只为最近一条挂一个宿主定时器。最多一分钟校准一次墙钟，处理校时和睡眠恢复。
  local r, now = first.alarm, os.time()
  local time = r.due
  timer = island.after(math.max(0, math.min(60, time - now)) * 1000, function()
    timer = nil
    local current = os.time()
    if current < time then
      if same_day(now, current) then arm(first) else refresh() end
      return
    end
    -- 先持久化消费结果再发布，重启不重放；错过多轮只补一次。
    if r.days == 0 then first.alarm = nil else advance(r, current) end
    save(first, function()
      first.alert = island.alert { channel = "due", accent = yellow, duration = 12, ttl = 300,
        view = due_view(first, r, time), on_end = function() first.alert = nil end }
    end)
  end)
end

local function start_alarm(item)
  local r = item.alarm
  local due = r and r.due or os.time() + 30 * 60
  picker = { item = item, date = plan.date(due), at = r and r.at or minute(due),
    days = r and r.days or 0, exact = r and r.days == 0 and due or nil }
  refresh()
end

-- plain 按钮仍按外框绘制悬停和焦点，留白要放在内容里。
local list_inset = 14

local function bell(item, in_list)
  local r = item.alarm
  local recurring = r and r.days ~= 0 and minute(r.due) == r.at
  local child = ui.symbol(recurring and "RepeatAll" or "Bell", {
    size = in_list and 13 or 15, color = r and yellow or color.secondary })
  local label = "编辑提醒 " .. title(item)
  if r then
    local day, time = day_label(r.due), os.date("%H:%M", r.due)
    local rule = repeat_label(r.days)
    if in_list then
      local prefix = (r.days ~= 0 or day == "今天" or day == "明天") and day .. " " or ""
      child = ui.vstack { align = "end", spacing = 3, padding = { x = list_inset },
        ui.hstack { spacing = 5, child, ui.text(prefix .. time, { style = "metric", color = yellow }) },
        ui.text(r.days ~= 0 and rule or calendar_day(r.due), { style = "caption", color = color.secondary }) }
    else
      child = ui.hstack { spacing = 5, padding = { x = 8 }, child,
        ui.text(day .. " " .. time, { style = "metric", color = yellow }) }
    end
    label = label .. " " .. rule .. " " .. day .. " " .. time
  elseif item.todo then
    child = ui.hstack { spacing = 5, padding = { x = 9 }, child, ui.text("提醒", { style = "subtitle" }) }
  end
  return ui.button(child, function() start_alarm(item) end, {
    key = "alarm:" .. item.key, accessible_name = label, shrink = false,
    frame = in_list and { h = 50, max_w = 160 + 2 * list_inset } or { min_w = r and 78 or 32, h = 32 },
    style = in_list and "plain" or nil, accent = not in_list and r and alarm_tint or nil,
  })
end

local function schedule(s)
  local r, item = s.picker, s.picker.item
  local function cancel() picker = nil; refresh() end
  local function apply(value)
    item.alarm = value
    picker = nil
    if item.id then save(item) else refresh() end
  end
  local once = r.days == 0
  local function target()
    if once then
      -- 快捷提醒按完整分钟倒计时。重开后直接保存也保留原来的秒数。
      if r.exact then
        if r.exact <= os.time() then return end
        return { at = r.at, days = 0, due = r.exact, previous = 0 }
      end
      -- 与 MCP 使用同一套本地时间校验。错过所选分钟时不能静默顺延到明天。
      return plan.alarm(("%sT%02d:%02d"):format(r.date, math.floor(r.at / 60), r.at % 60))
    end
    local old = item.alarm
    local first = old and old.days == r.days and plan.date(old.due)
    return { at = r.at, days = r.days, due = next_time(r, os.time(), first), previous = 0 }
  end
  local alarm = target()
  local function day(label, value, selected)
    return ui.button(ui.text(label), function()
      r.days = value == 0 and 0 or bit.bxor(r.days, value)
      if r.days ~= 0 then r.exact = nil end
      refresh()
    end, { key = "day:" .. value, selected = selected, accent = selected and yellow or nil,
      accessible_name = value == 0 and label or "每周" .. label, frame = { w = value == 0 and 84 or "fill", h = 36 } })
  end
  local week = { spacing = 8, frame = { w = "fill" }, day("仅下次", 0, once) }
  for i, label in ipairs(days) do
    local value = 2^(i-1)
    week[#week + 1] = day(label, value, bit.band(value, r.days) ~= 0)
  end
  local summary, weekly = "请选择未来的提醒时间"
  if alarm then
    local date = calendar_day(alarm.due)
    if once then
      local day = day_label(alarm.due)
      local relative = (day == "今天" or day == "明天") and day .. " · " or ""
      summary = relative .. date .. os.date("  %H:%M", alarm.due)
    else
      summary = repeat_label(r.days) .. os.date("  %H:%M", alarm.due)
      weekly = ui.vstack { frame = { w = "fill" }, spacing = 6,
        ui.text("下次提醒", { style = "subtitle", color = color.secondary }),
        ui.text(date, { style = "title", color = yellow }) }
    end
  end
  return {
    size = { tier = "xl", w = 536, h = 302 }, header_height = 48,
    leading = left_slot(icon("ChevronLeft", "取消设置", "cancel", cancel)),
    center = ui.hstack { key = group_key(s.pinned), spacing = 8,
      ui.vstack { align = "start", spacing = 4, frame = { w = "fill" },
        ui.text(title(item), { style = "title" }),
        ui.hstack { spacing = 5, ui.symbol(once and "Bell" or "RepeatAll",
          { size = 13, color = alarm and yellow or ui.color.warning, shrink = false }),
          ui.text(summary, { style = "subtitle", color = alarm and yellow or ui.color.warning }) } },
      item.alarm and ui.button(ui.text("关闭提醒", { style = "subtitle", color = color.secondary }),
        function() apply(nil) end, { key = "disable", style = "plain", frame = { w = 72, h = 36 }, shrink = false }) or nil },
    trailing = ui.button(ui.text("保存", { color = yellow }), function()
      local value = target()
      if value then apply(value) else refresh() end
    end, { key = "save", disabled = not alarm, frame = { w = 68, h = 36 }, accent = yellow }),
    bottom = ui.vstack { frame = { w = "fill" }, spacing = 12,
      plan.wheels(r, refresh, weekly), plan.shortcuts(r, refresh, yellow), ui.hstack(week) },
  }
end

local function back()
  if edit then edit = nil else home() end
  refresh()
end

local function add_button()
  -- 点击编辑框外的按钮时，宿主先交回旧正文。保留同一个「＋」连续记下一条。
  local function new(todo)
    offset, page, edit = 0, 1, draft(todo)
    refresh()
  end
  return ui.button(ui.symbol("Add", { color = yellow }), function() new(cfg.default_kind == "todo") end,
    { key = "new", accessible_name = "新建", accent = yellow, frame = { w = 34, h = 34 },
      on_long_press = function() new(cfg.default_kind ~= "todo") end })
end

-- 只描正文外沿，让编辑框和留白沿用宿主底色；圆弧中心与原有 15 DIP 圆角对齐。
local function focus_ring(w, h, y)
  return ui.canvas(w, h, function(g)
    local stroke = { width = 1.5, color = ui.color.focus }
    local left, right, top, bottom, r = 27, w - 27, y + 15, h - 25, 15 - stroke.width / 2
    g:line(left, top - r, right, top - r, stroke)
    g:arc(right, top, r, -90, 90, stroke)
    g:line(right + r, top, right + r, bottom, stroke)
    g:arc(right, bottom, r, 0, 90, stroke)
    g:line(right, bottom + r, left, bottom + r, stroke)
    g:arc(left, bottom, r, 90, 90, stroke)
    g:line(left - r, bottom, left - r, top, stroke)
    g:arc(left, top, r, 180, 90, stroke)
  end)
end
local ring_l, ring_xl = focus_ring(380, 204, 80), focus_ring(480, 260, 90)

local function editor(s)
  local item, empty = s.edit, #s.rows == 0 and not s.edit.id
  local wide = item.todo or item.alarm or item.large
  local focused = s.focused and s.focused.item == item
  local leading
  if empty and s.undo then
    leading = undo_button(s.undo)
  elseif empty and s.completed then
    leading = icon("History", "已完成", "history", show_history)
  elseif empty then
    leading = ui.symbol("Edit", { key = "pencil", color = yellow, size = 20 })
  else
    leading = left_slot(icon("ChevronLeft", "返回列表", "back:" .. item.key, back))
  end
  local mode = item.done > 0 and ui.button(ui.text("恢复待办"), function() toggle_done(item) end,
    { key = "restore:" .. item.key, frame = { w = 106, h = 32 } })
    or ui.segmented(item.todo and "todo" or "note", function(kind)
      item.todo = kind == "todo"
      if not item.todo and item.alarm then item.alarm.checked = false end
      if item.id then save(item, nil, true) else refresh() end
    end, { key = "kind:" .. item.key, color = yellow, frame = { w = wide and 124 or 100, h = 32 },
      { key = "note", label = "便签" }, { key = "todo", label = "待办" } })
  -- 状态行借用工具栏下的留白，聚焦与失焦时按钮和正文都不移位。
  local hint = focused and ui.hstack { spacing = 5, ui.symbol("Edit", { size = 12, color = yellow }),
    ui.text("编辑中", { style = "caption", color = yellow, shrink = false }),
    ui.text(" ·  Ctrl+Enter 保存", { style = "caption", color = color.secondary }) }
    or ui.text(item.todo and not item.alarm and item.done == 0 and "设置提醒后会显示在日历中" or "点击正文编辑",
      { style = "caption", color = color.secondary })
  return {
    size = wide and "xl" or "l", background = focused and (wide and ring_xl or ring_l) or nil,
    leading = ui.vstack { padding = { bottom = 22 }, leading },
    center = ui.vstack { key = group_key(item), spacing = 8,
      ui.hstack { spacing = 6, frame = { h = 34 }, mode, ui.spacer(4),
        item.id and icon("Delete", "删除", "delete:" .. item.key, function() remove(item) end) or nil,
        item.done == 0 and bell(item) or nil }, hint },
    trailing = item.done == 0 and ui.hstack { padding = { bottom = 22 }, spacing = 6, pin_button(item), add_button() } or nil,
    bottom = ui.text_editor(item.text, {
      key = "body:" .. item.key, placeholder = item.todo and "写一条待办…" or "记一笔…",
      autofocus = empty,
      -- 同一文档重开可能先取到旧帧，后续刷新不会替换原生编辑框的入场正文。
      on_focus = function(text) act:set { focused = { item = item, text = text } } end,
      on_blur = function() act:set { focused = false } end,
      on_commit = function(text)
        -- 入场值只用一次，不依赖后续 Blur 清理。
        local initial = focused and s.focused.text
        if focused then s.focused.text = nil end
        local saved = item.text
        if initial ~= saved then
          -- 旧库的硬换行按编辑框规则比较，不能因 CRLF 等差异误报冲突。
          saved = normalize(saved)
        end
        -- 仅显式删除能移除原条目；清空后失焦不能误删。
        if text == initial or text == saved or not text:gsub("　", " "):find("%S") then refresh(); return end
        -- 积压也可能丢失 Focus。无法核对起点时只另存正文，不沿用原 ID、图钉或提醒。
        if item.id and initial ~= saved then
          edit, copy = nil, draft(false)
          -- 提示页保持原档位，避免正文下方的指针因缩档落到岛外而触发收起。
          copy.text, copy.large = text, wide and true
          save(copy)
          return
        end
        item.text = text
        save(item)
      end,
      -- 正常确认回列表，失焦后仍可点原按钮。另存或写失败时旧框已离场。
      on_submit = function() if item.id then back() end end,
    }),
  }
end

local row_height, row_gap = 56, 2

local function row(item, header, archived)
  local label, done = title(item), item.done > 0 or item.alarm and item.alarm.checked
  local function select_item()
    -- 只在打开旧文档时选档，提交长正文不能把按下中的按钮挪走。
    item.large = #item.text > 260 or select(2, item.text:gsub("\n", "")) >= 5
    edit = item
    refresh()
  end
  local mark
  if item.todo then
    mark = icon(done and "Check" or circle, (done and "恢复 " or "完成 ") .. label,
      (done and "restore:" or "done:") .. item.key, function() toggle_done(item) end,
      done and ui.color.positive or color.secondary, done and ui.color.positive or nil)
  else
    mark = icon("Edit", "编辑 " .. label, "edit:" .. item.key, select_item, yellow)
  end
  -- 摘要只在本地展开列表中显示。单行长标题可用两行，正文取下一条非空行。
  local summary = item.text:match("^%s*%S[^\r\n]*[\r\n]%s*(%S[^\r\n]*)")
  local words = ui.vstack { align = "start", spacing = 3, frame = { w = "fill" }, padding = { x = list_inset, y = 6 },
    ui.text(label, { key = "title:" .. item.key, style = "title", lines = summary and 1 or 2,
      color = done and color.secondary or color.primary }),
    summary and ui.text(summary, { style = "subtitle", color = color.secondary }) or nil }
  local text = ui.button(words, select_item, { key = "open:" .. item.key, accessible_name = "打开 " .. label,
    on_long_press = item.done == 0 and function() start_alarm(item) end or nil,
    frame = { w = "fill", min_w = 48, min_h = 38, max_h = 52 }, style = "plain" })
  local action = archived and icon("Delete", "删除 " .. label, "delete:" .. item.key, function() remove(item) end)
    or item.done == 0 and pin_button(item) or nil
  local time
  if item.done > 0 then
    time = ui.vstack { align = "end", spacing = 3, shrink = false, padding = { right = list_inset },
      ui.text(os.date("%H:%M 完成", item.done), { style = "metric", color = color.secondary }),
      ui.text(calendar_day(item.done), { style = "caption", color = color.secondary }) }
  elseif item.alarm then
    time = bell(item, true)
  end
  -- 正文按钮占满余宽，文字右侧留白也可点击或长按。提醒和图钉各自响应。
  local content = ui.hstack { key = header and group_key(item) or nil, frame = { w = "fill" }, spacing = 4,
    text, time, action }
  if header then return left_slot(mark), content end
  -- 与 L 档顶行共用左槽和列间距，使置顶和翻页前后的标题列对齐。
  return ui.hstack { frame = { w = "fill", h = row_height }, spacing = 12, left_slot(mark, 56), content }
end

-- 宿主最多八页，每页三行，给跨组导航留一行。
local group_size = 8 * 3 - 1

local function pages(s, head)
  local rows, group = s.rows, s.group
  local from = group + (head and 2 or 1)
  local last = math.min(#rows, from + group_size - 1)
  local lines = {}
  for i = from, last do lines[#lines + 1] = row(rows[i], false, s.history) end
  if group > 0 or last < #rows then
    local function jump(label, delta)
      return ui.button(ui.text(label), function() offset, page = group + delta, 1; refresh() end,
        { key = "group:" .. (group + delta), frame = { w = "fill", h = 32 } })
    end
    lines[#lines + 1] = ui.hstack { spacing = 8, frame = { w = "fill", h = row_height },
      group > 0 and jump("较新记录", -group_size) or nil, last < #rows and jump("更早记录", group_size) or nil }
  end
  local list = { key = (s.history and "history" or group_key(head)) .. ":" .. group,
    on_change = function(index) if expanded then page = index end end }
  -- 排满三行再翻页，末页余高留在底部。
  for i = 1, #lines, 3 do
    list[#list + 1] = ui.vstack { key = "page:" .. i, frame = { w = "fill" }, spacing = row_gap,
      lines[i], lines[i + 1], lines[i + 2] or (#lines > 3 and ui.spacer() or nil) }
  end
  -- 编辑或调提醒时分页器离场；重建时恢复原页，删除末页则停在剩余的最后一页。
  list.initial_page = math.min(s.page, #list)
  return #list > 1 and ui.pager(list) or list[1], math.min(#lines, 3)
end

local cover = ui.symbol("Edit", { key = "pencil", size = 22, color = yellow,
  badge = ui.color.adaptive("#FFD60A24", { usage = "fill" }), frame = { w = 44, h = 44 } })

local function board(s)
  local rows = s.rows
  -- 写失败仍由重试页接管。成功后只保留新入口，旧框的确认、删除和「＋」都不能续接。
  if s.copy then
    return {
      size = s.copy.large and "xl" or "l", leading = cover, center = p.titles("改动已另存为便签", "原记录已保留"),
      trailing = ui.button(ui.text("查看", { color = yellow }), function()
        home()
        edit, copy = s.copy, nil
        refresh()
      end, { key = "copy:" .. s.copy.key, frame = { w = 60, h = 32 }, accent = yellow }),
      bottom = ui.scroll_text(s.copy.text, { key = "body:" .. s.copy.key, style = "subtitle" }),
    }
  end
  if s.picker then return schedule(s) end
  if s.edit then return editor(s) end
  local head = s.fixed and rows[1]
  local bottom, count = pages(s, head)
  -- L 档含上下边距 36、顶栏 56 和行距 14。只按整组行数定高，翻到末页不跳动。
  local size = { tier = "l", w = 536, h = 106 + math.max(count, 1) * (row_height + row_gap) - row_gap }
  if s.history then
    return {
      size = size,
      leading = left_slot(icon("ChevronLeft", "返回列表", "home", back)),
      center = ui.text("已完成 · " .. #rows, { style = "title", padding = { left = list_inset } }),
      trailing = s.undo and undo_button(s.undo) or nil,
      bottom = bottom or ui.text("还没有已完成的待办", { color = color.secondary, padding = { left = 68 + list_inset } }),
    }
  end
  local mark, text
  if head then
    mark, text = row(head, true)
  else
    mark = left_slot(cover)
    text = ui.hstack { key = "notes", padding = { left = list_inset },
      p.titles("随手记", #rows .. " 条记录 · " .. s.pending .. " 项待办") }
  end
  return {
    size = count == 0 and { tier = "s", w = 536, h = 96 } or size,
    leading = mark, center = text,
    trailing = ui.hstack { spacing = 6,
      s.undo and undo_button(s.undo) or s.completed and icon("History", "已完成", "history", show_history) or nil,
      add_button() },
    bottom = bottom,
  }
end

local function view(s)
  local pinned = s.pinned
  local mark = ui.symbol(pinned and pin_filled or s.pending > 0 and "List" or "Edit",
    { key = pinned and "mark" or "pencil", color = yellow, shrink = false })
  local count = s.pending > 0 and s.pending or s.count
  local number = cfg.show_count and count > 0 and ui.text(count > 99 and "99+" or tostring(count),
    { key = "count", style = count > 99 and "caption" or "metric", transition = "numeric" }) or nil
  local label = pinned and cfg.show_pin and ui.text(title(pinned), { key = "title:" .. pinned.key,
    scroll = { mode = "bounce", delay_ms = 1000, end_delay_ms = 1000 } }) or number
  return {
    active = pinned and true or (cfg.show_pending and s.pending > 0),
    compact = { leading = ui.hstack { key = group_key(pinned), frame = { w = "fit" }, spacing = 6, mark, label },
      vertical = ui.vstack { key = group_key(pinned), spacing = 3, mark, number } },
    minimal = mark, expanded = board(s),
  }
end

local function state()
  local rows, count, pending, pinned = {}, 0, 0
  local first, completed
  for _, item in ipairs(items or {}) do
    if item.done == 0 then
      local r = item.alarm
      if r and (not first or r.due < first.alarm.due) then first = item end
      if not item.todo then count = count + 1
      elseif not (r and r.checked) then pending = pending + 1 end
      if item.pin then pinned = item end
    else
      completed = true
    end
    if history and item.done > 0 or not history and (item.done == 0 or item.recent) then
      table.insert(rows, (item.pin or item.held) and 1 or #rows + 1, item)
    end
  end
  if history then
    table.sort(rows, function(a, b) return a.done > b.done or a.done == b.done and a.id > b.id end)
  elseif not edit and #rows == 0 then
    edit = draft(cfg.default_kind == "todo")
  end
  -- 单条记录直接用 S 档；多条时只把置顶（含暂留的勾选项）放在分页器外。
  local fixed = not history and rows[1] and (#rows == 1 or rows[1].pin or rows[1].held) or false
  if offset >= #rows - (fixed and 1 or 0) then offset, page = 0, 1 end
  arm(first)
  local s = { rows = rows, count = count, pending = pending, pinned = pinned or false, fixed = fixed,
    picker = picker or false, copy = copy or false,
    edit = edit or false, history = history, group = offset, page = page, undo = undo or false,
    completed = completed or false }
  -- 正文离场后宿主会丢弃旧文档的失焦事件；重开同一条时不能沿用上次焦点。
  if not edit or picker or retry then s.focused = false end
  return s
end

refresh = function() act:set(state()) end

local function load()
  close()
  items = open()
  if not items then close(); retry = load; return end
  home()
  retry = nil
  prune()
  todo.changed()
end

local function current(s)
  if not retry then return view(s) end
  return {
    active = true, compact = { leading = ui.symbol("Warning", { color = color.warning }) },
    expanded = {
      size = "s", leading = ui.symbol("Warning", { color = color.warning }),
      center = ui.text(items and "改动尚未保存" or "无法读取随手记"),
      trailing = ui.button(ui.text("重试"), function() retry(); refresh() end,
        { key = "retry", frame = { w = 60, h = 32 } }),
    },
  }
end

island.preview(function(request)
  if request.kind == "alert" and request.channel == "due" then
    return { view = due_view({ text = "下楼跑步", todo = true }, { days = 21 }, os.time()), accent = yellow }
  end
  if request.kind ~= "activity" or request.channel ~= "notes" then return end
  local rows = {
    { key = "a", text = "产品评审\nB306 · 带上平板", todo = true, done = 0, pin = true,
      alarm = { at = 900, days = 31, due = next_time({ at = 900, days = 31 }, os.time()) } },
    { key = "b", text = "给小林发设计稿\n附上交互原型和新版图标", todo = true, done = 0 },
    { key = "c", text = "手冲咖啡配方\n水洗耶加雪菲 · 92°C · 粉水比 1:15", done = 0 },
    { key = "d", text = "下班取快递\n南门自提柜", todo = true, done = 0 },
    { key = "e", text = "读书清单", done = 0 },
    { key = "f", text = "周末骑行路线", done = 0 },
  }
  return { view = view { rows = rows, pinned = rows[1], pending = 3, count = 3, group = 0, page = 1,
    fixed = true }, accent = yellow }
end)

island.on("settings", function(next_cfg)
  if edit and not edit.id and cfg.default_kind ~= next_cfg.default_kind then
    edit.todo = next_cfg.default_kind == "todo"
  end
  cfg = next_cfg
  refresh()
end)
island.on("presentation", function(id, mode)
  if id ~= "notes" then return end
  if expanded and mode ~= "expanded" and items and not retry then
    home()
    refresh()
  end
  expanded = mode == "expanded"
end)
island.on("unload", function()
  if timer then timer:cancel() end
  act = nil
  if items and retry then retry() end
  forget_undo()
  close()
end)

load()
act = island.activity { id = "notes", channel = "notes", accent = yellow, view = current, state = state() }

todo.register {
  items = function() if not retry then return items end end,
  draft = draft, title = title, normalize = normalize, change_done = change_done,
  -- 外部写入使用副本。失败不占用编辑器重试槽，也不能在卸载时意外重放。
  commit = function(item, old)
    if old and (edit == old or picker and picker.item == old) then return "conflict" end
    if not persist(item) then return "unavailable" end
    if old then
      dismiss(old)
      old.text, old.alarm = item.text, item.alarm
      old.done, old.pin, old.recent, old.held = item.done, item.pin, item.recent, item.held
    end
    if not expanded and edit and not edit.id then edit = nil end
    todo.changed()
    refresh()
  end,
}
