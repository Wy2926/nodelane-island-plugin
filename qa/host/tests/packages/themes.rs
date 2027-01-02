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
        load("liquid-glass", &format!("mode='dark'\n{settings}"))?,
        load("liquid-glass", settings)?,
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
    assert!(
        managed::uninstall(&root, id)?.is_some(),
        "未找到待卸载主题：{id}"
    );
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
    // 用明暗色带模拟其他主题请求的桌面帧，也用它检查液态玻璃不会读取旧帧。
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
fn transparent_anchor_and_glass_keep_ink_and_original_images() -> Result<(), Box<dyn Error>> {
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
    let render = |theme, desktop| {
        PreviewRenderer::with_theme(theme, desktop)?.pixels(
            &response,
            Presentation::Compact,
            None,
            2.,
            f32::MAX,
        )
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
    for (plain, flow) in glass_themes("")?
        .into_iter()
        .zip(glass_themes("wallpaper='flow'")?)
    {
        let mut solid = plain.clone();
        Arc::make_mut(&mut solid).reduce_transparency = true;
        let reference = render(solid, None)?;
        let pixels = reference.bgra.as_chunks::<4>().0;
        let Color { r, g, b, .. } = plain.base();
        let base = [b, g, r, 255];
        let Color { r, g, b, .. } = Color::TEXT_PRIMARY.themed(Some(&plain));
        let ink = [b, g, r, 255];
        let area = pixels.iter().filter(|&&p| p == base).count();
        assert!(area > pixels.len() / 4, "缺少实色底面");
        assert!(
            pixels.iter().filter(|&&p| p == ink).count() > 32,
            "缺少正文"
        );
        assert!(
            pixels.iter().filter(|&&p| p == original).count() > 256,
            "缺少原图"
        );
        let checked = |theme| -> windows::core::Result<Pixels> {
            let frame = render(theme, None)?;
            assert_eq!(
                (frame.width, frame.height),
                (reference.width, reference.height)
            );
            for (i, (&expected, &actual)) in
                pixels.iter().zip(frame.bgra.as_chunks::<4>().0).enumerate()
            {
                if expected == original || expected == ink {
                    assert_eq!(actual, expected, "前景像素 {i} 变色");
                }
            }
            Ok(frame)
        };
        changed(
            &checked(plain.clone())?,
            &checked(flow.clone())?,
            "流体壁纸",
        );
        for theme in [plain, flow] {
            assert!(!theme.backdrop && !theme.animated && !theme.pointer);
            // 强绑模拟旧帧，防止预览器主动丢弃桌面后掩盖着色器中的残留读取。
            let mut stale = theme.clone();
            Arc::make_mut(&mut stale).backdrop = true;
            assert!(render(stale, Some(backdrop()))?.bgra == checked(theme.clone())?.bgra);
            let tune = |row: usize, col: usize, value| {
                let mut t = (*theme).clone();
                Arc::make_mut(&mut t.uniforms)[row][col] = value;
                Arc::new(t)
            };
            let opaque = checked(tune(0, 0, 0.))?;
            let half = checked(tune(0, 0, 0.5))?;
            let clear = checked(tune(0, 0, 1.))?;
            for (i, &p) in pixels.iter().enumerate() {
                if p == base || p[3] < 255 {
                    assert_eq!(clear.bgra.as_chunks::<4>().0[i], [0; 4], "全透残留 {i}");
                }
                if p == base {
                    assert_eq!(opaque.bgra[4 * i + 3], 255, "底面未铺满 {i}");
                }
            }
            // 投影、壁纸、镜边和文字抗锯齿都必须遵循同一预乘插值，仅允许一级量化误差。
            for (i, &v) in half.bgra.iter().enumerate() {
                assert!(
                    v.abs_diff(opaque.bgra[i].midpoint(clear.bgra[i])) <= 1,
                    "通道 {i}"
                );
            }
            // 扩展到 200% 的滑块还要验证后半程确实改变画面。
            for (row, col, lo, hi, key) in [
                (0, 1, 0., 1., "blur"),
                (0, 2, 1., 2., "refraction"),
                (0, 3, 1., 2., "highlight"),
                (1, 0, 1., 2., "shadow"),
                (1, 2, 1., 2., "dispersion"),
            ] {
                changed(
                    &checked(tune(row, col, lo))?,
                    &checked(tune(row, col, hi))?,
                    key,
                );
            }
            for high_contrast in [false, true] {
                let mut limited = tune(0, 0, 1.);
                let env = Arc::make_mut(&mut limited);
                env.high_contrast = high_contrast;
                env.reduce_transparency = !high_contrast;
                assert!(
                    checked(limited)?.bgra == reference.bgra,
                    "辅助功能未恢复实色底面"
                );
            }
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
