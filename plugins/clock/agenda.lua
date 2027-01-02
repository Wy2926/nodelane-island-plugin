-- 只在日历展开时观察 nodelane.todo/1。每个登记实例独立查询、翻页和比较修订号。
local services = require "island.services"
local json = require "island.json"
local cal = require "calendar"
local fmt = require "format"
local M = {}

local watch, window, update
local sources, days = {}, {}

local function earlier(a, b)
  if a.time ~= b.time then return (a.time or "24:00") < (b.time or "24:00") end
  if a.source ~= b.source then return a.source < b.source end
  return a.title < b.title
end

local function publish()
  days = {}
  for _, source in pairs(sources) do
    for _, item in ipairs(source.rows) do
      local day = days[item.jdn] or {}
      -- 不同来源的 id 可以相同，甚至标题和时间也可能完全一样。
      day[#day + 1] = { title = item.title, time = item.time, source = source.name }
      days[item.jdn] = day
    end
  end
  for _, day in pairs(days) do table.sort(day, earlier) end
  update(days)
end

local function revision(value)
  return type(value) == "number" and value >= 0 and value < 2^53 and value % 1 == 0
end

local function append(rows, item)
  if type(item) ~= "table" or type(item.id) ~= "string" or item.id == ""
      or type(item.done) ~= "boolean" then return false end
  local jdn, title, time = window.dates[item.date], fmt.clean_line(item.title), item.time
  if not jdn or title == "" then return false end
  if time ~= nil and (type(time) ~= "string" or not time:match("^%d%d:[0-5]%d$") or time >= "24:00") then
    return false
  end
  if not item.done then rows[#rows + 1] = { jdn = jdn, title = title, time = time } end
  return true
end

local function fetch(source, restarted)
  if source.request then source.request:cancel() end
  local rows, seen, snapshot = {}, {}
  local function fail(reason)
    island.log.warn("查询待办失败", source.name, reason)
    if #source.rows > 0 then source.rows = {}; publish() end
  end
  local function page(cursor)
    local suffix = ""
    if cursor ~= nil then
      if type(cursor) ~= "string" or cursor == "" or seen[cursor] then return fail("无效游标") end
      seen[cursor] = true
      local quoted, err = json.quote(cursor)
      if not quoted then return fail(err) end
      suffix = ',"cursor":' .. quoted
    end
    local payload = ('{"from":"%s","to":"%s"%s}'):format(window.from, window.to, suffix)
    local request, err
    request, err = source.link:call("agenda", payload, {}, function(bytes, failure)
      if sources[source.key] ~= source or source.request ~= request then return end
      source.request = nil
      if failure then return fail(failure) end
      local data, why = json.decode(bytes)
      if type(data) ~= "table" then return fail(why or "无效答复") end
      if data.error == "stale_cursor" and cursor and not restarted then return fetch(source, true) end
      if data.error or not revision(data.revision) or type(data.items) ~= "table" then
        return fail("待办查询被拒绝或答复不完整")
      end
      -- 分页期间若内容已变化，丢弃前几页，避免把两份快照拼在一起。
      if data.revision < source.revision or (snapshot and snapshot ~= data.revision) then
        if not restarted then return fetch(source, true) end
        return fail("待办修订号不一致")
      end
      snapshot = data.revision
      for _, item in ipairs(data.items) do
        if not append(rows, item) then return fail("待办条目无效") end
      end
      if data.next_cursor ~= nil then return page(data.next_cursor) end
      source.rows, source.revision = rows, snapshot
      publish()
    end)
    source.request = request
    if not request then fail(err) end
  end
  page()
end

local function bind(key, instance, name)
  local source = { key = key, name = name, rows = {}, revision = -1 }
  local link, why = services.bind(instance, function()
    if sources[key] == source then
      sources[key] = nil
      if #source.rows > 0 then publish() end
    end
  end)
  if not link then island.log.warn("连接待办服务失败", name, why); return end
  source.link = link
  local sub, err = link:subscribe("changed", function(bytes)
    if sources[key] ~= source then return end
    local notice = json.decode(bytes)
    if type(notice) ~= "table" or not revision(notice.revision) then
      island.log.warn("待办通知无效", source.name)
      return
    end
    if notice.revision > source.revision then
      source.revision = notice.revision
      fetch(source)
    end
  end)
  if not sub then
    island.log.warn("订阅待办变更失败", name, err)
    link:close()
    return
  end
  fetch(source)
  return source
end

local function directory(view)
  local active, names, changed = {}, {}, false
  for _, plugin in ipairs(view.plugins) do
    if #plugin.registered > 0 then names[plugin.name] = (names[plugin.name] or 0) + 1 end
  end
  for _, plugin in ipairs(view.plugins) do
    for _, row in ipairs(plugin.registered) do
      local key = plugin.identity .. "\0" .. row.entry
      local name = fmt.clean_line(plugin.name, plugin.id)
      if names[plugin.name] > 1 then name = name .. " · " .. plugin.id end
      if #plugin.registered > 1 then name = name .. " · " .. row.entry end
      local source = sources[key]
      if source and source.link.instance == row.instance then
        if source.name ~= name then source.name, changed = name, true end
        active[key] = source
      else
        active[key] = bind(key, row.instance, name)
      end
    end
  end
  for key, source in pairs(sources) do
    if active[key] ~= source then
      source.link:close()
      if #source.rows > 0 then changed = true end
    end
  end
  sources = active
  if changed then publish() end
end

local function date(jdn)
  return ("%04d-%02d-%02d"):format(cal.from_jdn(jdn))
end

function M.show(weeks, today, on_change)
  local first, last = weeks[1][1].jdn, weeks[#weeks][7].jdn
  if window and first == window.first and last == window.last and today == window.today then return days end
  window = { first = first, last = last, today = today, from = date(first), to = date(last + 1), dates = {} }
  for j = first, last do window.dates[date(j)] = j end
  days, update = {}, on_change
  if not watch then
    watch = services.watch({ protocol = "nodelane.todo/1" }, directory)
  else
    for _, source in pairs(sources) do
      source.rows = {}
      fetch(source)
    end
  end
  return days
end

function M.close()
  if watch then watch:cancel() end
  for _, source in pairs(sources) do source.link:close() end
  watch, window, update = nil, nil, nil
  sources, days = {}, {}
end

return M
