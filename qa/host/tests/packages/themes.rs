use super::*;
use island_core::{
    activity::{InterruptionLevel, Presentation},
    prefs::PreviewResponse,
    theme::Theme,
    view::{CanvasOp, Color, DecodedImage, Rect, Size, TextStyle, View},
};
use island_win::{
    Pixels,
    preferences::{Apartment, PreviewRenderer, unpremultiply},
};
use std::{
    error::Error,
    path::{Component, Prefix},
    sync::Arc,
};

fn load(id: &str, settings: &str) -> Result<Arc<Theme>, Box<dyn Error>> {
    let tmp = temp::TempDir::in_temp("Island theme")?;
    let dir = tmp.dir.join("plugins");
    fs::create_dir(&dir)?;
    fs::copy(
        format!("../../plugins/{id}/init.lua"),
        dir.join(format!("{id}.lua")),
    )?;
    let mut paths = isolated_paths(&tmp.dir);
    paths.development = Some(dir);
    if !settings.is_empty() {
        fs::create_dir(&paths.config_dir)?;
        fs::write(
            paths.config_dir.join("config.toml"),
            format!("[plugins.{id}.settings]\n{settings}"),
        )?;
    }
    snapshot(paths, id)
}

// 导图与像素联测共用真实冷启动配置，默认档不覆盖插件的设置。
fn glass_themes(settings: &str) -> Result<[Arc<Theme>; 2], Box<dyn Error>> {
    Ok([
        load("liquid-glass", settings)?,
        load("liquid-glass", &format!("mode='clear'\n{settings}"))?,
    ])
}

fn load_package(path: &Path) -> Result<(String, Arc<Theme>), Box<dyn Error>> {
    // 只接受本地盘绝对路径，排除 UNC 和设备路径；扩展名和包大小由宿主检查。
    if !path.is_absolute()
        || !matches!(path.components().next(), Some(Component::Prefix(p))
            if matches!(p.kind(), Prefix::Disk(_) | Prefix::VerbatimDisk(_)))
    {
        return Err("ISLAND_EXPORT_THEME_PACKAGE 须为本地 .island 文件的绝对路径".into());
    }
    let bytes = package::read_file(path).map_err(|e| format!("{}：{e}", path.display()))?;
    let verified = package::verify_package(&bytes)?;
    // 验签同时校验发布 ID 可用作单个 Windows 目录名，不能用可任意改名的包文件名。
    let id = &verified.release.id;
    let tmp = temp::TempDir::in_temp("Island theme package")?;
    let paths = isolated_paths(&tmp.dir);
    let root = paths.packages_dir();
    let mut config = format!("theme = 'plugin:{id}'\n[notification_sources]\n");
    install(&root, &bytes, &verified, &mut config, |_| Ok(()))?;
    fs::create_dir(&paths.config_dir)?;
    fs::write(paths.config_dir.join("config.toml"), config)?;
    // 不配置开发目录。插件从受管包读取 .store，卸载并删除临时目录后只保留已解码的快照。
    let theme = snapshot(paths, id);
    assert!(managed::uninstall(&root, id)?, "未找到待卸载主题：{id}");
    Ok((verified.release.id, theme?))
}

fn snapshot(paths: RuntimePaths, id: &str) -> Result<Arc<Theme>, Box<dyn Error>> {
    let (tx, rx) = mpsc::channel();
    // SAFETY: 只运行仓库主题或调用者显式信任的本地包；验签本身不授予信任。不开启桌面取样。
    let host = unsafe {
        Supervisor::start(paths, PluginRouter::default(), move |input| match input {
            Input::Theme(Some(t)) => tx.send(t).is_ok(),
            _ => true,
        })
    }?;
    // 即使没有收到主题也要等待线程退出，避免清理目录时 VM 仍占用文件。
    let theme = rx.recv_timeout(Duration::from_secs(8));
    let view = host.diagnostics();
    host.shutdown()?;
    let Some(plugin) = view.plugin(id) else {
        return Err(format!(
            "未加载主题 {id}：{:?} {:?}",
            view.config_error, view.rejected
        )
        .into());
    };
    if plugin.health != PluginHealth::Running {
        return Err(format!("主题 {id} 状态异常：{:?}", plugin.health).into());
    }
    theme.map_err(|e| format!("未收到主题 {id} 的快照：{e}").into())
}

