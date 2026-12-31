# AI 工作桥

本机 AI 通过回环 HTTP 把任务、进度和待确认推到岛上，不需要任何 MCP 或 SDK：一条 `POST` 就能让胶囊变成「正在整理票据 62%」，也能让 AI 停在一个需要人点头的操作前面。

## 装配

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

默认监听 `127.0.0.1:4571`，端口在「桥接」设置里改。局域网访问默认关闭，须先设置访问令牌。开启后监听所有 IPv4 接口，仅在可信网络使用。设置令牌后，请求须带 `X-Island-Token` 头。

## 推送工作

```powershell
$h = @{ 'Content-Type' = 'application/json' }
Invoke-RestMethod -Method Post http://127.0.0.1:4571/v1/work -Headers $h `
  -Body '{"title":"整理本季票据","state":"running","detail":"第 3 批","progress":0.62}'
```

`state` 取 `running`、`waiting`、`done`、`failed`；带 `id` 是更新，不带就是新建。`GET /v1/work` 读全量，`DELETE /v1/work/{id}` 移除。胶囊显示第一条进行中的工作，展开体第一页是列表，最多 6 行、最多保留 24 条。

## 待确认

```powershell
$ask = Invoke-RestMethod -Method Post http://127.0.0.1:4571/v1/asks -Headers $h `
  -Body '{"title":"要删除 3 个缓存目录吗","detail":"共 1.2 GB","ttl":600}'
while ((Invoke-RestMethod "http://127.0.0.1:4571/v1/asks/$($ask.ask.id)").ask.state -eq 'pending') {
  Start-Sleep 2
}
```

每条新请求弹一次横幅。点横幅进入对应的待确认页，选择「批准」或「拒绝」后，客户端轮询同一地址读取结果。重复提交仍保留的待确认 ID 返回 409，过期状态为 `expired`。胶囊右侧显示待确认条数。`POST /v1/notify` 只弹一条不带按钮的提示，2 秒内只收一条。

## 豆包

- **工作与待确认**：`source` 写 `doubao` 的推送会单独计入豆包页，不需要凭据。
- **额度**：豆包页显示套餐名与「5 小时」「周限额」两个窗口的剩余比例，数据来自豆包网页端的订阅额度接口。凭据在偏好页「豆包」粘贴 Cookie 请求头（需含 `sessionid=`），保存进 Windows 凭据槽，设置里只留槽引用。
- **未接入**：没有凭据时显示「豆包未接入」，不发请求，桥的收发不受影响；凭据失效时显示原因，重新粘贴即可。

额度明细、赠额与分项在 [AI 额度](quota.md) 里维护，本插件只保留接入状态与两个窗口。

## 限额

正文最多 64 KiB，标题 120 字节，说明 4000 字节。服务器最多同时处理 12 个连接，单连接缓冲 128 KiB。连接超过 4 秒仍未收到完整请求时返回 408。桥每 200 ms 进行一次非阻塞检查，连续 5 次异常后停止监听并在岛上标明原因。

两份私有测试不需要宿主：`tests/work.lua` 覆盖状态机，`tests/proto.lua` 覆盖解析、鉴权与路由。

[开发指南](../index.md) · [发行插件](plugins.md)
