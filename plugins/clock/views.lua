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

-- 生成选中日期的直观状态说明（当日显示节气与最近节日倒计时，点选其他日显示该日公农历、节日休假与距今天数）
local function format_selected_summary(sel, snap, focused)
  if not sel or sel.jdn == snap.jdn then
    local term_part = snap.today_term and ("今日" .. snap.today_term.name)
      or (snap.season_note or (snap.term_window.current.name .. "第" .. (snap.term_window.days_since + 1) .. "天"))
    if focused then
      local cd = focused.days_left == 0 and ("今天" .. focused.name)
        or (focused.days_left == 1 and ("明天" .. focused.name) or ("距" .. focused.name .. " " .. focused.days_left .. "天"))
      return term_part .. "  ·  " .. cd, false
    end
    return term_part, false
  end

  local d = sel.delta_days
  local dist = d == 1 and "明天"
    or (d == -1 and "昨天" or (d > 0 and (d .. "天后") or ("已过" .. (-d) .. "天")))
  local fest = (sel.festivals[1] and sel.festivals[1].name)
    or (sel.term and sel.term.name)
    or nil
  local work = sel.holiday_span or (sel.work_tag == "休" and "休假" or (sel.work_tag == "班" and "补班" or nil))

  local parts = {
    string.format("%d/%d %s", sel.month, sel.day, sel.wday_short),
    sel.lunar.month_day_name,
  }
  if fest and fest ~= sel.lunar.month_day_name then parts[#parts + 1] = fest end
  if work then parts[#parts + 1] = work end
  parts[#parts + 1] = dist
  return table.concat(parts, " · "), true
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

local function date_content(cell, accent, month, show_month)
  local tag = cell.work_tag
  local tag_color = tag == "休" and GREEN or tag == "班" and AMBER
  if month then
    return ui.hstack {
      spacing = 3,
      ui.text(tostring(cell.day), { style = "caption", transition = "none",
        color = cell.in_month and color.primary or color.disabled }),
      ui.text(tag or cell.sub_text, { style = "caption", transition = "none",
        color = cell.in_month and tag_color or sub_label_color(cell, accent) }),
    }
  end
  local day = show_month and (cell.month .. "/" .. cell.day) or tostring(cell.day)
  local spans = { { text = day, color = not cell.is_today and cell.is_weekend and color.secondary or color.primary } }
  if tag then spans[2] = { text = " " .. tag, color = tag_color } end
  return ui.vstack {
    spacing = 0,
    ui.text(spans, { style = "metric", transition = "none" }),
    ui.text(cell.full_sub, { style = "caption", color = sub_label_color(cell, accent), transition = "none" }),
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

local function agenda_summary(cell, rows, accent, change)
  local first = rows[1]
  local summary = ui.hstack {
    spacing = 5,
    first.time and ui.text(first.time, { style = "caption", color = accent, shrink = false }) or nil,
    ui.text(first.title, { style = "caption", color = color.primary, layout_priority = -1 }),
    #rows > 1 and ui.text("另 " .. (#rows - 1) .. " 项", { style = "caption", color = accent, shrink = false }) or nil,
    ui.symbol("ChevronRight", { size = 10, color = accent, shrink = false }),
  }
  return ui.button(summary, function() change(1) end, {
    key = "agenda:" .. cell.jdn, frame = { h = 20 }, style = "plain", layout_priority = -1,
    accessible_name = "查看" .. day_name(cell) .. "待办",
  })
end

-- 当前日历页内查看当天清单，保留原有翻页手势和倒计时页。
local function agenda_list(cell, rows, page, accent, change)
  local pages = math.ceil(#rows / 4)
  page = math.min(page, pages)
  local function arrow(key, symbol, name, target)
    return ui.button(ui.symbol(symbol, { size = 12, color = color.secondary }), function() change(target) end, {
      key = key, accessible_name = name, frame = { w = 28, h = 24 },
      disabled = target and (target < 1 or target > pages) or false,
    })
  end
  local list = { key = "calendar", spacing = 3, frame = { w = 431, h = 140 },
    ui.hstack { frame = { w = "fill", h = 24 }, spacing = 8,
      arrow("agenda_back", "ChevronLeft", "返回日历", false),
      ui.text(day_name(cell) .. " · " .. #rows .. " 项待办", { style = "label" }),
      ui.spacer(),
      pages > 1 and arrow("agenda_prev", "ChevronLeft", "上一组待办", page - 1) or nil,
      pages > 1 and ui.text(page .. " / " .. pages, { style = "caption", color = color.secondary }) or nil,
      pages > 1 and arrow("agenda_next", "ChevronRight", "下一组待办", page + 1) or nil,
    },
  }
  for i = (page - 1) * 4 + 1, math.min(#rows, page * 4) do
    local item = rows[i]
    list[#list + 1] = ui.hstack { frame = { w = "fill", h = 25 }, spacing = 10,
      ui.text(item.time or "全天", { style = "metric", color = accent, frame = { w = 50 }, shrink = false }),
      ui.text(item.title, { frame = { w = "fill" }, scroll = { mode = "bounce", delay_ms = 1000 } }),
      ui.text(item.source, { style = "caption", color = color.secondary, frame = { max_w = 120 } }),
    }
  end
  if #list < 5 then list[#list + 1] = ui.spacer() end
  return ui.vstack(list)
end

-- 三周大格与整月紧凑模式共用工具栏、底图与全格命中；跨月时仅整月模式淡出邻月。
local function page_calendar(state, cfg, seed, accent, handlers)
  local snap = state.snap
  local month = cfg.calendar_view == "full_month"
  local cal_y = state.cal_year or snap.year
  local cal_m = state.cal_month or snap.month
  local sel_jdn = state.cal_selected_jdn or snap.jdn
  local page_off = state.cal_week_offset or 0
  local grid = state.grid or M.calendar_grid(state, cfg)
  local days = handlers and handlers.on_agenda_page and state.agenda or {}
  local selected = days[grid.selected.jdn]
  if selected and state.agenda_page then
    return agenda_list(grid.selected, selected, state.agenda_page, accent, handlers.on_agenda_page)
  end
  local row_count = #grid.weeks

  local at_home = sel_jdn == snap.jdn and (month and cal_y == snap.year and cal_m == snap.month
    or not month and page_off == 0)
  local summary_txt, is_inspecting = format_selected_summary(grid.selected, snap, state.focused)

  local prev_fn = handlers and handlers.on_cal_prev or nil
  local next_fn = handlers and handlers.on_cal_next or nil
  local today_fn = (not at_home and handlers and handlers.on_cal_today) or nil

  local cw, gx = 59, 3
  local ch, gy = month and 16.5 or 33, month and 1 or 2.5
  local total_w = 7 * cw + 6 * gx -- 431
  local total_h = row_count * ch + (row_count - 1) * gy
  local corner = month and 6 or 8.5
  local today_fill = with_alpha(seed, month and 0.26 or 0.24)
  local today_edge = C.adaptive(seed, { usage = "stroke" })
  local selected_edge = C.adaptive(month and "#FFFFFF99" or "#FFFFFFA8", { usage = "stroke" })

  local toolbar = ui.hstack {
    frame = { w = total_w, h = 20 },
    spacing = 3,
    align = "center",
    ui.button(ui.symbol("ChevronLeft", { size = 11, color = color.secondary }), prev_fn, {
      key = "cal_prev", disabled = not prev_fn, shrink = false,
      frame = { w = 22, h = 20 }, accessible_name = month and "上一个月" or "上一页日历",
    }),
    ui.button(ui.symbol("ChevronRight", { size = 11, color = color.secondary }), next_fn, {
      key = "cal_next", disabled = not next_fn, shrink = false,
      frame = { w = 22, h = 20 }, accessible_name = month and "下一个月" or "下一页日历",
    }),
    ui.button(
      ui.text("今", { style = "caption", color = at_home and color.disabled or accent, transition = "none" }),
      today_fn,
      {
        key = "cal_today", disabled = not today_fn, shrink = false,
        frame = { w = 24, h = 20 }, accessible_name = "回到今天",
      }
    ),
    ui.text(month and string.format("%04d.%02d", cal_y, cal_m) or grid.range_label, {
      key = "cal_range",
      style = "metric",
      padding = { left = 4 },
      shrink = false,
      transition = "none",
    }),
    ui.spacer(4),
    selected and agenda_summary(grid.selected, selected, accent, handlers.on_agenda_page) or ui.text(summary_txt, {
      key = "cal_summary",
      style = "caption",
      color = is_inspecting and accent or color.secondary,
      layout_priority = -1,
      transition = "none",
    }),
  }

  local head_cols = { spacing = gx }
  for i, hname in ipairs(grid.headers) do
    local wknd = (hname == "六" or hname == "日")
    head_cols[i] = ui.zstack {
      frame = { w = cw, h = 14 },
      ui.text(hname, { style = "caption", color = wknd and color.secondary or color.tertiary }),
    }
  end

  local dot = icon_color(seed)
  local tiles_bg = ui.canvas(total_w, total_h, function(g)
    for r = 1, row_count do
      for c = 1, 7 do
        local cell = grid.weeks[r][c]
        local x = (c - 1) * (cw + gx)
        local y = (r - 1) * (ch + gy)
        if cell.is_today then
          g:rect(x, y, cw, ch, { corner = corner, color = today_fill })
          date_outline(g, x, y, cw, ch, corner, month and 1.2 or 1.4, today_edge)
        elseif cell.is_selected then
          g:rect(x, y, cw, ch, { corner = corner, color = "#FFFFFF1C" })
          date_outline(g, x, y, cw, ch, corner, month and 1.2 or 1.3, selected_edge)
        elseif cell.in_month and cell.work_tag == "休" then
          g:rect(x, y, cw, ch, { corner = corner, color = "#30D15817" })
        elseif cell.in_month and cell.work_tag == "班" then
          g:rect(x, y, cw, ch, { corner = corner, color = "#FF9F0A17" })
        elseif not month then
          g:rect(x, y, cw, ch, { corner = corner, color = "#FFFFFF09" })
        end
        if days[cell.jdn] then disc(g, x + cw - 5, y + 5, month and 1.8 or 2.2, dot) end
      end
    end
  end, { key = month and "cal_month_bg" or "cal_tiles_bg", transition = "none" })

  local rows = { spacing = gy }
  local can_click = handlers and handlers.on_cal_select ~= nil
  for r = 1, row_count do
    local cols = { spacing = gx }
    for c = 1, 7 do
      local cell = grid.weeks[r][c]
      local show_month = grid.span_months and (cell.day == 1 or (r == 1 and c == 1))
      local inner = date_content(cell, accent, month, show_month)
      local slot_key = string.format(month and "cm:%d:%d" or "c3:%d:%d", r, c)
      if can_click then
        local day = days[cell.jdn]
        local label = day_name(cell) .. " " .. (month and cell.sub_text or cell.full_sub)
        cols[c] = ui.button(inner, function()
          handlers.on_cal_select(cell.year, cell.month, cell.jdn)
        end, {
          key = slot_key,
          style = "plain",
          coverage = "bounds",
          frame = { w = cw, h = ch },
          accessible_name = label .. (day and (" · 待办 " .. #day .. " 项") or ""),
        })
      else
        cols[c] = ui.zstack { key = slot_key, frame = { w = cw, h = ch }, inner }
      end
    end
    rows[r] = ui.hstack(cols)
  end

  return ui.vstack {
    key = "calendar",
    spacing = 1,
    toolbar,
    ui.hstack(head_cols),
    ui.zstack {
      frame = { w = total_w, h = total_h },
      tiles_bg,
      ui.vstack(rows),
    },
  }
end

-- 次页（Page 2）：节假日与自定义纪念日倒计时看板 + 底部翻组选择条
local function page_countdown(state, cfg, accent, handlers)
  local events = state.events or {}
  local focused = state.focused
  if not focused then
    return ui.vstack {
      key = "countdown",
      spacing = 6,
      align = "start",
      ui.text("暂无启用的节假日或倒计时目标", { style = "title" }),
      ui.text("可在偏好设置「节假日与倒计时」中开启节日类别或添加自定义纪念日。", {
        style = "subtitle",
      }),
    }
  end

  local precision = cfg.countdown_precision or "dhms"
  local big_days, detail_line = fmt.format_countdown_spotlight(focused, precision)
  local tag_text = focused.holiday_span or focused.category_label
  local tag_color = focused.holiday_span and GREEN or color.tertiary

  local hero_bg = ui.canvas(432, 90, function(g)
    g:rect(0, 0, 432, 90, { corner = 14, color = "#FFFFFF0B" })
  end, { key = "cd_hero_bg", transition = "none" })

  local spotlight = ui.zstack {
    frame = { w = 432, h = 90 },
    hero_bg,
    ui.hstack {
      frame = { w = 432, h = 90 },
      padding = { x = 16, y = 14 },
      align = "center",
      spacing = 12,
      ui.vstack {
        frame = { w = "fill" },
        spacing = 6,
        align = "start",
        ui.hstack {
          spacing = 8,
          align = "center",
          ui.text(focused.name, { key = "cd_name", style = "title" }),
          ui.text(tag_text, { key = "cd_tag", style = "caption", color = tag_color }),
        },
        ui.text(string.format("%s %s  ·  农历%s", focused.date_text, focused.wday, focused.lunar_text), {
          key = "cd_date", style = "subtitle",
        }),
      },
      ui.vstack {
        spacing = 4,
        align = "end",
        ui.text(big_days, {
          key = "cd_val",
          style = "kpi",
          color = focused.days_left == 0 and C.positive or accent,
          transition = "numeric",
        }),
        ui.text(detail_line, {
          key = "cd_sub",
          style = "caption",
          transition = precision == "dhms" and "none" or "fade",
        }),
      },
    },
  }

  local count = #events
  local max_offset = math.max(0, count - 3)
  local group_offset = math.max(0, math.min(max_offset, state.cd_offset or 0))
  local start_idx = group_offset + 1

  local strip = { spacing = 6, frame = { w = "fill" } }
  local can_act = handlers ~= nil
  if count > 3 then
    local prev_off = group_offset == 0 and max_offset or math.max(0, group_offset - 3)
    strip[#strip + 1] = ui.button(
      ui.symbol("ChevronLeft", { size = 13, color = color.secondary }),
      can_act and function() handlers.on_cd_page(prev_off) end or nil,
      {
        key = "cd_prev",
        disabled = not can_act,
        shrink = false,
        frame = { w = 32, h = 38 },
        accessible_name = "上一组节日",
      }
    )
  end

  local visible_n = math.min(3, count)
  for slot = 1, visible_n do
    local ev = events[start_idx + slot - 1]
    local is_sel = (ev.id == focused.id)
    local d_txt = ev.days_left == 0 and "今天"
      or (ev.days_left == 1 and "明天" or (ev.days_left .. "天"))
    local pill_child = ui.hstack {
      spacing = 5,
      padding = { x = 6 },
      align = "center",
      ui.text(ev.name, { style = "label", transition = "none" }),
      ui.text(d_txt, {
        key = "cd_days:" .. slot,
        style = "caption",
        color = ev.days_left <= 3 and C.warning or accent,
        transition = "none",
        shrink = false,
      }),
    }
    strip[#strip + 1] = ui.button(
      pill_child,
      can_act and function() handlers.on_focus_event(ev.id) end or nil,
      {
        key = "cd_slot:" .. slot,
        disabled = not can_act,
        selected = is_sel,
        accent = is_sel and accent or nil,
        frame = { w = "fill", h = 38 },
        accessible_name = "关注节日 " .. ev.name,
      }
    )
  end

  if count > 3 then
    local next_off = group_offset >= max_offset and 0 or math.min(max_offset, group_offset + 3)
    strip[#strip + 1] = ui.button(
      ui.symbol("ChevronRight", { size = 13, color = color.secondary }),
      can_act and function() handlers.on_cd_page(next_off) end or nil,
      {
        key = "cd_next",
        disabled = not can_act,
        shrink = false,
        frame = { w = 32, h = 38 },
        accessible_name = "下一组节日",
      }
    )
  end

  return ui.vstack {
    key = "countdown",
    spacing = 12,
    spotlight,
    ui.hstack(strip),
  }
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

  -- 展开首行：左侧动态日历页（或腕表表盘），中栏大号时间 + 星期农历干支
  local exp_time = cfg.expanded_seconds ~= false
    and string.format("%02d:%02d:%02d", snap.hour, snap.min, snap.sec)
    or raw_time

  local head_tag = (snap.primary_festival and snap.primary_festival.name)
    or (snap.today_term and snap.today_term.name)
    or (snap.wday_short .. " · " .. snap.pillars.shichen)
  local head_tag_color = (snap.primary_festival or snap.today_term) and accent or color.secondary

  local sub_parts = {
    string.format("%02d月%02d日", snap.month, snap.day),
    string.format("农历%s%s年%s", snap.lunar.gz_year, snap.lunar.zodiac, snap.lunar.month_day_name),
  }
  if snap.work_tag then
    sub_parts[#sub_parts + 1] = snap.work_tag == "休" and "休" or "班"
  end
  local full_sub = table.concat(sub_parts, "  ·  ")

  local sel_cell = state.cal_selected_jdn and state.cal_selected_jdn ~= snap.jdn
    and cal.inspect_day(state.cal_selected_jdn, snap.jdn) or nil
  local exp_leading = (cfg.leading_style or "calendar") == "calendar"
    and calendar_emblem(sel_cell or snap, 52, palette)
    or analog_dial(snap, true, 54, palette)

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
      size = "xl",
      background = cfg.show_backdrop ~= false and build_backdrop(snap, seed, card_skin) or nil,
      leading = exp_leading,
      center = ui.vstack {
        spacing = 3,
        align = "start",
        ui.hstack {
          spacing = 10,
          align = "end",
          ui.text(exp_time, { key = "time", style = "kpi", transition = "none" }),
          ui.text(head_tag, {
            key = "head_status",
            style = "subtitle",
            color = head_tag_color,
            padding = { bottom = 3 },
          }),
        },
        ui.text(full_sub, {
          key = "extra",
          style = "subtitle",
        }),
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
