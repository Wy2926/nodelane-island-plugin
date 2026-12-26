--[[
==IslandPlugin==
@id          taskbar-clear
@name        透明 · 任务栏
@description 收起时只显示文字和图标，展开和临时内容保留实色底。默认跟随任务栏明暗。
@version     0.1.0
@author      NodeLane
@api         1
@min_host    0.4.15
@icon        Pin
@tags        系统 主题 任务栏
==/IslandPlugin==

==Settings==
[appearance]
type = "select"
label = "任务栏外观"
description = "使用自定义任务栏颜色时，可按实际底色选择明暗。"
default = "system"
options = [
    { value = "system", label = "跟随系统" },
    { value = "light", label = "浅色任务栏（深色文字）" },
    { value = "dark", label = "深色任务栏（浅色文字）" },
]
==/Settings==
]]

local theme = {
    -- 宿主在任务栏空隙两端各留 8 DIP，最小宽度 80 可进 96 DIP 的空隙；宽内容仍按需伸展。
    layout = {
        idle_width = 40,
        compact_min_width = 80,
        compact_gap = 6,
        compact_padding_x = 6,
        -- 单槽容纳图标和约 14 个汉字，短内容仍按实宽排版。
        slot_max_width = 200,
    },
    palette = {
        light = {
            surface = { fill = "#F1F4F9", on_fill = "#10141B" },
            text = { secondary = "#253044", tertiary = "#39465B", disabled = "#4F5D72" },
            icon = "#172133", focus = "#0058BA",
        },
        dark = {
            surface = { fill = "#20242C", on_fill = "#F4F8FF" },
            text = { secondary = "#D5DDE9", tertiary = "#BAC5D5", disabled = "#9EACC2" },
            icon = "#EAF2FF", focus = "#89C6FF",
        },
    },
    adapt = function(ctx)
        -- 收起时实际底色来自任务栏，给系统半透明效果留出对比度余量。
        local root = ctx.surface == "surface"
        if ctx.usage == "text" then
            return { opaque = true, min_contrast = root and 7.5 or 4.5 }
        elseif ctx.usage == "icon" or ctx.usage == "series" or ctx.usage == "stroke" then
            return { opaque = true, min_contrast = root and 5 or 3 }
        end
    end,
    -- 菜单和原生编辑框随色板成对切换底色和文字。菜单另加实线边界，避免与浅色系统菜单融在一起。
    controls = { menu = { border = "#737D91", radius = 12 } },
    material = [[
        float4 material(IslandSurface s) {
            // 短提醒也会占用收起的锚点。仅让常驻槽位透明，液桥另一端的展开体保留底色。
            if (!transient && !((expanded_mask | alert_mask) & (1u << s.slot))) return 0;
            float4 panel = s.base * s.mask;
            if (theme_high_contrast || theme_reduce_transparency) return panel;
            float rim = saturate(1.5 + s.distance_dip * theme_scale);
            panel.rgb = lerp(panel.rgb, theme_light ? 0 : s.mask, 0.16 * rim);
            panel.a += s.shadow * (1 - s.mask);
            return panel;
        }
    ]],
}

local function configure(settings)
    theme.appearance = settings.appearance
    assert(island.theme.apply(theme))
end

configure(island.settings)
island.on("settings", configure)
