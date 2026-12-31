//! 真实插件线程接收回环 HTTP，通过宿主横幅和按钮回写待确认结果。
#[allow(dead_code, reason = "只用展开布局和按钮回放")]
#[path = "common/activity.rs"]
mod activity;
#[path = "common/cdylib.rs"]
mod cdylib;
#[path = "common/prefs.rs"]
mod prefs;
#[path = "common/preview.rs"]
mod preview;
#[allow(dead_code, reason = "只用隔离插件目录和有界等待")]
#[path = "runtime/support.rs"]
mod support;

use island_core::{
    activity::{ActivityId, AlertEndReason, HostCommand},
    layout::Paint,
    stage::StageEvent,
    view::ViewKind,
};
use island_script::UnloadResult;
use serde_json::Value;
use std::{
    fs,
    io::{Read, Write},
    net::{SocketAddr, TcpListener, TcpStream},
    path::Path,
    time::Duration,
};
use support::{Fixture, next};

const ID: &str = "ai-bridge";

fn activity_id() -> ActivityId {
    ActivityId::new(ID, "work")
}

fn request(addr: SocketAddr, path: &str, body: &str) -> Value {
    let timeout = Duration::from_secs(5);
    let mut stream = TcpStream::connect_timeout(&addr, timeout).unwrap();
    stream.set_read_timeout(Some(timeout)).unwrap();
    stream.set_write_timeout(Some(timeout)).unwrap();
    let method = if body.is_empty() { "GET" } else { "POST" };
    write!(
        stream,
        "{method} /v1/{path} HTTP/1.1\r\nHost: {addr}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).unwrap();
    assert!(response.starts_with("HTTP/1.1 200 "), "{path}: {response}");
    serde_json::from_str(response.split_once("\r\n\r\n").unwrap().1).unwrap()
}

#[test]
fn loopback_work_and_decisions_follow_the_live_views() -> Result<(), Box<dyn std::error::Error>> {
    let f = Fixture::shadow();
    let src = Path::new("../../plugins/ai-bridge");
    let dir = f.dir.join("plugins/ai-bridge");
    fs::create_dir_all(dir.join("island"))?;
    fs::create_dir(dir.join("ai-bridge.store"))?;
    fs::copy(
        src.join("assets/icon.png"),
        dir.join("ai-bridge.store/icon.png"),
    )?;
    for entry in fs::read_dir(src)? {
        let file = entry?;
        if file.path().extension().is_some_and(|ext| ext == "lua") {
            fs::copy(file.path(), dir.join(file.file_name()))?;
        }
    }
    let dll = cdylib::build(&["json"], false);
    fs::copy(dll.join("island_json.dll"), dir.join("island/json.dll"))?;
    let addr = TcpListener::bind("127.0.0.1:0")?.local_addr()?;
    fs::write(
        f.dir.join("config.toml"),
        format!("[plugins.ai-bridge.settings]\nport = {}", addr.port()),
    )?;
    let mut host = f.start();
    let first = next(&host);
    assert!(
        matches!(&first, HostCommand::Upsert(s) if s.id == activity_id()),
        "{first:?}"
    );
    let session = host.router().open_preferences(ID)?.unwrap();
    assert_eq!(prefs::page(&session).tabs.len(), 2);
    drop(session);
    assert_eq!(request(addr, "health", "")["ok"], true);

    preview::check(&host, ID, "work", "整理周报");
    preview::check(&host, ID, "ask", "保存周报草稿");
    preview::check(&host, ID, "notice", "汇总销售数据");

    for title in ["整理周报", "校对文稿", "汇总数据"] {
        let item = request(addr, "work", &format!(r#"{{"title":"{title}"}}"#));
        assert_eq!(item["item"]["title"], title);
    }
    assert_eq!(
        request(addr, "work", "")["items"].as_array().unwrap().len(),
        3
    );
    let HostCommand::Upsert(work) = next(&host) else {
        panic!("缺少工作列表")
    };
    assert!(
        activity::expanded(&work)
            .primitives
            .iter()
            .any(|p| matches!(&p.paint, Paint::Text(t) if t.text.content.contains("汇总数据")))
    );

    for (button, result) in [("批准", "approved"), ("拒绝", "rejected")] {
        let ask = request(addr, "asks", r#"{"title":"保存草稿"}"#);
        assert_eq!(ask["ask"]["state"], "pending");
        let path = format!("asks/{}", ask["ask"]["id"].as_str().unwrap());
        let alert = host
            .drain()
            .into_iter()
            .find_map(|cmd| match cmd {
                HostCommand::Alert(a) if a.channel.as_ref() == "ask" => Some(a),
                _ => None,
            })
            .expect("缺少待确认横幅");
        assert!(alert.clickable);
        assert!(host.route(StageEvent::AlertEnded(
            alert.id,
            alert.revision,
            AlertEndReason::Activated(1),
        )));
        let HostCommand::Upsert(s) = next(&host) else {
            panic!("未打开待确认页")
        };
        assert!(matches!(
            s.views.expanded.bottom.as_ref().unwrap().kind,
            ViewKind::Pager {
                initial_page: 1,
                ..
            }
        ));
        assert_eq!(request(addr, &path, "")["ask"]["state"], "pending");
        assert!(
            !host
                .drain()
                .iter()
                .any(|cmd| matches!(cmd, HostCommand::Alert(_)))
        );
        activity::click(
            &host,
            &activity::expanded(&s),
            &format!("{button} 保存草稿"),
        );
        assert_eq!(request(addr, &path, "")["ask"]["state"], result);
    }
    assert_eq!(
        request(addr, "notify", r#"{"title":"处理完成"}"#)["ok"],
        true
    );
    assert!(
        host.drain()
            .iter()
            .any(|cmd| matches!(cmd, HostCommand::Alert(a) if a.channel.as_ref() == "notice"))
    );
    assert_eq!(host.unload(ID), UnloadResult::Exited);
    // 端口冲突或未配置局域网令牌时，不能接管现有监听，设置仍可打开。
    let _rebound = TcpListener::bind(addr)?;
    for (lan, reason) in [(false, "端口被占用"), (true, "配置访问令牌")] {
        fs::write(
            f.dir.join("config.toml"),
            format!(
                "[plugins.ai-bridge.settings]\nport = {}\nallow_lan = {lan}",
                addr.port()
            ),
        )?;
        let mut host = f.start();
        let session = host.router().open_preferences(ID)?.unwrap();
        prefs::page(&session);
        let HostCommand::Upsert(status) = next(&host) else {
            panic!("未提示无法监听的原因")
        };
        assert!(
            activity::expanded(&status)
                .primitives
                .iter()
                .any(|p| matches!(&p.paint, Paint::Text(t) if t.text.content.contains(reason)))
        );
        assert_eq!(host.unload(ID), UnloadResult::Exited);
    }
    Ok(())
}
