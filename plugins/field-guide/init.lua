--[[
==IslandPlugin==
@id          field-guide
@name        赤壳 · 像素图鉴
@description 赤红掌机外壳里嵌着浅绿液晶屏，配上像素小兽、徽章和等宽数字。
@version     0.1.2
@author      NodeLane
@api         1
@min_host    0.4.16
@icon        HeartFill
@tags        系统 主题
==/IslandPlugin==
]]

local lcd, ink, blue = "#FBFFF8", "#10222B", "#004085"
assert(island.theme.apply {
    appearance = "light",
    palette = {
        light = {
            surface = { fill = lcd, on_fill = ink },
            neutral = { fill = "#E2F2E6", on_fill = ink },
            accent = { fill = blue, on_fill = lcd },
            positive = { fill = "#00534D", on_fill = lcd },
            warning = { fill = "#773800", on_fill = lcd },
            -- 危险色用深酒红，在浅色底面上保持高对比度。
            destructive = { fill = "#380014", on_fill = lcd },
            text = { secondary = "#193B42", tertiary = "#2C4848", disabled = "#375051" },
            -- 分隔色也用于图表底槽，半透明浅底能衬出活动细线和分段。
            icon = "#556967", divider = "#36545D28", focus = blue,
        },
    },
    adapt = function(ctx)
        -- 根底面给液晶纹理和控件叠层留余量；填充和装饰保留原有透明度。
        if ctx.usage == "text" then
            return { opaque = true, min_contrast = ctx.surface == "surface" and 9 or 7.2 }
        elseif ctx.usage == "series" then
            return { opaque = true, min_contrast = 7.5, saturation = 1.1 }
        elseif ctx.usage == "icon" then
            return { opaque = true, min_contrast = ctx.surface == "surface" and 5.35 or 5.8 }
        elseif ctx.usage == "stroke" then
            return { opaque = true, min_contrast = 5.8 }
        end
    end,
    typography = {
        metric = { font = "Consolas", font_size = 12, line_height = 16, font_weight = 700 },
        kpi = { font = "Consolas", font_weight = 700, tracking = 0 },
        title = { font_weight = 700 },
    },
    radius = 4, exponent = 1,
    expanded_radius = 8, expanded_exponent = 1,
    -- 单元间的 1 DIP 线可能分摊到两列，用墨色；图表仍用色板分隔色。
    divider = ink,
    hover_scale = 1, press_scale = 0.96,
    layout = {
        compact_height = 46, compact_min_width = 80,
        compact_padding_x = 10, compact_padding_y = 5, compact_gap = 8,
        slot_max_width = 200,
        -- 80 DIP 内两个单元可各留 31 DIP 净宽；225% 时两位数字约宽 30、行高 36。
        segment_inset = 4, segment_gap = 2, segment_min_width = 26,
        segment_padding_x = 2, segment_padding_y = 1,
        minimal_width = 24, minimal_height = 24, minimal_padding_x = 1, minimal_padding_y = 1,
        vertical_padding_x = 1,
        -- 机壳上沿高 17 DIP，扩充外框以保留各档原有的正文空间。
        s = { width = 384, height = 92, padding_x = 20, padding_y = 20 },
        m = { width = 384, height = 148, padding_x = 20, padding_y = 20 },
        l = { width = 384, height = 208, padding_x = 20, padding_y = 20 },
        xl = { width = 480, height = 260, padding_x = 24, padding_y = 20 },
    },
    controls = require "controls",
    -- 普通和高对比度模式下，编辑时均使用整层背景。
    material = require "shell",
    textures = { "field-guide.store/specimens.png" },
})