fn backdrop() -> Arc<DecodedImage> {
    // 斜向色带同时包含明暗两端，固定输入可重复检查边缘折射，不回读用户桌面。
    let mut bgra = Vec::new();
    for y in 0..128 {
        for x in 0..256 {
            let v = ((x + y / 2) % 256) as u8;
            bgra.extend([v.saturating_add(48), v, v.saturating_sub(24), 255]);
        }
    }
    Arc::new(DecodedImage {
        natural: (256, 128),
        width: 256,
        height: 128,
        source_hash: 1,
        opaque: true,
        bgra: bgra.into(),
    })
}

#[test]
fn signed_theme_keeps_its_store_texture_after_unload() -> Result<(), Box<dyn Error>> {
    let tmp = temp::TempDir::in_temp("Island theme texture")?;
    // 宿主的崩溃过滤器由进程独占，不能和其他主题测试同时启动。
    if !appdata::isolated(&tmp.dir)? {
        return Ok(());
    }
    let src = tmp.dir.join("input");
    let store = src.join("probe.store");
    fs::create_dir_all(&store)?;
    fs::write(
        src.join("init.lua"),
        r#"--[[
==IslandPlugin==
@id probe
@name 纹理探针
@version 1.0.0
@api 1
==/IslandPlugin==
]]
assert(island.theme.apply {
    textures = {'probe.store/pixel.png'},
    material = 'float4 material(IslandSurface s) { return theme_texture0.Load(int3(0,0,0)); }'
})"#,
    )?;
    image::RgbaImage::from_pixel(1, 1, image::Rgba([1, 2, 3, 255]))
        .save(store.join("pixel.png"))?;
    let path = tmp.dir.join("renamed.island");
    fs::write(&path, package::pack(&src, &[0; 32], |_| unreachable!())?)?;
    fs::remove_dir_all(src)?;
    let (id, theme) = load_package(&path)?;
    assert_eq!(id, "probe");
    assert_eq!(&*theme.textures[0].bgra, &[3, 2, 1, 255]);
    // 宿主创建设备资源失败时可能回退到内置合成，须从实际帧中读回随包纹理的颜色。
    let _apartment = Apartment::init()?;
    let response = PreviewResponse {
        views: Default::default(),
        accent: None,
    };
    let mut renderer = PreviewRenderer::with_theme(theme, None)?;
    let frame = renderer.pixels(&response, Presentation::Compact, None, 2., f32::MAX)?;
    assert!(frame.bgra.as_chunks::<4>().0.contains(&[3, 2, 1, 255]));
    Ok(())
}

