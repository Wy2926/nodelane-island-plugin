--[[
==IslandPlugin==
@id          planner
@name        日历待办
@description 月历、日程提醒、待办与每日便签，数据只保存在本机
@version     0.1.0
@author      NodeLane
@api         1
@min_host    0.4.7
@icon        planner.store/icon.png
==/IslandPlugin==

==Settings==
[week_start]
type = "select"
label = "每周第一天"
default = "monday"
options = [{ value = "monday", label = "周一" }, { value = "sunday", label = "周日" }]

[default_duration]
type = "number"
label = "新日程默认时长"
default = 60
min = 15
max = 720
step = 15
unit = "分钟"

[default_reminder]
type = "select"
label = "新日程默认提醒"
default = 15
options = [
    { value = 0, label = "不提醒" },
    { value = 5, label = "提前 5 分钟" },
    { value = 15, label = "提前 15 分钟" },
    { value = 30, label = "提前 30 分钟" },
    { value = 60, label = "提前 1 小时" },
    { value = 1440, label = "提前 1 天" },
]

[snooze]
type = "select"
label = "稍后提醒"
default = 10
options = [{ value = 5, label = "5 分钟" }, { value = 10, label = "10 分钟" }, { value = 15, label = "15 分钟" }, { value = 30, label = "30 分钟" }]

[todo_done]
type = "select"
label = "已完成待办"
description = "勾选完成后在当天列表中的位置。"
default = "stay"
options = [{ value = "stay", label = "留在原地" }, { value = "bottom", label = "移到末尾" }, { value = "hide", label = "不显示" }]

[rollover]
type = "select"
label = "过期未完成待办"
default = "stay"
options = [{ value = "stay", label = "留在原来那天" }, { value = "today", label = "自动移到今天" }]
==/Settings==

==Channels==
[planner]
label = "日历与待办"
description = "月历、每天的日程、待办与便签。"
kind = "activity"
resident = "always"

[reminder]
label = "日程提醒"
description = "按设置的提前时间提醒即将开始或进行中的日程，可稍后提醒。"
kind = "alert"
level = "banner"
==/Channels==
]]
local ffi = require "ffi"
local ui, cfg = island.ui, island.settings
local p = require "island.presentation"
local color = p.color
local accent, teal, warn = "#5E5CE6", "#2DD4BF", "#FF9F0A"
local circle = "\u{EA3A}"

-- 使用 Windows 自带的 SQLite；路径全程保留 UTF-16，文本单独绑定为 UTF-8。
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

