//! 用内存中的会话回放状态、跳转和已读，不访问本机的 Claude 数据和窗口。
#[allow(dead_code)]
#[path = "common/activity.rs"]
mod activity;
#[path = "common/preview.rs"]
mod preview;
#[allow(dead_code)]
#[path = "runtime/support.rs"]
mod support;

use island_core::{
    activity::{ActivityId, HostCommand, Presentation},
    layout::{Layout, Paint},
};
use island_script::{PluginEvent, PluginHost, UnloadResult, trusted_vm};
use mlua::Table;
use std::{
    fs,
    path::Path,
    time::{Duration, Instant},
};
use support::{Fixture, next};

const ID: &str = "claude-monitor";
const UNREAD: &str = "已完成，还没看。跳到终端：会话 101";
const READ: &str = "跳到终端：会话 101";

fn activity_id() -> ActivityId {
    ActivityId::new(ID, "main")
}

fn open() -> (Fixture, PluginHost) {
    let files = Fixture::shadow();
    let src = Path::new("../../plugins").join(ID);
    let dir = files.dir.join("plugins").join(ID);
    let assets = dir.join(format!("{ID}.store"));
    fs::create_dir_all(&assets).unwrap();
    for (from, to) in [
        ("init.lua", dir.join("init.lua")),
        ("cm_core.lua", dir.join("cm_core.lua")),
        ("tests/win.lua", dir.join("cm_win.lua")),
        ("assets/icon.png", assets.join("icon.png")),
    ] {
        fs::copy(src.join(from), to).unwrap();
    }
    let host = files.start();
    activity::present(&host, Some(Presentation::Expanded));
    (files, host)
}

fn step(host: &PluginHost, input: &str) {
    assert!(host.send(
        ID,
        PluginEvent::Custom {
            name: "step".into(),
            payload: Some(input.as_bytes().to_vec()),
        }
    ));
}

fn has(view: &Layout, label: &str) -> bool {
    view.buttons().any(
        |p| matches!(&p.paint, Paint::Button(b) if b.accessible_name.as_deref() == Some(label)),
    )
}

/// 展开时每秒更新一次，等到指定的会话按钮出现。回调失败会先收到 Alert。
#[track_caller]
fn wait(host: &PluginHost, label: &str) -> Layout {
    let until = Instant::now() + Duration::from_secs(8);
    while Instant::now() < until {
        match next(host) {
            HostCommand::Upsert(s) => {
                assert_eq!(s.id, activity_id());
                let view = activity::expanded(&s);
                if has(&view, label) {
                    return view;
                }
            }
            other => panic!("等待 {label} 时收到 {other:?}"),
        }
    }
    panic!("没有等到 {label}");
}

#[test]
fn session_states_replay_from_memory() -> Result<(), Box<dyn std::error::Error>> {
    // SAFETY: 只加载本仓库的 Lua 模块和测试脚本。
    let lua = unsafe { trusted_vm() };
    let package = lua.globals().get::<Table>("package")?;
    package.set("path", "../../plugins/claude-monitor/?.lua")?;
    lua.load(include_str!(
        "../../../plugins/claude-monitor/tests/core.lua"
    ))
    .exec()?;
    Ok(())
}

#[test]
fn finished_session_stays_checked_until_opened() {
    let (_files, mut host) = open();
    preview::check(&host, ID, "sessions", "Claude 会话");
    preview::check(&host, ID, "jump", "只找到所在窗口");
    wait(&host, READ);
    step(&host, "101 idle");
    let view = wait(&host, UNREAD);
    // 启动前就空闲的会话不算刚完成。
    assert!(has(&view, "跳到终端：会话 102"));

    // 没能定位到标签时提示，并保留绿勾。
    step(&host, "code 2");
    activity::click(&host, &view, UNREAD);
    loop {
        match next(&host) {
            HostCommand::Upsert(_) => (),
            HostCommand::Alert(a) => {
                assert_eq!((&*a.id.plugin, &*a.channel), (ID, "jump"));
                break;
            }
            other => panic!("没有收到跳转提示：{other:?}"),
        }
    }
    let view = wait(&host, UNREAD);

    step(&host, "code 0");
    activity::click(&host, &view, UNREAD);
    wait(&host, READ);
    // 替身句柄会反复触发等待。若重复关闭，这里会先收到回调失败的 Alert。
    for _ in 0..3 {
        assert!(matches!(next(&host), HostCommand::Upsert(_)));
    }
    assert_eq!(host.unload(ID), UnloadResult::Exited);
}

#[test]
fn viewing_the_tab_clears_the_check() {
    let (_files, mut host) = open();
    wait(&host, READ);
    step(&host, "101 idle");
    wait(&host, UNREAD);
    step(&host, "seen 1");
    wait(&host, READ);
    assert_eq!(host.unload(ID), UnloadResult::Exited);
}
