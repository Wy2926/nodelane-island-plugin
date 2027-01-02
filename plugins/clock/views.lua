-- 直观可点击双历与节假日倒计时视图：
-- 首页默认采用「三周全景双行大格日历」（公历 + 农历/节气/节日 + 法定休/班角标一目了然，全格支持点击查日），
-- 亦可在设置中切换为「整月全景双历」；次页为节假日与自定义纪念日精确倒计时看板。
local cal = require "calendar"
local fmt = require "format"
local skins = require "skins"
local p = require "island.presentation"

local ui, C = island.ui, island.ui.color
local color = C.text
local with_alpha, disc = skins.with_alpha, skins.disc
local GREEN, AMBER, CORAL = C.adaptive("#30D158"), C.adaptive("#FF9F0A"), C.adaptive("#FF6B6B")
local function icon_color(seed)
  return C.adaptive(seed, { usage = "icon" })
end
local GOLD, ICE = icon_color("#FFD479"), icon_color("#D9F2FF")
local sun = { { 0, icon_color("#FFF6BD") }, { 1, icon_color("#FF9F0A") } }
local minute_color = icon_color("#EBEBF5E6")
-- 徽标是自带不透明深色页身的插画，白字和底图配套，不能借用岛面前景。
local emblem_text = C.fixed("#FFFFFF")

local M = {}

-- 表盘可能有独立于节日强调色的指针色。先用原色派生透明度，再给各尺寸共用。
local function skin_palette(skin, seed)
  local c = skin and skin.colors or {}
  local dial = c.dial or seed
  local ink = icon_color(dial)
  local rim = skin and icon_color(with_alpha(dial, 0.75))
  return {
    rim = rim or icon_color("#FFFFFF2B"),
    small_rim = rim or icon_color(with_alpha(seed, 0.70)),
    tick = icon_color(skin and "#FFFFFFD9" or "#FFFFFFCC"),
    tick_minor = icon_color(skin and with_alpha(dial, 0.5) or "#FFFFFF38"),
    dial = ink,
    hub = skin and ink or C.icon,
    emblem_head = c.emblem_head or "#E0483E",
    emblem_body = c.emblem_body or "#171A21",
  }
end

-- 极简现代腕表表盘
local function analog_dial(snap, show_sec, side, palette)
  local hour, min, sec = snap.hour, snap.min, snap.sec
  local cx, cy = side / 2, side / 2
  local r = side / 2 - 1.2
  local h_ang = (((hour % 12) + min / 60.0) / 12.0) * math.pi * 2 - math.pi / 2
  local m_ang = ((min + (show_sec and (sec / 60.0) or 0)) / 60.0) * math.pi * 2 - math.pi / 2
  local s_ang = (sec / 60.0) * math.pi * 2 - math.pi / 2
  local large = side >= 40

  return ui.canvas(side, side, function(g)
    if large then
      disc(g, cx, cy, r, "#FFFFFF07")
    end
    g:arc(cx, cy, r, 0, 360, {
      width = large and 1.35 or 1.15,
      color = large and palette.rim or palette.small_rim,
    })

    local ticks = large and 12 or 4
    for i = 0, ticks - 1 do
      local step = i * (12 / ticks)
      local a = (step / 12.0) * math.pi * 2 - math.pi / 2
      local cardinal = (step % 3 == 0)
      local outer = r - (large and 2.5 or 1.6)
      local inner = outer - (cardinal and (large and 3.8 or 2.0) or 2.0)
      g:line(
        cx + inner * math.cos(a), cy + inner * math.sin(a),
        cx + outer * math.cos(a), cy + outer * math.sin(a),
        {
          width = cardinal and (large and 1.5 or 1.1) or 0.95,
          color = cardinal and palette.tick or palette.tick_minor,
        }
      )
    end

    local h_len = r * 0.46
    local m_len = r * 0.70
    g:line(cx, cy, cx + h_len * math.cos(h_ang), cy + h_len * math.sin(h_ang),
      { width = large and 2.2 or 1.55, color = C.icon })
    g:line(cx, cy, cx + m_len * math.cos(m_ang), cy + m_len * math.sin(m_ang),
      { width = large and 1.6 or 1.25, color = minute_color })

    if show_sec then
      local s_len = r * 0.78
      local tail = r * 0.18
      g:line(
        cx - tail * math.cos(s_ang), cy - tail * math.sin(s_ang),
        cx + s_len * math.cos(s_ang), cy + s_len * math.sin(s_ang),
        { width = large and 1.15 or 0.9, color = palette.dial }
      )
    end
    disc(g, cx, cy, large and 2.0 or 1.35, show_sec and palette.dial or palette.hub)
  end, { key = "dial", transition = "none" })
