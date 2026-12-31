-- 工作项与待确认的状态机。只管数据，界面、套接字和 HTTP 解析分别由 views、net、proto 负责。
local M = {}

M.MAX_TASKS = 24
M.MAX_ASKS = 8
M.STATES = { running = true, waiting = true, done = true, failed = true }
M.DECISIONS = { approved = true, rejected = true }

local function copy(source)
    local out = {}
    for key, value in pairs(source) do out[key] = value end
    return out
end

function M.new(now)
    return {
        tasks = {}, order = {}, asks = {}, ask_order = {}, seq = 0,
        started = now or os.time(), received = 0,
    }
end

local function drop(order, id)
    for index = 1, #order do
        if order[index] == id then table.remove(order, index); return end
    end
end

-- 队列满了先淘汰已结束的旧项；都在进行中时淘汰最早进入的一项。
local function evict(st)
    for index, id in ipairs(st.order) do
        local task = st.tasks[id]
        if task and (task.state == "done" or task.state == "failed") then
            table.remove(st.order, index)
            st.tasks[id] = nil
            return
        end
    end
    local id = table.remove(st.order, 1)
    if id then st.tasks[id] = nil end
end

function M.upsert(st, input, now)
    local id = input.id
    if not id then
        st.seq = st.seq + 1
        id = string.format("%06x-%03x", (now or os.time()) % 0x1000000, st.seq % 0x1000)
    end
    local task = st.tasks[id]
    if not task then
        while #st.order >= M.MAX_TASKS do evict(st) end
        task = { id = id, created = now }
        st.tasks[id] = task
        st.order[#st.order + 1] = id
    end
    task.title = input.title
    task.source = input.source or task.source or "local"
    task.state = input.state or task.state or "running"
    task.updated = now
    if input.detail ~= nil then
        task.detail = input.detail ~= "" and input.detail or nil
    end
    if input.progress ~= nil then task.progress = input.progress end
    if task.state == "done" or task.state == "failed" then
        -- 结束时间独立记录：读数和保留时长按它判断，后续修改标题不应延长保留。
        task.ended = task.ended or now
    else
        task.ended = nil
    end
    st.received = st.received + 1
    return copy(task)
end

function M.remove(st, id)
    if not st.tasks[id] then return false end
    st.tasks[id] = nil
    drop(st.order, id)
    return true
end

-- 列表按进入顺序返回，界面直接照单渲染；每次都给副本，调用方改不坏状态。
function M.list(st)
    local out = {}
    for _, id in ipairs(st.order) do
        local task = st.tasks[id]
        if task then out[#out + 1] = copy(task) end
    end
    return out
end

function M.add_ask(st, input, now)
    if input.id and st.asks[input.id] then return nil, "duplicate" end
    while #st.ask_order >= M.MAX_ASKS do
        local oldest = table.remove(st.ask_order, 1)
        if oldest then st.asks[oldest] = nil end
    end
    local id = input.id
    if not id then
        st.seq = st.seq + 1
        id = string.format("q%06x-%03x", (now or os.time()) % 0x1000000, st.seq % 0x1000)
    end
    local ask = {
        id = id, title = input.title, detail = input.detail, source = input.source or "local",
        options = input.options, state = "pending", created = now,
        expires = now + (input.ttl or 3600), seq = st.seq,
    }
    st.asks[id] = ask
    st.ask_order[#st.ask_order + 1] = id
    return copy(ask)
end

local function expire(st, ask, now)
    if ask.state == "pending" and now and ask.expires and now >= ask.expires then
        ask.state, ask.decided_at = "expired", ask.expires
    end
    return ask
end

function M.get_ask(st, id, now)
    local ask = st.asks[id]
    if not ask then return nil end
    return copy(expire(st, ask, now))
end

function M.decide(st, id, decision, now, choice)
    local ask = st.asks[id]
    if not ask then return nil, "missing" end
    expire(st, ask, now)
    if ask.state ~= "pending" then return nil, "settled" end
    ask.state, ask.decision, ask.decided_at, ask.choice = decision, decision, now, choice
    return copy(ask)
end

-- 未决的待确认按创建顺序返回；过期的顺手落定，界面不会挂着过期的按钮。
function M.pending(st, now)
    local out = {}
    for _, id in ipairs(st.ask_order) do
        local ask = st.asks[id]
        if ask then
            expire(st, ask, now)
            if ask.state == "pending" then out[#out + 1] = copy(ask) end
        end
    end
    return out
end

-- keep 是已结束项的保留秒数；进行中的项不受影响。
function M.prune(st, now, keep)
    local deadline = now - (keep or 600)
    local changed = false
    local index = 1
    while index <= #st.order do
        local id, task = st.order[index], st.tasks[st.order[index]]
        if not task then
            table.remove(st.order, index)
        elseif (task.state == "done" or task.state == "failed") and (task.ended or task.updated or 0) <= deadline then
            table.remove(st.order, index)
            st.tasks[id] = nil
            changed = true
        else
            index = index + 1
        end
    end
    index = 1
    while index <= #st.ask_order do
        local id, ask = st.ask_order[index], st.asks[st.ask_order[index]]
        if not ask then
            table.remove(st.ask_order, index)
        else
            if ask.state == "pending" and ask.expires <= now then
                expire(st, ask, now)
                changed = true
            end
            if ask.state == "expired" and (ask.decided_at or 0) <= deadline then
                table.remove(st.ask_order, index)
                st.asks[id] = nil
            else
                index = index + 1
            end
        end
    end
    return changed
end

function M.counts(st, now)
    local running, failed = 0, 0
    for _, id in ipairs(st.order) do
        local task = st.tasks[id]
        if task then
            if task.state == "running" or task.state == "waiting" then
                running = running + 1
            elseif task.state == "failed" then
                failed = failed + 1
            end
        end
    end
    return { tasks = #M.list(st), running = running, failed = failed, asks = #M.pending(st, now) }
end

return M
