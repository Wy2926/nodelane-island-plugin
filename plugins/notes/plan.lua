-- 日历与提醒共用本地时间，日期范围按公历日计算，不假设每天都有 24 小时。
local bit, ui = require "bit", island.ui
local M = {}
local month_days = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

local function days(y, m)
  if m == 2 and y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0) then return 29 end
  return month_days[m]
end

local function parts(date)
  local y, m, d = date:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
  return tonumber(y), tonumber(m), tonumber(d)
end

local function valid(date)
  if type(date) ~= "string" then return false end
  local y, m, d = parts(date)
  return y and y >= 1900 and y <= 2101 and m >= 1 and m <= 12 and d >= 1 and d <= days(y, m)
end

local function shift(date, delta)
  local y, m, d = parts(date)
  d = d + delta
  if d > days(y, m) then m, d = m + 1, d - days(y, m) end
  if m == 13 then m, y = 1, y + 1 end
  return ("%04d-%02d-%02d"):format(y, m, d)
end

function M.range(first, stop)
  if not valid(first) or not (valid(stop) or stop == "2102-01-01") or first >= stop then return false end
  -- 整月视图包括相邻月的日期。范围有界，也可查询 Windows 时间戳起点以前的日历。
  for _ = 1, 62 do
    first = shift(first, 1)
    if first == stop then return true end
  end
  return false
end

function M.date(time)
  return os.date("%Y-%m-%d", time or os.time())
end

function M.alarm(value, weekdays)
  if type(value) ~= "string" then return end
  local date, h, m = value:match("^(.-)T(%d%d):(%d%d)$")
  if not valid(date) or date < M.date() or tonumber(h) > 23 or tonumber(m) > 59 then return end
  local y, month, d = parts(date)
  local due = os.time { year = y, month = month, day = d, hour = tonumber(h), min = tonumber(m), sec = 0 }
  if not due or due <= os.time() or os.date("%Y-%m-%dT%H:%M", due) ~= value then return end
  local mask = 0
  if weekdays ~= nil then
    if type(weekdays) ~= "table" or #weekdays == 0 or #weekdays > 7 then return end
    for i = 1, #weekdays do
      local n = weekdays[i]
      if type(n) ~= "number" or n % 1 ~= 0 or n < 1 or n > 7 or bit.band(mask, 2^(n-1)) ~= 0 then return end
      mask = mask + 2^(n-1)
    end
    if bit.band(mask, 2^((os.date("*t", due).wday + 5) % 7)) == 0 then return end
  end
  return { due = due, at = tonumber(h) * 60 + tonumber(m), days = mask, previous = 0 }
end

-- 星期一是最低位。逐个本地日期构造时刻，跨月、跨夏令时也不用固定的 24 小时推算。
function M.next_time(r, after, first_date)
  if first_date and first_date > M.date(after) then
    local y, m, day = parts(first_date)
    after = os.time { year = y, month = m, day = day, hour = 0, min = 0, sec = 0 } - 1
  end
  local d = os.date("*t", after)
  for delta = 0, 7 do
    if bit.band(r.days, 2^((d.wday + 5 + delta) % 7)) ~= 0 then
      local t = os.time { year = d.year, month = d.month, day = d.day + delta,
        hour = math.floor(r.at / 60), min = r.at % 60, sec = 0 }
      if t > after then return t end
    end
  end
end

local function labels(first, last, unit)
  local items = {}
  for i = first, last do items[#items + 1] = ("%02d%s"):format(i, unit) end
  return items
end

local years, months = labels(1900, 2101, "年"), labels(1, 12, "月")
local hours, minutes = labels(0, 23, "时"), labels(0, 59, "分")

function M.wheels(r, refresh, weekly)
  local function set(at)
    r.at, r.exact = at, nil
    refresh()
  end
  local function column(items, index, change, key)
    return ui.wheel_picker(items, index, change, { key = key, wrap = key ~= "year",
      frame = { w = "fill", min_w = key == "year" and 24 or 0, h = 102 } })
  end
  local y, m, d = parts(r.date)
  local function set_date(year, month, day)
    r.date = ("%04d-%02d-%02d"):format(year, month, math.min(day, days(year, month)))
    r.exact = nil
    refresh()
  end
  return ui.hstack { spacing = 16, frame = { w = "fill" },
    weekly or ui.hstack { spacing = 8, frame = { w = "fill" },
      column(years, y - 1899, function(i) set_date(1899 + i, m, d) end, "year"),
      column(months, m, function(i) set_date(y, i, d) end, "month"),
      column(labels(1, days(y, m), "日"), d, function(i) set_date(y, m, i) end, "day") },
    ui.hstack { spacing = 8, frame = { w = "fill" },
      column(hours, math.floor(r.at / 60) + 1, function(i) set((i - 1) * 60 + r.at % 60) end, "hour"),
      column(minutes, r.at % 60 + 1, function(i) set(r.at - r.at % 60 + i - 1) end, "minute") } }
end

function M.shortcuts(r, refresh, accent)
  local function button(label, click, selected)
    return ui.button(ui.text(label, { style = "subtitle", color = selected and accent or ui.color.text.primary }),
      function() click(); refresh() end, { key = "preset:" .. label, selected = selected,
        accent = selected and accent or nil, frame = { w = "fill", h = 36 } })
  end
  if r.days ~= 0 then
    return ui.hstack { spacing = 8, frame = { w = "fill" },
      button("周一至五", function() r.days = 31 end, r.days == 31),
      button("周末", function() r.days = 96 end, r.days == 96),
      button("每天", function() r.days = 127 end, r.days == 127) }
  end
  local today = M.date()
  local function day(label, offset)
    return button(label, function() r.date, r.exact = shift(M.date(), offset), nil end, r.date == shift(today, offset))
  end
  local function later(label, minutes)
    return button(label, function()
      local time = os.time() + minutes * 60
      local d = os.date("*t", time)
      r.date, r.at, r.exact = M.date(time), d.hour * 60 + d.min, time
    end)
  end
  return ui.hstack { spacing = 16, frame = { w = "fill" },
    ui.hstack { spacing = 8, frame = { w = "fill" }, day("今天", 0), day("明天", 1), day("一周后", 7) },
    ui.hstack { spacing = 8, frame = { w = "fill" },
      later("10 分钟后", 10), later("30 分钟后", 30), later("1 小时后", 60) } }
end

return M
