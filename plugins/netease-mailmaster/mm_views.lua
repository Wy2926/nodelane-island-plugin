local ui, p = island.ui, require "island.presentation"
local C = ui.color
local red, rose, blue = C.adaptive("#FF7682"), C.adaptive("#FF9EA7"), C.adaptive("#97D5FF")
local gray = C.text.secondary
local function icon(size)
  return ui.image("netease-mailmaster.store/icon.png", { size = size, corner = 0, fit = "contain", key = "envelope" })
end
local small, large = icon(22), icon(46)
local M = { color = red }

function M.failed()
  return p.feedback { kind = "error", title = "未能打开邮箱大师", subtitle = "请检查客户端是否已安装" }
end

local function action(label, key, click, w, color, name, disabled)
  return ui.button(ui.text(label, { color = color }), click, {
    key = key, accessible_name = name or label, accent = color, disabled = disabled or false,
    frame = { w = w, h = 30 }, shrink = false,
  })
end

local function reply_button(row, start, short)
  return action("回复", "reply:" .. row.key, function() start(row) end,
    short and 52 or 76, red, "在网易邮箱大师中回复 " .. row.subject)
end

local function mark_button(row, mark, pending, short)
  local busy = pending == row.key
  return action(busy and "处理中" or "标为已读", "seen:" .. row.key, function() mark(row) end,
    short and 75 or 88, blue, "标为已读 " .. row.subject, pending and pending ~= "")
end

-- 固定字段名，长主题只在用户主动展开后滚动，横幅始终静止。
local function field(label, tint, value, style, color, key, scroll)
  return ui.hstack { spacing = 8, frame = { w = "fill" },
    ui.text(label, { style = "label", color = tint, frame = { w = 42 }, shrink = false }),
    ui.text(value, { style = style, color = color, key = key, frame = { w = "fill" },
      scroll = scroll and { mode = "bounce", speed = 28, delay_ms = 1200 } or nil }) }
end

local function header(row, detail)
  local address = detail and row.address and row.address ~= row.sender
  return ui.vstack { align = "start", spacing = address and 3 or 7, frame = { w = "fill" },
    field("主题", rose, row.subject, "title", nil, "subject:" .. row.key, detail),
    field("发件人", blue, row.sender, "subtitle", C.text.primary, "sender:" .. row.key, detail),
    address and field("地址", gray, row.address, "label", gray, "address:" .. row.key, true) or nil }
end

local function summary(row)
  if row.quoted_only then return "仅含历史引用，未找到新增正文" end
  return row.summary ~= "" and row.summary or "内容同步中，可在邮箱大师查看原文"
end

-- 正文栏两端各留 12 DIP，分隔线不随内容宽度缩放。
local function divider(height)
  return ui.canvas(1, height - 24, function(g)
    g:rect(0, 0, 1, height - 24, { color = C.divider })
  end)
end
local banner_divider, detail_divider = divider(60), divider(98)
local function body(row, detail)
  return ui.hstack { surface = "neutral", spacing = 0, padding = { x = 13 },
    frame = { w = "fill", h = detail and 98 or 60 },
    ui.text("正文", { style = "label", color = gray, frame = { w = 38 }, shrink = false }),
    detail and detail_divider or banner_divider,
    ui.text(summary(row), { style = "subtitle", color = row.summary == "" and gray or nil,
      key = "body:" .. row.key, lines = detail and 4 or 2, padding = { left = 11 }, frame = { w = "fill" } }) }
end

local function inline(label,tint,text,width,style)
  return ui.text({{text=label .. "  ",color=tint},text}, {
    style=style or "label",color=C.text.primary,frame={w=width or "fill"},shrink=not width })
end

