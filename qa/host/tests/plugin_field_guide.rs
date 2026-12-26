#[allow(dead_code)]
#[path = "common/theme.rs"]
mod theme;

use island_core::{
    Stage,
    activity::{ActivityId, ActivitySnapshot, ExpandedSize, HostCommand},
    arbiter::Owner,
    geometry::Viewport,
    layout::{Monospace, Paint},
    stage::{Gesture, Input, StageEvent},
    theme::{
        Theme,
        controls::Surface,
        palette::{Appearance, Role, Usage},
    },
    view::{CanvasBrush, CanvasOp, Color, Rect, TextStyle, View},
};
use island_script::discover;
use std::{fs, path::Path, time::Duration};
use theme::contrast;

fn check_theme(theme: &Theme) {
    assert_eq!(theme.appearance, Appearance::Light);
    assert!(!theme.shader.as_ref().expect("缺少材质").is_empty());
    assert!(theme.palette.is_some() && theme.is_light());
    assert!(!theme.animated && !theme.backdrop);
    let texture = &theme.textures[0];
    assert_eq!((texture.width, texture.height), (48, 24));
    let pixels = texture.bgra.as_chunks::<4>().0;
    assert!(pixels.iter().any(|p| p[3] == 0) && pixels.iter().any(|p| p[3] > 0));

    for role in [Role::Primary, Role::Secondary, Role::Tertiary, Role::Accent] {
        let ink = Color::semantic(role).resolve(Some(theme), Usage::Text);
        contrast(theme.base(), ink, 4.5);
    }
    let solid = |part: &Option<Surface>| match part {
        Some(Surface::Color(c)) => *c,
        _ => panic!("缺少滑块配色：{part:?}"),
    };
    let slider = &theme.controls.slider;
    let track = solid(&slider.states.background);
    let fill = solid(&slider.fill);
    // 主题要求已完成区、未完成区和液晶底色两两达到 4.5:1。
    contrast(track, fill, 4.5);
    contrast(track, theme.base(), 4.5);
    contrast(fill, theme.base(), 4.5);

    // 拨钮由多层矩形绘制。这里只检查画布内有可见填充，成图对比度由 GPU 专项验证。
    let Some(Surface::Canvas(thumb)) = &slider.thumb else {
        panic!("缺少滑块拨钮画布：{:?}", slider.thumb);
    };
    let bounds = Rect::new(0., 0., thumb.width, thumb.height);
    let visible = thumb.ops.iter().any(|op| match op {
        CanvasOp::Rect {
            rect,
            color: CanvasBrush::Solid(ink),
            ..
        } => {
            let r = rect.intersection(bounds);
            r.width > 0. && r.height > 0. && ink.resolve(Some(theme), Usage::Fill).a > 0
        }
        _ => false,
    });
    assert!(visible, "滑块拨钮画布内没有可见填充：{thumb:?}");
}

#[test]
fn field_guide_keeps_the_same_activity_clickable_through_unload() {
    let root = theme::Files::with_plugins("Island field guide");
    let dir = root.dir.join("plugins/field-guide");
    let source = Path::new("../../plugins/field-guide");
    fs::create_dir_all(dir.join("field-guide.store")).unwrap();
    for file in ["init.lua", "shell.lua", "controls.lua"] {
        fs::copy(source.join(file), dir.join(file)).unwrap();
    }
    fs::copy(
        source.join("assets/specimens.png"),
        dir.join("field-guide.store/specimens.png"),
    )
    .unwrap();
    let [spec] = discover(&root.dir).unwrap().plugins.try_into().unwrap();
    assert_eq!(spec.id, "field-guide");
    assert_eq!(spec.name, "赤壳 · 像素图鉴");
    assert_eq!(spec.api, 1);
    assert_eq!(spec.min_host.as_deref(), Some("0.4.16"));
    let (host, next) = theme::start(&root);
    let theme = next().unwrap();
    check_theme(&theme);

    let monitor = Rect::new(0., 0., 1280., 720.);
    let mut stage = Stage::new(
        Viewport {
            monitor,
            work: monitor,
        },
        true,
        Monospace,
    );
    let mut now = Duration::ZERO;
    let id = ActivityId::new("probe", "main");
    let mut activity = ActivitySnapshot {
        id: id.clone(),
        channel: "default".into(),
        active: true,
        prevent_auto_hide: true,
        priority: 0,
        accent: None,
        views: Default::default(),
    };
    activity.views.expanded.size = ExpandedSize::M;
    activity.views.expanded.bottom =
        Some(View::button(View::text("查看", TextStyle::Label)).key("view"));
    stage.handle(Input::Configure(id.plugin.clone(), Default::default()), now);
    stage.handle(Input::Command(HostCommand::Upsert(Box::new(activity))), now);
    stage.handle(Input::OpenActivity(id.clone(), false), now);

    // 活动只发布一次。每次换肤后按实际排版重新命中按钮。
    let mut click = |theme: Option<_>| {
        let themed = theme.is_some();
        stage.handle(Input::Theme(theme), now);
        for _ in 0..20 {
            now += Duration::from_millis(50);
            stage.advance(0.05, now);
        }
        assert_eq!(stage.theme().is_some(), themed);
        let mut point = None;
        stage.draw_commands(|c| {
            if c.interactive && matches!(c.paint, Paint::Button(_)) {
                point = Some(c.rect.midpoint());
            }
        });
        let point = point.expect("未显示活动按钮");
        stage.handle(Input::Down(point, Gesture::Left), now);
        stage.handle(Input::Up(point), now);
        let clicks: Vec<_> = stage
            .drain_events()
            .filter_map(|event| match event {
                StageEvent::Click { owner, .. } => Some(owner),
                _ => None,
            })
            .collect();
        assert_eq!(clicks, [Owner::Activity(id.clone())]);
    };
    click(None);
    click(Some(theme));
    fs::remove_dir_all(dir).unwrap();
    let restored = next();
    assert!(restored.is_none());
    click(restored);
    host.shutdown().unwrap();
}
