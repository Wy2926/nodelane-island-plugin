//! 用宿主路由正文、分页、提醒、插件服务与 MCP，SQLite 仅写入隔离的本机目录。
#[allow(dead_code)]
#[path = "common/activity.rs"]
mod activity;
#[path = "common/appdata.rs"]
mod appdata;
#[path = "common/cdylib.rs"]
mod cdylib;
#[allow(dead_code)]
#[path = "common/inbox.rs"]
mod inbox;
#[path = "common/preview.rs"]
mod preview;
#[allow(dead_code)]
#[path = "runtime/support.rs"]
mod support;

use activity::{button, change, click, expanded, present};
use island_core::{
    Stage,
    activity::{
        ActivityId, ActivitySnapshot, AlertSnapshot, ExpandedSize, HostCommand, Presentation,
    },
    arbiter::Owner,
    layout::{self, CompactKind, Identity, Layout, Monospace, NodeId, Paint, Slot, ViewPath},
    stage::{Gesture, Input, PageChange, StageEvent, TextEdit},
    theme::palette::Role,
    view::{CanvasBrush, CanvasOp, EditorEvent, ViewKind},
};
use island_script::{
    PluginEvent, PluginHost, UnloadResult,
    mcp::{Failure, Output},
};
use serde_json::{Value, json};
use std::{collections::BTreeMap, env, fs, path::PathBuf, sync::mpsc, time::Duration};
use support::Fixture;

const SOURCE: &str = include_str!("../../../plugins/notes/init.lua");

fn activity_id() -> ActivityId {
    ActivityId::new("notes", "notes")
}

fn setup() -> Option<Fixture> {
    let files = Fixture::shadow();
    if !appdata::isolated(&files.dir).unwrap() {
        return None;
    }
    install(&files, "notes");
    Some(files)
}

fn install(files: &Fixture, id: &str) {
    let dir = files.dir.join("plugins").join(id);
    fs::create_dir_all(dir.join("island")).unwrap();
    let store = dir.join(format!("{id}.store"));
    fs::create_dir(&store).unwrap();
    let source = PathBuf::from("../../plugins").join(id);
    for file in fs::read_dir(&source).unwrap() {
        let file = file.unwrap();
        if file.path().extension().is_some_and(|ext| ext == "lua") {
            fs::copy(file.path(), dir.join(file.file_name())).unwrap();
        }
    }
    fs::copy(
        cdylib::build(&["json"], false).join("island_json.dll"),
        dir.join("island/json.dll"),
    )
    .unwrap();
    fs::copy(source.join("assets/icon.png"), store.join("icon.png")).unwrap();
}

#[track_caller]
fn next(host: &PluginHost) -> Box<ActivitySnapshot> {
    match support::next(host) {
        HostCommand::Upsert(s) if s.id == activity_id() => s,
        other => panic!("随手记发布失败：{other:?}"),
    }
}

fn compact(s: &ActivitySnapshot) -> String {
    layout::compact(&s.views, 1280., CompactKind::Single, None, &Monospace)
        .primitives
        .iter()
        .filter_map(|p| match &p.paint {
            Paint::Text(t) => Some(t.text.content.as_ref()),
            _ => None,
        })
        .collect()
}

#[track_caller]
fn text_left(view: &Layout, label: &str) -> f32 {
    view.primitives
        .iter()
        .find(|p| matches!(&p.paint, Paint::Text(t) if &*t.text.content == label))
        .unwrap_or_else(|| panic!("缺少文字 {label}"))
        .rect
        .x
}

#[track_caller]
fn body(s: &ActivitySnapshot) -> &str {
    match &s.views.expanded.bottom.as_ref().unwrap().kind {
        ViewKind::TextEditor { content, .. } => content,
        _ => panic!("没有正文编辑框"),
    }
}

fn edit(host: &PluginHost, view: &Layout, text: &str, kind: EditorEvent) {
    let editor = view
        .primitives
        .iter()
        .find(|p| p.path.slot == Slot::Bottom)
        .unwrap();
    assert!(matches!(&editor.paint, Paint::ScrollText(r) if r.editor.is_some()));
    assert!(host.route(StageEvent::TextEditor(TextEdit {
        id: activity_id(),
        node: editor.id.clone(),
        path: editor.path.clone(),
        text: text.into(),
        selection: Default::default(),
        kind,
    })));
}

fn commit(host: &PluginHost, view: &Layout, text: &str) {
    edit(host, view, text, EditorEvent::Commit);
}

// 同一 VM 的预览回执排在整批编辑、点击之后，出箱中只留最后一份活动快照。
fn after_batch(host: &PluginHost) -> Box<ActivitySnapshot> {
    preview::check(host, "notes", "notes", "产品评审");
    next(host)
}

#[track_caller]
fn tap(host: &PluginHost, s: &ActivitySnapshot, label: &str) -> Box<ActivitySnapshot> {
    click(host, &expanded(s), label);
    next(host)
}

fn settle(stage: &mut Stage<Monospace>, now: &mut Duration) -> usize {
    for frame in 0..120 {
        *now += Duration::from_secs_f32(1. / 60.);
        if !stage.advance(1. / 60., *now) {
            assert!(stage.is_settled());
            return frame;
        }
    }
    panic!("展开界面未停帧")
}

fn expanded_stage(host: &PluginHost, s: &ActivitySnapshot) -> (Stage<Monospace>, Duration) {
    use island_core::{geometry::Viewport, view::Rect};
    let screen = Rect::new(0., 0., 1280., 720.);
    let mut stage = Stage::new(
        Viewport {
            monitor: screen,
            work: screen,
        },
        false,
        Monospace,
    );
    let mut now = Duration::ZERO;
    stage.handle(
        Input::Configure("notes".into(), host.plugins()[0].policy.clone()),
        now,
    );
    stage.handle(
        Input::Command(HostCommand::Upsert(Box::new(s.clone()))),
        now,
    );
    settle(&mut stage, &mut now);
    let dock = stage.frame().blobs[0].contour.center;
    stage.handle(Input::Down(dock, Gesture::Left), now);
    stage.handle(Input::Up(dock), now);
    settle(&mut stage, &mut now);
    (stage, now)
}

// 从实际绘制的列注入滚轮，覆盖宿主命中、索引换算、Lua 回传与吸附停帧。
#[track_caller]
fn roll(host: &PluginHost, s: &ActivitySnapshot, label: &str, steps: i32) -> Box<ActivitySnapshot> {
    let (mut stage, mut now) = expanded_stage(host, s);
    let mut point = None;
    stage.draw_commands(|c| {
        if c.interactive
            && let Paint::WheelPicker(p) = c.paint
            && &*p.items[p.index] == label
        {
            point = Some(c.rect.midpoint());
        }
    });
    let point = point.unwrap_or_else(|| panic!("找不到滚轮项 {label}"));
    stage.handle(
        Input::Wheel {
            point,
            delta: -120 * steps,
        },
        now,
    );
    let mut events = stage
        .drain_events()
        .filter(|e| matches!(e, StageEvent::WheelPickerCommit { .. }));
    assert!(host.route(events.next().expect("滚轮应提交选中项")));
    assert!(events.next().is_none());
    drop(events);
    let updated = next(host);
    stage.handle(Input::Command(HostCommand::Upsert(updated.clone())), now);
    let frames = settle(&mut stage, &mut now);
    eprintln!("{label} 滚动 {steps} 格，60 Hz 下 {frames} 帧后停止");
    updated
}

fn hold(host: &PluginHost, view: &Layout, label: &str) -> Box<ActivitySnapshot> {
    let target = button(view, label);
    let Paint::Button(b) = &target.paint else {
        unreachable!()
    };
    assert!(host.route(StageEvent::ButtonHold {
        serial: 1,
        owner: Owner::Activity(activity_id()),
        node: target.id.clone(),
        path: target.path.clone(),
        hold: b.hold.unwrap(),
        repeat: None,
    }));
    next(host)
}