local function list_view(s, cb)
  local total = math.max(#s.rows, s.unread)
  local n = math.ceil(total / 3)
  local page = math.min(s.page or 1, math.ceil(#s.rows / 3))
  local list = { spacing = 4, frame = { w = "fill" } }
  for i = page * 3 - 2, math.min(page * 3, #s.rows) do
    local row = s.rows[i]
    local open = function() cb.select(row.key) end
    local title = ui.vstack { align = "start", spacing = 2, padding={x=13}, frame = { w = "fill" },
      ui.hstack { spacing=7,frame={w="fill"},
        inline("主题",rose,row.subject), inline("发件人",blue,row.sender,105) },
      inline("正文",gray,summary(row),nil,"subtitle") }
    list[#list+1] = ui.hstack { spacing = 6, frame = { w = "fill", h = 42 },
      ui.button(title, open, { key = "read:" .. row.key, style = "plain", accessible_name = "查看 " .. row.subject,
        frame = { w = "fill", h = 42 } }),
      mark_button(row, cb.mark, s.marking, true),
      reply_button(row, cb.start, true) }
  end
  local controls
  if n > 1 then
    controls = ui.vstack { spacing = 4,
      ui.hstack { spacing = 4,
        action("上页", "prev:" .. page, function() cb.page(page-1) end, 42, nil, "上一页", page <= 1),
        action("下页", "next:" .. page, function() cb.page(page+1) end, 42, nil, "下一页", page >= n) },
      action("打开邮箱", "open", cb.open, 88) }
  else
    controls = action("打开邮箱", "open", cb.open, 84)
  end
  local title = s.status == "partial" and "部分收件箱暂不可用" or (total .. " 封未读邮件")
  local hint = n > 1 and ("第 " .. page .. " / " .. n .. " 页 · 点标题查看") or "点标题查看内容"
  return { size = "xl", leading = large, center = p.titles(title, hint), trailing = controls, bottom = ui.vstack(list) }
end

local function detail(s, cb)
  local row
  for _,r in ipairs(s.rows) do if r.key == s.selected then row = r; break end end
  if #s.rows > 1 and not row then return list_view(s, cb) end
  row = row or s.rows[1]
  local open = action("打开邮箱", "open", cb.open, 84, nil, "打开网易邮箱大师")
  if row then
    local back = #s.rows > 1 and action("全部未读", "list", function() cb.select("") end, 84) or nil
    return { size = "xl", leading = large, trailing = open,
      center = header(row,true),
      bottom = ui.vstack { spacing = 8, frame = { w = "fill" }, align = "start",
        body(row,true),
        ui.hstack { spacing = 6, frame = { w = "fill", h = 32 },
          back or ui.text("网易邮箱大师", { style = "caption", color = gray }),
          ui.spacer(), mark_button(row,cb.mark,s.marking), reply_button(row, cb.start) } } }
  end
  local status = ({ empty = "请在客户端添加邮箱", starting = "正在读取收件箱",
    partial = "部分收件箱暂不可用", ready = s.unread > 0 and (s.unread .. " 封未读") or "收件箱 · 全部已读" })[s.status]
  return { size = "s", leading = large, center = p.titles("网易邮箱大师", status or "暂未读到收件箱"), trailing = open }
end

function M.inbox(s, cb)
  local ready = s.status == "ready"
  local function value(vertical)
    if ready and s.unread == 0 and not s.show_zero then return nil end
    local label = ready and (vertical and s.unread > 99 and "99+" or tostring(s.unread)) or "–"
    return ui.text(label, { key = "unread", style = vertical and "caption" or "metric",
      color = ready and s.unread > 0 and C.text.primary or gray,
      transition = ready and "numeric" or "fade" })
  end
  -- 这里不要绑定按钮。横排、竖排和精简图标的点击全部交给 Island 展开。
  return { active = s.unread > 0,
    compact = {
      leading = ui.hstack { spacing = 6, frame = { w = "fit" }, small, value(false) },
      vertical = ui.vstack { spacing = 3, small, value(true) },
    },
    minimal = small, expanded = detail(s, cb) }
end

function M.arrival(n, row, start, mark, pending)
  local title = "收到 " .. n .. " 封新邮件"
  if not row then
    return { compact = { leading = small, trailing = ui.text(title) },
      expanded = { size = "s", leading = large, center = p.titles(title, "网易邮箱大师 · 点击打开") } }
  end
  local count = n > 1 and (n .. " 封新邮件") or "网易邮箱大师"
  return {
    compact = { leading = small, trailing = ui.text({{text="主题  ",color=rose},row.subject}, { frame = { max_w = 195 } }) },
    expanded = { size = "l", leading = large,
      center = header(row,false),
      bottom = ui.vstack { align = "start", spacing = 6, frame = { w = "fill" },
        body(row,false),
        ui.hstack { frame = { w = "fill", h = 32 }, spacing = 6,
          ui.text(count, { style = "label", color = gray, frame = { w = "fill" } }),
          mark_button(row,mark,pending),
          reply_button(row, start) },
      },
    },
  }
end
return M
