-- 状态机只吃参数里的时间。验证淘汰顺序、重复落定、过期和结束项的保留时长。
package.path = "plugins/ai-bridge/?.lua;" .. package.path
local work = require "work"

local state = work.new(1000)
assert(state.started == 1000)

local first = work.upsert(state, { title = "写周报", state = "running" }, 1000)
assert(first.id and first.state == "running" and first.source == "local")
work.upsert(state, { id = first.id, title = "写周报", progress = 0.4, detail = "第 2 段" }, 1010)
assert(#work.list(state) == 1)
local again = work.list(state)[1]
assert(again.progress == 0.4 and again.detail == "第 2 段" and again.title == "写周报")
assert(again.created == 1000 and again.updated == 1010)

-- 结束时间在第一次落定时固定，之后改标题不会延长保留。
work.upsert(state, { id = again.id, title = "写周报（改名）", state = "done" }, 1100)
assert(state.tasks[again.id].ended == 1100)
work.upsert(state, { id = again.id, title = "写周报（再改名）" }, 1200)
assert(state.tasks[again.id].ended == 1100 and #work.list(state) == 1)

work.prune(state, 1300, 600)
assert(#work.list(state) == 1)
work.prune(state, 1700, 600)
assert(#work.list(state) == 0)

-- 队列满时先淘汰已结束的旧项，进行中的项只在没有更早的结束项时才让位。
local full = work.new(2000)
work.upsert(full, { title = "done-0", state = "done" }, 2000)
for index = 1, work.MAX_TASKS do
    work.upsert(full, { title = "run-" .. index, state = "running" }, 2000 + index)
end
assert(#work.list(full) == work.MAX_TASKS)
local titles = {}
for _, task in ipairs(work.list(full)) do titles[task.title] = true end
assert(not titles["done-0"] and titles["run-" .. work.MAX_TASKS])
work.upsert(full, { title = "extra", state = "running" }, 3000)
assert(#work.list(full) == work.MAX_TASKS)
local oldest_gone = true
for _, task in ipairs(work.list(full)) do
    if task.title == "run-1" then oldest_gone = false end
end
assert(oldest_gone)

-- 待确认：重复落定只认第一次，过期后按 expired 返回，按钮不再有效。
local asks = work.new(3000)
local ask = work.add_ask(asks, { title = "要删吗", detail = "3 个缓存文件", ttl = 60 }, 3000)
assert(ask.state == "pending" and ask.expires == 3060)
assert(#work.pending(asks, 3000) == 1)
local decided, reason = work.decide(asks, ask.id, "approved", 3010)
assert(decided.state == "approved" and decided.decided_at == 3010)
local none, second = work.decide(asks, ask.id, "rejected", 3020)
assert(none == nil and second == "settled")
assert(#work.pending(asks, 3020) == 0)

local late = work.add_ask(asks, { title = "超时", ttl = 30 }, 3030)
assert(#work.pending(asks, 3059) == 1)
assert(#work.pending(asks, 3061) == 0)
assert(work.get_ask(asks, late.id, 3061).state == "expired")

local same = work.new(3100)
work.upsert(same, { id = "item", title = "整理资料" }, 3100)
work.add_ask(same, { id = "item", title = "保存草稿", ttl = 30 }, 3100)
assert(work.remove(same, "item") and #work.pending(same, 3101) == 1)
assert(not work.prune(same, 3129, 60))
assert(work.prune(same, 3130, 60) and #work.pending(same, 3130) == 0)
assert(not work.prune(same, 3131, 60))

local capped = work.new(4000)
for index = 1, work.MAX_ASKS + 2 do
    work.add_ask(capped, { title = "q" .. index }, 4000)
end
assert(#capped.ask_order == work.MAX_ASKS)
assert(capped.asks[capped.ask_order[1]].title == "q3")

assert(work.counts(asks, 3061).asks == 0)
local empty = work.new(5000)
assert(work.counts(empty, 5000).tasks == 0 and work.counts(empty, 5000).running == 0)
assert(work.remove(empty, "nope") == false)
