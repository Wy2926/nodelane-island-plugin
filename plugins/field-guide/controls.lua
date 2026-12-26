local ui = island.ui
local ink, muted, shadow = "#10222B", "#374952", "#342B56"
local white, ivory, lemon, lime = "#FFFFFF", "#FFF6DA", "#FFF59D", "#CBFFA5"
local coral, teal = "#CC4920", "#008474"

-- 键帽共用 64 × 36 的两格切角。整片填充，半透明反馈不会在转角重复叠色。
local function plate(g, x, top, bottom, color)
    local r = 64 - x
    g:fill({
        {x+2, top}, {r-2, top}, {r-2, top+2}, {r, top+2},
        {r, bottom-2}, {r-2, bottom-2}, {r-2, bottom}, {x+2, bottom},
        {x+2, bottom-2}, {x, bottom-2}, {x, top+2}, {x+2, top+2},
    }, { color = color })
end

local function keycap(face, lip)
    return ui.canvas(64, 36, function(g)
        -- 焦点紧贴外沿，硬阴影退入亮边，底部多留两格行程。
        plate(g, 3, 2, 34, shadow)
        plate(g, 4, 3, 32, lip)
        plate(g, 4, 3, 29, white)
        plate(g, 5, 5, 29, face)
        g:rect(7, 5, 11, 1, { color = white })
    end)
end

local selected = ui.canvas(64, 36, function(g)
    -- 白色内沿隔开选中描边与下沉的绿键面。
    g:rect(0, 0, 64, 36, { color = white })
    plate(g, 6, 4, 32, "#62C99D")
    plate(g, 7, 6, 32, "#E6FFD9")
    plate(g, 7, 6, 30, lime)
end)

-- plain 可含多行文字，只给整片键面着色。按下时青色叠在悬停的黄色上。
local function feedback(color)
    return ui.canvas(64, 36, function(g)
        plate(g, 6, 4, 32, color)
    end)
end
local hover, pressed = feedback("#FFF62B60"), feedback("#88FFFF78")

local function well(base, shade)
    return ui.canvas(44, 26, function(g)
        g:rect(0, 0, 44, 26, { color = shade })
        g:rect(1, 2, 43, 24, { color = base })
    end)
end

-- 对 #FBFFF8 和黑色都须达到 4.5:1。轨道与缓冲的相对亮度分别为 0.1774、0.1771。
local track, done = "#697590", "#000000"
local function ticks(start)
    return ui.canvas(100, 6, function(g)
        for x = start, 99, 10 do
            g:rect(x - 0.5, 2, 1, 2, { color = white })
        end
    end)
end

-- 环可多层叠放，只加半透明背轨，保留宿主的系列色、笔宽和中心空间。
local dial = { background = "#28395C1A", round = false }

return {
    button = {
        -- 2× 实测直角选中描边会在四角混入白底，改用 1 DIP 小圆角。
        -- 常态沿用色板前景，退场中撤销主题时文字仍能随底色切换。
        radius = 1, selected_foreground = ink, disabled_foreground = muted,
        background = keycap(ivory, "#DEBC90"), hover = hover, pressed = pressed,
        selected = selected, border = teal, border_width = 1,
        disabled = ui.canvas(64, 36, function(g)
            plate(g, 3, 2, 34, "#B9C6CE")
            plate(g, 4, 3, 33, "#E7EAF0")
        end),
        loading = keycap(lemon, "#FFA653"),
        -- 整框边线由宿主画在图片之上，选中时也只留一条。
        bounds = {
            background = ivory, selected = lime, hover = "#FFEF5740", pressed = "#7BFFE13C",
            border_width = 0, edge = coral,
        },
    },
    segmented = {
        radius = 2, foreground = ink, selected_foreground = ink, disabled_foreground = muted,
        background = well("#DDEDE6", "#96AEB5"), fill = keycap(lime, "#65D8A8"),
        hover = hover, pressed = pressed, disabled = "#E7EAF09A",
    },
    toggle = {
        radius = 3, thumb_radius = 2,
        background = well("#3B395E", "#221E40"), fill = well("#00554F", "#003339"),
        hover = "#FFFFFF14", pressed = "#100D3970",
        thumb = ui.canvas(20, 20, function(g)
            g:rect(0, 0, 20, 20, { color = "#CBD4EB" })
            g:rect(0, 0, 19, 18, { color = white })
            for x = 6, 12, 3 do
                g:rect(x, 5, 1, 9, { color = "#CBD4EB" })
            end
        end),
    },
    progress = { radius = 0, background = track, fill = done, buffer = coral },
    slider = {
        radius = 0, background = track, fill = done, thumb_radius = 1,
        -- 悬停显示主刻度，拖动补半格；不整条染色，避免压低读数对比。
        hover = ticks(10), pressed = ticks(5),
        thumb = ui.canvas(14, 14, function(g)
            g:rect(0, 0, 14, 14, { color = shadow })
            g:rect(1, 1, 12, 11, { color = white })
            g:rect(6, 2, 2, 9, { color = coral })
        end),
    },
    ring = dial, gauge = dial, spinner = dial,
    menu = {
        radius = 2, background = ivory, foreground = ink, border = shadow, border_width = 1,
        hover = lemon, pressed = "#FFD3B3",
    },
    editor = { background = "#FAFFF4", foreground = ink, placeholder = muted },
    focus = { color = "#000000", offset = 0, width = 1 },
}
