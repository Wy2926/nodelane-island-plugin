# 隐私指示

`plugins/privacy/` 适用于 Windows x64 和 Island 0.4.15 起的宿主，在应用占用麦克风或摄像头时于主岛显示提示和占用应用名。

## 源码调试与打包

在 Island 插件商店搜索「隐私指示」安装，也可[本地导入](../../docs/guide/publish.md#本地导入)签名包。

从源码构建时，按[开发指南](../../docs/guide/index.md)设置 0.4.15 或更高版本的 `$island` 和 `$cli`。以下 PowerShell 命令从仓库根目录执行。构建辅助程序需要 .NET Framework 4.8 x64 自带的 `csc.exe`，无需额外依赖。

```powershell
$dir = & .\plugins\privacy\stage.ps1
```

[装配脚本](stage.ps1)编译 `helpers/privacy_probe.exe`，连同 Lua 和图标放在本插件的 `target/dev/privacy/`。

使用 Debug 或 `dev-tools` 宿主时，监听装配目录的上一级：

```powershell
& $island --dev-plugins (Split-Path $dir)
```

单独打包前先运行上述装配脚本。公共打包脚本按 [build.json](build.json) 的 `artifacts` 清单收录辅助程序，验签后输出至仓库的 `target/packages/`：

```powershell
.\scripts\pack.ps1 -Only privacy -Cli $cli
```

## 检测方式

- Windows 11 26H2（build 26300）及以后，桌面应用占用麦克风或摄像头不再更新 `CapabilityAccessManager\ConsentStore` 下的 `LastUsedTimeStart/Stop`，因此由随包的 `privacy_probe.exe` 检测：
  - 麦克风：枚举 Core Audio 的活动采集会话（`AudioSessionStateActive`），读取会话进程名。
  - 摄像头：读取 `CapabilityAccessManager\Capabilities\webcam` 的 `UsageChangeWnf` 状态，变更戳为奇数时表示使用中；通过 `KSENUM#` 设备句柄识别 DirectShow 程序，未找到占用进程且「相机」正在运行时显示「相机」。
- 较早的 Windows 版本仍使用原有的 `ConsentStore` 注册表监听；26H2 上缺少 `privacy_probe.exe` 时（例如只把 `init.lua` 当作开发源码加载）也会退回注册表路径。

辅助程序通过 `%TEMP%\island_privacy_state_<宿主 PID>.txt` 把状态交给插件，插件每 300 ms 读取；停止标记文件为同目录下的 `island_privacy_stop_<宿主 PID>.txt`。宿主卸载插件或宿主进程退出时辅助程序会自行结束并清理文件。

## 离线验证

在 `qa/host` 运行注册表回退路径的联测：

```powershell
Push-Location .\qa\host
cargo test --locked --test plugin_privacy
Pop-Location
```

在 Windows 11 26H2 上可打开任意录音或相机应用（如系统「录音机」「相机」），确认主岛出现对应提示；关闭应用后提示消失。也可运行 `stage.ps1` 后直接用 `helpers\privacy_probe.exe <state> <stop> <parent-pid>` 观察状态文件。