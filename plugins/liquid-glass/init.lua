--[[
==IslandPlugin==
@id          liquid-glass
@name        清透 · 液态玻璃
@description 明亮的玻璃胶囊，边缘随指针和展开动效折射桌面，深色文字保持清晰。
@version     0.2.1
@author      NodeLane
@api         1
@min_host    0.4.15
@icon        Brightness
@tags        系统 主题
==/IslandPlugin==

==Settings==
[transmission]
type = "slider"
label = "背景透光度"
description = "向右调可看清更多背景。深色桌面会自动提亮，文字不随滑块变淡。"
default = 52
min = 0
max = 60
step = 1
unit = "%"

[backdrop]
type = "toggle"
label = "桌面折射"
description = "取样岛后的窗口，轻柔模糊并折射边缘。截图、录屏或共享屏幕时可能看不到岛，关闭后改用普通半透明玻璃。"
default = true
==/Settings==
]]

local ink, muted, blue = "#10141C", "#3F4C60", "#00499F"
local theme = {
    appearance = "light",
    -- 单槽容纳图标和约 14 个汉字，短内容仍按实宽排版。
    layout = { slot_max_width = 200 },
    palette = {
        light = {
            surface = { fill = "#F6F9FF", on_fill = ink },
            neutral = { fill = "#E2EBF7", on_fill = ink },
            accent = { fill = blue, on_fill = "#FFFFFF" },
            positive = { fill = "#005D38", on_fill = "#FFFFFF" },
            warning = { fill = "#783700", on_fill = "#FFFFFF" },
            destructive = { fill = "#A1192A", on_fill = "#FFFFFF" },
            text = { secondary = "#1F2B3A", tertiary = "#303E51", disabled = muted },
            icon = "#17273B", divider = "#142A4633", focus = blue,
        },
    },
    adapt = function(ctx)
        -- 宿主以实色底计算对比度。玻璃还要为最大透光量和内沿阴影留余量，局部实色底不用。
        local glass = ctx.surface == "surface"
        if ctx.usage == "text" then
            return { opaque = true, min_contrast = glass and 10.2 or 4.5 }
        elseif ctx.usage == "icon" or ctx.usage == "series" or ctx.usage == "stroke" then
            return { opaque = true, min_contrast = glass and 7 or 3 }
        end
    end,
    pointer = true,
    expanded_radius = 32, expanded_exponent = 2.6,
    press_scale = 0.96,
    springs = {
        morph_expand = { response = 0.42, damping = 0.85 },
        morph_collapse = { response = 0.30, damping = 0.94 },
    },
    controls = {
        button = {
            background = "#FFFFFF60", selected = "#DEEDFF", selected_foreground = "#003A84",
            disabled_foreground = muted, border = blue, hover = "#FFFFFF55", pressed = "#11264118",
        },
        segmented = {
            foreground = ink, selected_foreground = blue, disabled_foreground = muted,
            background = "#142A461A", fill = "#FCFDFF", radius = 14,
        },
        toggle = {
            -- 实色轨道隔开白色拨钮和玻璃底，按下层叠在悬停高光上。
            background = "#334256", fill = "#005332", thumb = "#FFFFFF",
            hover = "#FFFFFF14", pressed = "#06132270",
        },
        slider = { background = "#142A4630", thumb = "#FCFDFF" },
        progress = { background = "#142A4624" },
        menu = {
            background = "#F5F8FC", foreground = ink, border = "#17263A20",
            hover = "#DFEBFB", pressed = "#CFDFF5", radius = 14,
        },
        editor = { foreground = ink, placeholder = muted, background = "#F9FBFF" },
        focus = { color = blue },
    },
    material = [[
        float4 material(IslandSurface s) {
            if (theme_high_contrast || theme_reduce_transparency) return s.base * s.mask;
            float4 shade = float4(0, 0, 0, s.shadow * (1 - s.mask) * 0.65);
            [branch] if (s.mask <= 0) return shade;

            // 整个液桥共用一个形变速度，避免最近槽位变化时折射断开。
            float gleam = 0, stretch = 0;
            if (!reduced_motion) {
                float2 delta = theme_pointer - s.position;
                gleam = pointer_present ? rcp(1 + dot(delta, delta) / 4096) : 0;
                uint card = firstbithigh(expanded_mask | 1u);
                stretch = saturate(length(theme_velocity[card].zw) / 1600);
            }
            float bevel = 1 - smoothstep(0, 9, -s.distance_dip);
            float bend = bevel * bevel * (9 + 3 * gleam + 4 * stretch);
            float4 under = desktop_blur(s.position - s.normal * bend, 1.8 - 1.2 * bevel);
            under = under * (1 - 0.18 * s.background.a) + 0.18 * s.background;

            // 预乘底图只混合一次。无桌面帧时透明黑自然退为低透光，黑底下也保留亮度。
            float3 weights = float3(0.2126, 0.7152, 0.0722);
            under.rgb = clamp(lerp(dot(under.rgb, weights), under.rgb, 1.18), 0, under.a);
            float t = theme_uniforms[0].x * (0.32 + 0.68 * dot(under.rgb, weights));
            float4 glass = lerp(s.base, under, t);

            // 外缘反射两侧光源，向内先压暗再过渡到平面，正文由宿主在材质之上绘制。
            float facing = dot(s.normal, float2(-0.6, -0.8));
            float rim = saturate(0.5 + (s.distance_dip + 1) * theme_scale);
            float shine = rim * (0.36 + 0.55 * facing * facing)
                        + bevel * (0.18 * saturate(facing) + 0.25 * gleam + 0.15 * stretch);
            glass.rgb *= 1 - bevel * (1 - rim) * (0.08 - 0.04 * facing);
            return shade + s.mask * lerp(glass, float4(1, 1, 1, 1), saturate(shine));
        }
    ]],
}

local function configure(settings)
    theme.uniforms = {{settings.transmission / 100, 0, 0, 0}}
    -- 桌面取样开关需要重新提交主题，拖动滑块只更新参数。
    if theme.backdrop ~= settings.backdrop then
        theme.backdrop = settings.backdrop
        assert(island.theme.apply(theme))
    else
        assert(island.theme.update(theme.uniforms))
    end
end

configure(island.settings)
island.on("settings", configure)