end

-- 精致日历页卡片图标（利用 clip 精确分割顶栏与页身，消除透明叠色接缝）
local function calendar_emblem(date, side, palette)
  local month, day = date.month, date.day
  local large = side >= 40
  local corner = large and 13 or 5.5
  local head_h = large and 17 or 6

  local bg = ui.canvas(side, side, function(g)
    g:rect(0, 0, side, side, { corner = corner, color = "#FFFFFF22" })
    g:clip(0.8, 0.8, side - 1.6, head_h - 0.8, function(gc)
      gc:rect(0.8, 0.8, side - 1.6, side - 1.6, { corner = corner - 0.8, color = palette.emblem_head })
    end)
    g:clip(0.8, head_h, side - 1.6, side - head_h - 0.8, function(gc)
      gc:rect(0.8, 0.8, side - 1.6, side - 1.6, { corner = corner - 0.8, color = palette.emblem_body })
    end)
  end, { transition = "none" })

  if not large then
    return ui.zstack {
      key = "dial",
      frame = { w = side, h = side },
      bg,
      ui.text(tostring(day), {
        style = "caption",
        color = emblem_text,
        padding = { top = 4 },
        transition = "numeric",
      }),
    }
  end

  return ui.zstack {
    key = "dial",
    frame = { w = side, h = side },
    bg,
    ui.vstack {
      frame = { w = side, h = side },
      spacing = 0,
      ui.zstack {
        frame = { w = side, h = head_h },
        ui.text(month .. "月", { style = "caption", color = emblem_text, transition = "numeric" }),
      },
      ui.zstack {
        frame = { w = side, h = side - head_h },
        ui.text(tostring(day), { style = "kpi", color = emblem_text, transition = "numeric" }),
      },
    },
  }
end

