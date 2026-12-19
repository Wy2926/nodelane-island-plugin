//! 用隔离的本机目录与真实 SQLite 回放月历、日程、待办、便签和提醒。
#[allow(dead_code)]
#[path = "common/activity.rs"]
mod activity;
#[path = "common/appdata.rs"]
mod appdata;
#[allow(dead_code)]
#[path = "common/inbox.rs"]
mod inbox;
#[path = "common/preview.rs"]
mod preview;
#[allow(dead_code)]
#[path = "runtime/support.rs"]
mod support;

use activity::{button, change, click, expanded};
use island_core::{
    activity::{ActivityId, ActivitySnapshot, AlertSnapshot, HostCommand},
    arbiter::Owner,
    layout::{Layout, Paint, Slot},
    stage::{StageEvent, TextEdit},
    view::{EditorEvent, ViewKind},
};
use island_script::{PluginHost, UnloadResult};
use std::{env, fs, path::PathBuf};
use support::{Fixture, next};

const SOURCE: &str = include_str!("../../../plugins/planner.lua");

const CLOCK: &str = r#"
local real_time = os.time
local now = real_time { year = 2026, month = 12, day = 19, hour = 10, min = 0, sec = 0 } + OFFSET * 60
os.time = function(d) if d then return real_time(d) end return now end
"#;

const TIMERS: &str = r#"
local real_time = os.time
local now = real_time { year = 2026, month = 12, day = 19, hour = 8, min = 0, sec = 0 }
os.time = function(d) if d then return real_time(d) end return now end
local pending
island.after = function(ms, callback)
  assert(ms > 0 and ms <= 3600000 and not pending)
  pending = callback
  return { cancel = function() pending = nil end }
end
island.on("step", function(arg)
  if arg == "idle" then assert(not pending)
  else
    now = now + tonumber(arg) * 60
    local fire = assert(pending)
    pending = nil
    fire()
  end
  island.activity { id = "receipt" }
end)
"#;

fn activity_id() -> ActivityId {
    ActivityId::new("planner", "planner")
}

fn write_source(files: &Fixture, extra: Option<&str>) {
    let plugins = files.dir.join("plugins");
    let mut source = SOURCE.to_owned();
    if let Some(extra) = extra {
        let pos = source.find("]]").unwrap() + 2;
        source.insert_str(pos, extra);
    }
    fs::write(plugins.join("planner.lua"), source).unwrap();
}

fn setup_with(extra: Option<&str>) -> Option<Fixture> {
    let files = Fixture::shadow();
    if !appdata::isolated(&files.dir).unwrap() {
        return None;
    }
    let plugins = files.dir.join("plugins");
    write_source(&files, extra);
    fs::create_dir(plugins.join("planner.store")).unwrap();
    fs::copy(
        "../../plugins/planner.store/icon.png",
        plugins.join("planner.store/icon.png"),
    )
    .unwrap();
    Some(files)
}

fn setup() -> Option<Fixture> {
    setup_with(Some(&CLOCK.replace("OFFSET", "0")))
}

fn setup_at(offset_minutes: i32) -> Option<Fixture> {
    setup_with(Some(&CLOCK.replace("OFFSET", &offset_minutes.to_string())))
}

fn setup_timers() -> Option<Fixture> {
    setup_with(Some(TIMERS))
}

fn next_activity(host: &PluginHost) -> Box<ActivitySnapshot> {
    match next(host) {
        HostCommand::Upsert(s) if s.id == activity_id() => s,
        other => panic!("日历待办发布异常：{other:?}"),
    }
}

fn view(s: &ActivitySnapshot) -> Layout {
    expanded(s)
}

fn has(layout: &Layout, text: &str) -> bool {
    layout.primitives.iter().any(|p| match &p.paint {
        Paint::Text(t) => t.text.content.contains(text),
        _ => false,
    })
}

fn has_choice(layout: &Layout, label: &str) -> bool {
    layout
        .primitives
        .iter()
        .any(|p| matches!(&p.paint, Paint::Choice(c) if &*c.label == label))
}

fn body(s: &ActivitySnapshot) -> &str {
    match &s.views.expanded.bottom.as_ref().unwrap().kind {
        ViewKind::TextEditor { content, .. } => content,
        _ => panic!("没有正文编辑框"),
    }
}

