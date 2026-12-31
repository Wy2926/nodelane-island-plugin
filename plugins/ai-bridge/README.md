# AI 工作桥

本机 AI 通过 `127.0.0.1` 上的 HTTP 把任务、进度和待确认推到岛上：胶囊显示当前在跑的工作，展开体三页分别是工作列表、待确认审批和豆包额度。

## 目录

| 文件 | 作用 |
| --- | --- |
| `init.lua` | Header、设置、通道、生命周期与定时轮询 |
| `net.lua` | `ws2_32` FFI 的非阻塞 HTTP 服务端，只在插件线程做常数级工作 |
| `proto.lua` | 请求解析与路由，纯函数，可直接喂 Lua 表测试 |
| `work.lua` | 工作项与待确认的状态机，时间全部由参数传入 |
| `views.lua` | 胶囊与展开体三页 |
| `doubao.lua` | 豆包额度接入位，凭据取自凭据槽 |
| `prefs.lua` | 偏好页：豆包 Cookie 与桥接令牌 |
| `tests/` | 私有测试，见文末 |

## 开发装配

```powershell
cargo build --release --locked -p island-json
if ($LASTEXITCODE) { throw '编译失败' }
$dir = '.\target\dev\ai-bridge'
New-Item -ItemType Directory -Force "$dir\island", "$dir\ai-bridge.store" | Out-Null
Copy-Item .\plugins\ai-bridge\*.lua $dir
Copy-Item .\plugins\ai-bridge\assets\icon.png "$dir\ai-bridge.store"
Copy-Item .\target\release\island_json.dll "$dir\island\json.dll"
& $island --dev-plugins .\target\dev
```

## 端点

全部返回 JSON，`Content-Type: application/json; charset=utf-8`，`Connection: close`。

| 方法与路径 | 作用 |
| --- | --- |
| `GET /v1/health` | 名称、版本、任务与待确认计数、豆包接入状态、运行时长 |
| `GET /v1/work` | 工作项列表，按进入顺序 |
| `POST /v1/work` | 新增或更新工作项：`title`（必填）、`id`、`source`、`state`、`detail`、`progress` |
| `DELETE /v1/work/{id}` | 移除工作项 |
| `GET /v1/asks` | 未决的待确认 |
| `POST /v1/asks` | 提出待确认：`title`、`detail`、`options`、`ttl`（30–86400 秒，默认 3600） |
| `GET /v1/asks/{id}` | 读取待确认：`pending`、`approved`、`rejected`、`expired` |
| `POST /v1/notify` | 弹一条岛内通知：`title`、`detail`，2 秒内只收一条 |
| `GET /v1/doubao` | 豆包接入状态与套餐、两个滚动窗口的剩余比例 |

`state` 只有 `running`、`waiting`、`done`、`failed`。`progress` 是 `0..1` 的数字。标题上限 120 字节，说明 4000 字节，正文 64 KiB，超限一律 4xx。

```powershell
$h = @{ 'Content-Type' = 'application/json' }
Invoke-RestMethod -Method Post http://127.0.0.1:4571/v1/work -Headers $h `
  -Body '{"title":"整理本季票据","state":"running","detail":"第 3 批"}'
$ask = Invoke-RestMethod -Method Post http://127.0.0.1:4571/v1/asks -Headers $h `
  -Body '{"title":"要删除 3 个缓存目录吗","detail":"共 1.2 GB","ttl":600}'
Invoke-RestMethod "http://127.0.0.1:4571/v1/asks/$($ask.ask.id)"
```

## 待确认

每条新请求弹一次横幅。点横幅进入对应的待确认页，选择「批准」或「拒绝」后，客户端通过 `GET /v1/asks/{id}` 读取结果。重复提交仍保留的 ID 返回 409，不会覆盖已有决定。过期后状态为 `expired`，按钮失效。

## 监听范围与鉴权

默认只监听 `127.0.0.1:4571`，端口被占用时请在「桥接」里改用其他端口。开启「允许局域网访问」前须在「桥接」中设置访问令牌，否则停止监听。开启后会绑定 `0.0.0.0`，HTTP 为明文，请只在可信网络使用。设置令牌后，所有请求均需携带 `X-Island-Token` 头。设置只保存令牌和豆包凭据的槽引用。

## 豆包接入

- **工作与待确认**：任何以 `source = "doubao"` 推送的工作项都计入豆包页与统计，不需要凭据。
- **额度**：豆包页读取 `sale/subscription/quota/summary`（`product_line = membership`），显示套餐名与「5 小时」「周限额」两个窗口的剩余比例。凭据在偏好页「豆包」粘贴 Cookie 请求头（需含 `sessionid=`），保存进 Windows 凭据槽。
- **未接入**：没有凭据时整页显示「豆包未接入」和一句提示，不发请求，桥的收发不受影响；凭据失效时显示对应原因（登录失效、需要验证）。

额度明细、赠额和分项留给「AI 额度」插件，本插件只保留接入状态与两个窗口，避免两处口径分叉。

## 资源与限额

- 服务器最多同时处理 12 个连接，单连接缓冲 128 KiB，连接超过 4 秒仍未收到完整请求时返回 408。
- 工作项最多 24 条，待确认最多 8 条；已结束的工作项按「已结束工作项保留」（默认 10 分钟）清理。
- 轮询间隔 200 ms：宿主没有可等待的套接字句柄，桥只能用 `select` 零超时轮询，每次 tick 只处理少量连接并立即返回；连续 5 次异常后停止监听并在岛上标明原因，避免持续报错。

## 测试

```powershell
python .\qa\run_lua.py <lua51.dll 路径> .\plugins\ai-bridge\tests\work.lua
python .\qa\run_lua.py <lua51.dll 路径> .\plugins\ai-bridge\tests\proto.lua
```

`tests/work.lua` 覆盖淘汰顺序、重复落定、过期与结束项的保留时长；`tests/proto.lua` 覆盖请求解析、鉴权、字段校验、待确认落定、404/405 与通知限频。两份都不需要宿主，也不碰套接字。

在 `qa/host` 下运行 `cargo test --locked --test plugin_ai_bridge`，用临时端口验证插件加载、任务展示、横幅与审批、通知、三个渠道的预览、卸载释放端口和端口冲突。
