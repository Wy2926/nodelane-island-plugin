--[[
==IslandPlugin==
@id          liquid-glass
@name        液态玻璃
@description 深色或清透的半透明玻璃，可选随窗口舒展的流体壁纸。可调磨砂、折射和高光。
@version     0.4.0
@author      NodeLane
@api         1
@min_host    0.4.16
@icon        Brightness
@tags        系统 主题
==/IslandPlugin==

==Settings==
[mode]
type = "select"
label = "玻璃外观"
default = "dark"
options = [
    { value = "dark", label = "深色" },
    { value = "clear", label = "清透" },
]

[wallpaper]
type = "select"
style = "dropdown"
label = "壁纸"
default = "none"
options = [
    { value = "none", label = "无" },
    { value = "flow", label = "流体" },
]

[transmission]
type = "slider"
label = "背景透明度"
description = "向右调可透出更多背景。过亮时自动压暗文字和图标附近的玻璃。"
default = 75
min = 0
max = 100
step = 1
unit = "%"

[blur]
type = "slider"
label = "磨砂"
default = 50
min = 0
max = 100
step = 1
unit = "%"

[refraction]
type = "slider"
label = "折射"
default = 60
min = 0
max = 100
step = 1
unit = "%"

[highlight]
type = "slider"
label = "高光"
default = 65
min = 0
max = 100
step = 1
unit = "%"

[backdrop]
type = "toggle"
label = "桌面取样"
description = "仅在壁纸为「无」时生效。开启后取样岛后的桌面以显示磨砂和折射。截图、录屏或共享屏幕时可能看不到岛。"
default = false
==/Settings==
]]

