#[allow(dead_code)]
#[path = "common/files.rs"]
mod files;

use island_core::{
    activity::Presentation,
    prefs::{Number, PreviewResponse, SelectStyle, SelectValue, SettingType},
    stage::Input,
    theme::{
        Theme,
        controls::{States, Surface},
        palette::{Appearance, Role, SurfaceId, Usage},
    },
    view::{CanvasOp, Color, DecodedImage, Rect, View},
};
use island_script::{PluginRouter, RuntimePaths, Supervisor, discover};
use island_win::preferences::{Apartment, PreviewRenderer};
use std::{
    fs,
    path::PathBuf,
    sync::{Arc, mpsc},
    time::Duration,
};

// 宿主在不透明底色上按 sRGB 字节叠加反馈层，每层合成后取整。
fn overlay(track: Color, layer: Color) -> Color {
    let a = u32::from(layer.a);
    let mix = |x, y| ((u32::from(x) * (255 - a) + u32::from(y) * a + 127) / 255) as u8;
    Color {
        r: mix(track.r, layer.r),
        g: mix(track.g, layer.g),
        b: mix(track.b, layer.b),
        ..track
    }
}

fn check_readability<const PX: usize>(
    themes: &[Arc<Theme>],
    samples: &[(Color, f32)],
) -> windows::core::Result<()> {
    let white = Arc::new(DecodedImage {
        natural: (1, 1),
        width: 1,
        height: 1,
        source_hash: 1,
        opaque: true,
        bgra: Box::new([255; 4]),
    });
    let mut response = PreviewResponse {
        views: Default::default(),
        accent: None,
    };
    // 2 倍缩放下每隔 16 个物理像素画一条，避免相邻笔画帮细线压暗玻璃。
    let bars: Vec<_> = samples
        .iter()
        .enumerate()
        .map(|(i, &(ink, _))| CanvasOp::Rect {
            rect: Rect::new(i as f32 * 8., 0., PX as f32 / 2., 18.),
            corner: 0.,
            color: ink.into(),
        })
        .collect();
    response.views.compact_leading = Some(View::canvas(bars.len() as f32 * 8., 18., bars));
    let mut brightest = vec![0.; samples.len()];
    for theme in themes {
        for desktop in [Some(white.clone()), None] {
            // 未开取样时宿主会丢弃桌面帧；仅取样模式的宽条需另测丢帧回退。
            if desktop.is_none() && (PX == 1 || !theme.backdrop) {
                continue;
            }
            let mut renderer = PreviewRenderer::with_theme(theme.clone(), desktop)?;
            let frame = renderer.pixels(&response, Presentation::Compact, None, 2., f32::MAX)?;
            let width = frame.width as usize;
            let mut row =
                &frame.bgra.as_chunks::<4>().0[frame.height as usize / 2 * width..][..width];
            for (&(ink, _), peak) in samples.iter().zip(&mut brightest) {
                let fg = [ink.b, ink.g, ink.r, 255];
                // 按顺序匹配完整的纯色笔画，避免重复取同色样本或把抗锯齿边缘当玻璃。
                let x = row
                    .windows(PX + 2)
                    .position(|p| p[0] != fg && p[1..=PX] == [fg; PX] && p[PX + 1] != fg)
                    .unwrap_or_else(|| panic!("未找到 {PX}px 前景 {ink:?}"));
                row = &row[x + PX + 1..];
                // 半透明玻璃还会透出白色桌面，直接按黑底计算会高估对比度。
                let [b, g, r, a] = row[0];
                assert!(r.max(g).max(b) <= a);
                let behind = 255 - a;
                let bg = Color {
                    r: r + behind,
                    g: g + behind,
                    b: b + behind,
                    ..Color::TEXT_PRIMARY
                };
                *peak = bg.contrast_on_black().max(*peak);
            }
        }
    }
    // 一次列出各色在玻璃和高对比实色底上的最差结果，避免首个失败掩盖其他状态。
    let card = themes[0].base().contrast_on_black();
    let mut failures = Vec::new();
    for (&(ink, minimum), peak) in samples.iter().zip(brightest) {
        let glass = ink.contrast_on_black() / peak;
        let solid = ink.contrast_on_black() / card;
        if glass < minimum || solid < 4.5 {
            failures.push(format!(
                "#{:02X}{:02X}{:02X} {PX}px 玻璃 {glass:.2}（须 ≥ {minimum}），高对比 {solid:.2}（须 ≥ 4.5）",
                ink.r, ink.g, ink.b
            ));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    Ok(())
}

fn check_palette(themes: &[Arc<Theme>]) -> windows::core::Result<()> {
    let theme = &themes[0];
    let mut samples = Vec::new();
    let primary = Color::semantic(Role::Primary).resolve(Some(theme), Usage::Text);
    assert_eq!(primary, Color::TEXT_PRIMARY);
    for role in [
        Role::Primary,
        Role::Secondary,
        Role::Tertiary,
        Role::Disabled,
        Role::Accent,
        Role::Positive,
        Role::Warning,
        Role::Destructive,
    ] {
        let ink = Color::semantic(role).resolve(Some(theme), Usage::Text);
        assert_eq!(ink.a, 255);
        samples.push((ink, 4.5));
    }
    let seed = Color {
        role: Role::Adaptive,
        ..Color::rgba(0x62E0BE80)
    };
    for (usage, minimum) in [(Usage::Text, 4.5), (Usage::Icon, 3.), (Usage::Series, 3.)] {
        let ink = seed.resolve(Some(theme), usage);
        assert_eq!(ink.a, 255);
        assert!(ink.g > ink.b && ink.b > ink.r);
        samples.push((ink, minimum));
    }
    // 徽标可采用深字浅底，按局部配对检查。
    let fill = Color::surface(SurfaceId::Destructive).themed(Some(theme));
    let label = Color::on_surface(SurfaceId::Destructive).themed(Some(theme));
    let ratio = label.contrast_on_black() / fill.contrast_on_black();
    assert!(ratio.max(1. / ratio) >= 4.5);

    let color = |part: &Option<Surface>| match part {
        Some(Surface::Color(c)) => *c,
        _ => panic!("控件应显式配置纯色：{part:?}"),
    };
    // 按下保留悬停层。两次反馈的绿通道差都应超过探针的 8 级阈值。
    let check_feedback = |states: &States, base| {
        let hover = color(&states.hover);
        let press = color(&states.pressed);
        assert!((1..255).contains(&hover.a) && (1..255).contains(&press.a));
        let hovered = overlay(base, hover);
        let pressed = overlay(hovered, press);
        assert!(hovered.g.saturating_sub(base.g) > 8);
        assert!(hovered.g.saturating_sub(pressed.g) > 8);
        [base, hovered, pressed]
    };
    // 无底按钮直接叠在蓝灰玻璃上；分段选项的反馈层随选中程度淡出。
    check_feedback(&theme.controls.button.normal.states, Color::rgb(0x5a708f));
    let segmented = &theme.controls.segmented;
    let label = segmented.foreground.unwrap();
    for bg in check_feedback(&segmented.states, color(&segmented.states.background)) {
        assert!(label.contrast_on_black() / bg.contrast_on_black() >= 4.5);
    }
    let selected = segmented.selected_foreground.unwrap();
    assert!(selected.contrast_on_black() / color(&segmented.fill).contrast_on_black() >= 4.5);

    let toggle = &theme.controls.toggle;
    let off = color(&toggle.states.background);
    let on = color(&toggle.fill);
    let thumb = color(&toggle.thumb);
    assert!(off.r < off.g && off.g < off.b);
    assert!(on.g > on.r && on.g > on.b);
    assert_eq!(thumb.a, 255);
    for track in [off, on] {
        assert_eq!(track.a, 255);
        for state in check_feedback(&toggle.states, track) {
            samples.push((state, 3.));
            let ratio = state.contrast_on_black() / thumb.contrast_on_black();
            assert!(ratio.max(1. / ratio) >= 4.5, "拨钮：{state:?}");
        }
    }
    check_readability::<8>(themes, &samples)?;
    check_readability::<1>(themes, &samples)
}

fn setup() -> (files::Files, PathBuf) {
    let root = files::Files::with_plugins("Island liquid glass");
    let file = root.dir.join("plugins/liquid-glass.lua");
    fs::copy("../../plugins/liquid-glass/init.lua", &file).unwrap();
    (root, file)
}

#[test]
fn glass_defaults_to_no_wallpaper_or_desktop_sampling() {
    let (root, _) = setup();
    let [spec] = discover(&root.dir).unwrap().plugins.try_into().unwrap();
    assert_eq!(spec.id, "liquid-glass");
    assert_eq!(spec.version, "0.4.0");
    assert_eq!(spec.min_host.as_deref(), Some("0.4.16"));
    for (key, choices) in [
        ("mode", [("dark", "深色"), ("clear", "清透")]),
        ("wallpaper", [("none", "无"), ("flow", "流体")]),
    ] {
        let SettingType::Select { options, style } = &spec.schema.get(key).unwrap().kind else {
            panic!("{key} 须为选择项");
        };
        if key == "wallpaper" {
            assert_eq!(*style, SelectStyle::Dropdown);
        }
        assert_eq!(spec.settings[key].as_str(), Some(choices[0].0));
        assert_eq!(options.len(), choices.len());
        for (option, (value, label)) in options.iter().zip(choices) {
            assert_eq!(option.value, SelectValue::String(value.into()));
            assert_eq!(option.label, label);
        }
    }
    assert_eq!(spec.settings["backdrop"].as_bool(), Some(false));
    assert_eq!(
        spec.schema.get("backdrop").unwrap().kind,
        SettingType::Toggle
    );
    for key in ["transmission", "blur", "refraction", "highlight"] {
        let SettingType::Slider(bounds) = &spec.schema.get(key).unwrap().kind else {
            panic!("{key} 须为滑块");
        };
        assert_eq!(
            (bounds.min, bounds.max),
            (Number::Integer(0), Number::Integer(100)),
            "{key}"
        );
    }
}

#[test]
fn glass_changes_only_the_background_and_withdraws_on_unload() -> windows::core::Result<()> {
    let (root, file) = setup();
    let paths = RuntimePaths {
        config_dir: root.dir.clone(),
        development: Some(root.dir.join("plugins")),
        state_dir: root.dir.join("state"),
        shadow_root: root.dir.join("shadow"),
    };
    let (tx, rx) = mpsc::channel();
    // SAFETY: 仅在隔离目录加载本仓库的主题，不启动桌面取样。
    let host = unsafe {
        Supervisor::start(paths, PluginRouter::default(), move |input| match input {
            Input::Theme(theme) => tx.send(theme).is_ok(),
            _ => true,
        })
    }
    .unwrap();
    let next = || rx.recv_timeout(Duration::from_secs(8)).unwrap();
    let initial = next().unwrap();
    assert!(initial.shader.is_some() && !initial.backdrop && initial.pointer && !initial.animated);
    assert!(initial.palette.is_some() && initial.appearance == Appearance::Dark);
    assert_eq!(initial.layout.capsule.slot_max_width, 200.);
    assert_eq!(initial.base().a, 255);
    assert_eq!(
        &*initial.uniforms,
        &[[0.75, 0., 0.50, 0.60], [0.65, 0., 0., 0.]]
    );
    let config = root.dir.join("config.toml");
    let set = |settings: &str| {
        fs::write(
            &config,
            format!("[plugins.liquid-glass.settings]\n{settings}"),
        )
        .unwrap();
        next().unwrap()
    };
    // 两档和四个滑块都应复用程序、色板与控件。
    let updated = |prev: &Theme, theme: &Theme| {
        assert!(prev.same_program(theme));
        assert!(Arc::ptr_eq(
            prev.palette.as_ref().unwrap(),
            theme.palette.as_ref().unwrap()
        ));
        assert!(Arc::ptr_eq(&prev.controls, &theme.controls));
        assert_eq!(prev.backdrop, theme.backdrop);
        assert_eq!(prev.animated, theme.animated);
    };
    // 三种底图都检查两档外观在默认和最大透光量下的正文对比度。
    let mut themes = Vec::new();
    for (settings, backdrop, animated) in [
        ("", false, false),
        ("backdrop=true", true, false),
        ("backdrop=true\nwallpaper='flow'", false, true),
    ] {
        let dark = if settings.is_empty() {
            initial.clone()
        } else {
            set(settings)
        };
        assert_eq!((dark.backdrop, dark.animated), (backdrop, animated));
        assert!(!dark.ignore_reduced_motion);
        let clear = set(&format!("{settings}\nmode='clear'"));
        updated(&dark, &clear);
        let flow = f32::from(animated);
        for (mode, flag, normal) in [("dark", 0., dark), ("clear", 1., clear)] {
            assert_eq!(normal.uniforms[0], [0.75, flag, 0.50, 0.60]);
            assert_eq!(normal.uniforms[1], [0.65, flow, 0., 0.]);
            let full = set(&format!(
                "{settings}\nmode='{mode}'\ntransmission=100\nblur=100\nrefraction=100\nhighlight=100"
            ));
            updated(&normal, &full);
            assert_eq!(full.uniforms[0], [1., flag, 1., 1.]);
            assert_eq!(full.uniforms[1], [1., flow, 0., 0.]);
            themes.extend([normal, full]);
        }
    }
    // 流体只暂停取样，切回「无」应恢复原开关。
    let restored = set("wallpaper='none'\nbackdrop=true");
    assert!(restored.backdrop && !restored.animated);
    assert_eq!(restored.uniforms, initial.uniforms);
    let minimum = "transmission=0\nblur=0\nrefraction=0\nhighlight=0";
    let zero = set(&format!("{minimum}\nbackdrop=true"));
    updated(&restored, &zero);
    assert_eq!(&*zero.uniforms, &[[0.; 4]; 2]);

    let off = set(&format!("{minimum}\nbackdrop=false"));
    assert!(!off.backdrop && !zero.same_program(&off));
    assert_eq!(off.uniforms, zero.uniforms);
    let custom = "mode='clear'\ntransmission=23\nblur=37\nrefraction=71\nhighlight=89";
    let edited = set(&format!("{custom}\nbackdrop=false"));
    updated(&off, &edited);
    assert_eq!(
        &*edited.uniforms,
        &[[0.23, 1., 0.37, 0.71], [0.89, 0., 0., 0.]]
    );
    // 取样本来就关闭时，仍须切换动画状态，并能在流体运行时卸载。
    let flow = set(&format!("{custom}\nwallpaper='flow'"));
    assert!(!flow.backdrop && flow.animated && !edited.same_program(&flow));
    assert_eq!(flow.uniforms[0], edited.uniforms[0]);
    assert_eq!(flow.uniforms[1], [0.89, 1., 0., 0.]);
    fs::remove_file(file).unwrap();
    assert!(next().is_none());
    host.shutdown().unwrap();
    let _apartment = Apartment::init()?;
    check_palette(&themes)
}
