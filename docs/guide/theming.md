# 插件界面与主题适配

沿用 `@api 1`。颜色引用、局部底面、`plain` 按钮和主题色板要求 `@min_host 0.4.15`；使用整框按钮、`controls.button.bounds`、网格分页或 HLSL 输入 `expanded_shape_mask` 时声明 `@min_host 0.4.16`。业务插件提交内容和颜色用途，主题插件提交配色、控件样式与材质，宿主在同一份 View 上切换外观。双方都不需要知道对方的 ID、Key、文案或颜色清单。

[业务插件规范](#业务插件规范) · [主题插件规范](#主题插件规范) · [主题示例](#主题示例) · [验收](#验收) · [设计参考](#设计参考)

## 业务插件规范

普通标题、标签和读数直接使用 `ui.text`。`subtitle` 和 `caption` 默认使用次要、三级文字色，`title`、`label`、`metric` 和 `kpi` 使用主文字色。用字号和颜色表达层级，避免调低包含文字的父 View 的 `opacity`。

需要指定颜色时，令 `C = island.ui.color`：

| 内容 | 写法 | 颜色来源 |
| --- | --- | --- |
| 文字、图标、分隔线、焦点 | 省略，或 `C.text.primary`、`C.text.secondary`、`C.text.tertiary`、`C.icon`、`C.divider`、`C.focus` | 主题色板与所在底面 |
| 强调、成功、警告、危险 | `C.accent`、`C.positive`、`C.warning`、`C.destructive` | 就近的强调色或主题状态色 |
| 气温、涨跌、用户选色、封面取色 | `C.adaptive(seed)` | 用实际色值作为起点，按当前用途和底面适配 |
| 图表曲线、刻度、填充 | `C.adaptive(seed, { usage = "series" })` 等 | 按绘图用途声明，渐变逐个指定色标 |
| 品牌标志、插画、颜色样本 | 原图或 `C.fixed(rgba)` | 保留画刷原色和输入 alpha，跳过颜色变换 |

`seed`、`rgba` 是 `#RRGGBB` 或 `#RRGGBBAA`。把原色保存在配置或业务模型中，在构建 View 时才创建颜色引用。`image:accent()` 的取色结果也可直接作 `seed`。不要拼接、截取或序列化引用。`island.presentation` 的 `p.color` 保留字符串类型。

### 同色不同用途

低温读数和曲线可以使用一个色值。文字和线条需要的对比度不同，主题可以分别处理。

```lua
local ui, C = island.ui, island.ui.color
local function low(value, cold)
    return ui.hstack {
        ui.text(value, { style = "metric", color = C.adaptive(cold) }),
        ui.canvas(32, 12, function(g)
            g:line(1, 6, 31, 6, { width = 2, color = C.adaptive(cold, { usage = "series" }) })
        end),
    }
end
```

### 底面与前景

`ui.hstack`、`ui.vstack`、`ui.zstack` 可用 `surface` 画局部底面并继承配套前景，用 `tint` 指定子树强调色。嵌套时就近生效；手工叠放的兄弟节点没有这种继承关系。

未读点等状态标记请用语义底面和配套前景，避免用满进度条模拟，因为主题可以改变进度条的形状和配色。

```lua
local ui = island.ui
local badge = ui.zstack {
    surface = "destructive", padding = { x = 5, y = 2 },
    ui.text("3", { style = "caption" }),
}
```

例如未读徽标由 `destructive.fill` 画底，数字取 `destructive.on_fill`。在 `#AF1B20` 上，`#10141C` 的对比度约为 2.63:1，白色则约为 7:1。即使玻璃上的主文字是深色，徽标仍然能用白字。

### 动作范围与分页

[天气](../examples/weather.md#读懂预报)的预报表和 [AI 额度](../examples/quota.md#读懂订阅卡)的订阅卡都用 `ui.button(content, open_details, { style = "plain", coverage = "bounds" })`。系统时间的日期格、[股票](../examples/stocks.md)的自选卡和快捷打开的图标格也用整框按钮，分别用于选择日期、查看详情和打开目标。两个选项可独立使用：

- `plain` 跳过常态底色和按钮默认前景，保留悬停、按压和焦点反馈。
- `coverage = "bounds"` 表示最终矩形内的内容、留白和四角共用一个动作。命中、状态反馈和外偏焦点环以零圆角矩形为准，仍受父级裁剪和遮挡限制。省略时沿用主题按钮轮廓。查看、暂停等独立操作分别用按钮。

[随手记](../examples/index.md#随手记)把正文和提醒时间放在两个独立的圆角按钮里。正文按钮和内部文字栈都用 `frame.w = "fill"`，文字靠左，右侧留白可点击或长按。把 `padding` 放在文字栈上，图文与悬停背景边缘就能保持距离。直接给按钮设置 `padding` 会缩小背景和命中范围。

主题可以画出悬停和按压效果。宿主按布局和轮廓判定目标，调用业务插件声明的动作。把边角画成透明不会让点击穿过；要改变可点范围，请使用轮廓。若按住时目标被完全裁掉，恢复后须重新按下。

一组同类项目可在 Activity 或分栏 Transient 的 M / L / XL `expanded.bottom` 根部用 `ui.pager { key = "jobs", grid = { min_w = 100, min_h = 56, spacing = 8 }, item1, item2 }`。从 1 起连续传入 1–32 项，为各项保留稳定 Key。最小宽高必填，取有限正数 DIP；行列间距非负且有限，默认 0。宿主按正文净空间逐行排布和分页，重排时焦点跟随项目。分页器不能嵌套，也不用于 Alert。

网格换列或每页容量改变时，宿主取消正在进行的滑块拖动，恢复业务快照里的值，不触发 `on_commit`。同一项只改变格宽时按新轨道继续拖动。

需要 `initial_page`、`open_from` 或 `on_change` 时，省略 `grid`，手排 1–8 页。上述三处网格仍由插件手排：日历每周七列，股票按用户设置的列数排列，快捷打开按分组分页。天气的城市列表和 AI 额度的订阅页都保留各自的分组。

### 提交前检查

1. **布局**：Compact 留对象和关键状态，Minimal 留识别信息，Expanded 提供详情和操作。适应窄槽、竖排、长文和放大字号，数字留出单位和正负号的空间。
2. **操作**：优先用标准控件保留键盘操作、按压和焦点。纯图标按钮写 `accessible_name`。普通按钮前景用于默认内容；显式业务色与片段色由各自的用途决定。禁用、加载由控件管理。
3. **数据**：[股票](../examples/stocks.md)涨跌方向由业务决定，保留符号或标签。曲线用 `series`，边线用 `stroke`，底色用 `fill`，纯装饰用 `decoration`。状态、错误和系列之间不能只靠颜色区分。
4. **图像**：头像、封面、二维码默认 `rendering = "original"`。单色操作图标用 `ui.symbol` 或 `ui.image` 的 `rendering = "template"`，后者取图片 alpha 作蒙版。
5. **背景**：`background`、`background_vertical`、`expanded.background` 只放可弱化或移除的装饰。同一胶囊可能共用别的活动提供的背景。正文、必要图形和交互必须留在内容层。
6. **更新**：同一对象和动作复用稳定 Key，切换对象或动作时换 Key。按[事件](api.md#发布内容)更新内容，动效由宿主驱动。预览使用样例数据并复用实际构建函数。不要按主题名分支或为切换外观重新取数。

## 主题插件规范

主题插件无需发布 Activity。`island.theme.apply(spec)` 整份替换候选，`reset()` 撤销。用户可选内置、指定主题，或自动取最近成功提交的候选。`apply` 成功表示宿主已接受；用户选择和设备加载结果另行决定是否生效。

### 色板与适配函数

`appearance` 取 `system`（默认）、`light` 或 `dark`。跟随系统时提交两套 `palette`，固定外观只需对应一套。每套必填 `surface`，其余底面为 `neutral`、`accent`、`positive`、`warning`、`destructive`。每个底面成对提供 `fill` 和 `on_fill`。根底色 `surface.fill` 必须不透明，玻璃或透明效果由材质控制。可单独指定 `text.secondary`、`text.tertiary`、`text.disabled`、`icon`、`divider`、`focus`。省略 `accent` 时优先采用系统强调色。

```lua
local spec = {
    appearance = "system",
    palette = {
        light = {
            surface = { fill = "#F6F8FC", on_fill = "#10141C" },
            destructive = { fill = "#AF1B20", on_fill = "#FFFFFF" },
        },
        dark = {
            surface = { fill = "#151820", on_fill = "#F4F7FF" },
            destructive = { fill = "#FFC8C4", on_fill = "#490008" },
        },
    },
    adapt = function(ctx)
        if ctx.usage == "text" then return { opaque = true, min_contrast = 4.5 } end
        if ctx.usage == "series" or ctx.usage == "icon" then return { min_contrast = 3 } end
    end,
}
assert(island.theme.apply(spec))
```

宿主只在提交时于主题插件线程调用 `adapt`，每套生效的外观有 6 种用途 × 6 种底面。函数返回规则表或 `nil`。宿主保存不可变快照，用 Rust 在本地处理后来出现的任意颜色。换封面、业务数据更新、悬停和逐帧绘制都不会回调主题。

- `min_contrast` 范围为 1–21，默认文字 4.5，图标、系列和描边 3，填充和装饰 1。先按 `saturation`、`brightness` 调整颜色（非负倍率，默认 1），再校正对比度。规则作用于自适应色、强调色和状态色；配套角色直接使用色板中的颜色。系统高对比度下宿主会额外校正。
- `opaque` 默认关闭。开启后保留完全透明输入、抗锯齿、View 的 `opacity` 和进退场动效。用半透明区分已完成和待处理时，给两种状态分配不同图形或单独的 View，避免画刷变为实色后丢失信息。
- 使用色板的主题还会叠加 Windows 的文字缩放（100%–225%）。系统开启高对比度或关闭透明效果时，宿主停止桌面取样。

没有 `palette` 的旧主题沿用原接口，不为其生成适配规则。`colors` 是精确 RGBA 替换，不能表示同色在不同底面上的用途。新主题应直接声明色板，避免维护业务插件原色表。

### 主题可以控制什么

| 方向 | 接口与边界 |
| --- | --- |
| 布局、轮廓、排版 | `layout`、`shape`、`expanded_shape`、`typography`。轮廓参与命中，着色器画出的透明区不会移除交互热区 |
| 控件皮肤 | `controls` 定制按钮、分段选择、开关、滑块、进度、菜单、焦点环和编辑框等。按钮和分段选择可用 `selected_foreground`，部分表面可用 `ui.canvas` |
| 动效 | `springs`、`transitions`、时间、指针、按压和运动状态。静态材质无需 `animated` |
| 玻璃与装饰 | `backdrop` 请求桌面纹理。带 `palette` 的 `material` 收到 `s.base` 和预乘 `s.background`，可保留、减弱或舍弃装饰。宿主只在材质上合成一次正文 |
| 自由合成 | 可同时使用 `palette`、`composite`、`passes`、历史帧与自带纹理。整帧着色器能改写所有像素，包括原图和 `fixed` 画刷；主题作者负责最终可读性 |
| 实时调参 | `update(rows)` 替换等行数的整组 `uniforms`，保留程序、历史和动效时钟。改色板、控件或 `backdrop` 时重新 `apply` |

HLSL 可读 `theme_base`、`theme_light`、`theme_high_contrast`、`theme_reduce_transparency` 和 `reduced_motion`。无桌面帧时取样为透明黑；启用取样可能让截图、录屏或屏幕共享看不到岛。色板根底色应能独立承载正文，以便材质不可用时降级。完整字段见 `island` 仓库的 `docs/plugin-api/theme.md`、`sdk/lua/island.d.lua` 和 `sdk/hlsl/island.hlsl`。

## 主题示例

- **经典黑色**（`classic-black`，宿主 0.4.15 起）：只提供「背景透明度」。0% 直接使用内置合成，100% 隐去底色、整幅装饰、描边和投影。文字、图片、控件、布局和点击区域不随滑块变化，完全透明的空闲岛仍可点击。无需桌面取样。高对比度或关闭系统透明效果时恢复内置背景。选择「内置主题」时插件的设置不生效。
- **赤壳 · 像素图鉴**（`field-guide`，宿主 0.4.16 起）：入口 `plugins/field-guide/init.lua` 为液晶屏和机壳留出边距，数字采用等宽字体。材质 `plugins/field-guide/shell.lua` 按 `expanded_shape_mask` 选择展开装饰，用随包纹理画原创像素贴花。`plugins/field-guide/controls.lua` 定义按键、轨道和焦点反馈。灯和贴花只作装饰，操作沿用原有控件。无需采集桌面。
- **液态玻璃**（`liquid-glass`，宿主 0.4.16 起）：默认「清透」配深色图文，深色桌面可选「深色」配白字。分段选择用蓝色标出选中项，镜片随宿主的选中框移动。0.5.0 起移除桌面取样，旧配置中的开关不再生效。
  - **背景透明度**：默认 30%。0% 为不透明底面，100% 隐去玻璃、壁纸、镜边和投影。文字、图片、控件和点击范围保持不变。背景复杂时可调低透明度或切换明暗。系统开启高对比度或关闭透明效果时恢复实色底。
  - **磨砂与折光**：磨砂从 0% 的光洁表面过渡到 100% 的颗粒雾面，同时柔化反光和流体色带。边缘折射、高光、边缘色散和投影可分别调至 200%。折射作用于岛的镜边和内置色带，不会模糊或放大背后的窗口。
  - **壁纸**：默认「无」。选「流体」后，岛内色带随开合和按压变化。两种模式都用单遍 GPU 材质，不订阅指针移动，停稳后主题不请求续帧。滑块和壁纸切换通过 `island.theme.update` 更新参数，切换明暗时用 `apply` 更换配色与控件。
- **透明 · 任务栏**（`taskbar-clear`）：把停靠位置设为任务栏左侧或右侧。常驻收起时只画内容，去掉底面、装饰、描边和阴影；展开、提醒和临时岛保留可读底面。材质用 `alert_mask` 识别借用常驻槽位的短提醒。透明区域仍可点击和拖动。默认跟随系统；若任务栏由第三方改色，可手动选择明暗。

经典黑色沿用内置布局，其余三个示例将横排 Compact 每个 Slot 的宽度上限（`layout.slot_max_width`）从内置的 132 DIP 调至 200 DIP。宿主仍按内容和可用空间分配宽度，文字过长或槽位过窄时会显示省略号。

透明主题的常规单单元宽度下限为 80 DIP。只填一侧且该 Slot 的根 View 设为 `frame.w = "fit"` 时，胶囊可收窄至 34 DIP。入槽仍按常规下限计算，两端各预留 8 DIP，因此底部任务栏至少要有 96 × 34 DIP 的空隙（150% 缩放时为 144 × 51 像素）。宿主通过 Windows UI 自动化测量系统按钮之间的空隙；自动隐藏、替代任务栏隐藏了系统任务栏或空间不足时，岛退到同侧工作区。独立悬浮窗可能占用这块空隙。

液态玻璃提供[发行包](../examples/plugins.md)，也可用 `.\scripts\pack.ps1 -Only classic-black,liquid-glass -Cli $cli` 分别打包两款主题。[本地导入](publish.md#本地导入)后，在「首页 → 交互与动效 → 主题」选择主题，到「插件 → 已安装」打开对应插件调整参数，在桌面上查看效果。偏好窗口使用自己的控件和 `tone`，常规渠道预览使用内置外观。

## 验收

在 `qa/host` 运行 `cargo test --locked --test packages`。默认不导图。依赖已缓存时，可在该目录新开 PowerShell，替换下面的路径，离线选跑导出用例。

**只加载已确认可信的主题包。** 验签可检查包的完整性，不能证明签名者可信或代码安全。联测以当前用户权限执行 Lua，也可能加载随包 DLL。临时目录不提供沙箱隔离，`--offline` 只限制 Cargo，插件仍可联网和读写文件。

```powershell
$env:ISLAND_EXPORT_THEME_FRAMES = 'D:\IslandQA\frames'
$env:ISLAND_EXPORT_THEME_PACKAGE = 'D:\IslandQA\my-theme.island'
try {
    cargo test --locked --offline --test packages -- --exact signed_packages_start_in_an_empty_installation
} finally {
    $env:ISLAND_EXPORT_THEME_PACKAGE = $null
    $env:ISLAND_EXPORT_THEME_FRAMES = $null
}
```

- `ISLAND_EXPORT_THEME_FRAMES` 指定绝对输出目录。默认导出 `builtin`（内置）、`glass` 和 `glass-clear`（无壁纸的深色、清透玻璃）、`glass-flow` 和 `glass-flow-clear`（流体壁纸的深色、清透玻璃）、`light` 和 `dark`（浅色、深色任务栏）。预览只输出静止帧，检查开合和按压时的色带变化需使用运行中的岛。
- `ISLAND_EXPORT_THEME_PACKAGE` 可选，仅在导图时读取。填写本地盘上已签名 `.island` 文件的绝对路径，不接受相对路径、UNC 路径或网址。直接使用本地包，无需访问商店或把包放进仓库的 `packages/`。追加组以验签后的包内 `@id` 命名，与文件名无关；与默认组重名会报错。可用经典黑色包的默认帧与 `builtin` 逐像素比对。

**冷启动与卸载**：联测从仓库发行包取得各渠道预览后卸载业务插件。额外主题经本地验签和兼容性检查，在独立临时目录初装并冷启动，不加载开发目录。收到主题快照后关闭测试宿主、卸载主题并清理临时目录，再用快照和已解码的随包纹理渲染。各组复用同一份业务预览；需要 `backdrop` 时使用固定模拟纹理，不采集真实桌面。

**输出与覆盖**：每组按 `<插件 ID>-<渠道>-<呈现>.png` 输出 2 倍图。Activity 导出 `Compact` 和 `Expanded`；Alert 文件名统一以 `-Expanded.png` 结尾，实际按渠道默认打扰等级绘制：`peek` 用 Compact，`banner` 用声明的展开档位，`prominent` 强制 XL。宿主 0.4.16 导出时以 512 × 316 DIP 为模拟工作区，展开时按需增大；紧凑态的弹性宽度可能因默认 320 DIP 的 Dock 预算而收窄，实机按当前工作区排版。重跑逐张覆盖同名 PNG，不清理其他旧图。建议使用专用空目录，组目录不能是目录联接。

- 检查天气高低温读数与曲线对应、未读数和底面配对、行情方向不变、换封面保留原图。检查分段选择、编辑框、菜单和焦点。分别测无桌面帧、关闭透明效果、切换系统外观与撤销主题。
- 以[普通文字 4.5:1](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html)和[必要图形 3:1](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html)为验收目标。对比度规则基于声明的底色，任意着色器和透出的真实桌面仍需检查合成后的像素。

## 设计参考

- [UITraitCollection](https://developer.apple.com/documentation/uikit/uitraitcollection)、[动态颜色](https://developer.apple.com/documentation/uikit/uicolor/init(dynamicprovider:))、[元素色](https://developer.apple.com/documentation/uikit/ui-element-colors)和 [UIView.tintColor](https://developer.apple.com/documentation/uikit/uiview/tintcolor)：保留用途，按环境与所在子树解析。
- [UIControl.State](https://developer.apple.com/documentation/uikit/uicontrol/state-swift.struct)、[UIConfigurationColorTransformer](https://developer.apple.com/documentation/uikit/uiconfigurationcolortransformer-swift.struct)、[UIImage.RenderingMode](https://developer.apple.com/documentation/uikit/uiimage/renderingmode-swift.enum)、[UIFontMetrics](https://developer.apple.com/documentation/uikit/uifontmetrics)：区分状态、画刷、图像和文字度量。
- [UIGlassEffect](https://developer.apple.com/documentation/uikit/uiglasseffect)、[UIVisualEffectView](https://developer.apple.com/documentation/uikit/uivisualeffectview)和 [Material 3 的前景与底面配对](https://developer.android.com/develop/ui/compose/designsystems/material3#color-accessibility)：分开处理背景材质和内容层。
