--[[
==IslandPlugin==
@id          classic-black
@name        经典黑色
@description 保留内置主题的外观和动效，只调节黑色背景的透明度。
@version     0.1.0
@author      NodeLane
@api         1
@min_host    0.4.15
@icon        Brightness
@tags        系统 主题
==/IslandPlugin==

==Settings==
[transparency]
type = "slider"
label = "背景透明度"
description = "背景完全透明时，空闲岛仍可点击。系统开启高对比度或降低透明度时保留内置背景。"
default = 0
min = 0
max = 100
step = 1
unit = "%"
==/Settings==
]]

local function configure(settings)
    if settings.transparency == 0 then
        -- 空快照保留主题候选，让宿主继续跳过被遮挡的动画帧。
        assert(island.theme.apply({}))
        return
    end

    local rows = { { settings.transparency / 100, 0, 0, 0 } }
    -- 首次加载、从零档切回或候选被撤销时，需重新提交着色器。
    if island.theme.update(rows) then return end
    assert(island.theme.apply {
        uniforms = rows,
        composite = [[
        float4 foreground(float2 p) {
            float4 result = 0;
            [loop] for (uint group = 0; group < groups; ++group) {
                float4 ink = content.Load(int4(p, group, 0));
                [branch] if (ink.a == 0) continue;

                // 每组是一个连通面。多轮廓时按宿主的折叠顺序把液桥结果写回下一端。
                float3 field = 0, distances[8];
                [loop] for (uint i = 0; i < count; ++i) {
                    Blob b = blobs[i];
                    if (b.layer != group) continue;
                    field = contour(p - b.center, b, i == flat_slot ? flat_edge : 0, i);
                    distances[i] = field;
                }
                [loop] for (uint j = 0; j < links; ++j) {
                    Coupling e = edges[j];
                    if (e.layer != group) continue;
                    float3 a = distances[e.a], b = distances[e.b];
                    float h = e.k <= 1e-4 ? step(a.x, b.x) : saturate(0.5 + 0.5 * (b.x - a.x) / e.k);
                    field = bridge(a, b, e.k, h);
                    distances[e.b] = field;
                }
                // 预乘正文已含动效透明度，只按原轮廓裁切，再按层序叠放。
                ink *= coverage(distance_px(field));
                result = ink + result * (1 - ink.a);
            }
            return result;
        }

        float4 composite(float4 p : SV_Position) : SV_Target {
            float t = theme_uniforms[0].x;
            if (theme_high_contrast || theme_reduce_transparency || raster_pass != 0) t = 0;
            // 无色板时宿主会在材质上叠加装饰，插值整份内置结果才能连同描边和投影一起淡出。
            float4 original = 0;
            [branch] if (t < 1) original = pixel(p);
            [branch] if (t == 0) return original;
            return lerp(original, foreground(p.xy), t);
        }
        ]],
    })
end

configure(island.settings)
island.on("settings", configure)