local function append(buffer, at, literal)
  for i = 1, #literal do buffer[at + i - 1] = literal:byte(i) end
  buffer[at + #literal] = 0
  return at + #literal
end

local function close()
  if db then sql.sqlite3_close(db); db = nil end
end

local function bind(stmt, ...)
  local rc = 0
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" then
      -- SQLITE_TRANSIENT：SQLite 在返回前复制正文，不借用 Lua 字符串。
      rc = sql.sqlite3_bind_text(stmt, i, value, #value, ffi.cast("void (*)(void *)", -1))
    else
      rc = sql.sqlite3_bind_int64(stmt, i, math.floor(tonumber(value) or 0))
    end
    if rc ~= 0 then return rc end
  end
  return 0
end

local function exec(statement, ...)
  if not db then return false end
  local out = ffi.new("sqlite3_stmt *[1]")
  if sql.sqlite3_prepare_v2(db, statement, -1, out, nil) ~= 0 then return false end
  local stmt = out[0]
  local rc = bind(stmt, ...)
  if rc == 0 then rc = sql.sqlite3_step(stmt) end
  local fin = sql.sqlite3_finalize(stmt)
  return rc == 101 and fin == 0
end

local function text_column(stmt, index, limit)
  local ptr = sql.sqlite3_column_text(stmt, index)
  if ptr == nil then return "" end
  local size = sql.sqlite3_column_bytes(stmt, index)
  if size < 0 or size > (limit or 32767 * 3) then return nil end
  local value = ffi.string(ptr, size)
  if value:find("%z", 1, true) then return nil end
  return value
end

local function number_column(stmt, index)
  return tonumber(sql.sqlite3_column_int64(stmt, index))
end

local function query_rows(statement, map, ...)
  if not db then return nil end
  local out = ffi.new("sqlite3_stmt *[1]")
  if sql.sqlite3_prepare_v2(db, statement, -1, out, nil) ~= 0 then return nil end
  local stmt = out[0]
  local rc = bind(stmt, ...)
  local rows = {}
  if rc == 0 then
    while true do
      rc = sql.sqlite3_step(stmt)
      if rc ~= 100 then break end
      local row = map(stmt)
      if not row then rows = nil; break end
      rows[#rows + 1] = row
    end
  else
    rows = nil
  end
  local fin = sql.sqlite3_finalize(stmt)
  if rc ~= 101 or fin ~= 0 then return nil end
  return rows
end

-- 日期使用本地日历键 YYYY-MM-DD；日程时间戳使用本地秒。
local function parse_day(value)
  if type(value) ~= "string" then return nil end
  local y, m, d = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  y, m, d = tonumber(y), tonumber(m), tonumber(d)
  if not y or y < 2000 or y > 2200 or m < 1 or m > 12 or d < 1 or d > 31 then return nil end
  local t = os.time { year = y, month = m, day = d, hour = 12, min = 0, sec = 0 }
  if not t or os.date("%Y-%m-%d", t) ~= value then return nil end
  return { year = y, month = m, day = d }
end

local function day_time(year, month, day, hour, min)
  return os.time { year = year, month = month, day = day, hour = hour or 12, min = min or 0, sec = 0 }
end

local function day_key(timestamp)
  return os.date("%Y-%m-%d", timestamp)
end

local function today_key()
  return day_key(os.time())
end

local function shift_day(day, delta)
  local d = parse_day(day)
  if not d then return day end
  return os.date("%Y-%m-%d", os.time { year = d.year, month = d.month, day = d.day + delta, hour = 12 })
end

local function date_diff(from_day, to_day)
  local a, b = parse_day(from_day), parse_day(to_day)
  if not a or not b then return 0 end
  local ta = day_time(a.year, a.month, a.day, 12)
  local tb = day_time(b.year, b.month, b.day, 12)
  return math.floor((tb - ta) / 86400 + 0.5)
end

local function days_in_month(year, month)
  return os.date("*t", os.time { year = year, month = month + 1, day = 0, hour = 12 }).day
end

local function weekday_of(day)
  local d = parse_day(day)
  if not d then return 1 end
  local w = os.date("*t", day_time(d.year, d.month, d.day, 12)).wday
  return w == 1 and 7 or w - 1
end

local weekday_names = { "一", "二", "三", "四", "五", "六", "日" }

local function date_text(day)
  local d = parse_day(day)
  if not d then return day end
  return string.format("%d月%d日", d.month, d.day)
end

local function date_weekday_text(day)
  return date_text(day) .. " 周" .. weekday_names[weekday_of(day)]
end

local function short_date(day)
  local d = parse_day(day)
  return d and string.format("%02d/%02d", d.month, d.day) or day
end

local function trim(value)
  return (value or ""):gsub("　", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

local function first_line(value)
  local line = (value or ""):match("^[^\r\n]+")
  line = line and trim(line) or ""
  return line ~= "" and line or nil
end

local function month_grid(year, month)
  local first = string.format("%04d-%02d-01", year, month)
  local wd = weekday_of(first)
  local offset = cfg.week_start == "sunday" and (wd % 7) or (wd - 1)
  local start = shift_day(first, -offset)
  local out = {}
  for i = 0, 41 do out[#out + 1] = shift_day(start, i) end
  return out
end

local repeat_order = { "none", "daily", "weekdays", "weekly", "monthly", "yearly" }
local repeat_labels = {
  none = "不重复", daily = "每天", weekdays = "工作日", weekly = "每周", monthly = "每月", yearly = "每年",
}

local function repeat_label(value)
  return repeat_labels[value] or "不重复"
end

local remind_order = { 0, 5, 15, 30, 60, 1440 }

local function remind_label(minutes)
  minutes = math.floor(tonumber(minutes) or 0)
  if minutes <= 0 then return "不提醒" end
  if minutes % 1440 == 0 then return "提前 " .. math.floor(minutes / 1440) .. " 天" end
  if minutes % 60 == 0 then return "提前 " .. math.floor(minutes / 60) .. " 小时" end
  return "提前 " .. minutes .. " 分钟"
end

local function is_skipped(ev, day)
  return ev.skipped ~= "" and ("," .. ev.skipped .. ","):find("," .. day .. ",", 1, true) ~= nil
end

local function repeat_match(ev, day)
  local repeat_kind = ev.repeat_kind
  if repeat_kind == "none" then return day == day_key(ev.start) end
  if day < day_key(ev.start) then return false end
  if ev.repeat_until ~= "" and day > ev.repeat_until then return false end
  if repeat_kind == "daily" then return true end
  if repeat_kind == "weekdays" then return weekday_of(day) <= 5 end
  if repeat_kind == "weekly" then return weekday_of(day) == weekday_of(day_key(ev.start)) end
  local p1, p2 = parse_day(day), parse_day(day_key(ev.start))
  if not p1 or not p2 then return false end
  if repeat_kind == "monthly" then return p1.day == p2.day end
  if repeat_kind == "yearly" then return p1.month == p2.month and p1.day == p2.day end
  return false
end

local function occurrence_for_start_day(ev, candidate)
  local start_day = day_key(ev.start)
  if candidate < start_day then return nil end
  if ev.repeat_kind == "none" then
    if candidate ~= start_day then return nil end
    return { start = ev.start, finish = ev.finish, occ_day = start_day, day = candidate }
  end
  if ev.repeat_until ~= "" and candidate > ev.repeat_until then return nil end
  if not repeat_match(ev, candidate) or is_skipped(ev, candidate) then return nil end
  local span = math.max(0, date_diff(start_day, day_key(ev.finish)))
  if ev.all_day then
    local p1, p2 = parse_day(candidate), parse_day(shift_day(candidate, span))
    return {
      start = day_time(p1.year, p1.month, p1.day, 12),
      finish = day_time(p2.year, p2.month, p2.day, 12),
      occ_day = candidate, day = candidate,
    }
  end
  local base, p1 = os.date("*t", ev.start), parse_day(candidate)
  local start_at = os.time { year = p1.year, month = p1.month, day = p1.day,
    hour = base.hour, min = base.min, sec = base.sec }
  return { start = start_at, finish = start_at + (ev.finish - ev.start), occ_day = candidate, day = candidate }
end

local function event_occurrences(ev, day)
  local start_day, finish_day = day_key(ev.start), day_key(ev.finish)
  if ev.repeat_kind == "none" then
    if day < start_day or day > finish_day then return {} end
    return { { start = ev.start, finish = ev.finish, occ_day = start_day, day = day } }
  end
  local span = math.max(0, date_diff(start_day, finish_day))
  local out = {}
  for offset = 0, span do
    local occ = occurrence_for_start_day(ev, shift_day(day, -offset))
    if occ then out[#out + 1] = occ end
  end
  return out
end

local function events_on(list, day)
  local out = {}
  for _, ev in ipairs(list) do
    for _, occ in ipairs(event_occurrences(ev, day)) do
      out[#out + 1] = { ev = ev, occ = occ,
        key = tostring(ev.id) .. ":" .. occ.occ_day .. ":" .. tostring(occ.start) }
    end
  end
  table.sort(out, function(a, b)
    if a.ev.all_day ~= b.ev.all_day then return a.ev.all_day end
    if a.occ.start ~= b.occ.start then return a.occ.start < b.occ.start end
    return (a.ev.id or 0) < (b.ev.id or 0)
  end)
  return out
end

local function todos_on(list, day)
  local today = today_key()
  local out, seen = {}, {}
  for _, item in ipairs(list) do
    local entry
    if item.due == day then
      entry = { todo = item, overdue = false }
    elseif item.due == "" then
      entry = { todo = item, overdue = false }
    elseif day == today and cfg.rollover == "today" and item.due < day then
      if item.done == 0 or (item.completed > 0 and day_key(item.completed) == day) then
        entry = { todo = item, overdue = true }
      end
    end
    if entry and not seen[item.id] then
      seen[item.id] = true
      if item.done == 0 or cfg.todo_done ~= "hide" then out[#out + 1] = entry end
    end
  end
  local function group(entry)
    if entry.todo.due == "" then return 2 end
    return entry.overdue and 0 or 1
  end
  table.sort(out, function(a, b)
    local ga, gb = group(a), group(b)
    if ga ~= gb then return ga < gb end
    if cfg.todo_done == "bottom" and (a.todo.done == 0) ~= (b.todo.done == 0) then
      return a.todo.done == 0
    end
    return a.todo.id < b.todo.id
  end)
  return out
end

local events, todos, notes = {}, {}, {}
local loaded, load_failed = false, false

local function load_events()
  return query_rows([[SELECT id,title,body,start,finish,all_day,repeat,remind,until,skipped
      FROM events ORDER BY start, id]], function(stmt)
    local id = number_column(stmt, 0)
    if not id or id < 1 or id >= 2^53 then return nil end
    local title, body = text_column(stmt, 1, 2048), text_column(stmt, 2)
    if not title or not body or trim(title):gsub("[\r\n]+", " ") == "" then return nil end
    title = trim(title):gsub("[\r\n]+", " ")
    local start_ts, finish_ts = number_column(stmt, 3), number_column(stmt, 4)
    if not start_ts or not finish_ts or start_ts <= 0 or finish_ts < start_ts
        or finish_ts >= 32503680000 then return nil end
    local all_day = number_column(stmt, 5) == 1
    local repeat_kind = text_column(stmt, 6, 16)
    if not repeat_labels[repeat_kind] then return nil end
    local remind = number_column(stmt, 7) or 0
    if remind < 0 or remind > 10080 then remind = 0 end
    local until_day = text_column(stmt, 8, 16)
    if not until_day or (until_day ~= "" and not parse_day(until_day)) then return nil end
    local skipped = text_column(stmt, 9, 4096)
    if not skipped then return nil end
    return { id = id, title = title, body = body, start = start_ts, finish = finish_ts,
      all_day = all_day, repeat_kind = repeat_kind, remind = remind, repeat_until = until_day, skipped = skipped }
  end)
end

local function load_todos()
  return query_rows([[SELECT id,title,done,due,created,completed FROM todos ORDER BY id]], function(stmt)
    local id = number_column(stmt, 0)
    if not id or id < 1 or id >= 2^53 then return nil end
    local title = text_column(stmt, 1, 4096)
    if not title then return nil end
    title = trim(title):gsub("[\r\n]+", " ")
    if title == "" then return nil end
    local done = number_column(stmt, 2) == 1 and 1 or 0
    local due = text_column(stmt, 3, 16)
    if not due or (due ~= "" and not parse_day(due)) then return nil end
    local created = number_column(stmt, 4) or 0
    local completed = number_column(stmt, 5) or 0
    if created < 0 or created >= 32503680000 or completed < 0 or completed >= 32503680000 then return nil end
    return { id = id, title = title, done = done, due = due, created = created, completed = completed }
  end)
end

local function load_notes()
  local rows = query_rows("SELECT day,text FROM notes", function(stmt)
    local day = text_column(stmt, 0, 16)
    if not day or not parse_day(day) then return nil end
    local text = text_column(stmt, 1)
    if not text then return nil end
    return { day = day, text = text }
  end)
  if not rows then return nil end
  local map = {}
  for _, row in ipairs(rows) do
    if row.text:find("%S") then map[row.day] = row.text end
  end
  return map
end

local function open()
  local path, name = ffi.new("uint16_t[32768]"), ffi.new("uint16_t[13]")
  append(name, 0, "LOCALAPPDATA")
  local n = ffi.C.GetEnvironmentVariableW(name, path, 32768)
  if n < 3 or n > 32768 - 32 or not (path[1] == 58 and path[2] == 92 or path[0] == 92 and path[1] == 92) then
    return false
  end
  n = append(path, n, "\\Island\\state")
  local err = shell.SHCreateDirectoryExW(nil, path, nil)
  if err ~= 0 and err ~= 183 then return false end
  append(path, n, "\\planner.sqlite3")
  local out = ffi.new("sqlite3 *[1]")
  local rc = sql.sqlite3_open16(path, out)
  db = out[0]
  if rc ~= 0 then db = nil; return false end
  local ok = exec([[CREATE TABLE IF NOT EXISTS events (
      id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, body TEXT NOT NULL DEFAULT '',
      start INTEGER NOT NULL, finish INTEGER NOT NULL, all_day INTEGER NOT NULL DEFAULT 0,
      repeat TEXT NOT NULL DEFAULT 'none', remind INTEGER NOT NULL DEFAULT 0,
      until TEXT NOT NULL DEFAULT '', skipped TEXT NOT NULL DEFAULT '')]])
    and exec([[CREATE TABLE IF NOT EXISTS todos (
      id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, done INTEGER NOT NULL DEFAULT 0,
      due TEXT NOT NULL DEFAULT '', created INTEGER NOT NULL, completed INTEGER NOT NULL DEFAULT 0)]])
    and exec([[CREATE TABLE IF NOT EXISTS notes (
      day TEXT PRIMARY KEY, text TEXT NOT NULL)]])
  if not ok then close(); return false end
  return true
end

local function find_event(id)
  for _, ev in ipairs(events) do if ev.id == id then return ev end end
end

local function find_todo(id)
  for _, item in ipairs(todos) do if item.id == id then return item end end
end

local function remove_todo_memory(id)
  for i, item in ipairs(todos) do
    if item.id == id then table.remove(todos, i); return item end
  end
end

local function remove_event_memory(id)
  for i, ev in ipairs(events) do
    if ev.id == id then table.remove(events, i); return ev end
  end
end

local function persist_event(ev)
  if ev.id then
    return exec([[UPDATE events SET title=?,body=?,start=?,finish=?,all_day=?,repeat=?,remind=?,until=?,skipped=?
        WHERE id=?]], ev.title, ev.body, ev.start, ev.finish, ev.all_day and 1 or 0, ev.repeat_kind,
      ev.remind or 0, ev.repeat_until or "", ev.skipped or "", ev.id)
  end
  local ok = exec([[INSERT INTO events (title,body,start,finish,all_day,repeat,remind,until,skipped)
      VALUES (?,?,?,?,?,?,?,?,?)]], ev.title, ev.body, ev.start, ev.finish, ev.all_day and 1 or 0,
    ev.repeat_kind, ev.remind or 0, ev.repeat_until or "", ev.skipped or "")
  if ok then ev.id = tonumber(sql.sqlite3_last_insert_rowid(db)) end
  return ok
end

local function persist_todo(item)
  if item.id then
    return exec("UPDATE todos SET title=?,done=?,due=?,completed=? WHERE id=?",
      item.title, item.done or 0, item.due or "", item.completed or 0, item.id)
  end
  local ok = exec("INSERT INTO todos (title,done,due,created,completed) VALUES (?,?,?,?,?)",
    item.title, item.done or 0, item.due or "", item.created or os.time(), item.completed or 0)
  if ok then item.id = tonumber(sql.sqlite3_last_insert_rowid(db)) end
  return ok
end

-- 视图状态与可变草稿。
local act, refresh, snapshot, flush_note, schedule_reminders
local mode = "month"
local selected_day = today_key()
local tab = "events"
local list_offset = 0
local month_y, month_m = tonumber(os.date("%Y")), tonumber(os.date("%m"))
local edit, edit_error, edit_from_todo = nil, nil, false
local todo_draft, todo_error = nil, nil
local pick_what, pick_y, pick_m = nil, month_y, month_m
local note_timer, note_dirty_day, note_dirty_text = nil, nil, nil
local reminder_timer = nil
local reminder_state, active_alerts = {}, {}

local function save_note(day, text)
  if not loaded then return end
  local existing = notes[day] or ""
  if existing == text then return end
  if not trim(text):find("%S") then
    if existing ~= "" then
      if exec("DELETE FROM notes WHERE day=?", day) then notes[day] = nil end
    end
    return
  end
  if exec("REPLACE INTO notes (day,text) VALUES (?,?)", day, text) then notes[day] = text end
end

local function commit_note(day, text)
  if note_timer then note_timer:cancel(); note_timer = nil end
  if note_dirty_day == day then note_dirty_day, note_dirty_text = nil, nil end
  save_note(day, text)
end

flush_note = function()
  if note_timer then note_timer:cancel(); note_timer = nil end
  if note_dirty_day then
    local day, text = note_dirty_day, note_dirty_text
    note_dirty_day, note_dirty_text = nil, nil
    save_note(day, text)
  end
end

local function schedule_note(day, text)
  note_dirty_day, note_dirty_text = day, text
  if note_timer then note_timer:cancel() end
  note_timer = island.after(400, function()
    note_timer = nil
    local d, t = note_dirty_day, note_dirty_text
    note_dirty_day, note_dirty_text = nil, nil
    if d then save_note(d, t) end
  end)
end

snapshot = function()
  return {
    loaded = loaded, load_failed = load_failed, mode = mode, day = selected_day, tab = tab,
    offset = list_offset, month_y = month_y, month_m = month_m, events = events, todos = todos,
    notes = notes, edit = edit or false, todo = todo_draft or false,
    pick = pick_what or false, pick_y = pick_y, pick_m = pick_m,
  }
end

refresh = function()
  if act then act:set(snapshot()) end
end

local function dismiss_event_alerts(event_id)
  local prefix = tostring(event_id) .. ":"
  for key, handle in pairs(active_alerts) do
    if key:sub(1, #prefix) == prefix then
      active_alerts[key] = nil
      handle:dismiss()
    end
  end
end

local function set_day(day)
  flush_note()
  selected_day = day
  local d = parse_day(day)
  if d then month_y, month_m = d.year, d.month end
  list_offset = 0
end

local function go_today()
  flush_note()
  set_day(today_key())
  mode = "day"
  refresh()
end

local function shift_month(delta)
  month_m = month_m + delta
  if month_m < 1 then month_m, month_y = 12, month_y - 1 end
  if month_m > 12 then month_m, month_y = 1, month_y + 1 end
  refresh()
end

local function shift_pick_month(delta)
  pick_m = pick_m + delta
  if pick_m < 1 then pick_m, pick_y = 12, pick_y - 1 end
  if pick_m > 12 then pick_m, pick_y = 1, pick_y + 1 end
  refresh()
end

local function select_day(day)
  if mode == "pick" then
    local what = pick_what
    if what == "event" and edit then
      local p = parse_day(day)
      local old = edit.start
      local old_clock = os.date("*t", old)
      if edit.all_day then
        local span = date_diff(day_key(edit.start), day_key(edit.finish))
        local pf = parse_day(shift_day(day, span))
        edit.start = day_time(p.year, p.month, p.day, 12)
        edit.finish = day_time(pf.year, pf.month, pf.day, 12)
      else
        local duration = edit.finish - edit.start
        edit.start = os.time { year = p.year, month = p.month, day = p.day,
          hour = old_clock.hour, min = old_clock.min, sec = old_clock.sec }
        edit.finish = edit.start + duration
      end
      edit.occ_day = day_key(edit.start)
      pick_what = nil
      mode = "event-options"
    elseif what == "todo" and todo_draft then
      todo_draft.due = day
      if todo_draft.id then
        local item = find_todo(todo_draft.id)
        if item then
          item.title = trim(todo_draft.title)
          if item.title ~= "" then
            item.due = day
            persist_todo(item)
          end
        end
      end
      pick_what = nil
      mode = "todo"
    end
    refresh()
    return
  end
  set_day(day)
  mode = "day"
  refresh()
end

local function move_day(delta)
  flush_note()
  set_day(shift_day(selected_day, delta))
  refresh()
end

local function open_month()
  flush_note()
  local d = parse_day(selected_day)
  if d then month_y, month_m = d.year, d.month end
  mode = "month"
  refresh()
end

local function set_tab(next_tab)
  if next_tab == tab then return end
  flush_note()
  tab = next_tab
  list_offset = 0
  refresh()
end

local function new_event()
  flush_note()
  local day = selected_day
  local p1 = parse_day(day)
  local start = day_time(p1.year, p1.month, p1.day, 9)
  if day == today_key() and start <= os.time() then
    local now = os.date("*t", os.time())
    start = os.time { year = now.year, month = now.month, day = now.day, hour = now.hour + 1, min = 0, sec = 0 }
  end
  local duration = math.max(15, tonumber(cfg.default_duration) or 60) * 60
  edit = { id = false, title = "", body = "", start = start, finish = start + duration,
    all_day = false, repeat_kind = "none", remind = math.max(0, math.floor(tonumber(cfg.default_reminder) or 0)),
    repeat_until = "", skipped = "", occ_day = day_key(start), delete_menu = false }
  edit_from_todo, edit_error = false, nil
  mode = "event"
  refresh()
end

local function open_event(ev, occ)
  flush_note()
  edit = { id = ev.id, title = ev.title, body = ev.body or "", start = ev.start, finish = ev.finish,
    all_day = ev.all_day == true, repeat_kind = ev.repeat_kind or "none", remind = ev.remind or 0,
    repeat_until = ev.repeat_until or "", skipped = ev.skipped or "",
    occ_day = occ and occ.occ_day or day_key(ev.start), delete_menu = false }
  edit_from_todo, edit_error = false, nil
  mode = "event"
  refresh()
end

local function event_text(e)
  if not e then return "" end
  if e.body and e.body ~= "" then return e.title .. "\n" .. e.body end
  return e.title or ""
end

local function set_event_text(text)
  if not edit then return end
  local title, body = text:match("^([^\r\n]*)\r?\n?(.*)$")
  edit.title = title or ""
  edit.body = body or ""
  edit_error = nil
end

local function open_event_options()
  if not edit then return end
  if edit.all_day and not parse_day(day_key(edit.start)) then return end
  edit_error = nil
  mode = "event-options"
  refresh()
end

local function shift_event_day(delta)
  if not edit then return end
  local start_day, finish_day = day_key(edit.start), day_key(edit.finish)
  if edit.all_day then
    local span = date_diff(start_day, finish_day)
    local new_day = shift_day(start_day, delta)
    local p1, p2 = parse_day(new_day), parse_day(shift_day(new_day, span))
    edit.start = day_time(p1.year, p1.month, p1.day, 12)
    edit.finish = day_time(p2.year, p2.month, p2.day, 12)
  else
    local base = os.date("*t", edit.start)
    local p1 = parse_day(shift_day(start_day, delta))
    local duration = edit.finish - edit.start
    edit.start = os.time { year = p1.year, month = p1.month, day = p1.day,
      hour = base.hour, min = base.min, sec = base.sec }
    edit.finish = edit.start + duration
  end
  edit.occ_day = day_key(edit.start)
  refresh()
end

local function shift_event_time(delta)
  if not edit or edit.all_day then return end
  if edit.start + delta <= 0 then return end
  edit.start = edit.start + delta
  edit.finish = edit.finish + delta
  edit.occ_day = day_key(edit.start)
  refresh()
end

local function shift_event_duration(delta)
  if not edit or edit.all_day then return end
  local duration = (edit.finish - edit.start) + delta * 60
  duration = math.max(15 * 60, math.min(duration, 7 * 86400))
  edit.finish = edit.start + duration
  refresh()
end

local function toggle_all_day()
  if not edit then return end
  if edit.all_day then
    local p1 = parse_day(day_key(edit.start))
    local start = day_time(p1.year, p1.month, p1.day, 9)
    edit.start = start
    edit.finish = start + math.max(15, tonumber(cfg.default_duration) or 60) * 60
    edit.all_day = false
  else
    local start_day, finish_day = day_key(edit.start), day_key(edit.finish)
    if finish_day < start_day then finish_day = start_day end
    local p1, p2 = parse_day(start_day), parse_day(finish_day)
    edit.start = day_time(p1.year, p1.month, p1.day, 12)
    edit.finish = day_time(p2.year, p2.month, p2.day, 12)
    edit.all_day = true
  end
  edit.occ_day = day_key(edit.start)
  refresh()
end

local function cycle_repeat()
  if not edit then return end
  local index = 1
  for i, key in ipairs(repeat_order) do if key == edit.repeat_kind then index = i; break end end
  local next_key = repeat_order[index % #repeat_order + 1]
  edit.repeat_kind = next_key
  if next_key == "none" then edit.repeat_until, edit.skipped = "", "" end
  refresh()
end

local function cycle_remind()
  if not edit then return end
  local current = math.floor(tonumber(edit.remind) or 0)
  local index = 1
  for i, value in ipairs(remind_order) do
    if value == current then index = i; break end
    if value < current then index = i + 1 end
  end
  edit.remind = remind_order[index % #remind_order + 1]
  refresh()
end

local function open_event_picker()
  if not edit then return end
  local d = parse_day(day_key(edit.start)) or parse_day(selected_day)
  pick_what, pick_y, pick_m = "event", d.year, d.month
  mode = "pick"
  refresh()
end

local function save_event()
  if not edit then return end
  local title = trim(edit.title):gsub("[\r\n]+", " ")
  if title == "" then
    edit_error = "请填写日程标题"
    refresh()
    return
  end
  local start_ts, finish_ts = edit.start, edit.finish
  if edit.all_day then
    local p1 = parse_day(day_key(start_ts))
    local finish_day = day_key(finish_ts)
    if finish_day < day_key(start_ts) then finish_day = day_key(start_ts) end
    local p2 = parse_day(finish_day)
    start_ts = day_time(p1.year, p1.month, p1.day, 12)
    finish_ts = day_time(p2.year, p2.month, p2.day, 12)
  elseif finish_ts <= start_ts then
    finish_ts = start_ts + 15 * 60
  end
  local repeat_kind = edit.repeat_kind or "none"
  local until_day = repeat_kind == "none" and "" or (edit.repeat_until or "")
  local skipped = repeat_kind == "none" and "" or (edit.skipped or "")
  local remind = math.max(0, math.min(10080, math.floor(tonumber(edit.remind) or 0)))
  local saved
  if edit.id then
    local ev = find_event(edit.id)
    if not ev then edit_error = "日程已不存在"; refresh(); return end
    ev.title, ev.body, ev.start, ev.finish = title, edit.body or "", start_ts, finish_ts
    ev.all_day, ev.repeat_kind, ev.remind, ev.repeat_until, ev.skipped = edit.all_day, repeat_kind, remind, until_day, skipped
    if not persist_event(ev) then edit_error = "保存失败"; refresh(); return end
  else
    saved = { title = title, body = edit.body or "", start = start_ts, finish = finish_ts,
      all_day = edit.all_day, repeat_kind = repeat_kind, remind = remind, repeat_until = until_day, skipped = skipped }
    if not persist_event(saved) then edit_error = "保存失败"; refresh(); return end
    events[#events + 1] = saved
  end
  if edit_from_todo then
    local item = find_todo(edit_from_todo)
    if item then
      if exec("DELETE FROM todos WHERE id=?", item.id) then remove_todo_memory(item.id) end
    end
  end
  if edit_error == nil then
    set_day(day_key(start_ts))
    mode, tab = "day", "events"
    edit, edit_from_todo, edit_error = nil, false, nil
    refresh()
    schedule_reminders()
  end
end

local function back_from_event()
  edit_error = nil
  if mode == "event-options" then
    mode = "event"
  else
    mode, tab = "day", "events"
    edit, edit_from_todo = nil, false
  end
  refresh()
end

local function delete_event_request()
  if not edit then return end
  if not edit.id or edit.repeat_kind == "none" then
    if edit.id then
      if exec("DELETE FROM events WHERE id=?", edit.id) then
        remove_event_memory(edit.id)
        dismiss_event_alerts(edit.id)
      end
    end
    mode, tab = "day", "events"
    edit, edit_error, edit_from_todo = nil, nil, false
    refresh()
    schedule_reminders()
  else
    edit.delete_menu = true
    refresh()
  end
end

local function cancel_delete_menu()
  if edit then edit.delete_menu = false end
  refresh()
end

local function delete_event_choice(choice)
  if not edit or not edit.id then return end
  local ev = find_event(edit.id)
  if not ev then
    mode, tab, edit = "day", "events", nil
    refresh()
    return
  end
  local occ_day = edit.occ_day or day_key(ev.start)
  if choice == "all" then
    if exec("DELETE FROM events WHERE id=?", ev.id) then
      remove_event_memory(ev.id)
      dismiss_event_alerts(ev.id)
    end
  elseif choice == "this" then
    if not is_skipped(ev, occ_day) then
      local skipped = ev.skipped == "" and occ_day or (ev.skipped .. "," .. occ_day)
      if exec("UPDATE events SET skipped=? WHERE id=?", skipped, ev.id) then ev.skipped = skipped end
    end
  elseif choice == "after" then
    if occ_day <= day_key(ev.start) then
      if exec("DELETE FROM events WHERE id=?", ev.id) then
        remove_event_memory(ev.id)
        dismiss_event_alerts(ev.id)
      end
    else
      local until_day = shift_day(occ_day, -1)
      if exec("UPDATE events SET until=? WHERE id=?", until_day, ev.id) then ev.repeat_until = until_day end
    end
  end
  set_day(occ_day)
  mode, tab = "day", "events"
  edit, edit_error, edit_from_todo = nil, nil, false
  refresh()
  schedule_reminders()
end

local function open_todo(item)
  flush_note()
  todo_draft = { id = item.id, title = item.title, done = item.done, due = item.due }
  todo_error = nil
  mode = "todo"
  refresh()
end

local function new_todo()
  flush_note()
  todo_draft = { id = false, title = "", done = 0, due = selected_day }
  todo_error = nil
  mode = "todo"
  refresh()
end

local function save_todo_draft(close)
  if not todo_draft then return end
  local title = trim(todo_draft.title):gsub("[\r\n]+", " ")
  if title == "" then
    todo_error = "请填写待办内容"
    refresh()
    return
  end
  todo_draft.title = title
  todo_error = nil
  if todo_draft.id then
    local item = find_todo(todo_draft.id)
    if not item then todo_draft, mode, tab = nil, "day", "todos"; refresh(); return end
    item.title, item.due, item.done = title, todo_draft.due or "", todo_draft.done or 0
    if not persist_todo(item) then todo_error = "保存失败"; refresh(); return end
    if close then
      todo_draft, todo_error = nil, nil
      mode, tab, list_offset = "day", "todos", 0
      refresh()
    end
  elseif close then
    local item = { title = title, done = 0, due = todo_draft.due or "", created = os.time(), completed = 0 }
    if not persist_todo(item) then todo_error = "保存失败"; refresh(); return end
    todos[#todos + 1] = item
    todo_draft, todo_error = nil, nil
    mode, tab, list_offset = "day", "todos", 0
    refresh()
  end
end

local function back_from_todo()
  if todo_draft and todo_draft.id then save_todo_draft(false) end
  todo_draft, todo_error = nil, nil
  mode, tab = "day", "todos"
  refresh()
end

local function delete_todo_draft()
  if todo_draft and todo_draft.id then
    if exec("DELETE FROM todos WHERE id=?", todo_draft.id) then remove_todo_memory(todo_draft.id) end
  end
  todo_draft, todo_error = nil, nil
  mode, tab = "day", "todos"
  refresh()
end

local function toggle_todo_long()
  if not todo_draft then return end
  if todo_draft.due == "" then todo_draft.due = selected_day else todo_draft.due = "" end
  if todo_draft.id then save_todo_draft(false) end
  refresh()
end

local function open_todo_picker()
  if not todo_draft then return end
  local day = todo_draft.due ~= "" and todo_draft.due or selected_day
  local d = parse_day(day) or parse_day(selected_day)
  pick_what, pick_y, pick_m = "todo", d.year, d.month
  mode = "pick"
  refresh()
end

local function convert_todo_to_event()
  if not todo_draft then return end
  local title = trim(todo_draft.title):gsub("[\r\n]+", " ")
  if title == "" then todo_error = "请填写待办内容"; refresh(); return end
  local due_day = todo_draft.due ~= "" and todo_draft.due or selected_day
  local d = parse_day(due_day) or parse_day(selected_day)
  local start = day_time(d.year, d.month, d.day, 9)
  local now = os.time()
  if due_day == today_key() and start <= now then
    local t = os.date("*t", now)
    start = os.time { year = t.year, month = t.month, day = t.day, hour = t.hour + 1, min = 0, sec = 0 }
  end
  local duration = math.max(15, tonumber(cfg.default_duration) or 60) * 60
  edit = { id = false, title = title, body = "", start = start, finish = start + duration,
    all_day = false, repeat_kind = "none", remind = math.max(0, math.floor(tonumber(cfg.default_reminder) or 0)),
    repeat_until = "", skipped = "", occ_day = day_key(start), delete_menu = false }
  edit_from_todo = todo_draft.id or false
  edit_error = nil
  todo_draft, todo_error = nil, nil
  mode = "event"
  refresh()
end

local function toggle_todo_item(item)
  if not loaded then return end
  if item.done > 0 then item.done, item.completed = 0, 0 else item.done, item.completed = 1, os.time() end
  if not persist_todo(item) then
    if item.done > 0 then item.done, item.completed = 0, 0 else item.done, item.completed = 1, os.time() end
    return
  end
  refresh()
end

-- 提醒周期检查：只对已开启提醒且未结束的日程触发，错过时也在结束前补发。
local function reminder_span(ev, occ)
  if ev.all_day then
    local sd = parse_day(occ.occ_day or day_key(occ.start))
    local ed = parse_day(day_key(occ.finish)) or sd
    return day_time(sd.year, sd.month, sd.day, 0), day_time(ed.year, ed.month, ed.day, 23, 59)
  end
  return occ.start, occ.finish
end

local function reminder_view(ev, occ, on_view, on_snooze)
  local day = occ.occ_day or day_key(occ.start)
  local time_label = ev.all_day and "全天"
    or (os.date("%H:%M", occ.start) .. "–" .. os.date("%H:%M", occ.finish))
  local subtitle = (day == today_key() and "今天" or date_text(day)) .. " " .. time_label
  local line = first_line(ev.body)
  if line then subtitle = subtitle .. " · " .. line end
  return p.alert {
    size = "m", icon = "Bell", color = accent, title = ev.title, subtitle = subtitle,
    status = ui.text(time_label, { style = "metric", shrink = false }),
    bottom = p.actions {
      { key = "reminder-view", label = "查看", on_click = on_view },
      { key = "reminder-snooze", label = "稍后提醒", on_click = on_snooze },
    },
  }
end

local function fire_reminder(ev, occ, key)
  local handle
  local function dismiss_self()
    if active_alerts[key] == handle then active_alerts[key] = nil end
    if handle then handle:dismiss() end
  end
  local function on_view()
    dismiss_self()
    set_day(occ.day or day_key(occ.start))
    mode, tab = "day", "events"
    refresh()
  end
  local function on_snooze()
    dismiss_self()
    local _, occ_finish = reminder_span(ev, occ)
    reminder_state[key] = { finish = occ_finish, snooze = os.time() + (tonumber(cfg.snooze) or 10) * 60 }
    schedule_reminders()
  end
  handle = island.alert {
    id = "event:" .. key, channel = "reminder", accent = accent, duration = 8, ttl = 300,
    view = function() return reminder_view(ev, occ, on_view, on_snooze) end,
    on_end = function() if active_alerts[key] == handle then active_alerts[key] = nil end end,
  }
  active_alerts[key] = handle
end

schedule_reminders = function()
  if reminder_timer then reminder_timer:cancel(); reminder_timer = nil end
  if not loaded or not act then return end
  local now = os.time()
  local today = today_key()
  local active_keys = {}
  for _, ev in ipairs(events) do
    if ev.remind > 0 then
      local span = math.max(0, date_diff(day_key(ev.start), day_key(ev.finish)))
      for offset = -span, 2 do
        local candidate = shift_day(today, offset)
        local occ = occurrence_for_start_day(ev, candidate)
        if occ then
          local occ_start, occ_finish = reminder_span(ev, occ)
          if now < occ_finish then
            local key = tostring(ev.id) .. ":" .. occ.occ_day
            active_keys[key] = true
            local state = reminder_state[key]
            if state and state.snooze then
              if state.snooze <= now then
                fire_reminder(ev, occ, key)
                reminder_state[key] = { finish = occ_finish, notified = true }
              end
            elseif not state then
              local remind_at = occ_start - ev.remind * 60
              if remind_at <= now then
                fire_reminder(ev, occ, key)
                reminder_state[key] = { finish = occ_finish, notified = true }
              end
            end
          end
        end
      end
    end
  end
  for key, state in pairs(reminder_state) do
    if not active_keys[key] or (state.finish and state.finish <= now) then reminder_state[key] = nil end
  end
  local next_at
  for _, ev in ipairs(events) do
    if ev.remind > 0 then
      for offset = 0, 370 do
        local candidate = shift_day(today, offset)
        local occ = occurrence_for_start_day(ev, candidate)
        if occ then
          local key = tostring(ev.id) .. ":" .. occ.occ_day
          local state = reminder_state[key]
          local occ_start, occ_finish = reminder_span(ev, occ)
          local candidate_at
          if state and state.snooze and state.snooze > now then
            candidate_at = state.snooze
          elseif not state then
            local remind_at = occ_start - ev.remind * 60
            if remind_at > now then candidate_at = remind_at end
          end
          if candidate_at then
            if not next_at or candidate_at < next_at then next_at = candidate_at end
            break
          end
        end
      end
    end
  end
  if next_at then
    local delay = math.min(math.max(1000, (next_at - now) * 1000), 3600000)
    reminder_timer = island.after(delay, function()
      reminder_timer = nil
      schedule_reminders()
    end)
  end
end

-- 视图构建。
local function compact_summary(s)
  local today = today_key()
  local count = #events_on(s.events, today)
  for _, entry in ipairs(todos_on(s.todos, today)) do
    if entry.todo.done == 0 then count = count + 1 end
  end
  return short_date(today) .. (count > 0 and (" · " .. count) or "")
end

local function month_compact(s)
  return {
    compact = { leading = ui.symbol("Calendar", { key = "calendar-icon", color = accent }),
      trailing = ui.text(compact_summary(s), { key = "compact-summary", style = "metric", transition = "none" }) },
    minimal = ui.symbol("Calendar", { key = "calendar-min", color = accent }),
  }
end

local function day_markers(s, day)
  local has_event = #events_on(s.events, day) > 0
  local has_todo = false
  for _, entry in ipairs(todos_on(s.todos, day)) do
    if entry.todo.done == 0 then has_todo = true; break end
  end
  local has_note = s.notes[day] ~= nil and s.notes[day]:find("%S") ~= nil
  local marks, tint = "", nil
  if has_event then marks = marks .. "•"; tint = accent end
  if has_todo then marks = marks .. "○"; tint = tint or warn end
  if has_note then marks = marks .. "·"; tint = tint or teal end
  return marks, tint
end

local function calendar_grid(s, year, month, chosen_day, pick)
  local labels = cfg.week_start == "sunday"
    and { "日", "一", "二", "三", "四", "五", "六" }
    or { "一", "二", "三", "四", "五", "六", "日" }
  local head = { spacing = 1, frame = { w = "fill", h = 14 }, padding = { x = 0 } }
  for i = 1, 7 do
    head[#head + 1] = ui.vstack { frame = { w = "fill", h = 14 }, align = "center",
      ui.text(labels[i], { style = "caption", color = color.secondary }) }
  end
  local rows = { spacing = 1, frame = { w = "fill" } }
  rows[#rows + 1] = ui.hstack(head)
  local days = month_grid(year, month)
  local today = today_key()
  for row = 0, 5 do
    local line = { spacing = 1, frame = { w = "fill", h = 19 } }
    for col = 0, 6 do
      local day = days[row * 7 + col + 1]
      local d = parse_day(day)
      local same_month = d and d.month == month and d.year == year
      local is_today = day == today
      local is_chosen = day == chosen_day
      local marks, mark_tint = day_markers(s, day)
      local text_color = is_today and accent or (same_month and color.primary or color.tertiary)
      local cell = { spacing = 1, align = "center", frame = { w = "fill" } }
      cell[#cell + 1] = ui.text(tostring(d.day), { style = "caption", color = text_color })
      if marks ~= "" then
        cell[#cell + 1] = ui.text(marks, { style = "caption", color = mark_tint, shrink = false })
      end
      line[#line + 1] = ui.button(ui.hstack(cell), function() select_day(day) end, {
        key = (pick and "pick-day:" or "day:") .. day, frame = { w = "fill", h = 19 },
        accent = (is_chosen or is_today) and "#5E5CE633" or nil,
        selected = is_chosen, accessible_name = (pick and "选择日期 " or "选择 ") .. day,
        on_long_press = pick and nil or function()
          local d0 = parse_day(day)
          if d0 then month_y, month_m = d0.year, d0.month end
          set_day(day)
          mode = "day"
          refresh()
        end,
      })
    end
    rows[#rows + 1] = ui.hstack(line)
  end
  return ui.vstack(rows)
end

local function month_summary(s, year, month)
  local counts_events, counts_todos, seen_todos = 0, 0, {}
  for _, day in ipairs(month_grid(year, month)) do
    local d = parse_day(day)
    if d and d.year == year and d.month == month then
      counts_events = counts_events + #events_on(s.events, day)
      for _, entry in ipairs(todos_on(s.todos, day)) do
        if entry.todo.done == 0 and not seen_todos[entry.todo.id] then
          seen_todos[entry.todo.id] = true
          counts_todos = counts_todos + 1
        end
      end
    end
  end
  return string.format("本月 %d 项日程 · %d 项未完成待办", counts_events, counts_todos)
end

local function month_page(s)
  local title = string.format("%d年%d月", s.month_y, s.month_m)
  local parts = month_compact(s)
  parts.expanded = {
    size = "xl",
    leading = ui.button(ui.symbol("ChevronLeft", { size = 16 }), function() shift_month(-1) end,
      { key = "prev-month", frame = { w = 36, h = 36 }, accessible_name = "上个月" }),
    center = ui.vstack { spacing = 1, align = "start",
      ui.hstack { spacing = 8, frame = { w = "fill" },
        ui.text(title, { key = "month-title", style = "title", frame = { w = "fill" } }),
        ui.button(ui.text("今天", { style = "caption", color = accent, shrink = false }), go_today,
          { key = "today", frame = { w = 44, h = 26 }, accent = "#5E5CE622", accessible_name = "回到今天" }),
      },
      ui.text(month_summary(s, s.month_y, s.month_m),
        { key = "month-summary", style = "caption", color = color.secondary }),
    },
    trailing = ui.button(ui.symbol("ChevronRight", { size = 16 }), function() shift_month(1) end,
      { key = "next-month", frame = { w = 36, h = 36 }, accessible_name = "下个月" }),
    bottom = calendar_grid(s, s.month_y, s.month_m, s.day, false),
  }
  return parts
end

local function tabs_view(s)
  return ui.segmented(s.tab, function(key)
    if key ~= s.tab then set_tab(key) end
  end, {
    key = "tabs", color = accent, frame = { w = 186, h = 24 },
    { key = "events", label = "日程" },
    { key = "todos", label = "待办" },
    { key = "notes", label = "便签" },
  })
end

local function events_panel(s)
  local list = events_on(s.events, s.day)
  local offset = s.offset
  local max_offset = #list > 0 and math.floor((#list - 1) / 3) * 3 or 0
  if offset > max_offset then offset = max_offset end
  list_offset = offset
  local box = { spacing = 4, frame = { w = "fill" } }
  if #list == 0 then
    box[#box + 1] = ui.vstack { frame = { w = "fill", h = 40 }, align = "center",
      ui.text("当天没有日程", { style = "caption", color = color.secondary }) }
  else
    local stack = { spacing = 3, frame = { w = "fill" } }
    for i = offset + 1, math.min(offset + 3, #list) do
      local entry = list[i]
      local ev, occ = entry.ev, entry.occ
      local time = ev.all_day and "全天" or (os.date("%H:%M", occ.start) .. "–" .. os.date("%H:%M", occ.finish))
      local row = { spacing = 6, frame = { w = "fill" } }
      row[#row + 1] = ui.text(time, { style = "caption", color = ev.all_day and teal or accent,
        shrink = false, frame = { w = ev.all_day and 32 or 78 } })
      row[#row + 1] = ui.text(ev.title, { style = "label", frame = { w = "fill" } })
      if ev.remind > 0 then row[#row + 1] = ui.symbol("Bell", { size = 12, color = color.secondary }) end
      if ev.repeat_kind ~= "none" then row[#row + 1] = ui.symbol("RepeatAll", { size = 12, color = color.secondary }) end
      stack[#stack + 1] = ui.button(ui.hstack(row), function() open_event(ev, occ) end, {
        key = "event:" .. entry.key, frame = { w = "fill", h = 28 }, accent = "#FFFFFF0F",
        accessible_name = "打开日程 " .. ev.title,
      })
    end
    box[#box + 1] = ui.vstack(stack)
  end
  local bar = { spacing = 6, frame = { w = "fill", h = 30 }, align = "center" }
  bar[#bar + 1] = ui.button(ui.hstack { spacing = 5, ui.symbol("Add", { size = 13, color = accent }),
    ui.text("添加日程", { style = "caption", color = accent }) }, function() new_event() end,
    { key = "add-event", frame = { w = "fill", h = 30 }, accent = "#5E5CE622", accessible_name = "添加日程" })
  if #list > 3 then
    bar[#bar + 1] = ui.button(ui.symbol("ChevronUp", { size = 12 }), function()
      list_offset = math.max(0, offset - 3); refresh()
    end, { key = "events-prev", frame = { w = 28, h = 30 }, accessible_name = "上一页日程" })
    bar[#bar + 1] = ui.button(ui.symbol("ChevronDown", { size = 12 }), function()
      list_offset = math.min(max_offset, offset + 3); refresh()
    end, { key = "events-next", frame = { w = 28, h = 30 }, accessible_name = "下一页日程" })
  end
  box[#box + 1] = ui.hstack(bar)
  return ui.vstack(box)
end

local function todos_panel(s)
  local list = todos_on(s.todos, s.day)
  local offset = s.offset
  local max_offset = #list > 0 and math.floor((#list - 1) / 3) * 3 or 0
  if offset > max_offset then offset = max_offset end
  list_offset = offset
  local box = { spacing = 4, frame = { w = "fill" } }
  if #list == 0 then
    box[#box + 1] = ui.vstack { frame = { w = "fill", h = 40 }, align = "center",
      ui.text("当天没有待办", { style = "caption", color = color.secondary }) }
  else
    local stack = { spacing = 3, frame = { w = "fill" } }
    for i = offset + 1, math.min(offset + 3, #list) do
      local entry = list[i]
      local item = entry.todo
      local done = item.done > 0
      local label = item.title
      if item.due == "" then label = label .. " · 长期" elseif entry.overdue then label = label .. " · 逾期" end
      local row = { spacing = 6, frame = { w = "fill" } }
      row[#row + 1] = ui.button(ui.symbol(done and "Check" or circle, {
        size = 14, color = done and color.positive or color.secondary }), function() toggle_todo_item(item) end, {
        key = "todo-check:" .. item.id, frame = { w = 28, h = 28 },
        accent = done and "#30D15833" or "#FFFFFF14",
        accessible_name = (done and "恢复待办 " or "完成待办 ") .. item.title,
      })
      row[#row + 1] = ui.button(ui.text(label, { style = "label", frame = { w = "fill" },
        color = done and color.tertiary or color.primary }), function() open_todo(item) end, {
        key = "todo-open:" .. item.id, frame = { w = "fill", h = 28 }, accent = "#FFFFFF0F",
        accessible_name = "编辑待办 " .. item.title,
      })
      stack[#stack + 1] = ui.hstack(row)
    end
    box[#box + 1] = ui.vstack(stack)
  end
  local bar = { spacing = 6, frame = { w = "fill", h = 30 }, align = "center" }
  bar[#bar + 1] = ui.button(ui.hstack { spacing = 5, ui.symbol("Add", { size = 13, color = accent }),
    ui.text("添加待办", { style = "caption", color = accent }) }, function() new_todo() end,
    { key = "add-todo", frame = { w = "fill", h = 30 }, accent = "#5E5CE622", accessible_name = "添加待办" })
  if #list > 3 then
    bar[#bar + 1] = ui.button(ui.symbol("ChevronUp", { size = 12 }), function()
      list_offset = math.max(0, offset - 3); refresh()
    end, { key = "todos-prev", frame = { w = 28, h = 30 }, accessible_name = "上一页待办" })
    bar[#bar + 1] = ui.button(ui.symbol("ChevronDown", { size = 12 }), function()
      list_offset = math.min(max_offset, offset + 3); refresh()
    end, { key = "todos-next", frame = { w = 28, h = 30 }, accessible_name = "下一页待办" })
  end
  box[#box + 1] = ui.hstack(bar)
  return ui.vstack(box)
end

local function note_panel(s)
  local day = s.day
  return ui.text_editor(s.notes[day] or "", {
    key = "note:" .. day, placeholder = "记录这一天的便签…",
    on_change = function(text) schedule_note(day, text) end,
    on_commit = function(text) commit_note(day, text) end,
    on_blur = function(text) commit_note(day, text) end,
  })
end

local function day_page(s)
  local day = s.day
  local today = today_key()
  local parts = month_compact(s)
  local title_children = { spacing = 8, frame = { w = "fill" }, align = "center" }
  title_children[#title_children + 1] = ui.text(date_weekday_text(day),
    { key = "day-title", style = "title", frame = { w = "fill" } })
  if day ~= today then
    title_children[#title_children + 1] = ui.button(ui.text("今天", { style = "caption", color = accent, shrink = false }),
      go_today, { key = "day-today", frame = { w = 44, h = 24 }, accent = "#5E5CE622", accessible_name = "回到今天" })
  end
  local bottom
  if s.tab == "notes" then bottom = note_panel(s)
  elseif s.tab == "events" then bottom = events_panel(s)
  else bottom = todos_panel(s) end
  parts.expanded = {
    size = "xl",
    leading = ui.button(ui.symbol("Calendar", { size = 16 }), open_month,
      { key = "open-month", frame = { w = 36, h = 36 }, accessible_name = "返回月历" }),
    center = ui.vstack { spacing = 2, align = "start",
      ui.hstack(title_children),
      tabs_view(s),
    },
    trailing = ui.hstack { spacing = 4,
      ui.button(ui.symbol("ChevronLeft", { size = 14 }), function() move_day(-1) end,
        { key = "prev-day", frame = { w = 30, h = 34 }, accessible_name = "前一天" }),
      ui.button(ui.symbol("ChevronRight", { size = 14 }), function() move_day(1) end,
        { key = "next-day", frame = { w = 30, h = 34 }, accessible_name = "后一天" }),
    },
    bottom = bottom,
  }
  return parts
end

local function event_options_page(s)
  local e = s.edit
  if not e then return month_page(s) end
  local start_day = day_key(e.start)
  local time_label = os.date("%H:%M", e.start) .. "–" .. os.date("%H:%M", e.finish)
  local duration_min = math.max(1, math.floor((e.finish - e.start) / 60 + 0.5))
  local p1 = parse_day(start_day)
  local date_big = string.format("%d月%d日 周%s", p1.month, p1.day, weekday_names[weekday_of(start_day)])
  local row1 = { spacing = 4, frame = { w = "fill", h = 30 }, align = "center" }
  row1[#row1 + 1] = ui.button(ui.text("前一天", { style = "caption", color = color.secondary }),
    function() shift_event_day(-1) end,
    { key = "start-prev-day", frame = { w = 58, h = 30 }, accent = "#FFFFFF14", accessible_name = "开始日期前一天" })
  row1[#row1 + 1] = ui.button(ui.text(date_big, { style = "label", color = accent }), open_event_picker,
    { key = "start-date", frame = { w = 126, h = 30 }, accent = "#5E5CE622", accessible_name = "选择开始日期" })
  row1[#row1 + 1] = ui.button(ui.text("后一天", { style = "caption", color = color.secondary }),
    function() shift_event_day(1) end,
    { key = "start-next-day", frame = { w = 58, h = 30 }, accent = "#FFFFFF14", accessible_name = "开始日期后一天" })
  row1[#row1 + 1] = ui.spacer(0)
  row1[#row1 + 1] = ui.button(ui.text("全天", { style = "caption", color = e.all_day and accent or color.secondary }),
    toggle_all_day, { key = "all-day", frame = { w = 50, h = 30 }, selected = e.all_day,
    accent = e.all_day and "#5E5CE633" or "#FFFFFF14", accessible_name = "全天日程" })

  local row2
  if e.all_day then
    row2 = ui.hstack { spacing = 8, frame = { w = "fill", h = 30 }, align = "center",
      ui.text("全天日程不设具体时间", { style = "caption", color = color.secondary }) }
  else
    local r2 = { spacing = 6, frame = { w = "fill", h = 30 }, align = "center" }
    r2[#r2 + 1] = ui.button(ui.text("-30", { style = "caption", color = color.secondary }),
      function() shift_event_time(-1800) end,
      { key = "time-minus", frame = { w = 42, h = 30 }, accent = "#FFFFFF14", accessible_name = "开始时间提前半小时" })
    r2[#r2 + 1] = ui.text(time_label, { key = "time-label", style = "metric", frame = { w = "fill" } })
    r2[#r2 + 1] = ui.button(ui.text("+30", { style = "caption", color = color.secondary }),
      function() shift_event_time(1800) end,
      { key = "time-plus", frame = { w = 42, h = 30 }, accent = "#FFFFFF14", accessible_name = "开始时间推后半小时" })
    r2[#r2 + 1] = ui.button(ui.text("−15", { style = "caption", color = color.secondary }),
      function() shift_event_duration(-15) end,
      { key = "duration-minus", frame = { w = 38, h = 30 }, accent = "#FFFFFF14", accessible_name = "缩短15分钟" })
    r2[#r2 + 1] = ui.text(duration_min .. "分", { key = "duration-label", style = "metric", shrink = false })
    r2[#r2 + 1] = ui.button(ui.text("+15", { style = "caption", color = color.secondary }),
      function() shift_event_duration(15) end,
      { key = "duration-plus", frame = { w = 38, h = 30 }, accent = "#FFFFFF14", accessible_name = "延长15分钟" })
    row2 = ui.hstack(r2)
  end

  local row3 = { spacing = 8, frame = { w = "fill", h = 30 } }
  row3[#row3 + 1] = ui.button(ui.text("重复：" .. repeat_label(e.repeat_kind),
    { style = "caption", color = e.repeat_kind ~= "none" and accent or color.secondary }), cycle_repeat, {
    key = "repeat-cycle", frame = { w = "fill", h = 30 }, accent = "#FFFFFF14", accessible_name = "切换重复",
  })
  row3[#row3 + 1] = ui.button(ui.text("提醒：" .. remind_label(e.remind),
    { style = "caption", color = (tonumber(e.remind) or 0) > 0 and accent or color.secondary }), cycle_remind, {
    key = "remind-cycle", frame = { w = "fill", h = 30 }, accent = "#FFFFFF14", accessible_name = "切换提醒",
  })

  local parts = month_compact(s)
  parts.expanded = {
    size = "xl",
    leading = ui.button(ui.symbol("ChevronLeft", { size = 16 }), function() back_from_event() end,
      { key = "options-back", frame = { w = 36, h = 36 }, accessible_name = "返回日程内容" }),
    center = ui.vstack { spacing = 2, align = "start",
      ui.text("时间与重复", { key = "options-title", style = "title" }),
      ui.text(date_weekday_text(start_day) .. " · " .. (e.all_day and "全天" or time_label),
        { key = "options-sub", style = "caption", color = color.secondary }),
    },
    trailing = ui.button(ui.symbol("Check", { size = 16, color = accent }), save_event,
      { key = "options-save", frame = { w = 36, h = 36 }, accent = "#5E5CE633", accessible_name = "保存日程" }),
    bottom = ui.vstack { spacing = 6, frame = { w = "fill" }, ui.hstack(row1), row2, ui.hstack(row3) },
  }
  return parts
end

local function event_delete_page(s)
  local e = s.edit
  local parts = month_compact(s)
  parts.expanded = {
    size = "xl",
    leading = ui.button(ui.symbol("ChevronLeft", { size = 16 }), cancel_delete_menu,
      { key = "delete-cancel", frame = { w = 36, h = 36 }, accessible_name = "取消删除" }),
    center = ui.vstack { spacing = 2, align = "start",
      ui.text("删除重复日程", { key = "delete-title", style = "title" }),
      ui.text("选择删除范围", { style = "caption", color = color.secondary }),
    },
    bottom = ui.vstack { spacing = 6, frame = { w = "fill" },
      ui.button(ui.text("仅删除本次", { style = "label" }), function() delete_event_choice("this") end,
        { key = "delete-this", frame = { w = "fill", h = 34 }, accent = "#FFFFFF14", accessible_name = "仅删除本次" }),
      ui.button(ui.text("删除本次及以后", { style = "label" }), function() delete_event_choice("after") end,
        { key = "delete-after", frame = { w = "fill", h = 34 }, accent = "#FFFFFF14", accessible_name = "删除本次及以后" }),
      ui.button(ui.text("删除全部日程", { style = "label", color = color.destructive }),
        function() delete_event_choice("all") end,
        { key = "delete-all", frame = { w = "fill", h = 34 }, accent = "#FF453A22", accessible_name = "删除全部日程" }),
    },
  }
  return parts
end

local function event_editor_page(s)
  local e = s.edit
  if not e then return month_page(s) end
  if e.delete_menu then return event_delete_page(s) end
  local is_new = not e.id
  local time_summary = e.all_day and "全天"
    or (short_date(day_key(e.start)) .. " " .. os.date("%H:%M", e.start) .. "–" .. os.date("%H:%M", e.finish))
  local summary = time_summary .. " · " .. repeat_label(e.repeat_kind)
    .. ((tonumber(e.remind) or 0) > 0 and (" · " .. remind_label(e.remind)) or "")
  if e.repeat_kind ~= "none" and e.repeat_until ~= "" then summary = summary .. " · 至 " .. e.repeat_until end
  local parts = month_compact(s)
  local actions = { spacing = 4, frame = { h = 36 }, align = "center" }
  if not is_new then
    actions[#actions + 1] = ui.button(ui.symbol("Delete", { size = 15, color = color.secondary }),
      delete_event_request, { key = "event-delete", frame = { w = 34, h = 36 }, accessible_name = "删除日程" })
  end
  actions[#actions + 1] = ui.button(ui.symbol("Check", { size = 16, color = accent }), save_event,
    { key = "event-save", frame = { w = 34, h = 36 }, accent = "#5E5CE633", accessible_name = "保存日程" })
  parts.expanded = {
    size = "xl",
    leading = ui.button(ui.symbol("ChevronLeft", { size = 16 }), back_from_event,
      { key = "event-back", frame = { w = 36, h = 36 }, accessible_name = "返回当天" }),
    center = ui.vstack { spacing = 3, align = "start",
      ui.text(is_new and "添加日程" or "编辑日程", { key = "event-heading", style = "title", transition = "fade" }),
      ui.button(ui.hstack { spacing = 5, ui.symbol("Clock", { size = 12, color = accent }),
        ui.text(summary, { style = "caption", color = accent, frame = { w = "fill" } }),
        ui.symbol("ChevronRight", { size = 12, color = color.secondary }) }, open_event_options,
        { key = "event-options", frame = { w = "fill", h = 24 }, accent = "#5E5CE622", accessible_name = "设置时间与重复" }),
    },
    trailing = ui.hstack(actions),
    bottom = ui.text_editor(event_text(e), {
      key = "event-text:" .. tostring(e.id or "new"), placeholder = "日程标题\n换行写正文…",
      autofocus = is_new, max_length = 32767,
      on_change = function(text) set_event_text(text) end,
      on_commit = function(text) set_event_text(text) end,
      on_submit = function(text) set_event_text(text); save_event() end,
    }),
  }
  if edit_error then
    parts.expanded.center = ui.vstack { spacing = 2, align = "start",
      ui.text(edit_error, { key = "event-error", style = "caption", color = color.warning }),
      ui.text(summary, { key = "event-summary", style = "caption", color = color.secondary }) }
  end
  return parts
end

local function due_button_text(due)
  if due == "" then return "长期" end
  return date_text(due) .. (due == today_key() and " 今天" or "")
end

local function todo_editor_page(s)
  local d = s.todo
  if not d then return day_page(s) end
  local is_new = not d.id
  local date_button = ui.button(ui.text(due_button_text(d.due or ""), { style = "caption", color = accent }),
    open_todo_picker, { key = "todo-date", frame = { h = 24 }, accent = "#5E5CE622", accessible_name = "选择待办日期" })
  local long_selected = (d.due or "") == ""
  local long_button = ui.button(ui.text("长期", { style = "caption", color = long_selected and accent or color.secondary }),
    toggle_todo_long, { key = "todo-long", frame = { w = 44, h = 24 }, selected = long_selected,
    accent = long_selected and "#5E5CE633" or "#FFFFFF14", accessible_name = "设为长期" })
  local convert_button = ui.button(ui.text("转为日程", { style = "caption", color = accent }), convert_todo_to_event,
    { key = "todo-convert", frame = { w = 64, h = 24 }, accent = "#5E5CE622", accessible_name = "转为日程" })
  local actions = { spacing = 4, frame = { h = 36 }, align = "center" }
  if not is_new then
    actions[#actions + 1] = ui.button(ui.symbol("Delete", { size = 15, color = color.secondary }), delete_todo_draft,
      { key = "todo-delete", frame = { w = 34, h = 36 }, accessible_name = "删除待办" })
  end
  actions[#actions + 1] = ui.button(ui.symbol("Check", { size = 16, color = accent }),
    function() save_todo_draft(true) end,
    { key = "todo-save", frame = { w = 34, h = 36 }, accent = "#5E5CE633", accessible_name = "保存待办" })
  local parts = month_compact(s)
  local center
  if todo_error then
    center = ui.vstack { spacing = 2, align = "start",
      ui.text(todo_error, { key = "todo-error", style = "title", color = color.warning }),
      ui.hstack { spacing = 6, align = "center", date_button, long_button, convert_button } }
  else
    center = ui.vstack { spacing = 3, align = "start",
      ui.text(is_new and "添加待办" or "编辑待办", { key = "todo-heading", style = "title" }),
      ui.hstack { spacing = 6, align = "center", date_button, long_button, convert_button } }
  end
  parts.expanded = {
    size = "l",
    leading = ui.button(ui.symbol("ChevronLeft", { size = 16 }), back_from_todo,
      { key = "todo-back", frame = { w = 36, h = 36 }, accessible_name = "返回当天" }),
    center = center,
    trailing = ui.hstack(actions),
    bottom = ui.text_editor(d.title or "", {
      key = "todo-text:" .. tostring(d.id or "new"), multiline = false, enter_behavior = "submit",
      autofocus = true, placeholder = "写一条待办…", max_length = 200,
      on_change = function(text) if todo_draft then todo_draft.title = text end end,
      on_commit = function(text)
        if todo_draft then todo_draft.title = text; if todo_draft.id then save_todo_draft(false) end end
      end,
      on_submit = function(text)
        if todo_draft then todo_draft.title = text; save_todo_draft(true) end
      end,
    }),
  }
  return parts
end

local function pick_page(s)
  local title = s.pick == "event" and "选择开始日期" or "选择待办日期"
  local chosen = s.pick == "event" and edit and day_key(edit.start) or (todo_draft and todo_draft.due or "") or ""
  local parts = month_compact(s)
  parts.expanded = {
    size = "xl",
    leading = ui.button(ui.symbol("ChevronLeft", { size = 16 }), function()
      local what = pick_what
      pick_what = nil
      mode = what == "event" and "event-options" or "todo"
      refresh()
    end, { key = "pick-back", frame = { w = 36, h = 36 }, accessible_name = "取消选择日期" }),
    center = ui.vstack { spacing = 1, align = "start",
      ui.text(title, { key = "pick-title", style = "title" }),
      ui.text(string.format("%d年%d月", s.pick_y, s.pick_m),
        { key = "pick-month", style = "caption", color = color.secondary }),
    },
    trailing = ui.hstack { spacing = 4,
      ui.button(ui.symbol("ChevronLeft", { size = 14 }), function() shift_pick_month(-1) end,
        { key = "pick-prev-month", frame = { w = 30, h = 34 }, accessible_name = "上个月" }),
      ui.button(ui.symbol("ChevronRight", { size = 14 }), function() shift_pick_month(1) end,
        { key = "pick-next-month", frame = { w = 30, h = 34 }, accessible_name = "下个月" }),
    },
    bottom = calendar_grid(s, s.pick_y, s.pick_m, chosen, true),
  }
  return parts
end

local function error_view()
  return {
    active = false,
    compact = { leading = ui.symbol("Warning", { key = "error-icon", color = color.warning }),
      trailing = ui.text("读取失败", { style = "metric" }) },
    minimal = ui.symbol("Warning", { key = "error-min", color = color.warning }),
    expanded = {
      size = "s", leading = ui.symbol("Warning", { size = 22, color = color.warning }),
      center = ui.text("无法读取日历待办数据"),
      trailing = ui.button(ui.text("重试"), function()
        loaded, load_failed = false, false
        close()
        if not open() then load_failed = true; refresh(); return end
        events, todos, notes = {}, {}, {}
        local ev, td, nt = load_events(), load_todos(), load_notes()
        if not ev or not td or not nt then close(); load_failed = true; loaded = false; refresh(); return end
        events, todos, notes = ev, td, nt
        loaded = true
        refresh()
        schedule_reminders()
      end, { key = "retry", frame = { w = 60, h = 32 }, accessible_name = "重试" }),
    },
  }
end

local function view(s)
  if s.load_failed then return error_view() end
  if s.mode == "event" and s.edit then return event_editor_page(s) end
  if s.mode == "event-options" and s.edit then return event_options_page(s) end
  if s.mode == "todo" and s.todo then return todo_editor_page(s) end
  if s.mode == "pick" and s.pick then return pick_page(s) end
  if s.mode == "day" then return day_page(s) end
  return month_page(s)
end

local function create_activity()
  local initial = snapshot()
  act = island.activity {
    id = "planner", channel = "planner", accent = accent,
    state = initial,
    view = function(s) return view(s) end,
  }
end

local function load()
  loaded, load_failed = false, false
  close()
  events, todos, notes = {}, {}, {}
  if not open() then load_failed = true; return end
  local ev, td, nt = load_events(), load_todos(), load_notes()
  if not ev or not td or not nt then
    close()
    load_failed = true
    return
  end
  events, todos, notes = ev, td, nt
  local d = parse_day(today_key())
  if d then selected_day, month_y, month_m = today_key(), d.year, d.month end
  loaded = true
end

island.preview(function(request)
  if request.kind == "alert" and request.channel == "reminder" then
    local ev = { id = 1, title = "团队周会", body = "同步本周进展", start = os.time() + 1800,
      finish = os.time() + 5400, all_day = false, repeat_kind = "weekly", remind = 15 }
    local occ = { start = ev.start, finish = ev.finish, occ_day = today_key(), day = today_key() }
    return { view = reminder_view(ev, occ, function() end, function() end), accent = accent }
  end
  if request.kind ~= "activity" or request.channel ~= "planner" then return end
  local today = today_key()
  local p1 = parse_day(today)
  local start = day_time(p1.year, p1.month, p1.day, 10)
  local sample = {
    loaded = true, load_failed = false, mode = "day", day = today, tab = "events", offset = 0,
    month_y = p1.year, month_m = p1.month,
    events = {
      { id = 1, title = "产品评审", body = "B306 · 带上平板", start = start, finish = start + 3600,
        all_day = false, repeat_kind = "weekly", remind = 15, repeat_until = "", skipped = "" },
      { id = 2, title = "整理资料", body = "", start = day_time(p1.year, p1.month, p1.day, 15),
        finish = day_time(p1.year, p1.month, p1.day, 16), all_day = false, repeat_kind = "none", remind = 0,
        repeat_until = "", skipped = "" },
    },
    todos = {
      { id = 1, title = "给小林发设计稿", done = 0, due = today, created = start, completed = 0 },
      { id = 2, title = "取快递", done = 1, due = today, created = start, completed = start },
    },
    notes = { [today] = "今天记得复盘" }, edit = false, todo = false, pick = false,
    pick_y = p1.year, pick_m = p1.month,
  }
  return { view = view(sample), accent = accent }
end)

island.on("settings", function(next_cfg)
  flush_note()
  cfg = next_cfg
  refresh()
  schedule_reminders()
end)

island.on("presentation", function(id, presentation)
  if id ~= "planner" then return end
  if presentation ~= "expanded" then flush_note() end
end)

island.on("unload", function()
  flush_note()
  if reminder_timer then reminder_timer:cancel(); reminder_timer = nil end
  act = nil
  close()
end)

load()
create_activity()
schedule_reminders()
