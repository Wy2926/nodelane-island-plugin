--[[
==IslandPlugin==
@id claude-monitor
@name Claude 监控
@version 0.1.0
@api 1
@min_host 0.4.16
@description 同时查看本机所有 Claude Code 会话：谁在请求模型、谁在执行工具、谁在等你确认、谁跑完了你还没看、谁在待命。点击会话可跳到对应的终端标签。只读本机文件，不联网。
@tags 开发 AI 效率
@icon claude-monitor.store/icon.png
@author YangD1
==/IslandPlugin==
==Channels==
sessions = { kind = "activity", label = "Claude 会话", resident = "always" }
jump = { kind = "alert", label = "跳转失败提示", level = "banner", sound = "none" }
==/Channels==
]]
local win = require "cm_win"
local core = require "cm_core"
local ui = island.ui
local C = ui.color
local ACCENT = C.adaptive "#D97757"
local feedback = require "island.presentation".feedback
local home = win.env "CLAUDE_CONFIG_DIR" or (win.env "USERPROFILE" or "") .. "\\.claude"

local STATE = {
  wait    = { label = "等你确认", short = "确认", rank = 1, color = C.warning, icon = "Bell" },
  done    = { short = "✓", rank = 2, color = C.positive },
  request = { label = "请求中", short = "请求", rank = 3, color = C.adaptive "#E08A5F" },
  run     = { label = "执行中", short = "执行", rank = 3, color = C.adaptive "#5AA9FF", icon = "Play" },
  shell   = { label = "后台命令", short = "后台", rank = 4, color = C.adaptive "#B08CFF", icon = "Play" },
  idle    = { label = "Zzz", short = "Zzz", rank = 5, color = C.text.tertiary },
}
local ORDER = { "wait", "done", "request", "run", "shell", "idle" }

local function logo(size, key)
  return ui.image("claude-monitor.store/icon.png", { key = key, size = size, fit = "contain", corner = 0, shrink = false })
end

local function count(rows)
  local n = { wait = 0, done = 0, request = 0, run = 0, shell = 0, idle = 0 }
  for _, r in ipairs(rows) do n[r.state] = n[r.state] + 1 end
  return n
end

local function dot(color, size, key)
  return ui.canvas(12, 12, function(g)
    g:rect(6 - size / 2, 6 - size / 2, size, size, { corner = size / 2, color = color })
  end, { key = key, transition = "none", shrink = false })
end

-- 绿底圆圈白勾：跑完但还没看。
local function done_badge(size, key)
  return ui.canvas(size, size, function(g)
    g:rect(0, 0, size, size, { corner = size / 2, color = C.positive })
    g:path({ { size * .28, size * .52 }, { size * .44, size * .68 }, { size * .73, size * .35 } },
      { width = math.max(1.4, size * .1), color = C.fixed "#FFFFFF" })
  end, { key = key, transition = "none", shrink = false })
end

