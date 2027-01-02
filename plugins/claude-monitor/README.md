# Claude 监控

`plugins/claude-monitor/` 适用于 Windows x64 和 Island 0.4.16 起的宿主。它显示本机所有 Claude Code 会话的状态，点击会话可切到对应的终端标签。只读本机文件，不联网，也不修改 Claude Code 的配置。

| 状态 | 判断依据 |
| --- | --- |
| 请求中 | 会话忙碌，没有等待结果的工具调用 |
| 执行中 | 会话忙碌，有工具调用尚未返回结果 |
| 等你确认 | 会话状态为 `waiting`，或正在等待提问、计划确认的回答 |
| 后台命令 | 本轮已结束，后台命令仍在运行 |
| 绿底白勾 | 本轮已结束，还没有查看该会话 |
| Zzz | 待命 |

## 数据来源

- `~/.claude/sessions/<pid>.json` 提供会话名、工作目录和状态。用进程 ID 和启动时间排除已退出的会话。设置了 `CLAUDE_CONFIG_DIR` 时改用该目录。
- 会话忙碌时，增量读取 `~/.claude/projects/` 下对应的对话记录，首次最多读末尾 1 MiB。只取请求和工具调用的事件，对话正文不进入界面或日志。工具的说明、文件名或命令会显示在展开的列表中。
- 每秒检查一次。收起时，状态没有变化就不更新视图。

**这些文件是 Claude Code 的内部格式，不是公开接口，升级后可能变化。** 当前按 2.1.355 开发和核对。`waiting` 状态未在真实会话中核对。

## 跳转和已读

`cm_focus.exe` 只在点击会话，或有未查看的会话且前台是终端时短暂运行，结束后立即退出。

- 它附着到会话所在的控制台读取标题，再通过 UI Automation 匹配 Windows Terminal 的标签。标题重名时，短暂写入唯一标记，找到后还原。
- 在岛上跳转成功，或自己切到该标签且一分钟内操作过键鼠，绿勾变回 Zzz。重载插件后不保留绿勾。
- VS Code、WezTerm 等只能切到所在窗口，也不能自动识别已读。同一标签内的多个窗格不保证能定位。看不到 WSL 和远程机器上的会话。
- 宿主 0.5.0 及更早版本会在被等待的进程退出后反复回调。插件在首次回调中退订，进程句柄只关闭一次。

## 构建和验证

按[开发指南](../../docs/guide/index.md)准备相邻宿主。编译定位程序需要 .NET Framework 4.8 x64 及其 WPF 组件，Windows 10 22H2 和 Windows 11 已自带。在仓库根目录运行：

```powershell
$dir = & .\plugins\claude-monitor\stage.ps1
.\plugins\claude-monitor\tests\helper.ps1 $dir
.\scripts\pack.ps1 -Only claude-monitor -Cli ..\island\target\debug\island-cli.exe

Push-Location qa\host
cargo test --locked --test plugin_claude_monitor
Pop-Location
```

调试时用 `--dev-plugins (Split-Path $dir)`。联测使用内存中的会话和替身定位程序，不读取 Claude 数据，也不切换窗口。