#[test]
fn transparent_anchor_keeps_ink_and_glass_can_refract_without_fading_text()
-> Result<(), Box<dyn Error>> {
    let _apartment = Apartment::init()?;
    let mut response = PreviewResponse {
        views: Default::default(),
        accent: None,
    };
    response.views.background = Some(View::canvas(
        1.,
        1.,
        [CanvasOp::Rect {
            rect: Rect::new(0., 0., 1., 1.),
            corner: 0.,
            color: Color::rgb(0xAA0011).into(),
        }],
    ));
    let mut clear = load("taskbar-clear", "")?;
    for light in [false, true] {
        Arc::make_mut(&mut clear).system_light = light;
        let mut renderer = PreviewRenderer::with_theme(clear.clone(), None)?;
        response.views.compact_leading = None;
        let empty = renderer.pixels(&response, Presentation::Compact, None, 2., f32::MAX)?;
        assert!(
            empty.bgra.iter().all(|&v| v == 0),
            "常驻态残留底图、描边或阴影"
        );
        response.views.compact_leading = Some(View::text("22:38", TextStyle::Metric));
        let ink = renderer.pixels(&response, Presentation::Compact, None, 2., f32::MAX)?;
        assert!(
            ink.bgra
                .as_chunks::<4>()
                .0
                .iter()
                .any(|p| p[3] == 255 && (p[1] < 128) == light)
        );
        // 同一份 Compact 内容作为短提醒出现时，需要能独立阅读的底面。
        let peek = renderer.pixels(
            &response,
            Presentation::Compact,
            Some(InterruptionLevel::Peek),
            2.,
            f32::MAX,
        )?;
        let expanded = renderer.pixels(&response, Presentation::Expanded, None, 2., f32::MAX)?;
        // 任务栏主题可收窄胶囊。按含阴影留白的画幅检查实色底面，不能把文字或装饰算作底面。
        let Color { r, g, b, .. } = clear.base();
        for panel in [peek, expanded] {
            let pixels = panel.bgra.as_chunks::<4>().0;
            assert!(pixels.iter().filter(|&&p| p == [b, g, r, 255]).count() > pixels.len() / 4);
        }
    }
    // 原图和默认正文分居两个槽位。用实色底上的不透明像素定位前景，避免把边缘高光当成白字。
    let original = [31, 69, 237, 255];
    response.views.compact_trailing = Some(View::image(
        Arc::new(DecodedImage {
            natural: (1, 1),
            width: 1,
            height: 1,
            source_hash: 2,
            opaque: true,
            bgra: Box::new(original),
        }),
        Some(Size::new(16., 16.)),
        Some(0.),
    ));
    let [dark, clear] = glass_themes("backdrop=true")?;
    let render = |theme, desktop| {
        PreviewRenderer::with_theme(theme, desktop)?.pixels(
            &response,
            Presentation::Compact,
            None,
            2.,
            f32::MAX,
        )
    };
    let mut solid = dark.clone();
    Arc::make_mut(&mut solid).reduce_transparency = true;
    let reference = render(solid, None)?;
    let pixels = reference.bgra.as_chunks::<4>().0;
    let Color { r, g, b, .. } = dark.base();
    let base = [b, g, r, 255];
    let area = pixels.iter().filter(|&&p| p == base).count();
    assert!(area > pixels.len() / 4, "缺少实色底面");
    assert!(
        pixels.iter().filter(|&&p| p == [255; 4]).count() > 32,
        "缺少白字"
    );
    assert!(
        pixels.iter().filter(|&&p| p == original).count() > 256,
        "缺少原图"
    );
    let checked = |theme, desktop| -> windows::core::Result<Pixels> {
        let frame = render(theme, desktop)?;
        assert_eq!(
            (frame.width, frame.height),
            (reference.width, reference.height)
        );
        for (i, (&expected, &actual)) in
            pixels.iter().zip(frame.bgra.as_chunks::<4>().0).enumerate()
        {
            if expected == original || expected == [255; 4] {
                assert_eq!(actual, expected, "前景像素 {i} 变色");
            }
        }
        Ok(frame)
    };
    // 逐项改变设置，排除只改了参数表、未参与最终合成或只有舍入噪声的情况。
    let changed = |before: &Pixels, after: &Pixels, setting: &str| {
        let count = before
            .bgra
            .as_chunks::<4>()
            .0
            .iter()
            .zip(after.bgra.as_chunks::<4>().0)
            .filter(|(a, b)| (0..4).any(|i| a[i].abs_diff(b[i]) >= 4))
            .count();
        assert!(count >= 64, "{setting} 仅改变 {count} 个像素");
    };
    let sampled = checked(dark.clone(), Some(backdrop()))?;
    let transparent = checked(clear.clone(), Some(backdrop()))?;
    changed(&sampled, &transparent, "mode");
    for (theme, frame) in [(&dark, &sampled), (&clear, &transparent)] {
        let missing = checked(theme.clone(), None)?;
        changed(frame, &missing, "桌面取样");
    }
    let [glass, glass_clear] = glass_themes("")?;
    let [flow, flow_clear] = glass_themes("wallpaper='flow'")?;
    let unsampled = |theme: &Arc<Theme>, animated| -> windows::core::Result<Pixels> {
        assert_eq!((theme.backdrop, theme.animated), (false, animated));
        let frame = checked(theme.clone(), None)?;
        // 预览器会丢弃未请求的桌面帧；给流体副本强绑模拟旧帧，验证着色器也不读它。
        let mut stale = theme.clone();
        Arc::make_mut(&mut stale).backdrop = animated;
        assert!(
            frame.bgra == checked(stale, Some(backdrop()))?.bgra,
            "关闭取样后仍使用桌面纹理"
        );
        // 只统计实色回退中的纯底面，排除阴影、原图和文字边缘。流体还须比蓝黑底色更鲜明。
        let count = pixels
            .iter()
            .zip(frame.bgra.as_chunks::<4>().0)
            .filter(|&(&solid, &[b, g, r, a])| {
                solid == base
                    && (1..255).contains(&a)
                    && (!animated || b.max(g).max(r) - b.min(g).min(r) > 24)
            })
            .count();
        assert!(
            count > area / 8,
            "半透明底面不足：{count}/{area}，流体={animated}"
        );
        Ok(frame)
    };
    let wall = unsampled(&flow, true)?;
    let wall_clear = unsampled(&flow_clear, true)?;
    changed(&unsampled(&glass, false)?, &wall, "深色流体壁纸");
    changed(
        &unsampled(&glass_clear, false)?,
        &wall_clear,
        "清透流体壁纸",
    );
    changed(&wall, &wall_clear, "流体外观");
    // 两种背景分别实现磨砂和折射，防止某条路径只更新了参数，画面没有变化。
    for (source, before) in [
        ("backdrop=true", transparent),
        ("wallpaper='flow'", wall_clear),
    ] {
        for key in ["transmission", "blur", "refraction", "highlight"] {
            let theme = load("liquid-glass", &format!("mode='clear'\n{source}\n{key}=0"))?;
            let desktop = theme.backdrop.then(backdrop);
            changed(&before, &checked(theme, desktop)?, key);
        }
    }
    for theme in [dark, clear, glass, glass_clear, flow, flow_clear] {
        for high_contrast in [false, true] {
            let mut limited = theme.clone();
            let env = Arc::make_mut(&mut limited);
            env.high_contrast = high_contrast;
            env.reduce_transparency = !high_contrast;
            // 即使仍绑定着旧桌面帧，两种辅助功能都应独立回退到同一张实色底图。
            let panel = checked(limited.clone(), Some(backdrop()))?;
            assert!(
                panel.bgra == reference.bgra
                    && (!theme.backdrop || panel.bgra == checked(limited, None)?.bgra),
                "回退时残留桌面纹理或壁纸"
            );
        }
    }
    Ok(())
}

