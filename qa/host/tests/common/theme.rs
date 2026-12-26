#[path = "files.rs"]
mod files;
pub use files::Files;
use island_core::{stage::Input, theme::Theme, view::Color};
use island_script::{PluginRouter, RuntimePaths, Supervisor};
use std::{
    fs,
    path::PathBuf,
    sync::{Arc, mpsc},
    time::Duration,
};

pub fn install(id: &str) -> (Files, PathBuf) {
    let root = Files::with_plugins(&format!("Island {id}"));
    let file = root.dir.join(format!("plugins/{id}.lua"));
    fs::copy(format!("../../plugins/{id}/init.lua"), &file).unwrap();
    (root, file)
}

pub fn start(root: &Files) -> (Supervisor, impl Fn() -> Option<Arc<Theme>>) {
    let paths = RuntimePaths {
        config_dir: root.dir.clone(),
        development: Some(root.dir.join("plugins")),
        state_dir: root.dir.join("state"),
        shadow_root: root.dir.join("shadow"),
    };
    let (tx, rx) = mpsc::channel();
    // SAFETY: 只在隔离目录加载本仓库主题。保留卸载的空快照，不启动桌面取样。
    let host = unsafe {
        Supervisor::start(paths, PluginRouter::default(), move |input| match input {
            Input::Theme(theme) => tx.send(theme).is_ok(),
            _ => true,
        })
    }
    .unwrap();
    (host, move || {
        rx.recv_timeout(Duration::from_secs(8)).unwrap()
    })
}

#[track_caller]
pub fn contrast(a: Color, b: Color, minimum: f32) {
    assert_eq!((a.a, b.a), (255, 255));
    let ratio = a.contrast_on_black() / b.contrast_on_black();
    assert!(ratio.max(1. / ratio) >= minimum, "{a:?} / {b:?}");
}