-- 日夜时段图标
local function period_icon(is_daytime, side, palette)
  return ui.canvas(32, 32, function(g)
    if is_daytime then
      for i = 1, 8 do
        local a = math.pi * i / 4
        g:line(
          16 + 10.5 * math.cos(a), 16 + 10.5 * math.sin(a),
          16 + 13.5 * math.cos(a), 16 + 13.5 * math.sin(a),
          { width = 1.8, color = GOLD }
        )
      end
      disc(g, 16, 16, 7.2, g:linear_gradient(16, 8, 16, 24, sun))
    else
      local pts = {}
      local function arc(cx, cy, r, from, to)
        for i = 0, 16 do
          local a = from + (to - from) * i / 16
          pts[#pts + 1] = { cx + r * math.cos(a), cy + r * math.sin(a) }
        end
      end
      local ang, half = -math.pi / 4, math.acos(0.58 / math.sqrt(2))
      arc(15, 17, 9.8, ang + half, ang + math.pi * 2 - half)
      arc(20.6, 11.4, 9.8, ang + math.pi + half, ang + math.pi - half)
      g:fill(pts, { color = ICE })
      disc(g, 24, 8, 1.6, palette.dial)
    end
  end, { key = "dial", frame = { w = side, h = side } })
end

-- 克制的左上角微光氛围背景；启用节日卡片背景时叠加静态装饰。
local cached_bg_sig, cached_bg_view
local function build_backdrop(snap, accent, skin)
  local festive = snap.primary_festival and snap.primary_festival.category == "statutory" or false
  local glow_tint = (skin and (skin.colors and skin.colors.glow or skin.accent))
    or (festive and "#FF6B6B" or accent)
  local sig = glow_tint .. "|" .. (skin and skin.id or "")
  if cached_bg_sig == sig and cached_bg_view then return cached_bg_view end

  cached_bg_view = ui.canvas(480, 260, function(g)
    g:rect(0, 0, 480, 260, {
      color = g:radial_gradient(64, 42, 195, {
        { 0, with_alpha(glow_tint, 0.14) },
        { 0.55, with_alpha(glow_tint, 0.04) },
        { 1, "#00000000" },
      }),
    })
    if skin then skins.paint(g, 480, 260, skin) end
  end, { key = skin and ("clock_bg:" .. skin.id) or "clock_bg" })
  cached_bg_sig = sig
  return cached_bg_view
end

-- 收起胶囊（主岛）节日背景：横排与竖排窄胶囊各用适配画幅。
local cached_capsule = {}
local function build_capsule(skin, vertical)
  if not skin then return nil end
  local sig = (vertical and "v:" or "h:") .. skin.id
  if cached_capsule[sig] then return cached_capsule[sig] end
  local w, h = vertical and 34 or 640, vertical and 120 or 34
  local view = ui.canvas(w, h, function(g)
    skins.paint_capsule(g, w, h, skin, vertical)
  end, { key = "clock_capsule:" .. sig })
  cached_capsule[sig] = view
  return view
end

local function build_leading_glyph(snap, cfg, palette)
  local style = cfg.leading_style or "calendar"
  if style == "none" then return nil end
  if style == "calendar" then
    return calendar_emblem(snap, 18, palette)
  elseif style == "icon" then
    return ui.symbol("Clock", { key = "dial", size = 18, color = palette.dial })
  elseif style == "period" then
    return period_icon(snap.is_daytime, 18, palette)
  end
  return analog_dial(snap, cfg.analog_seconds == true, 18, palette)
end

local function sub_label_color(cell, accent)
  if not cell.in_month then return color.disabled end
  if cell.sub_kind == "statutory" then return CORAL end
  if cell.sub_kind == "term" or cell.sub_kind == "traditional" then return accent end
  if cell.is_today then return color.primary end
  if cell.sub_kind == "lunar_month" or cell.sub_kind == "public" then return color.secondary end
  return color.tertiary
end

-- 画布圆角矩形只有填充。沿四角描边，格内保留透明度，不用深色内芯盖住主题底面。
local function date_outline(g, x, y, w, h, corner, width, ink)
  local points, radius = {}, corner - width / 2
  for i = 0, 3 do
    local cx = x + ((i == 0 or i == 3) and w - corner or corner)
    local cy = y + (i < 2 and h - corner or corner)
    for j = 0, 4 do
      local a = (i * 4 + j) * math.pi / 8
      points[#points + 1] = { cx + radius * math.cos(a), cy + radius * math.sin(a) }
    end
  end
  g:path(points, { closed = true, width = width, color = ink })
end

-- XL 左右各 24、上下各 20，顶行 54、行距 16，正文两页共用 648 × 276。
local body_h, head_h, detail_w, gutter = 276, 54, 220, 18
local day_w, gap_x, grid_h = 56, 3, 216
local calendar_w = 7 * day_w + 6 * gap_x
local expanded_size = { tier = "xl", w = 48 + calendar_w + gutter + detail_w, h = 40 + head_h + 16 + body_h }

local panel_bg = ui.canvas(detail_w, body_h, function(g)
  g:rect(0, 0, detail_w, body_h, { corner = 18, color = C.adaptive("#FFFFFF10", { usage = "fill" }) })
end)

local function split_page(key, left, right)
  return ui.hstack { key = key, frame = { w = "fill", h = body_h }, spacing = gutter, left,
    ui.zstack { frame = { w = "fill", h = body_h }, panel_bg, right },
  }
end

local function date_content(cell, accent, month, show_month)
  local ink = not cell.in_month and color.disabled
    or cell.is_today and accent or cell.is_weekend and color.secondary or color.primary
  local day = show_month and (cell.month .. "/" .. cell.day) or tostring(cell.day)
  local spans = { { text = day, color = ink } }
  if cell.work_tag and cell.in_month then
    spans[2] = { text = " " .. cell.work_tag, color = cell.work_tag == "休" and GREEN or AMBER }
  end
  return ui.vstack {
    spacing = month and 0 or 3,
    ui.text(spans, { style = month and "metric" or "title", transition = "none" }),
    ui.text(month and cell.sub_text or cell.full_sub, {
      style = "caption", color = sub_label_color(cell, accent), transition = "none" }),
  }
end

-- 查询和绘制复用同一张网格，包含跨月、跨年的相邻日期。
function M.calendar_grid(state, cfg)
  local snap, sunday = state.snap, cfg.week_start == "sunday"
  if cfg.calendar_view == "full_month" then
    return cal.month_grid(state.cal_year or snap.year, state.cal_month or snap.month,
      snap.jdn, sunday, state.cal_selected_jdn)
  end
  return cal.three_weeks_grid(snap.jdn, state.cal_week_offset, sunday, state.cal_selected_jdn)
end

local function day_name(cell)
  return ("%d月%d日"):format(cell.month, cell.day)
end

local function arrow(key, left, name, action)
  return ui.button(ui.symbol(left and "ChevronLeft" or "ChevronRight", { size = 13 }), action, {
    key = key, accessible_name = name, frame = { w = 28, h = 28 }, shrink = false, disabled = not action,
  })
end

local function day_distance(d)
  if d == 0 then return "今天" end
  if d == 1 then return "明天" end
  if d == -1 then return "昨天" end
  return d > 0 and (d .. "天后") or (-d .. "天前")
end

local function day_detail(cell)
  local parts = { "农历" .. cell.lunar.month_day_name }
  local festival = cell.festivals[1]
  if festival then parts[#parts + 1] = festival.name end
  if cell.term and (not festival or festival.name ~= cell.term.name) then parts[#parts + 1] = cell.term.name end
  local work = cell.holiday_span or (cell.work_tag == "休" and "休假" or cell.work_tag == "班" and "补班")
  if work then parts[#parts + 1] = work end
  return table.concat(parts, " · ")
end

-- 和日历共用一页，只切换右栏的组次，滚轮仍用于日历和倒计时之间的翻页。
local function agenda_panel(cell, rows, page, accent, change, focused)
  local panel = {
    frame = { w = "fill", h = body_h }, padding = { x = 16, y = 12 },
    spacing = 4, align = "start",
    ui.hstack { frame = { w = "fill", h = 24 }, spacing = 6,
      ui.text(day_name(cell) .. "  " .. cell.wday_short, { style = "title" }),
      ui.spacer(),
      ui.text(day_distance(cell.delta_days), { style = "subtitle", color = accent }),
    },
    ui.text(day_detail(cell), { style = "caption", color = color.secondary, scroll = { mode = "bounce" } }),
  }
  if not rows or #rows == 0 then
    panel[3] = ui.spacer()
    panel[4] = ui.vstack { frame = { w = "fill" }, spacing = 10,
      ui.symbol("Calendar", { size = 28, color = color.tertiary }),
      ui.text("当天暂无待办", { style = "subtitle" }),
    }
    panel[5] = ui.spacer()
    if focused and cell.is_today then
      local next_label = focused.days_left == 0 and ("今天是" .. focused.name)
        or ("距" .. focused.name .. " " .. focused.days_left .. "天")
      panel[6] = ui.text(next_label, { style = "subtitle", color = accent })
    end
    return ui.vstack(panel)
  end

  local pages = math.ceil(#rows / 4)
  page = math.min(page or 1, pages)
  panel[3] = ui.hstack { frame = { w = "fill", h = 28 }, spacing = 6,
    ui.text(#rows .. " 项待办", { style = "subtitle", color = color.secondary }),
    ui.spacer(),
    pages > 1 and arrow("agenda_prev", true, "上一组待办", page > 1 and function() change(page - 1) end or nil) or nil,
    pages > 1 and ui.text(page .. "/" .. pages, { style = "caption" }) or nil,
    pages > 1 and arrow("agenda_next", false, "下一组待办", page < pages and function() change(page + 1) end or nil) or nil,
  }
  for i = (page - 1) * 4 + 1, math.min(#rows, page * 4) do
    local item = rows[i]
    panel[#panel + 1] = ui.hstack { frame = { w = "fill", h = 38 }, spacing = 10, align = "start",
      ui.text(item.time or "全天", { style = "metric", color = accent, frame = { w = 42 }, shrink = false }),
      ui.vstack { align = "start", spacing = 2, frame = { w = "fill" },
        ui.text(item.title, { style = "label", scroll = { mode = "bounce", delay_ms = 1000 } }),
        ui.text(item.source, { style = "caption", color = color.secondary }),
      },
    }
  end
  panel[#panel + 1] = ui.spacer()
  return ui.vstack(panel)
end

local function noop() end
local PREVIEW_HANDLERS = {
  on_copy_primary = noop,
  on_open_prefs = noop,
  on_cal_prev = noop,
  on_cal_next = noop,
  on_cal_today = noop,
  on_cal_select = noop,
  on_focus_event = noop,
  on_cd_page = noop,
}

local function page_calendar(state, cfg, seed, accent, handlers)
  local month = cfg.calendar_view == "full_month"
  local grid = state.grid or M.calendar_grid(state, cfg)
  local selected = grid.selected
  -- 设置页可能传入正在展开的实时状态，预览始终只用示例数据。
  local days = handlers == PREVIEW_HANDLERS and {
    [selected.jdn] = {
      { time = "09:30", title = "项目评审", source = "工作" },
      { time = "15:00", title = "提交设计稿", source = "个人" },
      { time = "18:45", title = "下班取快递", source = "个人" },
    },
  } or state.agenda or {}
  local toolbar = ui.hstack {
    frame = { w = calendar_w, h = 32 }, spacing = 6,
    ui.text(grid.range_label, { key = "cal_range", style = "title", transition = "none" }),
    ui.spacer(),
    arrow("cal_prev", true, month and "上一个月" or "上一页日历", handlers.on_cal_prev),
    ui.button(ui.text("今天", { style = "subtitle", color = accent }),
      handlers.on_cal_today, { key = "cal_today", accessible_name = "回到今天",
        frame = { w = 54, h = 28 }, shrink = false }),
    arrow("cal_next", false, month and "下一个月" or "下一页日历", handlers.on_cal_next),
  }

  local weekdays = { spacing = gap_x }
  for i, name in ipairs(grid.headers) do
    weekdays[i] = ui.zstack { frame = { w = day_w, h = 18 },
      ui.text(name, { style = "caption", color = (name == "六" or name == "日") and color.tertiary or color.secondary }),
    }
  end

  local gap_y = month and 2 or 6
  local day_h = (grid_h - (#grid.weeks - 1) * gap_y) / #grid.weeks
  local edge = C.adaptive(seed, { usage = "stroke" })
  local dot = icon_color(seed)
  local corner = month and 9 or 14
  local tiles = ui.canvas(calendar_w, grid_h, function(g)
    for r, week in ipairs(grid.weeks) do
      for c, cell in ipairs(week) do
        local x, y = (c - 1) * (day_w + gap_x), (r - 1) * (day_h + gap_y)
        if cell.is_selected then
          g:rect(x, y, day_w, day_h, { corner = corner, color = with_alpha(seed, 0.20) })
          date_outline(g, x, y, day_w, day_h, corner, 1.25, edge)
        elseif cell.is_today then
          g:rect(x, y, day_w, day_h, { corner = corner, color = with_alpha(seed, 0.09) })
        end
        if days[cell.jdn] then
          if month then disc(g, x + day_w - 6, y + 6, 2, dot)
          else disc(g, x + day_w / 2, y + day_h - 7, 2.2, dot) end
        end
      end
    end
  end, { key = month and "cal_month_bg" or "cal_tiles_bg", transition = "none" })

  local rows = { spacing = gap_y }
  for r, week in ipairs(grid.weeks) do
    local cols = { spacing = gap_x }
    for c, cell in ipairs(week) do
      local show_month = grid.span_months and (cell.day == 1 or (r == 1 and c == 1))
      local items = days[cell.jdn]
      local label = day_name(cell) .. " " .. (month and cell.sub_text or cell.full_sub)
      cols[c] = ui.button(date_content(cell, accent, month, show_month), function()
        handlers.on_cal_select(cell.year, cell.month, cell.jdn)
      end, {
        key = "cal_day:" .. cell.jdn,
        style = "plain", coverage = "bounds", frame = { w = day_w, h = day_h },
        accessible_name = label .. (items and (" · 待办 " .. #items .. " 项") or ""),
      })
    end
    rows[r] = ui.hstack(cols)
  end
  return split_page("calendar",
    ui.vstack { spacing = 5, frame = { w = calendar_w },
      toolbar, ui.hstack(weekdays),
      ui.zstack { frame = { w = calendar_w, h = grid_h }, tiles, ui.vstack(rows) },
    },
    agenda_panel(selected, days[selected.jdn], state.agenda_page, accent, handlers.on_agenda_page, state.focused))
end

-- 次页沿用相同的分栏。切换左栏分组不改变已关注的目标。
local countdown_face = ui.canvas(120, 120, function(g)
  for i = 0, 59 do
    local a = i * math.pi / 30
    local x, y = math.cos(a), math.sin(a)
    local major = i % 5 == 0
    local r = major and 50 or 55
    g:line(60 + x * r, 60 + y * r, 60 + x * 58, 60 + y * 58,
      { width = major and 2 or 1, color = major and C.accent or color.disabled })
  end
end)

local function page_countdown(state, cfg, accent, handlers)
  local events, focused = state.events, state.focused
  if not focused then
    return ui.vstack { key = "countdown", spacing = 10,
      ui.symbol("Timer", { size = 32, color = accent }),
      ui.text("暂无倒计时", { style = "title" }),
      ui.text("在设置中开启节日类别或添加纪念日", { style = "subtitle" }),
    }
  end

  local pages = math.ceil(#events / 4)
  local page = math.min(pages, math.floor((state.cd_offset or 0) / 4) + 1)
  local function turn(step)
    return function() handlers.on_cd_page((page - 1 + step) % pages * 4) end
  end
  local rows = { frame = { w = calendar_w, h = body_h }, spacing = 7,
    ui.hstack { frame = { w = "fill", h = 32 }, spacing = 8,
      ui.text("节日与纪念日", { style = "title" }),
      ui.spacer(),
      pages > 1 and arrow("cd_prev", true, "上一组节日", turn(-1)) or nil,
      pages > 1 and ui.text(page .. " / " .. pages, { style = "metric", color = color.secondary }) or nil,
      pages > 1 and arrow("cd_next", false, "下一组节日", turn(1)) or nil,
    },
  }
  for i = (page - 1) * 4 + 1, math.min(#events, page * 4) do
    local ev = events[i]
    local active = ev.id == focused.id
    local label = ev.days_left <= 1 and day_distance(ev.days_left) or ev.days_left .. "天"
    rows[#rows + 1] = ui.button(ui.hstack {
      frame = { w = "fill" }, padding = { x = 16 }, spacing = 14,
      ui.text(ev.short_date, { style = "metric", color = active and accent or color.secondary, shrink = false }),
      ui.vstack { align = "start", spacing = 2, frame = { w = "fill" },
        ui.text(ev.name, { style = "label", color = active and accent or color.primary }),
        ui.text(ev.wday .. "  ·  " .. ev.category_label, { style = "caption", color = color.secondary }),
      },
      active and state.is_pinned and ui.symbol("Pin", { size = 14, color = accent }) or nil,
      ui.text(label, { style = "metric", color = active and accent or color.secondary, shrink = false }),
    }, function() handlers.on_focus_event(ev.id) end, {
      key = "cd_slot:" .. ev.id, accessible_name = "关注节日 " .. ev.name,
      frame = { w = "fill", h = 52 }, style = not active and "plain" or nil, selected = active, accent = accent,
    })
  end
  rows[#rows + 1] = ui.spacer()

  local precision = cfg.countdown_precision or "dhms"
  local days, remaining = fmt.format_countdown_spotlight(focused, precision)
  return split_page("countdown", ui.vstack(rows), ui.vstack {
    frame = { w = "fill", h = body_h }, spacing = 7, padding = { x = 12 },
    ui.spacer(),
    ui.text(focused.name, { key = "cd_name", style = "title", scroll = { mode = "bounce" } }),
    ui.text(focused.holiday_span or focused.category_label, { key = "cd_tag", style = "caption",
      color = focused.holiday_span and GREEN or color.secondary }),
    ui.zstack { frame = { w = 120, h = 120 }, countdown_face,
      ui.text(days, { key = "cd_val", style = "kpi", color = focused.days_left == 0 and C.positive or accent,
        transition = "numeric", frame = { max_w = 96 } }),
    },
    ui.text(remaining, { key = "cd_sub", style = "metric", transition = precision == "dhms" and "none" or "fade" }),
    ui.text(focused.date_text .. " " .. focused.wday .. " · " .. focused.lunar_text,
      { key = "cd_date", style = "caption", color = color.secondary }),
    ui.spacer(),
  })
end

-- 构建常驻 Activity 的完整呈现视图
function M.activity_view(state, cfg, handlers, force_expanded_bottom)
  if not handlers and force_expanded_bottom then
    handlers = PREVIEW_HANDLERS
  end
  local snap = state.snap
  local focused = state.focused
  local skin = skins.resolve(snap, cfg)
  local features = skins.features(cfg)
  local accent_skin = features.accent and skin or nil
  local seed = accent_skin and accent_skin.accent or cfg.accent or skins.default_accent()
  local accent = C.adaptive(seed)
  local palette = skin_palette(accent_skin, seed)
  local card_skin = (skin and features.card) and skin or nil
  local capsule_skin = (skin and features.capsule) and skin or nil

  local raw_time = fmt.format_primary_time(snap, focused, cfg)
  local blink_dim = cfg.blink_colon and (snap.sec % 2 == 1)
  local time_content = fmt.time_spans(raw_time, blink_dim, color.disabled)
  local use_none = fmt.needs_second_tick(cfg, false) or cfg.blink_colon
  local time_trans = (type(time_content) == "table" or use_none) and "none" or "numeric"

  local extra_text, extra_page = fmt.format_compact_extra(snap, focused, cfg)
  local lead_glyph = build_leading_glyph(snap, cfg, palette)
  local time = ui.text(time_content, { key = "time", style = "metric", transition = time_trans })
  local layout_mode = cfg.compact_layout or "split"

  local compact = {}
  if layout_mode == "stacked" and extra_text then
    local col = ui.vstack {
      spacing = 0,
      align = "start",
      ui.text(extra_text, { key = "extra", style = "caption", color = accent }),
      time,
    }
    if lead_glyph then
      compact.leading = ui.hstack { frame = { w = "fit" }, spacing = 6, align = "center", lead_glyph, col }
    else
      compact.leading = ui.hstack { frame = { w = "fit" }, col }
    end
  elseif layout_mode == "tight" or not extra_text then
    local row = { frame = { w = "fit" }, spacing = 6, align = "center" }
    if lead_glyph then row[#row + 1] = lead_glyph end
    row[#row + 1] = time
    if extra_text then
      row[#row + 1] = ui.text(extra_text, {
        key = "extra", style = "caption", color = color.secondary,
      })
    end
    compact.leading = ui.hstack(row)
  else
    if lead_glyph then
      compact.leading = ui.hstack {
        spacing = 6,
        align = "center",
        lead_glyph,
        time,
      }
    else
      compact.leading = time
    end
    compact.trailing = ui.text(extra_text, {
      key = "extra",
      style = "caption",
      color = (snap.primary_festival or cfg.compact_extra == "countdown") and accent or color.secondary,
    })
  end

  local v_col = { spacing = 2, align = "center" }
  if lead_glyph then v_col[#v_col + 1] = lead_glyph end
  v_col[#v_col + 1] = ui.text(string.format("%02d", snap.hour), {
    style = "caption", color = color.primary, transition = "numeric",
  })
  v_col[#v_col + 1] = ui.text(string.format("%02d", snap.min), {
    style = "caption", color = color.secondary, transition = "numeric",
  })
  if cfg.time_format == "hms_24" or cfg.time_format == "hms_12" or cfg.time_format == "hms_12_en" then
    v_col[#v_col + 1] = ui.text(string.format("%02d", snap.sec), {
      style = "caption", color = accent, transition = "none",
    })
  elseif snap.work_tag then
    v_col[#v_col + 1] = ui.text(snap.work_tag, {
      style = "caption", color = snap.work_tag == "休" and GREEN or AMBER,
    })
  end
  compact.vertical = ui.vstack(v_col)

  local minimal = (cfg.leading_style == "icon")
    and lead_glyph
    or (cfg.leading_style == "calendar" and calendar_emblem(snap, 20, palette))
    or analog_dial(snap, false, 22, palette)

  -- 顶行始终显示此刻的时间和日期；所查日期只影响日历与右栏。
  local exp_time = cfg.expanded_seconds ~= false
    and string.format("%02d:%02d:%02d", snap.hour, snap.min, snap.sec) or raw_time
  local date = ("%d年%d月%d日  %s"):format(snap.year, snap.month, snap.day, snap.wday_short)
  local lunar = ("农历%s%s年%s"):format(snap.lunar.gz_year, snap.lunar.zodiac, snap.lunar.month_day_name)
  local season = (snap.primary_festival and snap.primary_festival.name)
    or (snap.today_term and ("今日" .. snap.today_term.name)) or snap.season_note
    or (snap.term_window.current.name .. "第" .. (snap.term_window.days_since + 1) .. "天")
  local exp_leading = (cfg.leading_style or "calendar") == "calendar"
    and calendar_emblem(snap, 48, palette) or analog_dial(snap, true, 50, palette)

  local open_map = extra_page and { extra = extra_page } or nil
  local show_bottom = force_expanded_bottom or state.expanded
  local bottom = show_bottom and ui.pager {
    key = "clock_pages",
    initial_page = math.max(1, math.min(2, state.page or 1)),
    open_from = open_map,
    on_change = handlers and handlers.on_page_change or nil,
    page_calendar(state, cfg, seed, accent, handlers),
    page_countdown(state, cfg, accent, handlers),
  } or nil

  local can_act = handlers ~= nil
  return {
    active = snap.primary_festival ~= nil,
    background = capsule_skin and build_capsule(capsule_skin, false) or nil,
    background_vertical = capsule_skin and build_capsule(capsule_skin, true) or nil,
    compact = compact,
    minimal = minimal,
    expanded = {
      size = expanded_size,
      header_height = head_h,
      background = cfg.show_backdrop ~= false and build_backdrop(snap, seed, card_skin) or nil,
      leading = exp_leading,
      center = ui.hstack { frame = { w = "fill" }, spacing = 18,
        ui.text(exp_time, { key = "time", style = "kpi", transition = "none", layout_priority = -1 }),
        ui.vstack { spacing = 3, align = "start",
          ui.text(date, { style = "label" }),
          ui.text(lunar, { key = "extra", style = "subtitle" }),
        },
        ui.spacer(),
        ui.vstack { spacing = 3, align = "start",
          ui.text(season, { key = "head_status", style = "label", color = accent }),
          ui.text(snap.pillars.shichen .. "  ·  第" .. snap.week_no .. "周", { style = "caption", color = color.secondary }),
        },
        ui.spacer(),
      },
      trailing = ui.hstack {
        spacing = 6,
        align = "center",
        ui.button(ui.symbol("Copy", { size = 15, color = color.secondary }),
          can_act and handlers.on_copy_primary or nil, {
            key = "copy_time",
            disabled = not can_act,
            frame = { w = 34, h = 34 },
            accessible_name = "复制当前时间",
          }),
        ui.button(ui.symbol("Settings", { size = 15, color = color.secondary }),
          can_act and handlers.on_open_prefs or nil, {
            key = "open_prefs",
            disabled = not can_act,
            frame = { w = 34, h = 34 },
            accessible_name = "打开系统时间插件设置",
          }),
      },
      bottom = bottom,
    },
  }
end

-- 整点报时轻提示视图
function M.chime_alert_view(snap, accent)
  local hm = string.format("%02d:00", snap.hour)
  local title = string.format("整点报时 · %s %s", snap.period_cn, hm)
  local sub = string.format("%s（%s） · 农历%s",
    snap.pillars.shichen, snap.pillars.shichen_alias, snap.lunar.month_day_name)
  return p.alert {
    size = "s",
    icon = "Clock",
    color = accent,
    compact_title = true,
    title = title,
    subtitle = sub,
    status = ui.text(snap.pillars.shichen, { key = "chime_sc", style = "caption", color = accent }),
    trailing = ui.text(hm, { key = "chime_hm", style = "kpi", color = accent }),
  }
end

return M