fn edit(host: &PluginHost, layout: &Layout, text: &str, kind: EditorEvent) {
    let node = layout
        .primitives
        .iter()
        .find(|p| p.path.slot == Slot::Bottom)
        .expect("缺少底部编辑框");
    assert!(matches!(&node.paint, Paint::ScrollText(r) if r.editor.is_some()));
    assert!(host.route(StageEvent::TextEditor(TextEdit {
        id: activity_id(),
        node: node.id.clone(),
        path: node.path.clone(),
        text: text.into(),
        selection: Default::default(),
        kind,
    })));
}

fn commit(host: &PluginHost, layout: &Layout, text: &str) {
    edit(host, layout, text, EditorEvent::Commit);
}

fn submit(host: &PluginHost, layout: &Layout, text: &str) {
    edit(host, layout, text, EditorEvent::Submit);
}

fn choose(host: &PluginHost, snapshot: &ActivitySnapshot, label: &str) {
    let layout = view(snapshot);
    let option = layout
        .primitives
        .iter()
        .find(|p| matches!(&p.paint, Paint::Choice(c) if &*c.label == label))
        .unwrap_or_else(|| panic!("缺少选项：{label}"));
    assert!(host.route(StageEvent::Click {
        owner: Owner::Activity(activity_id()),
        node: option.id.clone(),
        path: option.path.clone(),
        toggle: None,
    }));
}

fn tap(host: &PluginHost, snapshot: &ActivitySnapshot, label: &str) -> Box<ActivitySnapshot> {
    click(host, &view(snapshot), label);
    next_activity(host)
}

#[test]
fn calendar_events_todos_notes_persist_and_convert() {
    let Some(files) = setup() else { return };
    let mut host = files.start();
    let month = next_activity(&host);
    let grid = view(&month);
    assert!(has(&grid, "2026年12月"));
    assert!(has(&grid, "今天"));
    preview::check(&host, "planner", "planner", "产品评审");
    preview::check(&host, "planner", "reminder", "团队周会");

    click(&host, &grid, "选择 2026-12-20");
    let day = next_activity(&host);
    let day_view = view(&day);
    assert!(has(&day_view, "12月20日 周日"));
    for label in ["日程", "待办", "便签"] {
        assert!(has_choice(&day_view, label), "当天缺少 {label}");
    }
    assert!(has(&day_view, "当天没有日程"));

    let editor_snap = tap(&host, &day, "添加日程");
    assert!(has(&view(&editor_snap), "添加日程"));
    commit(&host, &view(&editor_snap), "团队周会\n同步本周进展");
    let options = tap(&host, &editor_snap, "设置时间与重复");
    assert!(has(&view(&options), "时间与重复"));
    assert!(has(&view(&options), "09:00–10:00"));
    let longer = tap(&host, &options, "延长15分钟");
    assert!(has(&view(&longer), "09:00–10:15"));
    let events = tap(&host, &longer, "保存日程");
    let events_view = view(&events);
    assert!(has(&events_view, "团队周会") && has(&events_view, "09:00–10:15"));

    let detail = tap(&host, &events, "打开日程 团队周会");
    assert_eq!(body(&detail), "团队周会\n同步本周进展");
    let back = tap(&host, &detail, "返回当天");
    assert!(has(&view(&back), "团队周会"));

    choose(&host, &back, "待办");
    let todos_tab = next_activity(&host);
    assert!(has(&view(&todos_tab), "当天没有待办"));
    let todo_new = tap(&host, &todos_tab, "添加待办");
    submit(&host, &view(&todo_new), "买牛奶");
    let todos = next_activity(&host);
    assert!(has(&view(&todos), "买牛奶"));
    button(&view(&todos), "完成待办 买牛奶");

    let todo_edit = tap(&host, &todos, "编辑待办 买牛奶");
    let converted = tap(&host, &todo_edit, "转为日程");
    assert!(has(&view(&converted), "添加日程"));
    let converted_options = tap(&host, &converted, "设置时间与重复");
    let converted_saved = tap(&host, &converted_options, "保存日程");
    assert!(has(&view(&converted_saved), "买牛奶"));
    choose(&host, &converted_saved, "待办");
    let no_todos = next_activity(&host);
    assert!(has(&view(&no_todos), "当天没有待办"));

    choose(&host, &no_todos, "便签");
    let notes = next_activity(&host);
    assert_eq!(body(&notes), "");
    commit(&host, &view(&notes), "今天记得复盘");
    let month_back = tap(&host, &notes, "返回月历");
    assert!(has(&view(&month_back), "2026年12月"));
    let next_month = tap(&host, &month_back, "下个月");
    assert!(has(&view(&next_month), "2027年1月"));
    let prev_month = tap(&host, &next_month, "上个月");
    click(&host, &view(&prev_month), "选择 2026-12-20");
    let notes_again = next_activity(&host);
    assert_eq!(body(&notes_again), "今天记得复盘");
    assert_eq!(host.unload("planner"), UnloadResult::Exited);

    let mut host = files.start();
    let reopened = next_activity(&host);
    click(&host, &view(&reopened), "选择 2026-12-20");
    let day = next_activity(&host);
    assert!(has(&view(&day), "团队周会") && has(&view(&day), "买牛奶"));
    choose(&host, &day, "便签");
    let saved_note = next_activity(&host);
    assert_eq!(body(&saved_note), "今天记得复盘");
    assert_eq!(host.unload("planner"), UnloadResult::Exited);
}

