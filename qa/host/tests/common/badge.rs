use island_core::{
    layout::{Paint, Primitive},
    theme::palette::{Role, SurfaceId},
    view::{CanvasBrush, CanvasOp, Color},
};

// 内环用底面的配套前景描边，中心保留直径 6 DIP 的实心圆。
#[track_caller]
pub fn unread(dot: &Primitive, ring: &Primitive) {
    let surface = SurfaceId::Destructive;
    assert_eq!(dot.paint, Paint::Surface(Color::surface(surface)));
    assert_eq!(
        (dot.rect.width, dot.rect.height, dot.radius),
        (10., 10., 5.)
    );
    assert_eq!(ring.rect, dot.rect);
    let Paint::Canvas(c) = &ring.paint else {
        panic!("缺少未读点内环")
    };
    assert_eq!((c.width, c.height), (10., 10.));
    let ink = Color {
        surface,
        ..Color::semantic(Role::Primary)
    };
    assert!(matches!(&*c.ops, [CanvasOp::Arc {
        center: (5., 5.), radius: 4., sweep: 360., width: 2., color: CanvasBrush::Solid(color), ..
    }] if *color == ink));
}
