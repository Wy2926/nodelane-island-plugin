-- 岛的界面：胶囊只报当前工作与待确认数，展开体三页分别是工作、待确认、豆包。
local p = require "island.presentation"
local ui = island.ui

local M = {}

local state_label = { running = "进行中", waiting = "等待", done = "完成", failed = "失败" }
local state_icon = { running = "Sync", waiting = "QuietHours", done = "Check", failed = "Error" }
local color = ui.color
local state_color = { running = color.accent, waiting = color.warning, done = color.positive, failed = color.destructive }

local function first_running(tasks)
    for _, task in ipairs(tasks or {}) do
        if task.state == "running" or task.state == "waiting" then return task end
    end
end

local function one_line(text)
    if not text then return end
    local line = text:gsub("%c+", " "):gsub("\u{85}", " "):gsub("\u{2028}", " "):gsub("\u{2029}", " ")
    if line:find("%S") then return line end
end

local function progress(task)
    if task.progress and task.state == "running" then return string.format("%.0f%%", task.progress * 100) end
end

local function work_page(s)
    local tasks = s.tasks or {}
    if #tasks == 0 then
        return ui.vstack {
            key = "work-empty", spacing = 4,
            ui.text("还没有工作项", { style = "subtitle" }),
            ui.text(s.bridge or "正在启动", { style = "caption" }),
            ui.text("把本机 AI 的进度 POST 到 /v1/work", { style = "caption" }),
        }
    end
    -- 短列表最多放两项，用普通行在同一页展示最多六项。
    local items = { key = "tasks", spacing = #tasks > 3 and 4 or 10, align = "start" }
    items[1] = ui.hstack { spacing = 6,
        ui.text("AI 工作桥", { style = "title" }), ui.spacer(),
        ui.text(#tasks .. " 项工作", { style = "subtitle" }),
    }
    for index, task in ipairs(tasks) do
        if index > 6 then break end
        local tint, pct = state_color[task.state], progress(task)
        local detail = #tasks <= 3 and one_line(task.detail)
        items[#items + 1] = ui.hstack { key = "task:" .. task.id, spacing = 10,
            pct and ui.ring(task.progress, { color = tint, frame = { w = 16, h = 16 } })
                or ui.symbol(state_icon[task.state], { color = tint, size = 16 }),
            ui.vstack { align = "start", spacing = 1, frame = { w = "fill" },
                ui.text(task.title),
                detail and ui.text(detail, { style = "caption", color = color.text.secondary }) or nil,
            },
            ui.text(pct or state_label[task.state], { color = tint, shrink = false, transition = "numeric" }),
        }
    end
    return ui.vstack(items)
end

local function ask_row(ask, actions)
    local children = { spacing = 6 }
    children[#children + 1] = ui.text(one_line(ask.title), { style = "subtitle", frame = { max_w = 320 } })
    local detail = one_line(ask.detail)
    if detail then
        children[#children + 1] = ui.text(detail, { style = "caption", lines = 2 })
    end
    children[#children + 1] = ui.hstack {
        spacing = 8,
        ui.button(ui.text("批准"), function() actions.decide(ask.id, "approved") end, {
            key = "approve:" .. ask.id, accessible_name = "批准 " .. one_line(ask.title), accent = color.positive,
        }),
        ui.button(ui.text("拒绝"), function() actions.decide(ask.id, "rejected") end, {
            key = "reject:" .. ask.id, accessible_name = "拒绝 " .. one_line(ask.title), accent = color.destructive,
        }),
    }
    return ui.vstack(children)
end

local function ask_page(s, actions)
    local asks = s.asks or {}
    if #asks == 0 then
        return ui.text("没有待确认的事项", { key = "asks-empty", style = "subtitle" })
    end
    local rows = { key = "asks", spacing = 8 }
    local selected = asks[1]
    for _, ask in ipairs(asks) do
        if ask.id == s.selected then selected = ask end
    end
    rows[#rows + 1] = ask_row(selected, actions)
    if #asks > 1 then
        rows[#rows + 1] = ui.text("还有 " .. (#asks - 1) .. " 条待确认", { key = "asks-more", style = "caption" })
    end
    return ui.vstack(rows)
end

local function doubao_page(s, actions)
    local data = s.doubao or {}
    local rows = { key = "doubao", spacing = 6 }
    if data.linked then
        rows[#rows + 1] = ui.text(data.plan and ("豆包 · " .. data.plan) or "豆包",
            { key = "doubao-plan", style = "subtitle" })
        local parts = {}
        for _, window in ipairs(data.windows or {}) do
            parts[#parts + 1] = string.format("%s剩 %d%%", window.label, math.floor(window.left * 100 + 0.5))
        end
        rows[#rows + 1] = ui.text(#parts > 0 and table.concat(parts, " · ") or "暂无额度读数",
            { key = "doubao-windows", style = "caption", lines = 2 })
    else
        rows[#rows + 1] = ui.text("豆包未接入", { key = "doubao-state", style = "subtitle" })
        rows[#rows + 1] = ui.text(one_line(data.error)
            or "在设置里粘贴豆包 Cookie，即可显示套餐与额度。",
            { key = "doubao-hint", style = "caption", lines = 2 })
    end
    local tasks, pending = 0, 0
    for _, item in ipairs(s.tasks or {}) do
        if item.source == "doubao" then tasks = tasks + 1 end
    end
    for _, item in ipairs(s.asks or {}) do
        if item.source == "doubao" then pending = pending + 1 end
    end
    if tasks + pending > 0 then
        rows[#rows + 1] = ui.text(string.format("豆包 · %d 项工作 · %d 条待确认", tasks, pending), { style = "subtitle" })
    end
    rows[#rows + 1] = ui.text(s.bridge or "127.0.0.1:4571", { key = "bridge-addr", style = "caption" })
    rows[#rows + 1] = ui.hstack {
        key = "doubao-actions", spacing = 8,
        ui.button(ui.text("打开设置"), actions.open_settings, {
            key = "doubao-settings", accessible_name = "打开插件设置", style = "plain",
        }),
        ui.button(ui.text("刷新"), actions.refresh_doubao, {
            key = "doubao-refresh", accessible_name = "刷新豆包额度", style = "plain",
        }),
    }
    return ui.vstack(rows)
end

function M.build(s, actions)
    local asks = s.asks or {}
    local running = first_running(s.tasks)
    local title = running and running.title or nil
    local pct = running and progress(running)
    if pct then title = title .. " " .. pct end
    if not title then title = #asks > 0 and ("待确认 " .. #asks) or "AI 工作桥" end
    return p.activity {
        size = "l", header_height = 0, icon = "Sync", color = color.accent, compact_title = true,
        title = one_line(title),
        status = #asks > 0 and p.chip { key = "ask-chip", text = #asks .. " 待确认", icon = "QuietHours" } or nil,
        bottom = ui.pager {
            key = "pages", initial_page = s.page or 1,
            on_change = function(page) actions.set_page(page) end,
            work_page(s),
            ask_page(s, actions),
            doubao_page(s, actions),
        },
    }
end

-- 待确认提醒：只报标题和说明，操作留在展开体的待确认页，点击整条直达那一页。
function M.ask_alert(ask)
    return p.feedback { kind = "warning", title = one_line(ask.title), subtitle = one_line(ask.detail) }
end

function M.notice_alert(title, detail)
    return p.feedback { kind = "info", title = one_line(title), subtitle = one_line(detail) }
end

function M.preview(request)
    local ask = { id = "draft", title = "保存周报草稿？", detail = "已整理本周完成的工作和下周计划" }
    if request.channel == "work" then
        local idle = function() end
        local sample = { asks = { ask }, tasks = {
            { id = "report", state = "running", title = "整理周报", progress = 0.62, detail = "正在归纳会议记录" },
            { id = "draft", state = "waiting", title = "保存周报草稿", detail = "等待你确认" },
            { id = "table", state = "done", title = "汇总销售数据", detail = "已合并 12 份表格" },
        } }
        return { accent = color.accent, view = M.build(sample, {
            set_page = idle, decide = idle, open_settings = idle, refresh_doubao = idle,
        }) }
    elseif request.channel == "ask" then
        return { accent = color.warning, view = M.ask_alert(ask) }
    elseif request.channel == "notice" then
        return { accent = color.accent, view = M.notice_alert("汇总销售数据", "已合并 12 份表格") }
    end
end

return M