fn alert_layout(alert: &AlertSnapshot) -> Layout {
    inbox::expanded(&alert.views)
}

fn find_alert(commands: &[HostCommand]) -> Option<Box<AlertSnapshot>> {
    commands.iter().find_map(|cmd| match cmd {
        HostCommand::Alert(a) => Some(a.clone()),
        _ => None,
    })
}

fn press_alert(host: &PluginHost, alert: &AlertSnapshot, key: &str) {
    let layout = alert_layout(alert);
    inbox::press(host, Owner::Alert(alert.id.clone()), &layout, key);
}

fn next_alert(host: &PluginHost) -> Box<AlertSnapshot> {
    loop {
        match next(host) {
            HostCommand::Alert(a) => return a,
            HostCommand::Upsert(_) => continue,
            other => panic!("日程提醒异常：{other:?}"),
        }
    }
}

#[test]
fn reminder_snoozes_and_missed_reminder_is_recovered_on_start() {
    let Some(files) = setup_timers() else { return };
    let mut host = files.start();
    let month = next_activity(&host);
    let day = tap(&host, &month, "选择 2026-12-19");
    let created = tap(&host, &day, "添加日程");
    commit(&host, &view(&created), "站会");
    let options = tap(&host, &created, "设置时间与重复");
    let saved = tap(&host, &options, "保存日程");
    assert!(has(&view(&saved), "站会"));

    // 默认提前 15 分钟提醒：08:00 添加 09:00 日程，08:45 触发。
    let commands = inbox::step(&host, "45");
    let alert = find_alert(&commands).expect("缺少站会提醒");
    assert_eq!(&*alert.channel, "reminder");
    let alert_view = alert_layout(&alert);
    assert!(has(&alert_view, "站会") && has(&alert_view, "今天 09:00–10:00"));
    press_alert(&host, &alert, "reminder-snooze");
    assert_eq!(next(&host), HostCommand::Dismiss(alert.id.clone()));

    let commands = inbox::step(&host, "10");
    let again = find_alert(&commands).expect("缺少稍后提醒");
    assert_eq!(again.id, alert.id);
    press_alert(&host, &again, "reminder-view");
    assert_eq!(next(&host), HostCommand::Dismiss(again.id.clone()));
    let shown = next_activity(&host);
    assert!(has(&view(&shown), "站会") && has_choice(&view(&shown), "日程"));
    assert_eq!(host.unload("planner"), UnloadResult::Exited);

    // 插件停用期间错过提醒，启动后仍在日程结束前补发一次。
    drop(host);
    let later = format!("{}\nlocal offset = 55 * 60\nnow = now + offset\n", TIMERS);
    write_source(&files, Some(&later));
    let mut host = files.start();
    let _initial = next_activity(&host);
    let missed = next_alert(&host);
    assert!(has(&alert_layout(&missed), "站会"));
    assert_eq!(host.unload("planner"), UnloadResult::Exited);
}