fn choose_kind(host: &PluginHost, view: &Layout, label: &str) -> Box<ActivitySnapshot> {
    let option = view
        .primitives
        .iter()
        .find(|p| matches!(&p.paint, Paint::Choice(c) if &*c.label == label))
        .unwrap();
    assert!(host.route(StageEvent::Click {
        serial: 1,
        owner: Owner::Activity(activity_id()),
        node: option.id.clone(),
        path: option.path.clone(),
        toggle: None,
    }));
    next(host)
}

#[test]
fn capture_pin_and_restore_across_restart() {
    let Some(files) = setup() else { return };
    let mut host = files.start();
    let empty = next(&host);
    assert!(!empty.active);
    assert_eq!(body(&empty), "");
    assert!(
        matches!(&empty.views.expanded.bottom.as_ref().unwrap().kind,
        ViewKind::TextEditor { options, .. } if options.autofocus && options.style.multiline)
    );
    preview::check(&host, "notes", "notes", "产品评审");
    preview::check(&host, "notes", "due", "下楼跑步");
    present(&host, Some(Presentation::Expanded));
    let draft = expanded(&empty);
    commit(&host, &draft, " 　\n");
    assert_eq!(body(&next(&host)), "");
    let pinned = tap(&host, &empty, "置顶 新记录");
    assert!(!pinned.active);
    commit(&host, &draft, "评审会\nB306 '📝'");
    let note = next(&host);
    assert!(note.active);
    assert_eq!(compact(&note), "评审会");
    present(&host, Some(Presentation::Compact));
    let one = next(&host);
    assert_eq!(one.views.expanded.size, ExpandedSize::S);
    present(&host, Some(Presentation::Expanded));
    let new = tap(&host, &one, "新建");
    // 旧文档迟到的提交不能写入同一位置的新便签。
    commit(&host, &draft, "迟到的旧正文");
    let view = expanded(&new);
    assert_eq!(body(&choose_kind(&host, &view, "待办")), "");
    commit(&host, &view, "带平板");
    let saved = next(&host);
    assert_eq!(compact(&saved), "评审会");
    let list = tap(&host, &saved, "返回列表");
    let view = expanded(&list);
    assert!(matches!(&button(&view, "打开 评审会").paint, Paint::Button(b) if b.plain));
    assert_eq!(text_left(&view, "评审会"), text_left(&view, "B306 '📝'"));
    assert_eq!(text_left(&view, "评审会"), text_left(&view, "带平板"));
    assert_eq!(
        button(&view, "编辑 评审会").rect.x,
        button(&view, "完成 带平板").rect.x
    );
    let swapped = tap(&host, &list, "置顶 带平板");
    assert_eq!(compact(&swapped), "带平板");
    change(&mut host, toml::toml! {show_pin = false});
    assert_eq!(compact(&next(&host)), "1");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    let mut host = files.start();
    let list = next(&host);
    assert_eq!(compact(&list), "带平板");
    present(&host, Some(Presentation::Expanded));
    let completed = tap(&host, &list, "完成 带平板");
    assert!(!completed.active);
    assert_eq!(compact(&completed), "1");
    assert_eq!(
        button(&expanded(&completed), "恢复 带平板").rect,
        button(&expanded(&list), "完成 带平板").rect
    );
    // 立即撤勾应回到原来的置顶状态；从历史恢复则不抢图钉。
    let reverted = tap(&host, &completed, "恢复 带平板");
    assert_eq!(compact(&reverted), "带平板");
    tap(&host, &reverted, "完成 带平板");
    present(&host, Some(Presentation::Compact));
    let left = next(&host);
    assert_eq!(left.views.expanded.size, ExpandedSize::S);
    let past = tap(&host, &left, "已完成");
    let view = expanded(&past);
    assert_eq!(text_left(&view, "已完成 · 1"), text_left(&view, "带平板"));
    assert_eq!(
        button(&view, "返回列表").rect.x,
        button(&view, "恢复 带平板").rect.x
    );
    let detail = tap(&host, &past, "打开 带平板");
    let restored = tap(&host, &detail, "恢复待办");
    assert!(restored.active);
    assert_eq!(compact(&restored), "1");
    let original = tap(&host, &restored, "打开 评审会");
    assert_eq!(body(&original), "评审会\nB306 '📝'");
    let deleted = tap(&host, &original, "删除");
    let undone = tap(&host, &deleted, "撤销删除");
    assert_eq!(body(&tap(&host, &undone, "打开 评审会")), body(&original));
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn pin_while_typing_and_undo_the_last_deletion() {
    let Some(files) = setup() else { return };
    let mut host = files.start();
    let empty = next(&host);
    edit(&host, &expanded(&empty), "", EditorEvent::Focus);
    let focused = next(&host);
    let draft = expanded(&focused);
    let ViewKind::Canvas(ring) = &focused.views.expanded.background.as_ref().unwrap().kind else {
        panic!("缺少编辑焦点框")
    };
    // 焦点只描边，不能用实心黑底覆盖编辑区。
    assert!(ring.ops.iter().all(|op| matches!(
        op, CanvasOp::Line { color, .. } | CanvasOp::Arc { color, .. }
        if matches!(color, CanvasBrush::Solid(c) if c.role == Role::Focus)
    )));
    assert!(
        draft
            .primitives
            .iter()
            .any(|p| matches!(&p.paint, Paint::Text(t) if &*t.text.content == "编辑中"))
    );
    // 同一个原生编辑框保留草稿、选区和撤销栈。
    assert_eq!(focused.views.expanded.bottom, empty.views.expanded.bottom);
    let text = "行李清单\n充电器\n雨伞\n耳机\n水杯\n眼罩";
    // 鼠标按下触发提交，松开时仍要点到原地的图钉，不能因为正文变长而错位。
    commit(&host, &draft, text);
    let committed = next(&host);
    edit(&host, &draft, text, EditorEvent::Blur);
    let saved = next(&host);
    assert!(saved.views.expanded.background.is_none());
    assert_eq!(saved.views.expanded.bottom, committed.views.expanded.bottom);
    assert_eq!(
        button(&draft, "置顶 新记录").rect,
        button(&expanded(&saved), "置顶 行李清单").rect
    );
    click(&host, &draft, "置顶 新记录");
    let pinned = next(&host);
    assert_eq!(compact(&pinned), "行李清单");
    let list = tap(&host, &pinned, "返回列表");
    let opened = tap(&host, &list, "打开 行李清单");
    assert_eq!(opened.views.expanded.size, ExpandedSize::Xl);
    edit(&host, &expanded(&opened), text, EditorEvent::Focus);
    let focused = next(&host);
    assert!(focused.views.expanded.background.is_some());
    // 确认直接回列表，旧编辑框的 Blur 不会再投递。
    edit(&host, &expanded(&focused), text, EditorEvent::Submit);
    let opened = tap(&host, &next(&host), "打开 行李清单");
    assert!(opened.views.expanded.background.is_none());
    let todo = choose_kind(&host, &expanded(&opened), "待办");
    commit(&host, &expanded(&todo), "");
    let kept = next(&host);
    assert_eq!(body(&kept), text);
    let empty = tap(&host, &kept, "删除");
    assert_eq!(body(&empty), "");
    let restored = tap(&host, &empty, "撤销删除");
    assert_eq!(compact(&restored), "行李清单");
    let done = tap(&host, &restored, "完成 行李清单");
    assert!(!done.active);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn continuous_capture_reaches_older_groups_and_keeps_the_pin_visible() {
    let Some(files) = setup() else { return };
    let mut host = files.start();
    let mut draft = next(&host);
    present(&host, Some(Presentation::Expanded));
    for n in 1..=28 {
        let before = expanded(&draft);
        commit(&host, &before, &format!("记录 {n}"));
        let saved = next(&host);
        // 模拟在输入时按下「＋」触发失焦，松开仍命中同一个入口。
        assert_eq!(
            button(&before, "新建").rect,
            button(&expanded(&saved), "新建").rect
        );
        click(&host, &before, "新建");
        draft = next(&host);
        assert_eq!(body(&draft), "");
        if n == 4 {
            let list = tap(&host, &draft, "返回列表");
            let view = expanded(&list);
            assert_eq!(button(&view, "打开 记录 2").page, Some(0));
            assert_eq!(button(&view, "打开 记录 1").page, Some(1));
            draft = tap(&host, &list, "新建");
        }
    }
    let list = tap(&host, &draft, "返回列表");
    assert_eq!(compact(&list), "28");
    let view = expanded(&list);
    assert_eq!(button(&view, "更早记录").page, Some(7));
    assert_eq!(button(&view, "打开 记录 6").page, Some(7));
    let older = tap(&host, &list, "更早记录");
    // 末组五条记录与返回入口共用两页，翻页时不再单独替换顶行。
    let pager = older.views.expanded.bottom.as_ref().unwrap();
    let ViewKind::Pager {
        pages, generation, ..
    } = &pager.kind
    else {
        panic!("缺少分页器")
    };
    assert_eq!(pages.len(), 2);
    let view = expanded(&older);
    assert_eq!(button(&view, "打开 记录 5").page, Some(0));
    assert_eq!(button(&view, "打开 记录 2").page, Some(1));
    assert_eq!(button(&view, "较新记录").page, Some(1));
    assert!(host.route(StageEvent::PageChanged(PageChange {
        id: activity_id(),
        node: NodeId::Stable(Identity::Key(pager.common.key.clone().unwrap())),
        path: ViewPath {
            slot: Slot::Bottom,
            children: [].into(),
            generation: *generation
        },
        index: 1,
        key: pages[1].common.key.clone(),
    })));
    let detail = tap(&host, &older, "打开 记录 2");
    edit(&host, &expanded(&detail), "记录 2", EditorEvent::Submit);
    let last = next(&host);
    let picker = hold(&host, &expanded(&last), "打开 记录 2");
    let scheduled = tap(&host, &picker, "保存");
    // 编辑和新增提醒都要回到原页，不能因提醒改变整组的档位或行距。
    for snapshot in [&last, &scheduled] {
        assert!(matches!(
            &snapshot.views.expanded.bottom.as_ref().unwrap().kind,
            ViewKind::Pager {
                initial_page: 1,
                ..
            }
        ));
        assert_eq!(snapshot.views.expanded.size, ExpandedSize::L);
        let view = expanded(snapshot);
        let left = text_left(&view, "随手记");
        for n in 1..=5 {
            assert_eq!(text_left(&view, &format!("记录 {n}")), left);
        }
        let first = button(&view, "打开 记录 5").rect;
        let second = button(&view, "打开 记录 4").rect;
        assert_eq!(button(&view, "打开 记录 2").rect.y, first.y);
        assert_eq!(button(&view, "打开 记录 1").rect.y, second.y);
        // 单行标题的按钮收拢到文字周围，记录行距仍然是 56 + 2。
        assert_eq!(second.y - first.y, 58.);
        assert!(first.bottom() < second.y);
    }
    let pinned = tap(&host, &scheduled, "置顶 记录 1");
    assert_eq!(compact(&pinned), "记录 1");
    let view = expanded(&pinned);
    assert_eq!(button(&view, "打开 记录 1").path.slot, Slot::Center);
    assert_eq!(button(&view, "打开 记录 28").page, Some(0));
    let older = tap(&host, &pinned, "更早记录");
    let view = expanded(&older);
    assert_eq!(button(&view, "打开 记录 1").path.slot, Slot::Center);
    assert_eq!(button(&view, "打开 记录 2").page, Some(1));
    // 短页只有一条记录和导航，首行仍贴顶，提醒和置顶不改变标题列。
    assert_eq!(
        button(&view, "打开 记录 2").rect.y,
        button(&view, "打开 记录 5").rect.y
    );
    assert_eq!(text_left(&view, "记录 1"), text_left(&view, "记录 2"));
    let newer = tap(&host, &older, "较新记录");
    let task = hold(&host, &expanded(&newer), "新建");
    commit(&host, &expanded(&task), "下班取快递");
    let list = tap(&host, &next(&host), "返回列表");
    assert_eq!(button(&expanded(&list), "完成 下班取快递").page, Some(0));
    assert_eq!(compact(&list), "记录 1");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

fn block_journal() -> PathBuf {
    let journal = PathBuf::from(env::var_os("LOCALAPPDATA").unwrap())
        .join("Island/state/notes.sqlite3-journal");
    // 阻止 SQLite 创建回滚日志，模拟写入失败，无须改动本机目录权限。
    fs::create_dir(&journal).unwrap();
    journal
}

#[test]
fn write_failure_preserves_draft_and_last_saved_record() {
    let Some(files) = setup() else { return };
    let mut host = files.start();
    let draft = expanded(&next(&host));
    edit(&host, &draft, "", EditorEvent::Focus);
    commit(&host, &draft, "昨天");
    edit(&host, &draft, "昨天", EditorEvent::Blur);
    let saved = after_batch(&host);
    let journal = block_journal();
    let view = expanded(&saved);
    edit(&host, &view, body(&saved), EditorEvent::Focus);
    commit(&host, &view, "今天");
    edit(&host, &view, "今天", EditorEvent::Blur);
    let blocked = after_batch(&host);
    fs::remove_dir(journal).unwrap();
    let mut reader = files.start();
    let before = next(&reader);
    assert_eq!(body(&tap(&reader, &before, "打开 昨天")), "昨天");
    assert_eq!(reader.unload("notes"), UnloadResult::Exited);
    assert_eq!(body(&tap(&host, &blocked, "重试")), "今天");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
    let mut reopened = files.start();
    let after = next(&reopened);
    assert_eq!(body(&tap(&reopened, &after, "打开 今天")), "今天");
    assert_eq!(reopened.unload("notes"), UnloadResult::Exited);
}

#[test]
fn stale_entry_saves_a_plain_note_and_retires_old_buttons() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    next(&host);
    change(&mut host, toml::toml! { default_kind = "todo" });
    let pinned = tap(&host, &next(&host), "置顶 新记录");
    let draft = expanded(&pinned);
    edit(&host, &draft, "", EditorEvent::Focus);
    commit(&host, &draft, "旧稿");
    edit(&host, &draft, "旧稿", EditorEvent::Blur);
    let mut s = after_batch(&host);
    for label in [
        "编辑提醒 旧稿",
        "10 分钟后",
        "每周一",
        "每天",
        "保存",
        "返回列表",
        "完成 旧稿",
        "打开 旧稿",
    ] {
        s = tap(&host, &s, label);
    }
    let old = expanded(&s);
    let latest = "旧稿甲\n第一段 📝";
    edit(&host, &old, body(&s), EditorEvent::Focus);
    commit(&host, &old, latest);
    edit(&host, &old, latest, EditorEvent::Blur);
    assert_eq!(body(&after_batch(&host)), latest);

    // 同批重开时 EDIT 从旧帧入场。同代刷新已显示甲，原生框仍从「旧稿」追加乙。
    edit(&host, &old, body(&s), EditorEvent::Focus);
    assert_eq!(body(&next(&host)), latest);
    commit(&host, &old, "旧稿乙");
    edit(&host, &old, "旧稿乙", EditorEvent::Blur);
    for label in ["删除", "取消置顶 旧稿", "新建"] {
        click(&host, &old, label);
    }
    let notice = after_batch(&host);
    assert_eq!(notice.views.expanded.size, s.views.expanded.size);
    assert!(matches!(
        &notice.views.expanded.bottom.as_ref().unwrap().kind,
        ViewKind::ScrollText { content, .. } if &**content == "旧稿乙"
    ));
    text_left(&expanded(&notice), "改动已另存为便签");
    assert_eq!(compact(&notice), "旧稿甲");
    let copy = tap(&host, &notice, "查看");
    assert_eq!(body(&copy), "旧稿乙");
    assert!(copy.views.expanded.background.is_none());
    button(&expanded(&copy), "编辑提醒 旧稿乙");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    let mut host = start_at(&files, 0);
    let list = next(&host);
    let view = expanded(&list);
    assert_eq!(compact(&list), "旧稿甲");
    button(&view, "恢复 旧稿甲");
    button(&view, "编辑提醒 旧稿甲 每天 12月30日 00:05");
    button(&view, "编辑 旧稿乙");
    assert_eq!(
        button(&view, "打开 旧稿甲").id,
        inbox::button(&view, "open:1").id
    );
    assert_eq!(body(&tap(&host, &list, "打开 旧稿甲")), latest);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn missing_focus_after_reopen_retries_only_the_copy() {
    let Some(files) = setup() else { return };
    let mut host = files.start();
    let draft = expanded(&next(&host));
    // 丢失 Focus 不影响无 ID 的首次保存。旧帧输入恰好等于已保存正文时也不应写库。
    commit(&host, &draft, "第一稿");
    edit(&host, &draft, "第一稿", EditorEvent::Blur);
    let saved = expanded(&after_batch(&host));
    let journal = block_journal();
    edit(&host, &draft, "", EditorEvent::Focus);
    commit(&host, &draft, "第一稿");
    edit(&host, &draft, "第一稿", EditorEvent::Blur);
    assert_eq!(body(&after_batch(&host)), "第一稿");

    // 未改确认会先换页，旧 Blur 可能被丢弃；同 Key 再打开不能沿用上次的入场值。
    for kind in [EditorEvent::Focus, EditorEvent::Submit, EditorEvent::Blur] {
        edit(&host, &saved, "第一稿", kind);
    }
    let reopened = tap(&host, &after_batch(&host), "打开 第一稿");
    edit(&host, &saved, "第一稿", EditorEvent::Focus);
    commit(&host, &saved, "过期提交");
    let view = expanded(&reopened);
    for kind in [EditorEvent::Commit, EditorEvent::Submit, EditorEvent::Blur] {
        edit(&host, &view, "第二稿", kind);
    }
    let blocked = after_batch(&host);
    text_left(&expanded(&blocked), "改动尚未保存");
    fs::remove_dir(journal).unwrap();
    let notice = tap(&host, &blocked, "重试");
    assert_eq!(compact(&notice), "2");
    text_left(&expanded(&notice), "改动已另存为便签");
    assert_eq!(body(&tap(&host, &notice, "查看")), "第二稿");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    let mut host = files.start();
    let list = next(&host);
    assert_eq!(compact(&list), "2");
    button(&expanded(&list), "打开 第一稿");
    button(&expanded(&list), "打开 第二稿");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

// 从周一 23:55 推进本地时间。模拟睡眠后延迟投递，启动即到期的回调仍由真实消息泵派发。
fn start_at(files: &Fixture, minutes: u32) -> PluginHost {
    start_after(files, minutes * 60)
}

fn start_after(files: &Fixture, seconds: u32) -> PluginHost {
    let clock = r#"
local time, after = os.time, island.after
local now = time { year = 2026, month = 12, day = 28, hour = 23, min = 55, sec = 0 } + OFFSET
os.time = function(d) if d then return time(d) end; return now end
local pending
island.after = function(ms, callback)
  if ms == 0 then return after(ms, callback) end
  assert(not pending and ms > 0)
  pending = callback
  return { cancel = function() pending = nil end }
end
island.on("step", function(delta)
  if delta == "idle" then assert(not pending)
  else
    now = now + tonumber(delta) * 60
    local fire = assert(pending)
    pending = nil
    fire()
  end
  island.activity { id = "receipt" }
end)
"#;
    let mut source = SOURCE.to_owned();
    source.insert_str(
        source.find("]=]").unwrap() + 3,
        &clock.replace("OFFSET", &seconds.to_string()),
    );
    fs::write(files.dir.join("plugins/notes/init.lua"), source).unwrap();
    files.start()
}

fn action(host: &PluginHost, alert: &AlertSnapshot, key: &str) -> Box<ActivitySnapshot> {
    assert_eq!(&*alert.channel, "due");
    assert_eq!(alert.duration, Some(Duration::from_secs(12)));
    inbox::press(
        host,
        Owner::Alert(alert.id.clone()),
        &inbox::expanded(&alert.views),
        key,
    );
    assert_eq!(support::next(host), HostCommand::Dismiss(alert.id.clone()));
    next(host)
}

#[test]
fn once_snoozes_across_midnight_and_restarts_without_replaying() {
    let Some(files) = setup() else { return };
    let mut host = start_after(&files, 37);
    let empty = next(&host);
    let task = choose_kind(&host, &expanded(&empty), "待办");
    let before = expanded(&task);
    commit(&host, &before, "收衣服");
    let saved = expanded(&next(&host));
    assert_eq!(
        button(&before, "编辑提醒 新记录").rect,
        button(&saved, "编辑提醒 收衣服").rect
    );
    click(&host, &before, "编辑提醒 新记录");
    let picker = next(&host);
    assert_eq!(picker.views.expanded.size, ExpandedSize::Xl);
    let once = tap(&host, &picker, "10 分钟后");
    let detail = tap(&host, &once, "保存");
    let list = tap(&host, &detail, "返回列表");
    let day = json!({"from":"2026-12-29","to":"2026-12-30"});
    let checked = tap(&host, &list, "完成 收衣服");
    assert_eq!(
        tool(&host, "agenda", day.clone()).unwrap()["items"],
        json!([])
    );
    let list = tap(&host, &checked, "恢复 收衣服");
    assert_eq!(
        tool(&host, "agenda", day).unwrap()["items"][0]["time"],
        "00:05"
    );
    let picker = tap(&host, &list, "编辑提醒 收衣服 仅下次 明天 00:05");
    let list = tap(&host, &picker, "保存");
    let picker = tap(&host, &list, "编辑提醒 收衣服 仅下次 明天 00:05");
    let changed = roll(&host, &picker, "00时", 1);
    tap(&host, &changed, "取消设置");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    let mut host = start_after(&files, 9 * 60 + 37);
    let list = next(&host);
    button(&expanded(&list), "编辑提醒 收衣服 仅下次 今天 00:05");
    // 23:55:37 点「10 分钟后」，不能提前到 00:05:00。中途重开和保存也不能丢秒。
    assert!(inbox::step(&host, "0.5").is_empty());
    let commands = inbox::step(&host, "0.5");
    let [HostCommand::Alert(reminder), HostCommand::Upsert(_)] = &commands[..] else {
        panic!("单次提醒异常：{commands:?}")
    };
    let later = action(&host, reminder, "later");
    button(&expanded(&later), "编辑提醒 收衣服 仅下次 今天 00:15");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    // 宿主退出期间到期，重启补发一次。首屏快照可能与消费提醒后的快照合并。
    let mut host = start_at(&files, 21);
    let alert = loop {
        match support::next(&host) {
            HostCommand::Upsert(_) => continue,
            HostCommand::Alert(a) => break a,
            cmd => panic!("补发失败：{cmd:?}"),
        }
    };
    assert!(
        inbox::step(&host, "idle")
            .iter()
            .all(|cmd| matches!(cmd, HostCommand::Upsert(_)))
    );
    let done = action(&host, &alert, "ack");
    assert!(!done.active);
    assert_eq!(body(&done), "");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
    let mut host = start_at(&files, 30);
    let empty = next(&host);
    assert_eq!(body(&empty), "");
    button(&expanded(&empty), "已完成");
    assert!(inbox::step(&host, "idle").is_empty());
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn snooze_moves_an_unfinished_todo_to_its_new_local_day() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    after_batch(&host);
    let range = json!({"from":"2026-12-28","to":"2026-12-30"});
    let task = tool(
        &host,
        "create",
        json!({"text":"交接","remind_at":"2026-12-28T23:58"}),
    )
    .unwrap();
    next(&host);
    let rows = || tool(&host, "agenda", range.clone()).unwrap()["items"].clone();
    assert_eq!(rows()[0]["date"], "2026-12-28");
    let events = inbox::step(&host, "3");
    let [HostCommand::Alert(alert), HostCommand::Upsert(_)] = &events[..] else {
        panic!("到点提醒异常：{events:?}");
    };
    assert_eq!(rows(), json!([]));
    action(&host, alert, "later");
    assert_eq!(
        rows(),
        json!([{"id":task["item"]["id"],"title":"交接",
        "done":false,"date":"2026-12-29","time":"00:08"}])
    );
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn weekly_completion_keeps_pin_and_advances_once_after_sleep() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    let empty = next(&host);
    let task = choose_kind(&host, &expanded(&empty), "待办");
    let pinned = tap(&host, &task, "置顶 新记录");
    commit(&host, &expanded(&pinned), "跑步");
    let list = tap(&host, &next(&host), "返回列表");
    let mut picker = hold(&host, &expanded(&list), "打开 跑步");
    for label in ["10 分钟后", "每周一", "每周三", "每周五"] {
        picker = tap(&host, &picker, label);
    }
    let weekly = expanded(&picker);
    text_left(&weekly, "12月30日  周三");
    assert_eq!(
        weekly
            .primitives
            .iter()
            .filter(|p| matches!(p.paint, Paint::WheelPicker(_)))
            .count(),
        2
    );
    let list = tap(&host, &picker, "保存");
    let wednesday = "编辑提醒 跑步 每周一、三、五 12月30日 00:05";
    button(&expanded(&list), wednesday);
    let early = tap(&host, &list, "完成 跑步");
    button(
        &expanded(&early),
        "编辑提醒 跑步 每周一、三、五 1月1日 00:05",
    );
    let restored = tap(&host, &early, "恢复 跑步");
    button(&expanded(&restored), wednesday);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    let mut host = start_at(&files, 0);
    let list = next(&host);
    button(&expanded(&list), wednesday);
    // 一次跨过周三、周五两轮，下一次仍按周一而非按唤醒当天起算。
    let commands = inbox::step(&host, "4445");
    let [HostCommand::Alert(alert), HostCommand::Upsert(_)] = &commands[..] else {
        panic!("每周提醒异常：{commands:?}")
    };
    let done = action(&host, alert, "ack");
    assert_eq!(compact(&done), "跑步");
    button(&expanded(&done), "恢复 跑步");
    let monday = "编辑提醒 跑步 每周一、三、五 1月4日 00:05";
    button(&expanded(&done), monday);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);

    let mut host = start_at(&files, 4445);
    let list = next(&host);
    button(&expanded(&list), "恢复 跑步");
    let picker = tap(&host, &list, monday);
    let cleared = tap(&host, &picker, "关闭提醒");
    button(&expanded(&cleared), "完成 跑步");
    assert_eq!(compact(&cleared), "跑步");
    assert!(inbox::step(&host, "idle").is_empty());
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

// 和本机 MCP 入口一样，先按声明校验参数，再把实际插件的答复按输出 Schema 校验。
#[track_caller]
fn tool(host: &PluginHost, op: &str, args: Value) -> Result<Value, Failure> {
    let hub = host.mcp();
    let name = format!("todo_{op}");
    let entry = hub
        .entries()
        .into_iter()
        .find(|e| &*e.plugin == "notes" && *e.declaration.name == name)
        .unwrap_or_else(|| panic!("未登记 notes.{name}"));
    entry.declaration.validate_input(&args).unwrap();
    let (tx, rx) = mpsc::channel();
    let _call = hub.call(&entry, args, move |r| tx.send(r).unwrap())?;
    let Output::Tool { text, structured } = rx.recv_timeout(Duration::from_secs(5)).unwrap()?
    else {
        panic!("notes.{name} 应为工具")
    };
    assert!(!text.is_empty());
    assert!(entry.declaration.validate_output(structured.as_ref()));
    Ok(structured.unwrap())
}

#[test]
fn reminders_are_shared_by_the_editor_and_mcp_but_notes_stay_private() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    let empty = next(&host);
    commit(&host, &expanded(&empty), "私人便签");
    let note = next(&host);
    assert_eq!(host.mcp().entries().len(), 5);
    assert_eq!(tool(&host, "list", json!({})).unwrap()["items"], json!([]));
    // 已知普通便签的 ID 也不能通过待办工具修改它。
    assert!(matches!(
        tool(&host, "update", json!({"id":"1","text":"覆盖"})),
        Err(Failure::Rejected(_))
    ));
    let draft = hold(&host, &expanded(&note), "新建");
    commit(&host, &expanded(&draft), "提交报告\n私有备注");
    let mut s = next(&host);
    for label in ["编辑提醒 提交报告", "明天", "保存"] {
        s = tap(&host, &s, label);
    }
    let tomorrow = json!({"from":"2026-12-29","to":"2026-12-30"});
    let today = json!({"from":"2026-12-28","to":"2026-12-29"});
    assert_eq!(tool(&host, "agenda", today).unwrap()["items"], json!([]));
    let agenda = tool(&host, "agenda", tomorrow.clone()).unwrap();
    let id = &agenda["items"][0]["id"];
    assert!(id.is_string());
    assert_eq!(
        agenda["items"],
        json!([{"id":id,"title":"提交报告","date":"2026-12-29","time":"00:25","done":false}])
    );
    assert!(matches!(
        tool(&host, "update", json!({"id":id,"text":"编辑冲突"})),
        Err(Failure::Rejected(_))
    ));
    tap(&host, &s, "返回列表");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
    assert!(host.mcp().entries().is_empty());

    let mut host = start_at(&files, 0);
    let list = after_batch(&host);
    button(&expanded(&list), "打开 私人便签");
    assert_eq!(
        tool(&host, "agenda", tomorrow.clone()).unwrap()["items"],
        agenda["items"]
    );
    tool(&host, "update", json!({"id":id,"text":"发送报告"})).unwrap();
    button(&expanded(&next(&host)), "完成 发送报告");
    let done = json!({"id":id,"done":true});
    let first = tool(&host, "set_done", done.clone()).unwrap();
    assert!(!next(&host).active);
    let again = tool(&host, "set_done", done).unwrap();
    assert_eq!(again["item"], first["item"]);
    assert_eq!(first["item"]["done"], true);
    assert_eq!(tool(&host, "agenda", tomorrow).unwrap()["items"], json!([]));
    let completed = tool(&host, "list", json!({"done":true})).unwrap();
    assert_eq!(completed["items"], json!([first["item"]]));
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

// 用右邻控件定位，避免标题按钮缩回文字宽度时测试跟着缩到文字上。
fn press_list_space(
    host: &PluginHost,
    s: &ActivitySnapshot,
    neighbor: &str,
    long: bool,
) -> Box<ActivitySnapshot> {
    let (mut stage, mut now) = expanded_stage(host, s);
    let mut point = None;
    stage.draw_commands(|c| {
        if c.interactive
            && matches!(c.paint, Paint::Button(b) if b.accessible_name.as_deref() == Some(neighbor))
        {
            let mut p = c.rect.midpoint();
            p.x = c.rect.x - 16.;
            point = Some(p);
        }
    });
    let point = point.expect("缺少正文右侧按钮");
    stage.handle(Input::Down(point, Gesture::Left), now);
    if long {
        now += Duration::from_millis(500);
        stage.expire(now);
    }
    stage.handle(Input::Up(point), now);
    let mut actions = stage
        .drain_events()
        .filter(|e| matches!(e, StageEvent::Click { .. } | StageEvent::ButtonHold { .. }));
    let action = actions.next().expect("正文右侧空白没有响应");
    assert_eq!(matches!(action, StageEvent::ButtonHold { .. }), long);
    assert!(actions.next().is_none());
    assert!(host.route(action));
    next(host)
}

#[test]
fn list_text_column_accepts_blank_space_and_keeps_rounded_insets() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    after_batch(&host);
    tool(
        &host,
        "create",
        json!({"text":"提交设计稿","remind_at":"2026-12-29T18:43"}),
    )
    .unwrap();
    let single = next(&host);
    tool(&host, "create", json!({"text":"确认下周出差的交通、会议和住宿安排并发给团队成员\n核对参会名单","remind_at":"2027-12-11T15:00"})).unwrap();
    let two = next(&host);
    let alarm = "编辑提醒 提交设计稿 仅下次 明天 18:43";
    for view in [expanded(&single), expanded(&two)] {
        let gap = button(&view, alarm).rect.x - button(&view, "打开 提交设计稿").rect.right();
        assert!((0.0..=6.0).contains(&gap), "正文与提醒按钮的间隔 {gap}");
        for label in ["打开 提交设计稿", alarm] {
            let target = button(&view, label);
            assert!(matches!(&target.paint, Paint::Button(b) if b.plain && !b.bounds));
            let ink = view
                .primitives
                .iter()
                .filter(|p| p.parent_button.as_ref() == Some(&target.id))
                .map(|p| p.rect)
                .reduce(|a, b| a.union(b))
                .unwrap();
            let r = target.rect;
            assert!((10.0..=18.0).contains(&(ink.x - r.x)), "{label} 左侧留白");
            assert!(r.right() - ink.right() >= 10., "{label} 右侧留白不足");
            if label == alarm {
                assert!(r.right() - ink.right() <= 18., "提醒按钮右侧留白过大");
            }
            assert!(
                ink.y >= r.y + 4. && ink.bottom() <= r.bottom() - 4.,
                "{label} 上下留白不足"
            );
        }
    }
    let view = expanded(&two);
    assert_eq!(
        text_left(&view, "提交设计稿"),
        text_left(&view, "核对参会名单")
    );
    let editor = press_list_space(&host, &two, alarm, false);
    assert_eq!(body(&editor), "提交设计稿");
    tap(&host, &editor, "返回列表");
    tool(&host, "create", json!({"text":"书"})).unwrap();
    let three = next(&host);
    let view = expanded(&three);
    assert_eq!(text_left(&view, "书"), text_left(&view, "提交设计稿"));
    let picker = press_list_space(&host, &three, "置顶 书", true);
    let view = expanded(&picker);
    text_left(&view, "书");
    button(&view, "取消设置");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn list_shows_the_next_nonempty_line_and_reminder_or_completion_details() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    after_batch(&host);
    tool(
        &host,
        "create",
        json!({
            "text":"提交方案\n\n补充进度表\n核对预算", "remind_at":"2027-01-04T16:30"
        }),
    )
    .unwrap();
    let single = next(&host);
    let first = expanded(&single);
    assert_eq!(
        text_left(&first, "提交方案"),
        text_left(&first, "补充进度表")
    );
    text_left(&first, "16:30");
    text_left(&first, "2027年1月4日  周一");

    tool(
        &host,
        "create",
        json!({
            "text":"晨跑\n沿河慢跑五公里", "remind_at":"2026-12-29T07:30", "weekdays":[1,2,3,4,5]
        }),
    )
    .unwrap();
    let two = next(&host);
    let list = expanded(&two);
    let left = text_left(&list, "随手记");
    for line in ["晨跑", "沿河慢跑五公里", "提交方案", "补充进度表"] {
        assert_eq!(text_left(&list, line), left);
    }
    text_left(&list, "明天 07:30");
    text_left(&list, "周一至五");
    let pinned = tap(&host, &two, "置顶 晨跑");
    let view = expanded(&pinned);
    assert_eq!(
        text_left(&view, "沿河慢跑五公里"),
        text_left(&view, "提交方案")
    );
    let done = tap(&host, &pinned, "完成 提交方案");
    let history = tap(&host, &done, "已完成");
    let past = expanded(&history);
    text_left(&past, "补充进度表");
    text_left(&past, "23:55 完成");
    text_left(&past, "12月28日  周一");
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn reminder_wheels_share_one_page_and_only_commit_a_valid_instant() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    let empty = next(&host);
    let draft = choose_kind(&host, &expanded(&empty), "待办");
    commit(&host, &expanded(&draft), "月底对账");
    let editor = next(&host);
    let view = expanded(&editor);
    let body = view
        .primitives
        .iter()
        .find(|p| p.path.slot == Slot::Bottom)
        .unwrap();
    assert_eq!(button(&view, "返回列表").rect.x, body.rect.x);
    let picker = tap(&host, &editor, "编辑提醒 月底对账");
    let page = expanded(&picker);
    let year = page
        .primitives
        .iter()
        .find(|p| matches!(p.paint, Paint::WheelPicker(_)))
        .unwrap();
    assert_eq!(button(&page, "取消设置").rect.x, year.rect.x);
    let wheels = page
        .primitives
        .iter()
        .filter_map(|p| {
            let Paint::WheelPicker(w) = &p.paint else {
                return None;
            };
            assert!(p.rect.width >= 60. && p.rect.height >= 96.);
            Some(&*w.items[w.index])
        })
        .collect::<Vec<_>>();
    assert_eq!(wheels, ["2026年", "12月", "29日", "00时", "25分"]);
    text_left(&page, "明天 · 12月29日  周二  00:25");
    let past = tap(&host, &picker, "今天");
    let invalid = expanded(&past);
    text_left(&invalid, "请选择未来的提醒时间");
    assert!(invalid.primitives.iter().any(|p| matches!(&p.paint,
        Paint::Button(b) if b.disabled && b.accessible_name.as_deref() == Some("保存"))));
    let picker = tap(&host, &past, "30 分钟后");
    let end = roll(&host, &picker, "29日", 2);
    let leap = roll(&host, &end, "2026年", 2);
    let february = roll(&host, &leap, "12月", 2);
    text_left(&expanded(&february), "2028年2月29日  周二  00:25");
    let ordinary = roll(&host, &february, "2028年", 1);
    text_left(&expanded(&ordinary), "2029年2月28日  周三  00:25");
    let later = roll(&host, &ordinary, "00时", 9);
    let ready = roll(&host, &later, "25分", 5);
    let range = json!({"from":"2029-02-28","to":"2029-03-01"});
    assert_eq!(
        tool(&host, "agenda", range.clone()).unwrap()["items"],
        json!([])
    );
    let saved = tap(&host, &ready, "保存");
    let task = &tool(&host, "list", json!({})).unwrap()["items"][0];
    assert_eq!(task["remind_at"], "2029-02-28T09:30");
    let agenda = tool(&host, "agenda", range.clone()).unwrap();
    assert_eq!(agenda["items"][0]["time"], "09:30");
    let open = "编辑提醒 月底对账 仅下次 2月28日 09:30";
    let picker = tap(&host, &saved, open);
    let view = expanded(&picker);
    assert!(button(&view, "关闭提醒").rect.width >= 60.);
    assert!(button(&view, "保存").rect.width >= 60.);
    let changed = tap(&host, &picker, "一周后");
    let editor = tap(&host, &changed, "取消设置");
    assert_eq!(tool(&host, "agenda", range.clone()).unwrap(), agenda);
    let picker = tap(&host, &editor, open);
    tap(&host, &picker, "关闭提醒");
    assert_eq!(tool(&host, "agenda", range).unwrap()["items"], json!([]));
    let task = &tool(&host, "list", json!({})).unwrap()["items"][0];
    assert_eq!(task["title"], "月底对账");
    assert!(task.get("remind_at").is_none() && task.get("date").is_none());
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn agenda_includes_the_last_supported_reminder_day() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    after_batch(&host);
    tool(
        &host,
        "create",
        json!({"text":"年末","remind_at":"2101-12-31T12:30"}),
    )
    .unwrap();
    let day = tool(
        &host,
        "agenda",
        json!({"from":"2101-12-31","to":"2102-01-01"}),
    )
    .unwrap();
    assert_eq!(day["items"][0]["title"], "年末");
    assert!(matches!(
        tool(
            &host,
            "create",
            json!({"text":"超出范围","remind_at":"2102-01-01T12:30"})
        ),
        Err(Failure::Rejected(_))
    ));
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn editing_a_future_reminder_updates_its_calendar_time() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    after_batch(&host);
    let task = tool(
        &host,
        "create",
        json!({"text":"交报告","remind_at":"2027-01-04T16:30"}),
    )
    .unwrap();
    let picker = tap(&host, &next(&host), "编辑提醒 交报告 仅下次 1月4日 16:30");
    let changed = roll(&host, &picker, "30分", 1);
    let s = tap(&host, &changed, "保存");
    let saved = tool(&host, "list", json!({})).unwrap();
    assert_eq!(saved["items"][0]["date"], "2027-01-04");
    assert_eq!(saved["items"][0]["remind_at"], "2027-01-04T16:31");
    assert_eq!(saved["items"][0]["time"], "16:31");
    let editor = tap(&host, &s, "打开 交报告");
    choose_kind(&host, &expanded(&editor), "便签");
    assert_eq!(tool(&host, "list", json!({})).unwrap()["items"], json!([]));
    assert!(matches!(
        tool(
            &host,
            "set_done",
            json!({"id":task["item"]["id"],"done":true})
        ),
        Err(Failure::Rejected(_))
    ));
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn daily_agenda_pages_by_occurrence_and_rejects_stale_cursors() {
    let Some(files) = setup() else { return };
    let mut host = start_at(&files, 0);
    after_batch(&host);
    let created = tool(
        &host,
        "create",
        json!({
            "text":"晨跑","weekdays":[1,2,3,4,5,6,7],"remind_at":"2026-12-29T07:30"
        }),
    )
    .unwrap();
    let id = &created["item"]["id"];
    let range = json!({"from":"2026-12-29","to":"2027-03-01"});
    let first = tool(&host, "agenda", range.clone()).unwrap();
    // 插入普通便签会改变记录下标，不能改变待办版本或让续页重新从第一天开始。
    let draft = tap(&host, &next(&host), "新建");
    commit(&host, &expanded(&draft), "一条普通便签");
    tap(&host, &next(&host), "返回列表");
    let mut rest = range.clone();
    rest["cursor"] = first["next_cursor"].clone();
    let last = tool(&host, "agenda", rest.clone()).unwrap();
    assert_eq!(first["items"].as_array().unwrap().len(), 48);
    assert_eq!(last["items"].as_array().unwrap().len(), 14);
    assert!(last.get("next_cursor").is_none());
    assert_eq!(last["revision"], first["revision"]);
    assert_eq!(last["items"][13]["date"], "2027-02-28");
    let current = &first["items"][0];
    assert_eq!(current["time"], "07:30");
    assert!(current["occurrence_id"].is_string());
    assert_ne!(current["occurrence_id"], first["items"][1]["occurrence_id"]);
    assert!(matches!(
        tool(&host, "set_done", json!({"id":id,"done":true})),
        Err(Failure::Rejected(_))
    ));
    let done = json!({"id":id,"done":true,"occurrence_id":current["occurrence_id"]});
    let completed = tool(&host, "set_done", done.clone()).unwrap();
    assert_eq!(completed["item"]["done"], true);
    assert_eq!(
        tool(&host, "set_done", done).unwrap()["item"],
        completed["item"]
    );
    assert!(matches!(
        tool(&host, "agenda", rest),
        Err(Failure::Rejected(_))
    ));
    let after = tool(&host, "agenda", range).unwrap();
    assert_eq!(after["items"][0], first["items"][1]);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn protocol_client_and_mcp_observe_only_committed_changes() {
    let Some(files) = setup() else { return };
    files.plugin(
        "consumer",
        r#"
local services = require "island.services"
local link
local function report(id, bytes)
  island.activity { id = id, view = function()
    return { compact = { leading = island.ui.text(bytes) } }
  end }
end
island.on("probe", function(data)
  if not link then
    local view = services.snapshot { protocol = "nodelane.todo/1" }
    local provider = assert(view.plugins[1])
    link = assert(services.bind(provider.registered[1].instance))
    assert(link:subscribe("changed", function(bytes) report("changed", bytes) end))
  end
  local op, payload = data:match("^(%S+) (.*)$")
  assert(link:call(op, payload, {}, function(bytes, err) report("reply", assert(bytes, err)) end))
end)
"#,
    );
    let mut host = start_at(&files, 0);
    after_batch(&host);
    let request = |op: &str, payload: &str| {
        assert!(host.send(
            "consumer",
            PluginEvent::Custom {
                name: "probe".into(),
                payload: Some(format!("{op} {payload}").into_bytes()),
            }
        ));
    };
    // 一次写入的界面、答复和通知来自两个消息泵，不能假定交付顺序。
    let receive = |count| {
        let mut out = BTreeMap::new();
        for _ in 0..count {
            let HostCommand::Upsert(s) = support::next(&host) else {
                panic!("缺少待办回执")
            };
            let value = if s.id == activity_id() {
                json!(compact(&s))
            } else {
                assert_eq!(&*s.id.plugin, "consumer");
                serde_json::from_str(&compact(&s)).unwrap()
            };
            assert!(out.insert(s.id.id.to_string(), value).is_none());
        }
        out
    };
    request("list", "{}");
    let before = receive(1);
    assert_eq!(before["reply"]["items"], json!([]));
    // 写入只接受提醒时间。旧客户端传合法的独立日期也应明确报错。
    for (op, args) in [
        ("create", json!({"text":"旧请求","date":"2027-01-03"})),
        ("update", json!({"id":"1","date":"2027-01-03"})),
    ] {
        let name = format!("todo_{op}");
        let entry = host
            .mcp()
            .entries()
            .into_iter()
            .find(|e| *e.declaration.name == name)
            .unwrap();
        assert!(entry.declaration.validate_input(&args).is_err());
        request(op, &args.to_string());
        assert_eq!(receive(1)["reply"]["error"], "invalid_arguments");
    }
    for (op, payload, error) in [
        ("delete", "{}", "unsupported_operation"),
        ("create", "{", "invalid_arguments"),
        (
            "create",
            r#"{"text":"错误","remind_at":"2027-02-29T12:00"}"#,
            "invalid_arguments",
        ),
        (
            "agenda",
            r#"{"from":"2026-12-28","to":"2027-03-01"}"#,
            "invalid_arguments",
        ),
        ("set_done", r#"{"id":"123","done":true}"#, "not_found"),
    ] {
        request(op, payload);
        assert_eq!(receive(1)["reply"]["error"], error, "{op}");
    }
    let create = r#"{"text":"交付 \"海岛\" 🏝\n内部备注","remind_at":"2027-01-02T16:00"}"#;
    let journal = block_journal();
    request("create", create);
    assert_eq!(receive(1)["reply"]["error"], "unavailable");
    fs::remove_dir(journal).unwrap();
    assert_eq!(tool(&host, "list", json!({})).unwrap(), before["reply"]);
    request("create", create);
    let created = receive(3);
    let reply = &created["reply"];
    assert_eq!(created["notes"], "1");
    assert_eq!(created["changed"], json!({"revision":reply["revision"]}));
    assert!(reply["revision"].as_u64().unwrap() > before["reply"]["revision"].as_u64().unwrap());
    assert_eq!(reply["item"]["title"], "交付 \"海岛\" 🏝");
    let range = json!({"from":"2027-01-02","to":"2027-01-03"});
    request("agenda", &range.to_string());
    let agenda = receive(1);
    assert_eq!(
        agenda["reply"],
        tool(&host, "agenda", range.clone()).unwrap()
    );
    assert_eq!(agenda["reply"]["items"][0]["date"], "2027-01-02");
    assert_eq!(agenda["reply"]["items"][0]["time"], "16:00");
    assert!(!agenda["reply"].to_string().contains("内部备注"));

    let edit = json!({"id":reply["item"]["id"],"remind_at":""});
    let saved = tool(&host, "update", edit).unwrap();
    assert_eq!(
        saved["item"],
        json!({"id":reply["item"]["id"],"title":reply["item"]["title"],"done":false})
    );
    let changes = receive(2);
    assert_eq!(changes["changed"], json!({"revision":saved["revision"]}));
    assert_eq!(changes["notes"], "1");
    request("agenda", &range.to_string());
    assert_eq!(receive(1)["reply"]["items"], json!([]));
    request("list", r#"{"done":false}"#);
    assert_eq!(receive(1)["reply"]["items"], json!([saved["item"]]));

    // 从随手记本身勾选也应通知同一个消费者。
    present(&host, Some(Presentation::Expanded));
    preview::check(&host, "notes", "notes", "产品评审");
    present(&host, Some(Presentation::Compact));
    click(&host, &expanded(&next(&host)), "完成 交付 \"海岛\" 🏝");
    let checked = receive(2);
    request("list", r#"{"done":true}"#);
    let list = receive(1);
    assert_eq!(checked["changed"]["revision"], list["reply"]["revision"]);
    assert_eq!(list["reply"]["items"][0]["id"], reply["item"]["id"]);
    assert_eq!(host.unload("consumer"), UnloadResult::Exited);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn legacy_dates_never_schedule_tasks_and_fired_reminders_leave_the_calendar() {
    let Some(files) = setup() else { return };
    let state = PathBuf::from(env::var_os("LOCALAPPDATA").unwrap()).join("Island/state");
    fs::create_dir_all(&state).unwrap();
    // SAFETY: FFI 只调用系统 SQLite，在隔离子进程的临时目录中创建旧版数据库。
    unsafe { mlua::Lua::unsafe_new() }
        .load(
            r#"
local ffi = require "ffi"
ffi.cdef [[
  int sqlite3_open(const char *, void **);
  int sqlite3_exec(void *, const char *, void *, void *, void *);
  int sqlite3_close(void *);
]]
local sql, db = ffi.load("winsqlite3"), ffi.new("void *[1]")
assert(sql.sqlite3_open(..., db) == 0)
local due = os.time {year=2026,month=12,day=29,hour=0,min=5,sec=0}
local seed = [[CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, body TEXT,
  todo INTEGER, done INTEGER, pinned INTEGER, remind_at INTEGER, weekdays INTEGER,
  due INTEGER, previous INTEGER, checked INTEGER, planned TEXT NOT NULL DEFAULT '');
  INSERT INTO notes VALUES (1,'回信',1,0,0,5,0,%d,0,0,'2026-12-30'),
    (2,'便签',0,0,0,0,0,0,0,0,''), (3,'核对票据',1,0,0,0,0,0,0,0,'2026-12-29');]]
assert(sql.sqlite3_exec(db[0], seed:format(due), nil, nil, nil) == 0)
assert(sql.sqlite3_close(db[0]) == 0)
"#,
        )
        .call::<()>(state.join("notes.sqlite3").to_str().unwrap())
        .unwrap();
    let mut host = start_at(&files, 0);
    after_batch(&host);
    let range = json!({"from":"2026-12-29","to":"2026-12-31"});
    let before = tool(&host, "agenda", range.clone()).unwrap();
    assert_eq!(before["items"].as_array().unwrap().len(), 1);
    assert_eq!(before["items"][0]["title"], "回信");
    assert_eq!(before["items"][0]["date"], "2026-12-29");
    assert_eq!(before["items"][0]["time"], "00:05");
    assert!(matches!(inbox::step(&host, "10")[0], HostCommand::Alert(_)));
    let after = tool(&host, "agenda", range.clone()).unwrap();
    assert_eq!(after["items"], json!([]));
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
    let mut host = start_at(&files, 11);
    after_batch(&host);
    assert_eq!(tool(&host, "agenda", range).unwrap()["items"], json!([]));
    assert_eq!(
        tool(&host, "list", json!({})).unwrap()["items"],
        json!([
            {"id":"3","title":"核对票据","done":false},
            {"id":"1","title":"回信","done":false}
        ])
    );
    assert!(inbox::step(&host, "idle").is_empty());
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}

#[test]
fn mcp_writes_reach_the_running_calendar_through_the_public_protocol() {
    let Some(files) = setup() else { return };
    install(&files, "clock");
    fs::write(
        files.dir.join("config.toml"),
        "[plugins.clock.settings]\nsync_holidays = false\n",
    )
    .unwrap();
    // 两个独立 VM 使用同一固定日期，不模拟服务发现、MCP 或通知。
    let path = files.dir.join("plugins/clock/init.lua");
    let mut clock = fs::read_to_string(&path).unwrap();
    clock.insert_str(
        clock.find("]=]").unwrap() + 3,
        "\nlocal time = os.time\nlocal now = time {year=2026,month=12,day=28,hour=12}\n\
         os.time = function(d) if d then return time(d) end return now end\n",
    );
    fs::write(path, clock).unwrap();
    let mut host = start_at(&files, 0);
    let clock_id = ActivityId::new("clock", "clock");
    // 首张快照有可能比同代 MCP 入口的正式发布更早到达。
    preview::check(&host, "notes", "notes", "产品评审");
    preview::check(&host, "clock", "clock", "15:39:36");
    assert!(host.send(
        "clock",
        PluginEvent::Presentation("clock".into(), Some(Presentation::Expanded))
    ));
    let calendar = |expected: &str| {
        for _ in 0..10 {
            let cmd = support::next(&host);
            let HostCommand::Upsert(s) = cmd else {
                panic!("日历回调错误 {cmd:?}")
            };
            if s.id == clock_id {
                let view = expanded(&s);
                if inbox::labels(&view).iter().any(|t| t.contains(expected)) {
                    return view;
                }
            }
        }
        panic!("日历未更新为 {expected}");
    };
    let original = calendar("2026.12");
    let created = tool(
        &host,
        "create",
        json!({"text":"送样\n内部信息", "remind_at":"2026-12-28T23:58"}),
    )
    .unwrap();
    let updated = calendar("送样");
    assert!(inbox::labels(&updated).contains(&"23:58"));
    let summary = button(&updated, "查看12月28日待办");
    assert!(host.route(StageEvent::Click {
        serial: 1,
        owner: Owner::Activity(clock_id.clone()),
        node: summary.id.clone(),
        path: summary.path.clone(),
        toggle: None,
    }));
    let list = calendar("随手记");
    assert!(inbox::labels(&list).contains(&"23:58"));
    assert!(inbox::labels(&list).contains(&"送样"));
    assert!(!inbox::labels(&list).iter().any(|t| t.contains("内部信息")));
    tool(
        &host,
        "update",
        json!({"id":created["item"]["id"],"remind_at":"2026-12-28T23:59"}),
    )
    .unwrap();
    let changed = calendar("23:59");
    assert!(!inbox::labels(&changed).contains(&"23:58"));
    tool(
        &host,
        "set_done",
        json!({"id":created["item"]["id"], "done":true}),
    )
    .unwrap();
    assert_eq!(
        inbox::labels(&calendar("2026.12")),
        inbox::labels(&original)
    );
    assert_eq!(host.unload("clock"), UnloadResult::Exited);
    assert_eq!(host.unload("notes"), UnloadResult::Exited);
}
