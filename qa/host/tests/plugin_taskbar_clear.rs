#[allow(dead_code)]
#[path = "common/files.rs"]
mod files;

use island_core::{
    DockPosition, Stage,
    geometry::{Taskbar, Viewport},
    layout::Monospace,
    stage::Input,
    theme::{
        CapsuleMetrics, Theme,
        palette::{Role, Usage},
    },
    view::{Color, Rect},
};
use island_script::{PluginRouter, RuntimePaths, Supervisor};
use std::{fs, sync::mpsc, time::Duration};

fn contrast(background: Color, ink: Color, minimum: f32) {
    assert_eq!((background.a, ink.a), (255, 255));
    let ratio = background.contrast_on_black() / ink.contrast_on_black();
    assert!(ratio.max(1. / ratio) >= minimum, "{background:?} / {ink:?}");
}

fn check_appearance(theme: &Theme, light: bool) {
    assert_eq!(theme.is_light(), light);
    // 任务栏会混入壁纸，检查比不透明展开体更接近中间灰的实际底色。
    let bar = Color::rgb(if light { 0xDADDE2 } else { 0x3A3D44 });
    for role in [
        Role::Primary,
        Role::Secondary,
        Role::Tertiary,
        Role::Disabled,
        Role::Icon,
        Role::Accent,
    ] {
        let usage = if role == Role::Icon {
            Usage::Icon
        } else {
            Usage::Text
        };
        let ink = Color::semantic(role).resolve(Some(theme), usage);
        contrast(bar, ink, 4.5);
        contrast(theme.base(), ink, 4.5);
    }
    // 未覆盖的菜单与编辑框使用根底色和配套前景。菜单边界在两种外观下都要清晰。
    let primary = Color::semantic(Role::Primary).resolve(Some(theme), Usage::Text);
    let menu = theme.controls.menu;
    let panel = menu.background.unwrap_or(theme.base());
    contrast(panel, menu.foreground.unwrap_or(primary), 4.5);
    contrast(panel, menu.border.unwrap(), 3.);
    let editor = theme.controls.editor;
    contrast(
        editor.background.unwrap_or(theme.base()),
        editor.foreground.unwrap_or(primary),
        4.5,
    );
}

#[test]
fn taskbar_follows_system_accepts_overrides_and_withdraws_on_unload() {
    let root = files::Files::with_plugins("Island taskbar clear");
    let plugins = root.dir.join("plugins");
    let file = plugins.join("taskbar-clear.lua");
    fs::copy("../../plugins/taskbar-clear/init.lua", &file).unwrap();
    let paths = RuntimePaths {
        config_dir: root.dir.clone(),
        development: Some(plugins),
        state_dir: root.dir.join("state"),
        shadow_root: root.dir.join("shadow"),
    };
    let (tx, rx) = mpsc::channel();
    // SAFETY: 隔离目录只加载本仓库的主题，不操作真实任务栏。
    let host = unsafe {
        Supervisor::start(paths, PluginRouter::default(), move |input| match input {
            Input::Theme(theme) => tx.send(theme).is_ok(),
            _ => true,
        })
    }
    .unwrap();
    let next = || rx.recv_timeout(Duration::from_secs(8)).unwrap();
    let initial = next().unwrap();
    assert!(initial.palette.is_some() && initial.shader.is_some());
    assert!(!initial.backdrop && !initial.animated && initial.divider.is_none());

    // 96 × 34 DIP 的右侧空隙扣掉两端各 8 DIP 后恰好入槽，透明空闲态只占其中 40 DIP。
    let viewport = Viewport {
        monitor: Rect::new(0., 0., 1280., 720.),
        work: Rect::new(0., 0., 1280., 686.),
    };
    let mut stage = Stage::new(viewport, true, Monospace);
    let now = Duration::ZERO;
    stage.handle(Input::Theme(Some(initial.clone())), now);
    stage.handle(Input::DockPosition(DockPosition::TaskbarRight), now);
    stage.set_taskbars(vec![Taskbar {
        bounds: Rect::new(0., 686., 1280., 34.),
        left: 0.0..0.,
        right: 1000.0..1096.,
    }]);
    let idle = &stage.frame().blobs[0];
    assert_eq!(idle.taskbar_slot, Some(Rect::new(1008., 686., 80., 34.)));
    assert_eq!(idle.contour.rect().width, 40.);
    let c = initial.layout.capsule;
    assert_eq!(c.slot_max_width, 200.);
    assert_eq!((c.compact_gap, c.compact_padding_x), (6., Some(6.)));
    assert_eq!(
        (c.compact_min_width, c.compact_max_width),
        (80., CapsuleMetrics::default().compact_max_width)
    );

    let config = root.dir.join("config.toml");
    for (appearance, light) in [("light", true), ("dark", false)] {
        let mut system = (*initial).clone();
        system.system_light = light;
        check_appearance(&system, light);

        fs::write(
            &config,
            format!("[plugins.taskbar-clear.settings]\nappearance='{appearance}'"),
        )
        .unwrap();
        let mut manual = (*next().unwrap()).clone();
        manual.system_light = !light;
        check_appearance(&manual, light);
    }
    fs::remove_file(file).unwrap();
    assert!(next().is_none());
    host.shutdown().unwrap();
}