local white, muted, focus = "#FFFFFF", "#BAC7DD", "#D4F6FF"
local hover, pressed = "#BEDDFF20", "#0811245C"
local track = { background = "#38455B" }
local theme = {
    appearance = "dark",
    -- 单槽容纳图标和约 14 个汉字，短内容仍按实宽排版。
    layout = { slot_max_width = 200 },
    palette = {
        dark = {
            surface = { fill = "#090F1E", on_fill = white },
            neutral = { fill = "#26344A", on_fill = white },
            accent = { fill = "#99D4FF", on_fill = "#081C31" },
            positive = { fill = "#68EBBE", on_fill = "#05251F" },
            warning = { fill = "#FFD087", on_fill = "#301C04" },
            destructive = { fill = "#FFB0B1", on_fill = "#380B17" },
            text = { secondary = "#ECF3FF", tertiary = "#D6E0F0", disabled = muted },
            icon = white, divider = "#DBEBFF42", focus = focus,
        },
    },
    adapt = function(ctx)
        -- 宿主按实色根底校正；玻璃透光后还需为正文和必要图形留出对比度余量。
        local glass = ctx.surface == "surface"
        if ctx.usage == "text" then
            return { opaque = true, min_contrast = glass and 11.5 or 4.5 }
        elseif ctx.usage == "icon" or ctx.usage == "series" or ctx.usage == "stroke" then
            return { opaque = true, min_contrast = glass and 8 or 3 }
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
            background = "#1D2A42", foreground = white, selected = "#234162", selected_foreground = white,
            disabled = "#10192C", disabled_foreground = muted, loading = "#19263C",
            border = "#99D4FF", hover = hover, pressed = pressed,
        },
        segmented = {
            background = "#0D1524", fill = "#386B96", radius = 14,
            foreground = "#D6E0F0", selected_foreground = white, disabled_foreground = muted,
            disabled = "#10192CD0", hover = hover, pressed = pressed,
        },
        toggle = {
            -- 按下时保留悬停层。两种亮轨道在三态下都要与玻璃和深色拨钮分开。
            background = "#93A8C6", fill = "#34D399", thumb = "#090F1E",
            hover = "#FFFFFF38", pressed = "#06132220",
        },
        -- 只指定背轨，读数沿用业务系列色。
        slider = { background = track.background, thumb = white, hover = "#FFFFFF10", pressed = "#06132220" },
        progress = track, ring = track, gauge = track, spinner = track,
        menu = {
            background = "#111B2D", foreground = white, border = "#748BA6",
            hover = "#294264", pressed = "#1E3351", radius = 14,
        },
        editor = { foreground = white, placeholder = muted, background = "#0D1626" },
        focus = { color = focus },
    },
    material = [[
        static const float3 weights = float3(0.2126, 0.7152, 0.0722);

        float4 frost(float2 pos, float radius) {
            // 未请求桌面或缺帧时没有绑定纹理，直接走半透明底色。
            uint width, height;
            theme_desktop.GetDimensions(width, height);
            float4 sum = 0;
            [branch] if (width) {
                // 黄金角等面积取样，避免高缩放下的直线在规则采样网格上出现多重残影。
                [unroll] for (int i = 0; i < 16; ++i) {
                    float a = (i + 0.5) * 2.4;
                    float2 offset = float2(cos(a), sin(a)) * sqrt((i + 0.5) / 16);
                    float2 uv = (pos + radius * offset) * theme_scale / theme_size_px;
                    sum += theme_desktop.SampleLevel(theme_sampler, uv, 0);
                }
            }
            return sum / 16;
        }

        float3 flow_wall(IslandSurface s, float bend, float blur, out float across, out float stretch) {
            // 同一液桥共用可见面积加权的中心、尺寸和弹簧速度。只用相对位移，
            // 避免画布换桶、最近槽位切换或淡出的锚点消失时重置壁纸。
            float4 frame = 0;
            float2 velocity = 0;
            float area = 0;
            [loop] for (uint i = 0; i < count; ++i) {
                Blob b = blobs[i];
                if (b.layer != blobs[s.slot].layer) continue;
                float a = b.opacity * b.half_size.x * b.half_size.y;
                frame += a * float4(s.position * theme_scale - b.center, b.half_size);
                velocity += a * theme_velocity[i].zw;
                area += a;
            }
            frame /= max(area, 1e-4) * theme_scale;
            velocity = reduced_motion ? 0 : velocity / max(area, 1e-4);
            stretch = saturate(length(velocity) / 1600);
            float2 span = max(float2(frame.z, 0.82 * frame.w + 0.12 * frame.z), 12);
            across = saturate(0.5 + 0.5 * frame.x / span.x);
            // 中心透镜缓慢放大，边沿额外沿液桥融合后的法线折射。
            float2 p = (frame.xy - s.normal * bend * (0.55 + 0.2 * stretch)) / span;
            p *= 1 - 0.12 * theme_uniforms[0].w * saturate(1 - 0.5 * dot(p, p));
            // 顺着展开和回收的方向牵引曲面；静止后只保留宿主时钟驱动的慢流。
            float2 pull = velocity / (1000 + abs(velocity));
            float t = reduced_motion ? 0 : theme_time;
            float x = p.x + 0.10 * sin(0.37 * t + 1.6 * p.y) - 0.12 * p.x * pull.x;
            float y = p.y + 0.13 * sin(0.46 * t + 2.8 * p.x) - 0.20 * pull.y;

            // 靛蓝谷底上依次叠出冰蓝、紫罗兰和暖桃色的弧面。
            // 直接展宽色带和反光模拟磨砂，避免动画中逐点采样造成闪纹。
            float soft = 0.018 + 0.13 * blur * blur;
            float gloss = theme_uniforms[1].x * (1 - 0.65 * blur);
            float arch = y + 0.38 - 2.4 * (x + 0.38) * (x + 0.38) + 0.16 * sin(0.32 * t);
            float3 color = lerp(float3(0.14, 0.30, 0.94), float3(0.018, 0.035, 0.22),
                                smoothstep(-0.25, 0.70, arch));
            float ice = x + 0.64 + 0.27 * y + 0.12 * sin(2.5 * y - 0.41 * t);
            float3 blue = lerp(float3(0.10, 0.20, 0.85), float3(0.52, 0.75, 1),
                               smoothstep(-0.48, 0, ice));
            float edge = (ice + 0.26 + 0.1 * x + 0.14 * y) / (0.08 + soft);
            blue = lerp(blue, float3(0.67, 0.87, 1), 0.42 * exp2(-edge * edge));
            color = lerp(blue, color, smoothstep(-soft, soft, ice));
            float fold = x + 0.30 * y + 0.085 * sin(3.5 * y + 0.31 * t) + 0.08 * cos(0.43 * t);
            float3 violet = lerp(float3(0.56, 0.65, 1), float3(0.38, 0.18, 0.76),
                                 smoothstep(0, 0.27, fold));
            violet = lerp(violet, float3(1, 0.42, 0.55), smoothstep(0.10, 0.65, fold));
            color = lerp(color, violet, smoothstep(-soft, soft, fold));
            float peach = x - 0.43 + 0.44 * y - 0.10 * sin(3.1 * y - 0.35 * t);
            float3 warm = lerp(float3(1, 0.73, 0.46), float3(1, 0.39, 0.18),
                               smoothstep(0, 0.42, peach));
            color = lerp(color, warm, smoothstep(-soft, soft, peach));
            float curl = y + 1.1 * x - 1.16 + 0.10 * sin(4 * x + 0.42 * t);
            color = lerp(color, float3(1, 0.75, 0.53) - saturate(curl) * float3(0.06, 0.43, 0.36),
                         smoothstep(-soft, soft, curl));
            // 暖色前景盖住后层时收住后层亮边。
            float ridge = min(min(abs(ice), abs(fold)), min(abs(max(peach, curl)), abs(curl))) / soft;
            return lerp(color, 1, 0.62 * gloss * exp2(-ridge * ridge));
        }

        float4 shade_ink(IslandSurface s, float4 glass, float rim) {
            // 未取样部分按纯白桌面估算。用 sRGB 平方近似相对亮度，暗底直接通过。
            float3 brightest = glass.rgb + (1 - glass.a);
            float energy = dot(brightest * brightest, weights);
            float gain = 1;
            [branch] if (energy > 0.02) {
                // 内圈四点落在像素交界，连续覆盖中心 3×3，避免漏掉单像素斜线。
                // 外圈八点随缩放向外过渡，保护约 1 DIP 的笔画邻域。
                float2 p = s.position * theme_scale;
                uint layer = blobs[s.slot].layer;
                float4 center = content.Load(int4(p, layer, 0));
                float scale = saturate(theme_scale - 1);
                float outer = lerp(2.1, 2.4, scale);
                float w = lerp(0.22, 0.40, scale);
                float peak = center.a;
                float2 ink = 0, wash = float2(dot(center.rgb, weights), center.a);
                [unroll] for (int y = -1; y <= 1; y += 2)
                    [unroll] for (int x = -1; x <= 1; x += 2)
                        [unroll] for (int i = 0; i < 3; ++i) {
                            float2 radius = float2(i == 1 ? outer : 0.5, i == 2 ? outer : 0.5);
                            float2 uv = (p + float2(x, y) * radius) / theme_size_px;
                            float4 tap = content.SampleLevel(theme_sampler, float3(uv, layer), 0);
                            float2 sample_ink = float2(dot(tap.rgb, weights), tap.a);
                            wash = min(wash, sample_ink);
                            peak = max(peak, tap.a);
                            ink += sample_ink * (i == 0 ? 2 : w);
                        }

                // 扣除邻域共有的预乘亮度和覆盖率，避免把整块半透明底当作笔画。
                ink = max(0, ink - 8 * (1 + w) * wash);
                float light = ink.x / max(ink.y, 0.001);
                float nearby = saturate((ink.y + center.a - wash.y) / max(1 - wash.y, 0.5));
                nearby *= smoothstep(0.14, 0.25, peak);

                // 白字允许更亮的玻璃。浅色薄底会再次叠到玻璃上，预先扣除它带来的增亮。
                float target = 0.30 + 0.125 * smoothstep(0.82, 1, light);
                float lift = (wash.x - target * wash.y) / max(1 - wash.y, 0.5);
                target -= clamp(lift, 0, 0.16) * (1 - smoothstep(0.2, 0.4, wash.y));
                float limit = lerp(0.28 + 0.72 * rim, target * target, nearby);
                // 接近上限时渐缓增亮。以黑色压暗整个底层，连同真透明部分一起衰减。
                float excess = max(0, energy - 0.75 * limit);
                gain = sqrt(1 - excess * excess / (energy * (excess + 0.25 * limit)));
            }
            return lerp(float4(0, 0, 0, 1), glass, gain);
        }

        float4 material(IslandSurface s) {
            if (theme_high_contrast || theme_reduce_transparency) return s.base * s.mask;
            float4 shade = float4(0.01, 0.02, 0.05, 1) * s.shadow * (1 - s.mask);
            [branch] if (s.mask <= 0) return shade;

            float4 settings = theme_uniforms[0];
            float clear = settings.y;
            float gleam = 0, stretch = 0;
            if (!reduced_motion) {
                float2 delta = theme_pointer - s.position;
                gleam = pointer_present ? rcp(1 + dot(delta, delta) / 4096) : 0;
            }

            // 弧面越陡，折射越强、磨砂越浅。
            float depth = max(0, -s.distance_dip);
            float bevel = saturate(1 - depth / lerp(6, 9, clear));
            float bend = settings.w * bevel * bevel * lerp(13, 36, clear);
            float diffusion = 1 - 0.75 * bevel;
            float across = s.position.x * theme_scale / theme_size_px.x;
            float4 glass;
            [branch] if (theme_uniforms[1].y > 0) {
                float3 wall = flow_wall(s, bend * (1 + 0.1 * gleam), settings.z * diffusion, across, stretch);
                // 壁纸和实色底之外留出真透明，合成后仍可透出窗口下方的颜色。
                float t = settings.x * lerp(0.62, 0.80, clear);
                float gap = settings.x * lerp(0.115, 0.19, clear);
                glass = s.base * (1 - t - gap) + t * float4(wall, 1);
            } else {
                // 液桥两端共用形变速度，不随最近槽位切换。
                uint card = firstbithigh(expanded_shape_mask | 1u);
                stretch = reduced_motion ? 0 : saturate(length(theme_velocity[card].zw) / 1600);
                bend *= 1 + 0.1 * gleam + 0.2 * stretch;
                float4 under = frost(s.position - s.normal * bend, settings.z * lerp(12, 6, clear) * diffusion);
                under.rgb += 0.08 * (s.background.rgb * under.a - under.rgb * s.background.a);
                under.rgb = clamp(lerp(dot(under.rgb, weights), under.rgb, 1.08), 0, under.a);

                // 默认取样透光 18% / 65%；缺帧或越过屏幕边界时只留有限的真透明。
                float t = settings.x * lerp(0.24, 0.867, clear);
                float gap = settings.x * lerp(0.20, 0.26, clear) * (1 - under.a);
                glass = s.base * (1 - t * under.a - gap) + t * under;
            }

            // 左上冷光、右下暖光。细外沿与内反射之间留出暗带，沿长边逐渐减弱。
            float facing = dot(s.normal, float2(-0.65, -0.76));
            float key = saturate(0.70 + facing * (0.57 - across));
            float rim = saturate(0.5 + (lerp(0.78, 0.87, clear) - depth) * theme_scale);
            float specular = 0.08 + key * (0.20 + 0.95 * pow(abs(facing), 6) + 0.2 * saturate(facing));
            float band = (depth - 2.3) / 0.85;
            float inner = exp2(-band * band) * clear * (0.055 + 0.34 * specular);
            float shine = rim * specular + inner
                        + bevel * bevel * (0.12 * saturate(facing) + 0.16 * gleam + 0.09 * stretch);
            float3 light = lerp(float3(1, 0.91, 0.83), float3(0.83, 0.93, 1), 0.5 + 0.5 * facing);
            glass.rgb *= 1 - bevel * (1 - rim) * (0.12 + 0.17 * clear - 0.05 * facing);
            glass = lerp(glass, float4(light, 1), saturate(shine * theme_uniforms[1].x * lerp(0.97, 1.17, clear)));
            return shade + s.mask * shade_ink(s, glass, rim);
        }
    ]],
}

local function configure(settings)
    local clear = settings.mode == "clear"
    local flow = settings.wallpaper == "flow"
    -- 壁纸仅覆盖实际取样状态，切回「无」后沿用用户的开关偏好。
    local backdrop = not flow and settings.backdrop
    theme.uniforms = {
        { settings.transmission / 100, clear and 1 or 0, settings.blur / 100, settings.refraction / 100 },
        { settings.highlight / 100, flow and 1 or 0, 0, 0 },
    }
    -- 调参保留动效时钟；切换程序或看门狗撤销候选后重新提交完整主题。
    if theme.animated ~= flow or theme.backdrop ~= backdrop or not island.theme.update(theme.uniforms) then
        theme.animated, theme.backdrop = flow, backdrop
        assert(island.theme.apply(theme))
    end
end

configure(island.settings)
island.on("settings", configure)
