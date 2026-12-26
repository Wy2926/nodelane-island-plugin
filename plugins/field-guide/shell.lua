return [[
float3 rgb(uint c) {
    return float3(c >> 16, (c >> 8) & 255, c & 255) / 255;
}

float3 sensor(uint bit) {
    if (dragging_mask & bit) return rgb(0xB797FF);
    if (pressed_mask & bit) return rgb(0xFF7852);
    if (alert_mask & bit) return rgb(0xFFCF32);
    if (hovered_mask & bit) return rgb(0x42FFDC);
    return rgb(0x08C9FF);
}

// 镜片按整格分色，铬圈迎光面与玻璃反光点错开。
float3 lens(float2 p, float3 light) {
    float r = dot(p, p);
    if (r > 42) return rgb(0x40152D);
    if (r > 30) return p.x + p.y < 1 ? rgb(0xFFFFEF) : rgb(0x91ADC1);
    if (r > 22) return rgb(0x112447);
    if (all(abs(p + 2) <= 1) && p.x + p.y != -6) return 1;
    float d = dot(p + 1.5, p + 1.5);
    if (d < 9) return lerp(light, 1, 0.46);
    if (d < 19) return light;
    return lerp(light, rgb(0x122882), d < 30 ? 0.36 : 0.72);
}

float3 fascia(float3 red, float2 p, float w, uint bit) {
    float2 px = floor(p);
    float2 q = px - float2(20, 8);
    if (dot(q, q) <= 56) red = lens(q, sensor(bit));
    if (px.x >= 31 && px.x < 58) {
        float i = floor((px.x - 31) / 9);
        q = px - float2(35 + i * 9, 7);
        float r = dot(q, q);
        if (r <= 10) {
            float3 lamp = i == 0 ? rgb(0xFF6779) : i == 1 ? rgb(0xFFE447) : rgb(0x65FA8C);
            red = r > 5 ? rgb(0x54162C) : lamp * (q.y > 0 ? 0.72 : 1);
            if (all(q == -1)) red = 1;
        }
    }

    // 折缝绕开灯组和贴花；图集两半均按屏幕方向取整采样。
    float room = smoothstep(116, 156, w);
    float right = w - p.x;
    if (p.x >= 30 && right > 53) {
        float y = px.y - 12 + floor(clamp(min(px.x - 61, floor(right) - 64) * 0.5, 0, 6));
        float3 seam = y == 0 ? rgb(0x931231) : y == 1 ? rgb(0xFF6658) : red;
        red = lerp(red, seam, room);
    }
    [branch] if (right <= 44 && right > 12) {
        int2 texel = floor(float2(44 - right, p.y) * 1.5);
        float4 sticker = theme_texture0.Load(int3(texel, 0));
        red += room * (sticker.rgb - red * sticker.a);
    }
    return red;
}

float4 material(IslandSurface s) {
    uint bit = 1u << s.slot;
    bool expanded = (expanded_shape_mask & bit) != 0;
    // 编辑时完整保留展开体的焦点线和分隔线，预乘背景的颜色与透明度一起缩放。
    float4 bg = s.background * (editing && expanded ? 1 : theme_high_contrast ? 0 : 0.075);
    if (theme_high_contrast) return (bg + s.base * (1 - bg.a)) * s.mask;
    float4 shade = float4(0, 0, 0, s.shadow * (1 - s.mask));
    [branch] if (s.mask <= 0) return shade;

    float d = -s.distance_dip;
    float2 p = s.uv * s.size, tail = s.size - p;
    float2 m = min(p, tail);
    // 单根临时岛可以没有内边距；侧边读数即使展开也沿用紧凑轮廓。
    float room = (!transient && expanded)
        ? smoothstep(46, 84, s.size.y) * smoothstep(52, 110, s.size.x) : 0;
    // 靠近同一液桥的另一端时收窄到共用的薄边，换槽处只剩融合距离场。
    float open = room;
    [branch] if (open > 0 && links && min(m.x, m.y) < 23) {
        Blob b = blobs[s.slot];
        [loop] for (uint i = 0; i < count; ++i) {
            Blob other = blobs[i];
            if (i == s.slot || b.layer != other.layer) continue;
            float2 gap = abs(b.center - other.center) - b.half_size - other.half_size;
            float2 v = abs(s.position * theme_scale - other.center) - other.half_size;
            open *= max(smoothstep(10, 14, max(gap.x, gap.y) / theme_scale),
                        smoothstep(17, 37, max(v.x, v.y) / theme_scale));
        }
    }

    // 自动页码距右缘 7–11 DIP，最长时从 y=16 开始。右上角抬两格，缩短右侧切角。
    float lift = clamp(13 - tail.x, 0, 2);
    // 左、下各给编辑焦点框留出 2 DIP 液晶底。
    float2 inset = float2(min(p.x - 10, tail.x - 5.5), min(p.y - 17 + lift, tail.y - 8));
    float panel = min(min(inset.x, inset.y), (inset.x + inset.y - 4 + 1.5 * lift) * 0.7071);
    float screen = lerp(d - (transient ? 2.5 : 4), panel, open);
    float3 lcd = rgb(0xE5FBE6);
    // 宽高快速变化时，机壳和贴花一起淡到液晶底。忽略平移、回弹尾速和降低动态模式。
    float fade = expanded && !transient && !reduced_motion
        ? smoothstep(80, 320, length(theme_velocity[s.slot].zw)) : 0;
    // 格纹避开页码列。
    float2 cell = floor(s.position);
    float check = frac((cell.x + cell.y) * 0.5);
    lcd *= 1 - (1 - fade) * (1 - smoothstep(0, 3, screen)) * smoothstep(11, 15, tail.x) * (0.045 + 0.055 * check);
    lcd = bg.rgb + lcd * (1 - bg.a);
    [branch] if (screen >= 0.5 || fade >= 1) return shade + float4(lcd, 1) * s.mask;

    bool lit = s.normal.x + s.normal.y < 0;
    float3 red = rgb(0xEB1C3D);
    float3 bevel = lit ? rgb(0xFF735F) : rgb(0xA10E33);
    red = lerp(bevel, red, saturate(0.5 + (d - 1.25 - open * (lit ? 0.75 : 1.75)) * theme_scale));
    red = lerp(rgb(0x67112D), red, saturate(0.5 + (d - 0.75) * theme_scale));

    float2 px = floor(p);
    float right = floor(tail.x), bottom = floor(tail.y);
    [branch] if (open > 0.7 && p.y >= 0 && p.y < 16) {
        red = lerp(red, fascia(red, p, s.size.x, bit), smoothstep(0.7, 1, open));
    } else if (!transient && room < 0.2 && abs(d - p.y) < 0.5 && px.y >= 1 && px.y < 3) {
        // 紧凑和竖排只留微型灯带。
        float k = smoothstep(20, 42, s.size.x) * (1 - room * 5);
        if (px.x >= 9 && px.x < 16)
            red = lerp(red, px.x < 11 && px.y == 1 ? 1 : sensor(bit), k);
        if (px.x >= 18 && px.x < 20)
            red = lerp(red, rgb(0xFFE447), k);
        if (px.x >= 22 && px.x < 24)
            red = lerp(red, rgb(0x65FA8C), k);
    }
    if (open > 0.7 && bottom >= 2 && bottom < 6 && right >= 18 && right < 48) {
        float slit = frac((right + floor(bottom * 0.5)) / 5);
        float3 vent = slit < 0.4 ? rgb(0x66122B) : slit < 0.6 ? rgb(0xFF625B) : red;
        red = lerp(red, vent, smoothstep(0.7, 1, open));
    }
    float3 bezel = rgb(0x101528);
    if (!lit && screen < -1 && screen >= -2) bezel = rgb(0x38435A);
    // 上沿保留整幅 16 DIP 贴花，底边内沿收至两格，避开扬声器。
    float rim = 1 + open * clamp(min(p.y - 16, tail.x - 3.5), 0, 1 + saturate(tail.y - 8));
    float3 shell = lerp(red, bezel, saturate(0.5 + (screen + rim) * theme_scale));
    float3 face = lerp(shell, lcd, saturate(0.5 + screen * theme_scale));
    return shade + float4(lerp(face, lcd, fade), 1) * s.mask;
}
]]