-- 胶囊：每个会话一个点，请求中的点会转。
local function dots(rows, stack, prefix, limit)
  local items = { spacing = 4, key = prefix, frame = { w = "fit" } }
  for i = 1, math.min(#rows, limit) do
    local r = rows[i]
    local s, key = STATE[r.state], prefix .. r.key
    if r.state == "request" then
      items[i] = ui.spinner { size = 12, color = s.color, key = key, shrink = false }
    elseif r.state == "done" then
      items[i] = done_badge(13, key)
    else
      items[i] = dot(s.color, r.state == "idle" and 5 or 9, key)
    end
  end
  return stack(items)
end

-- tight 用于胶囊：右侧最宽 132 DIP，状态多于两种时去掉空格并省略后台命令（圆点仍会显示）。
local function summary(n, tight)
  local kinds = 0
  for _, k in ipairs(ORDER) do
    if n[k] > 0 and k ~= "idle" then kinds = kinds + 1 end
  end
  local dense = kinds > 2
  tight = tight and dense
  local spans, sep, gap = {}, dense and " " or "  ", dense and "" or " "
  for _, k in ipairs(ORDER) do
    if n[k] > 0 and k ~= "idle" and not (tight and k == "shell") then
      if #spans > 0 then spans[#spans + 1] = sep end
      spans[#spans + 1] = { text = n[k] .. gap .. STATE[k].short, color = STATE[k].color }
    end
  end
  return spans
end

local poll, mark_read = core.monitor(win, home)
local refresh

-- 运行定位程序，结束后把退出码交给 done。
local function helper(args, foreground, done)
  local process, err = win.helper(args, foreground)
  if not process then return nil, err end
  -- 宿主 0.5.0 及更早版本会在进程退出后反复回调。必须先退订，且句柄只能关一次：
  -- 重复关闭会误关宿主刚好复用了同一句柄号的资源，导致整个 Island 退出。
  local watch
  watch = island.wait(win.number(process), function()
    if not process then return end
    local handle = process
    process = nil
    watch:cancel()
    local code = win.exit_code(handle)
    win.close(handle)
    done(code)
  end)
  return true
end

-- 点击会话：切到它所在的终端标签。只有没能精确定位时才提示。
local function warning(title, subtitle)
  return feedback { kind = "warning", title = title, subtitle = subtitle }
end

local function jump(r)
  local function fail(title, subtitle)
    island.alert { id = "jump", channel = "jump", accent = C.warning, view = warning(title, subtitle) }
  end
  local ok, err = helper(r.pid, true, function(code)
    if code == 0 then
      mark_read(r.key)
      refresh()
    elseif code == 2 then
      fail("只找到所在窗口", "没能确定具体标签")
    else
      fail("没找到终端", core.clean(r.name, 60))
    end
  end)
  if not ok then
    island.log.warn("无法启动定位程序", err)
    fail("无法跳转", "定位程序启动失败")
  end
end

local function row_view(r, now)
  local s = STATE[r.state]
  local icon
  if r.state == "request" then
    icon = ui.spinner { size = 18, color = s.color }
  elseif r.state == "idle" then
    icon = ui.text("Zzz", { style = "caption", color = s.color })
  elseif r.state == "done" then
    icon = done_badge(20)
  else
    icon = ui.symbol(s.icon, { size = 15, color = s.color })
  end
  local sub = r.project
  if r.tool then
    sub = sub .. " · " .. r.tool .. (r.detail and "：" .. r.detail or "")
    if r.count > 1 then sub = sub .. "（共 " .. r.count .. " 个）" end
  elseif r.model then
    sub = sub .. " · " .. r.model
  end
  local dim = r.state == "idle"
  -- 跑完但还没看的只用左侧绿勾表示，右侧仅留时间。
  local right = { spacing = 2, align = "end", shrink = false }
  if r.state ~= "done" then
    right[1] = ui.text(dim and "待命" or s.label, { key = "state:" .. r.key, color = s.color, transition = "none" })
  end
  right[#right + 1] = ui.text(r.since > 0 and core.elapsed(now - r.since) or "—",
    { key = "time:" .. r.key, style = "caption", transition = "none" })
  return ui.button(ui.hstack {
    spacing = 10, frame = { w = "fill", h = 44 },
    ui.zstack { frame = { w = 26, h = 26 }, shrink = false, icon },
    ui.vstack {
      spacing = 2, align = "start", frame = { w = "fill" },
      ui.text(r.name, { key = "name:" .. r.key, color = dim and C.text.secondary or nil, transition = "none" }),
      ui.text(sub, { key = "sub:" .. r.key, style = "caption", transition = "none" }),
    },
    ui.vstack(right),
  }, function() jump(r) end, {
    key = "row:" .. r.key, style = "plain", frame = { w = "fill", h = 44 },
    accessible_name = (r.state == "done" and "已完成，还没看。" or "") .. "跳到终端：" .. r.name,
  })
end

local function view(st)
  local rows, n = st.rows, count(st.rows)
  local spans = summary(n, true)
  local busy = #spans > 0
  local asleep = #rows == 0 and "未运行" or "Zzz"
  local status = busy and ui.text(spans, { key = "status", transition = "none" })
    or ui.text(asleep, { key = "status", color = C.text.tertiary, transition = "none" })

  -- 左槽最宽 132 DIP：图标加 7 个圆点。
  local lead = logo(16, "logo")
  if #rows > 0 then
    lead = ui.hstack { key = "lead", spacing = 6, frame = { w = "fit" }, lead, dots(rows, ui.hstack, "dots", 7) }
  end
  local minimal
  if n.wait > 0 then
    minimal = ui.symbol("Bell", { size = 14, color = C.warning })
  elseif n.request > 0 then
    minimal = ui.spinner { size = 16, color = STATE.request.color }
  elseif n.done > 0 then
    minimal = done_badge(16)
  elseif busy then
    minimal = ui.symbol("Play", { size = 13, color = STATE.run.color })
  else
    minimal = logo(16, "logo")
  end

  local out = {
    active = busy,
    compact = {
      leading = lead, trailing = status,
      vertical = #rows > 0 and dots(rows, ui.vstack, "vdots", 7) or minimal,
    },
    minimal = minimal,
  }
  if #rows == 0 then
    out.expanded = { size = "s", center = ui.text "没有正在运行的 Claude Code" }
    return out
  end

  -- 需要你处理的在最前，其次是正在忙的，待命的在最后；组内按启动时间，避免来回跳。
  local sorted = {}
  for i, r in ipairs(rows) do sorted[i] = { r = r, i = i } end
  table.sort(sorted, function(a, b)
    local x, y = STATE[a.r.state].rank, STATE[b.r.state].rank
    if x ~= y then return x < y end
    return a.i < b.i
  end)
  local grid = { key = "sessions", grid = { min_w = 300, min_h = 44, spacing = 6 } }
  for i = 1, math.min(#sorted, 32) do grid[i] = row_view(sorted[i].r, st.now) end
  local shown = math.min(#sorted, 6)
  spans = summary(n)
  if n.idle > 0 then
    if #spans > 0 then spans[#spans + 1] = " " end
    spans[#spans + 1] = { text = n.idle .. " Zzz", color = C.text.tertiary }
  end
  out.expanded = {
    size = { tier = "l", w = 480, h = 36 + 28 + 14 + shown * 44 + (shown - 1) * 6 + 2 },
    header_height = 28,
    center = ui.hstack {
      spacing = 8, frame = { w = "fill" },
      logo(20, "logo"),
      ui.text("Claude 会话", { key = "heading", style = "title", shrink = false }),
      ui.spacer(8),
      ui.text(spans, { key = "totals", transition = "none" }),
    },
    bottom = ui.pager(grid),
  }
  return out
end

local now = os.time()
local act = island.activity {
  id = "main", channel = "sessions", accent = ACCENT, state = { rows = poll(now), now = now }, view = view,
}

local function signature(rows)
  local parts = {}
  for _, r in ipairs(rows) do
    parts[#parts + 1] = table.concat({ r.key, r.name, r.state, r.since, r.tool or "", r.detail or "", r.count or 0, r.model or "" }, "\1")
  end
  return table.concat(parts, "\2")
end

-- 有未看的会话、且你正在用终端时，核对前台标签是不是它。标签没换就不重复核对。
local checking, checked = false, nil
local function check_seen(rows)
  local pids, keys = {}, {}
  for _, r in ipairs(rows) do
    if r.state == "done" and #keys < 24 then
      pids[#pids + 1], keys[#keys + 1] = r.pid, r.key
    end
  end
  if #keys == 0 or checking or win.idle_ms() > 60000 then return end
  local front = win.terminal()
  local current = front and front .. "\1" .. table.concat(keys, "\1")
  if not front or current == checked then
    checked = current
    return
  end
  checking = helper("--seen " .. table.concat(pids, " "), false, function(code)
    checking, checked = false, current
    if code < 0x40000000 or code >= 0x41000000 then return end
    for i, key in ipairs(keys) do
      if math.floor(code / 2 ^ (i - 1)) % 2 == 1 then mark_read(key) end
    end
    refresh()
  end) or false
end

local expanded, last = false, signature(act.state.rows)
function refresh()
  local t = os.time()
  local rows = poll(t)
  check_seen(rows)
  local sig = signature(rows)
  -- 收起时只在状态变化后重绘；展开时每秒刷新计时。
  if sig == last and not expanded then return end
  last = sig
  act:set { rows = rows, now = t }
end

island.every(1000, refresh)
island.on("presentation", function(_, p)
  expanded = p == "expanded"
  if expanded then refresh() end
end)

island.preview(function(request)
  if request.kind == "activity" and request.channel == "sessions" then
    return { accent = ACCENT, view = view(act.state) }
  elseif request.kind == "alert" and request.channel == "jump" then
    return { accent = C.warning, view = warning("只找到所在窗口", "没能确定具体标签") }
  end
end)
