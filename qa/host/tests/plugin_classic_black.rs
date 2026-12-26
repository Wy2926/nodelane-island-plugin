#[allow(dead_code)]
#[path = "common/files.rs"]
mod files;

use island_core::{
    activity::Presentation,
    prefs::{Number, PreviewResponse, SettingType},
    stage::Input,
    theme::Theme,
    view::{CanvasOp, Color, DecodedImage, Rect, Size, TextStyle, View},
};
use island_script::{PluginRouter, RuntimePaths, Supervisor, discover};
use island_win::preferences::{Apartment, PreviewRenderer};
use std::{
    error::Error,
    fs,
    sync::{Arc, mpsc},
    time::Duration,
};

#[test]
fn classic_black_only_fades_the_background_and_withdraws_on_unload() -> Result<(), Box<dyn Error>> {
    let root = files::Files::with_plugins("Island classic black");
    let plugins = root.dir.join("plugins");
    let file = plugins.join("classic-black.lua");
    fs::copy("../../plugins/classic-black/init.lua", &file)?;
    let [spec] = discover(&root.dir)?.plugins.try_into().unwrap();
    assert_eq!(spec.id, "classic-black");
    assert_eq!(spec.schema.iter().len(), 1);
    let SettingType::Slider(bounds) = &spec.schema.get("transparency").unwrap().kind else {
        panic!("透明度须为滑块");
    };
    assert_eq!(
        (bounds.min, bounds.max),
        (Number::Integer(0), Number::Integer(100))
    );
    assert_eq!(spec.settings["transparency"].as_integer(), Some(0));

    let paths = RuntimePaths {
        config_dir: root.dir.clone(),
        development: Some(plugins),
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
    }?;
    let next = || rx.recv_timeout(Duration::from_secs(8)).unwrap();
    let zero = next().unwrap();
    let [half, full, reset, resumed] = [50, 100, 0, 50].map(|value| {
        fs::write(
            root.dir.join("config.toml"),
            format!("[plugins.classic-black.settings]\ntransparency={value}"),
        )
        .unwrap();
        next().unwrap()
    });
    fs::remove_file(file)?;
    assert!(next().is_none());
    host.shutdown()?;

    // 即使像素相同，自定义程序也会让被遮挡的动画续帧。
    assert!(
        zero.shader.is_none() && reset.shader.is_none(),
        "0% 仍有着色器"
    );
    assert!(half.same_program(&full), "非零档调参应复用着色器");
    assert!(resumed.shader.is_some());
    // 0.4.16 的布局与控件没有实现 PartialEq，直接与同版宿主的默认快照比较。
    let style = |t: &Theme| format!("{:?} {:?}", t.layout, t.controls);
    let builtin = style(&Theme::default());
    for theme in [&zero, &half, &full, &reset, &resumed] {
        assert!(!theme.backdrop && theme.palette.is_none() && theme.colors.is_empty());
        assert!(theme.divider.is_none() && theme.divider_width.is_none());
        assert_eq!(
            (
                theme.control_scale,
                theme.button_height,
                theme.button_radius
            ),
            (None, None, None)
        );
        assert_eq!(style(theme), builtin);
    }
    check_pixels([zero, reset], [half, resumed], full)?;
    Ok(())
}

fn check_pixels(
    zeros: [Arc<Theme>; 2],
    [half, resumed]: [Arc<Theme>; 2],
    full: Arc<Theme>,
) -> windows::core::Result<()> {
    let _apartment = Apartment::init()?;
    let mut response = PreviewResponse {
        views: Default::default(),
        accent: None,
    };
    // 左半黑底红字，右半绿底蓝图。图中依次为不透明、半透明、全透明色带。
    response.views.background = Some(View::canvas(
        2.,
        1.,
        [CanvasOp::Rect {
            rect: Rect::new(1., 0., 1., 1.),
            corner: 0.,
            color: Color::rgb(0x00ff00).into(),
        }],
    ));
    response.views.compact_leading = Some(View::text_with(
        "22:38",
        TextStyle::Metric,
        Some(Color::rgb(0xff0000)),
        None,
    ));
    response.views.compact_trailing = Some(View::image(
        Arc::new(DecodedImage {
            natural: (8, 1),
            width: 8,
            height: 1,
            source_hash: 1,
            opaque: false,
            bgra: [255, 255, 128, 128, 128, 128, 0, 0]
                .into_iter()
                .flat_map(|a| [a, 0, 0, a])
                .collect(),
        }),
        Some(Size::new(24., 16.)),
        Some(0.),
    ));
    let render = |mut renderer: PreviewRenderer| {
        renderer.pixels(&response, Presentation::Compact, None, 2., f32::MAX)
    };
    let builtin = render(PreviewRenderer::new()?)?;
    let themed = |theme| -> windows::core::Result<_> {
        let frame = render(PreviewRenderer::with_theme(theme, None)?)?;
        assert_eq!((frame.width, frame.height), (builtin.width, builtin.height));
        Ok(frame.bgra)
    };
    for zero in zeros {
        assert!(themed(zero)? == builtin.bgra, "0% 应与内置主题逐像素相同");
    }
    for high_contrast in [false, true] {
        let mut limited = (*full).clone();
        limited.high_contrast = high_contrast;
        limited.reduce_transparency = !high_contrast;
        assert!(
            themed(Arc::new(limited))? == builtin.bgra,
            "辅助功能回退失败：high_contrast={high_contrast}"
        );
    }

    let pixels = builtin.bgra.as_chunks::<4>().0;
    for sample in [
        [0, 0, 0, 255],
        [0, 255, 0, 255],
        [0, 0, 255, 255],
        [255, 0, 0, 255],
        [128, 127, 0, 255],
    ] {
        assert!(pixels.contains(&sample), "内置预览缺少 BGRA {sample:?}");
    }
    let half = themed(half)?;
    assert!(
        themed(resumed)? == half,
        "重新调至 50% 应恢复相同的透光效果"
    );
    let full = themed(full)?;
    for (i, &pixel) in pixels.iter().enumerate() {
        // 黑底、绿装饰、灰描边和阴影的红蓝分量相等。其余像素由单色前景的预乘分量还原覆盖率。
        let [b, _, r, _] = pixel;
        let ink = if b == r { [0; 4] } else { [b, 0, r, b.max(r)] };
        assert_eq!(full.as_chunks::<4>().0[i], ink, "100% 像素 {i}");
        // 50% 是内置与纯前景的中点，允许 GPU 量化产生一级舍入差。
        for c in 0..4 {
            let expected = pixel[c].midpoint(ink[c]);
            assert!(
                half[i * 4 + c].abs_diff(expected) <= 1,
                "50% 像素 {i} 通道 {c}"
            );
        }
    }
    Ok(())
}