pub(super) fn export(
    dir: &Path,
    previews: &[(String, Option<InterruptionLevel>, PreviewResponse)],
) -> Result<(), Box<dyn Error>> {
    if !dir.is_absolute() {
        return Err("ISLAND_EXPORT_THEME_FRAMES 须为绝对目录".into());
    }
    // 渠道名允许自由文本，不能借路径分隔符、数据流或同名文件覆盖其他预览。
    let mut names = BTreeSet::new();
    for (id, ..) in previews {
        if id.contains(['/', '\\', ':']) || !names.insert(id.to_uppercase()) {
            return Err(format!("预览文件名无效或重复：{id}").into());
        }
    }
    let extra = std::env::var_os("ISLAND_EXPORT_THEME_PACKAGE")
        .map(|path| load_package(Path::new(&path)))
        .transpose()?;
    let _apartment = Apartment::init()?;
    let [glass, glass_clear] = glass_themes("")?;
    let [flow, flow_clear] = glass_themes("wallpaper='flow'")?;
    let clear = load("taskbar-clear", "")?;
    let mut light = clear.clone();
    Arc::make_mut(&mut light).system_light = true;
    let mut renderers = vec![
        ("builtin", PreviewRenderer::new()?),
        ("glass", PreviewRenderer::with_theme(glass, None)?),
        (
            "glass-clear",
            PreviewRenderer::with_theme(glass_clear, None)?,
        ),
        ("glass-flow", PreviewRenderer::with_theme(flow, None)?),
        (
            "glass-flow-clear",
            PreviewRenderer::with_theme(flow_clear, None)?,
        ),
        ("light", PreviewRenderer::with_theme(light, None)?),
        ("dark", PreviewRenderer::with_theme(clear, None)?),
    ];
    if let Some((ref id, theme)) = extra {
        if renderers.iter().any(|(name, _)| *name == id) {
            return Err(format!("主题 {id} 与现有导出目录重名").into());
        }
        let desktop = theme.backdrop.then(backdrop);
        renderers.push((id, PreviewRenderer::with_theme(theme, desktop)?));
    }
    for (name, mut renderer) in renderers {
        let root = dir.join(name);
        fs::create_dir_all(&root)?;
        // 拒绝子目录联接；同卷替换 PNG，重复导出时不跟随旧文件的链接。
        let _guard = package::lock_directory(&root, true)?;
        let pending = root.join(format!(".frame-{}.tmp", std::process::id()));
        for (id, level, response) in previews {
            for mode in [Presentation::Compact, Presentation::Expanded] {
                if level.is_some() && mode == Presentation::Compact {
                    continue;
                }
                let mut frame = renderer.pixels(response, mode, *level, 2., f32::MAX)?;
                unpremultiply(&mut frame.bgra);
                for p in frame.bgra.as_chunks_mut::<4>().0 {
                    p.swap(0, 2);
                }
                let written = image::write_buffer_with_format(
                    &mut fs::File::create_new(&pending)?,
                    &frame.bgra,
                    frame.width,
                    frame.height,
                    image::ColorType::Rgba8,
                    image::ImageFormat::Png,
                );
                written
                    .map_err(io::Error::other)
                    .and_then(|()| fs::rename(&pending, root.join(format!("{id}-{mode:?}.png"))))
                    .inspect_err(|_| {
                        let _ = fs::remove_file(&pending);
                    })?;
            }
        }
    }
    Ok(())
}
