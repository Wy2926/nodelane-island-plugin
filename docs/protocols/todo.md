# 待办协作协议 nodelane.todo/1

需要把待办显示到日历的插件，登记一个支持 `agenda` 和 `changed` 的服务即可。消费者按协议精确发现所有已登记实例，入口名由提供者自定。一个插件可为多个账户分别登记入口。完整的待办管理还包括 `list`、`create`、`update`、`set_done`。只读实现对未支持的操作返回 `unsupported_operation`。

随手记 0.3.4 和系统时间 0.3.1 以包含插件协作、普通通知、本机 MCP 和滚轮选择器的宿主源码构建（0.5.1）联调。需使用支持这些声明的配套 CLI。宿主仓库 `docs/plugin-api/services.md`、`docs/plugin-api/mcp.md` 定义路由、生命周期和权限，本文定义业务约定。

## 日历展示

在[随手记](../examples/index.md#随手记)中新建待办，输入正文，点铃铛选一个未来的日期和时间并保存。展开系统时间，提醒当天的日期格会出现圆点。顶栏始终显示当前时间和日期。点左侧任意日期格，右栏会显示所选日的农历、节日、调休信息，以及各项待办的时间、标题和来源。每组最多四条，右栏单独翻组，切换日期后从第一组开始。点「今天」回到当前日期。

展开卡片为 696 × 386 DIP，顶栏高 54 DIP。两页共用 `plugins/clock/views.lua` 中的布局尺寸。滚动切到第二页，左侧选择节日或纪念日，右侧显示倒计时。设置页和渠道预览使用示例待办。

三周视图查询可见的 21 天，整月视图查询 42 天，包含相邻月份。不同来源即使返回相同 ID 和标题也分别显示。先按本地时间排序，无时间的排在后面，再按来源、标题排序。日历仅读取摘要，完成或改期由提供者处理。未安装提供者时仍可使用日历。

## 登记与发现

提供者在入口 Header 中可声明以下内容。

```toml
==Services==
personal = { protocol = "nodelane.todo/1" }
==/Services==
```

在初始化时调用 `services.register({entry="personal"}, handler)`，或省略静态声明并在登记时给出 `protocol`。以下是一个最小只读实现。它使用[随包 JSON 模块](../modules/http.md#json)，仅演示返回一条固定安排。

```lua
local services, json = require "island.services", require "island.json"
local service = services.register({entry="personal"}, function(req)
  if req.operation ~= "agenda" then return '{"error":"unsupported_operation"}' end
  local q = json.decode(req.payload)
  if type(q) ~= "table" or type(q.from) ~= "string" or type(q.to) ~= "string" or q.from >= q.to then
    return '{"error":"invalid_arguments"}'
  end
  if q.from <= "2027-01-05" and "2027-01-05" < q.to then
    return '{"revision":1,"items":[{"id":"1","title":"交周报","date":"2027-01-05","time":"14:00","done":false}]}'
  end
  return '{"revision":1,"items":[]}'
end)
```

消费者调用 `services.watch({protocol="nodelane.todo/1"}, callback)`。每次回调是完整目录。遍历 `view.plugins` 和各插件的 `registered`，按 `plugin.identity` 和 `entry` 区分来源，比较 `instance` 判断登记是否更换。每个来源独立 `bind`，独立管理查询和修订号。写操作要明确选择目标来源，切勿向所有来源广播。

1. 新连接先 `link:subscribe("changed", callback)`，再 `link:call("agenda", payload, {}, done)`。调用未入队时直接检查返回的错误，已入队的错误交给回调处理。
2. 提供者成功保存变化后递增本次登记的 `revision`，调用 `service:notify("changed", '{"revision":2}')`。通知仅提示重新查询，检查投递错误和丢弃数。新增、编辑、勾选、删除、撤销、变成普通便签、重复提醒推进都可能改变结果。
3. 只应用当前实例、当前请求和所需日期范围内的完整结果。低于已知修订号的结果应丢弃。普通通知可能丢失，重新展开、切换可见区间和跨日时重新查询。无需跟随秒针轮询。
4. 失联或出错只清除对应来源。实例更换后重新绑定和订阅，修订号重新比较。收起或卸载时取消观察并关闭连接。

## 消息与操作

请求、答复和通知都是 UTF-8 JSON 对象，每条最多 65,536 字节。未指定的参数省略，避免使用 `null`。日期按系统本地公历 `YYYY-MM-DD`，时间用 24 小时制 `HH:MM`。ID 和游标都是不透明字符串。只在同一来源内比较 ID，周期待办还需区分 `occurrence_id`。接收方忽略未知的响应字段，变更已有字段含义时改用新协议标识。

| 操作 | 请求字段 | 结果 |
| --- | --- | --- |
| `agenda` | 必填 `from`、`to`，可选 `cursor` | 按日期展开的未完成安排。包含起始日，不含结束日，跨度 1 至 62 天 |
| `list` | 可选布尔值 `done` 和 `cursor` | 每条待办一项，含未设提醒的待办。省略 `done` 时包括已完成 |
| `create` | 必填非空 `text`，可选 `remind_at`、`weekdays` | 创建待办，返回保存后的摘要 |
| `update` | 必填 `id`，至少指定 `text` 或 `remind_at` 之一。设置重复提醒时另传 `weekdays` | `text` 替换完整正文。`remind_at` 传空字符串关闭提醒 |
| `set_done` | 必填 `id` 和布尔值 `done`。每周待办另传当前的 `occurrence_id` | 设置目标状态。重复提交同一状态不会翻转，也不会完成下一次 |

查询返回 `{revision, items, next_cursor?}`。无记录时返回空数组。每项至少含 `id`、`title` 和 `done`，日历项还须有 `date`，有时间时提供 `time`。每周各次安排分别返回 `occurrence_id`。`list` 和写入结果还可包含下一次 `remind_at` 和 `weekdays`。普通便签、未提交草稿与待办正文均不会出现在答复中。

随手记只向 `agenda` 提供有提醒的未完成待办，按每次提醒的本地时间生成 `date` 和 `time`。其他提供者也可返回只有日期的日历项。例如，向支持全天安排的提供者请求 `agenda` 并传入 `{"from":"2027-01-01","to":"2027-02-01"}`，可得到以下答复。

```json
{
  "revision": 4,
  "items": [
    {"id":"128","title":"提交项目方案","date":"2027-01-05","time":"14:00","done":false},
    {"id":"135","title":"给猫买粮","date":"2027-01-05","done":false}
  ]
}
```

随手记每页最多 48 项，标题取首个非空行，超出 160 字节时按 UTF-8 边界截短并附省略号。收到 `next_cursor` 时，保留原查询条件并传入 `cursor` 继续读取，直到没有下一页。不得拼接不同修订的页面。游标只在当前登记、查询条件和修订中有效。

写入返回 `{revision, item}`。随手记的 `create` 和 `update` 使用 `remind_at` 指定未来的本地时间，格式为 `YYYY-MM-DDTHH:MM`。从 0.3.1 起，`date` 仅用于返回结果，写入时传入该字段会被拒绝。以下请求创建一条 1 月 5 日 14:00 提醒的待办，调用时请换成未来时间。

```json
{"text":"交周报\n附项目进度表","remind_at":"2027-01-05T14:00"}
```

- 随手记的 `agenda` 可查询 1900 至 2101 年的日期，排他结束日 `to` 最晚可填 `2102-01-01`。单次提醒响过后，该项移出日历，待办仍未完成，可用 `list` 查询。选择稍后提醒时，日历按新时间显示，跨日时会移到新的一天。
- 每周重复时，`weekdays` 是互不重复的整数数组，周一至周日为 1 至 7。须同时传入属于所选星期的首个 `remind_at`，例如 `{"text":"跑步","remind_at":"2027-01-06T07:30","weekdays":[1,3,5]}`。示例时间须替换成未来日期。更新 `remind_at` 时省略 `weekdays` 会改为单次。
- 每周任务由提供者按本地日期展开。提醒到点后未勾选的本次在当天继续显示，后续各次独立显示。用 `list` 取得当前这次的标识再修改完成状态。只能勾选或恢复本次，过期标识不能跳过后续安排。

业务拒绝返回 `{"error":"错误码"}`。参数错误为 `invalid_arguments`，待办不存在为 `not_found`，编辑中或周期不匹配为 `conflict`，无法读写为 `unavailable`，未支持操作为 `unsupported_operation`。`stale_cursor` 要求丢弃本轮结果并从第一页重查。服务调用本身的 `timeout_unknown` 等错误可能发生于写入之后，应先查询核对，尤其不要直接重放 `create`。

## 本机 MCP

在「插件与偏好 → 本机 MCP」配置令牌，启用本机入口，按需逐项开放随手记工具。客户端使用偏好页显示的 Streamable HTTP 地址与 Bearer 令牌，重连或刷新目录即可查看工具。只需查询时仅开放前两项。

| 工具 | 对应操作 |
| --- | --- |
| `notes.todo_list` | `list` |
| `notes.todo_agenda` | `agenda` |
| `notes.todo_create` | `create` |
| `notes.todo_update` | `update` |
| `notes.todo_set_done` | `set_done` |

参数与上表相同。成功时返回文本和结构化对象，业务拒绝返回可读原因。宿主按声明校验 Schema。MCP 只开放已登记且用户选中的工具，同一令牌的客户端共用授权范围。宿主内的受信任插件独立使用服务，MCP 开关不控制它们的读写。系统时间不会把其他来源的待办转发给 Agent。

## 验证

在 `qa/host` 下执行 `cargo test --locked --test plugin_notes --test plugin_clock`。联测覆盖旧库升级、工具校验、编辑冲突、滚轮联动与闰年、分页、失败恢复及多来源日历。可用上面的独立只读提供者测试其他来源登出后日历仍能显示剩余安排。

[开发指南](../index.md) · [随手记与日历联调](../examples/index.md#随手记)