#[test]
fn recurring_event_occurrence_delete() {
    let Some(files) = setup_at(24 * 60) else {
        return;
    };
    let mut host = files.start();
    let month = next_activity(&host);
    assert!(has(&view(&month), "2026年12月"));
    click(&host, &view(&month), "选择 2026-12-20");
    let day = next_activity(&host);
    assert!(has(&view(&day), "12月20日 周日"));

    let editor_snap = tap(&host, &day, "添加日程");
    commit(&host, &view(&editor_snap), "晨会");
    let options = tap(&host, &editor_snap, "设置时间与重复");
    let daily = tap(&host, &options, "切换重复");
    assert!(has(&view(&daily), "每天"));
    let saved = tap(&host, &daily, "保存日程");
    assert!(has(&view(&saved), "晨会"));

    let next_day = tap(&host, &saved, "后一天");
    assert!(has(&view(&next_day), "晨会"));
    let opened = tap(&host, &next_day, "打开日程 晨会");
    let delete_menu = tap(&host, &opened, "删除日程");
    assert!(has(&view(&delete_menu), "删除重复日程"));
    let removed = tap(&host, &delete_menu, "仅删除本次");
    assert!(has(&view(&removed), "当天没有日程"));
    let previous_day = tap(&host, &removed, "前一天");
    assert!(has(&view(&previous_day), "晨会"));
    assert_eq!(host.unload("planner"), UnloadResult::Exited);
}

#[test]
fn rollover_moves_overdue_todo_and_done_modes_filter() {
    let Some(files) = setup_at(24 * 60) else {
        return;
    };
    let mut host = files.start();
    let month = next_activity(&host);
    click(&host, &view(&month), "选择 2026-12-20");
    let day = next_activity(&host);
    assert!(has(&view(&day), "12月20日 周日"));
    choose(&host, &day, "待办");
    let todos = next_activity(&host);
    let todo_new = tap(&host, &todos, "添加待办");
    submit(&host, &view(&todo_new), "交报告");
    let todo_saved = next_activity(&host);
    assert!(has(&view(&todo_saved), "交报告"));

    // 把待办改到昨天：默认留在原来那天，不显示在今天。
    let edit = tap(&host, &todo_saved, "编辑待办 交报告");
    let picker = tap(&host, &edit, "选择待办日期");
    assert!(has(&view(&picker), "选择待办日期"));
    click(&host, &view(&picker), "选择日期 2026-12-19");
    let picked = next_activity(&host);
    assert!(has(&view(&picked), "12月19日"));
    let saved = tap(&host, &picked, "保存待办");
    assert!(!has(&view(&saved), "交报告"));

    change(&mut host, toml::toml! { rollover = "today" });
    let rolled = next_activity(&host);
    let rolled_view = view(&rolled);
    assert!(has(&rolled_view, "交报告") && has(&rolled_view, "逾期"));

    let done = tap(&host, &rolled, "完成待办 交报告");
    assert!(has(&view(&done), "交报告"));
    button(&view(&done), "恢复待办 交报告");
    change(&mut host, toml::toml! { todo_done = "hide" });
    let hidden = next_activity(&host);
    assert!(!has(&view(&hidden), "交报告"));
    change(&mut host, toml::toml! { todo_done = "bottom" });
    let shown = next_activity(&host);
    assert!(has(&view(&shown), "交报告"));
    assert_eq!(host.unload("planner"), UnloadResult::Exited);
}

#[test]
fn all_day_event_saves_and_keeps_full_day_window() {
    let Some(files) = setup_at(24 * 60) else {
        return;
    };
    let mut host = files.start();
    let month = next_activity(&host);
    click(&host, &view(&month), "选择 2026-12-21");
    let day = next_activity(&host);
    let created = tap(&host, &day, "添加日程");
    commit(&host, &view(&created), "休假");
    let options = tap(&host, &created, "设置时间与重复");
    let all_day = tap(&host, &options, "全天日程");
    assert!(has(&view(&all_day), "全天日程不设具体时间"));
    let events = tap(&host, &all_day, "保存日程");
    assert!(has(&view(&events), "全天") && has(&view(&events), "休假"));
    let opened = tap(&host, &events, "打开日程 休假");
    let options = tap(&host, &opened, "设置时间与重复");
    assert!(has(&view(&options), "全天日程不设具体时间"));
    assert_eq!(host.unload("planner"), UnloadResult::Exited);
}

#[test]
fn unreadable_database_shows_retry_without_overwriting() {
    let Some(files) = setup_at(24 * 60) else {
        return;
    };
    let root = PathBuf::from(env::var_os("LOCALAPPDATA").unwrap());
    let state = root.join("Island/state");
    fs::create_dir_all(state.join("planner.sqlite3")).unwrap();
    let mut host = files.start();
    let failed = next_activity(&host);
    assert!(has(&view(&failed), "无法读取日历待办数据"));
    fs::remove_dir(state.join("planner.sqlite3")).unwrap();
    let recovered = tap(&host, &failed, "重试");
    assert!(has(&view(&recovered), "2026年12月"));
    assert_eq!(host.unload("planner"), UnloadResult::Exited);
}
