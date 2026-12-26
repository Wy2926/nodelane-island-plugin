#[allow(dead_code)]
#[path = "common/files.rs"]
mod files;

use island_core::{
    stage::Input,
    theme::{
        controls::Surface,
        palette::{Role, SurfaceId, Usage},
    },
    view::Color,
};
use island_script::{PluginRouter, RuntimePaths, Supervisor};
use std::{
    fs,
    sync::{Arc, mpsc},
    time::Duration,
};

// 宿主在不透明轨道上按 sRGB 字节叠加反馈层，每层合成后取整。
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

#[test]
fn glass_changes_only_the_background_and_withdraws_on_unload() {
    let root = files::Files::with_plugins("Island liquid glass");
    let plugins = root.dir.join("plugins");
    let file = plugins.join("liquid-glass.lua");
    fs::copy("../../plugins/liquid-glass/init.lua", &file).unwrap();
    let paths = RuntimePaths {
        config_dir: root.dir.clone(),
        development: Some(plugins),
        state_dir: root.dir.join("state"),
        shadow_root: root.dir.join("shadow"),
    };
    let (tx, rx) = mpsc::channel();
    // SAFETY: 仅在隔离目录加载本仓库的主题；接收快照，不启动桌面取样。
    let host = unsafe {
        Supervisor::start(paths, PluginRouter::default(), move |input| match input {
            Input::Theme(theme) => tx.send(theme).is_ok(),
            _ => true,
        })
    }
    .unwrap();
    let next = || rx.recv_timeout(Duration::from_secs(8)).unwrap();
    let initial = next().unwrap();
    assert!(initial.shader.is_some() && initial.backdrop && initial.pointer && !initial.animated);
    assert!(initial.palette.is_some() && initial.is_light());
    assert_eq!(initial.layout.capsule.slot_max_width, 200.);
    assert_eq!(initial.base().a, 255);
    assert_eq!(initial.uniforms[0][0], 0.52);

    // 最大透光量下，计入内沿最多 12% 的压暗，取保守的灰阶下界检查小字。
    let glass = Color::rgb(0xAAAAAA).contrast_on_black();
    for role in [
        Role::Primary,
        Role::Secondary,
        Role::Tertiary,
        Role::Accent,
        Role::Positive,
        Role::Warning,
        Role::Destructive,
    ] {
        let ink = Color::semantic(role).resolve(Some(&initial), Usage::Text);
        assert_eq!(ink.a, 255);
        assert!(glass / ink.contrast_on_black() >= 4.5, "{role:?}: {ink:?}");
    }
    // 禁用态保留层级差异，仍能在没有内沿压暗的正文区域读清。
    let disabled = Color::semantic(Role::Disabled).resolve(Some(&initial), Usage::Text);
    assert_eq!(disabled.a, 255);
    assert!(Color::rgb(0xC2C2C2).contrast_on_black() / disabled.contrast_on_black() >= 4.5);
    let seed = Color {
        role: Role::Adaptive,
        ..Color::rgba(0x62E0BE80)
    };
    for (usage, minimum) in [(Usage::Text, 4.5), (Usage::Icon, 3.), (Usage::Series, 3.)] {
        let ink = seed.resolve(Some(&initial), usage);
        assert_eq!(ink.a, 255);
        assert!(ink.g > ink.b && ink.b > ink.r);
        assert!(
            glass / ink.contrast_on_black() >= minimum,
            "{usage:?}: {ink:?}"
        );
    }
    // 深色局部底面应有自己的浅色前景，不能沿用玻璃上的深色字。
    let fill = Color::surface(SurfaceId::Destructive).themed(Some(&initial));
    let label = Color::on_surface(SurfaceId::Destructive).themed(Some(&initial));
    assert!(label.contrast_on_black() / fill.contrast_on_black() >= 4.5);

    let toggle = &initial.controls.toggle;
    let color = |part: &Option<Surface>| match part {
        Some(Surface::Color(c)) => *c,
        _ => panic!("开关应显式配置纯色：{part:?}"),
    };
    let off = color(&toggle.states.background);
    let on = color(&toggle.fill);
    let thumb = color(&toggle.thumb);
    let hover = color(&toggle.states.hover);
    let pressed = color(&toggle.states.pressed);
    assert!(off.r < off.g && off.g < off.b);
    assert!(on.g > on.r && on.g > on.b);
    assert_eq!(thumb, Color::rgb(0xFFFFFF));
    assert!((1..255).contains(&hover.a) && (1..255).contains(&pressed.a));
    // 高对比度下材质直接返回不透明卡片底色。
    let card = initial.base().contrast_on_black();
    for track in [off, on] {
        assert_eq!(track.a, 255);
        // 按下保留悬停层，拨钮最后绘制。两次反馈的绿通道差都应超过探针的 8 级阈值。
        let hovered = overlay(track, hover);
        let down = overlay(hovered, pressed);
        assert!(hovered.g.saturating_sub(track.g) > 8);
        assert!(hovered.g.saturating_sub(down.g) > 8);
        for state in [track, hovered, down] {
            let value = state.contrast_on_black();
            assert!(glass / value >= 3., "最暗玻璃：{state:?}");
            assert!(card / value >= 4.5, "高对比度：{state:?}");
            assert!(thumb.contrast_on_black() / value >= 4.5, "拨钮：{state:?}");
        }
    }

    let config = root.dir.join("config.toml");
    fs::write(&config, "[plugins.liquid-glass.settings]\ntransmission=60").unwrap();
    let clear = next().unwrap();
    assert!(initial.same_program(&clear));
    assert_eq!(clear.uniforms[0][0], 0.60);
    assert!(Arc::ptr_eq(
        initial.palette.as_ref().unwrap(),
        clear.palette.as_ref().unwrap()
    ));
    fs::write(
        config,
        "[plugins.liquid-glass.settings]\ntransmission=0\nbackdrop=false",
    )
    .unwrap();
    let solid = next().unwrap();
    assert!(!solid.backdrop);
    assert_eq!(solid.uniforms[0][0], 0.);
    assert_eq!(solid.base(), initial.base());
    fs::remove_file(file).unwrap();
    assert!(next().is_none());
    host.shutdown().unwrap();
}
