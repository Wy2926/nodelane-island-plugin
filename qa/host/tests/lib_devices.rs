//! Exercise the distributed island.devices DLL through LuaJIT and the headless PluginHost.
#[allow(dead_code)]
#[path = "common/watch.rs"]
mod watch;

use mlua::Lua;
use std::{
    ffi::{CStr, c_char, c_int},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc,
    },
    thread,
    time::{Duration, Instant},
};
use watch::{API, Files, Result, busy_pairs, mock_vm, module_files, vm};

const MODULE: &str = "devices";

const CHECK_ROWS: &str = r#"
    local kinds = {
        headphones=true, speaker=true, microphone=true, phone=true, camera=true,
        bluetooth=true, mouse=true, keyboard=true, gamepad=true, wireless=true
    }
    local part_names = { left=true, right=true, case=true }
    function check_rows(rows, changes)
        assert(type(rows) == "table", "expected a device array")
        local count = 0
        for _ in next, rows do count = count + 1 end
        -- Counting all keys first also detects holes and non-array keys that ipairs would skip.
        for i = 1, count do
            local row = rawget(rows, i)
            assert(type(row) == "table", "missing device at index " .. i)
            assert(type(row.id) == "string" and #row.id > 0, "device.id")
            assert(type(row.name) == "string" and #row.name > 0, "device.name")
            assert(kinds[row.kind], "device.kind: " .. tostring(row.kind))
            assert(type(row.bluetooth) == "boolean", "device.bluetooth")
            assert(type(row.connected) == "boolean", "device.connected")
            local battery = row.battery
            assert(battery == nil or (type(battery) == "number" and battery % 1 == 0
                and battery >= 0 and battery <= 100), "device.battery")
            assert(row.charging == nil or type(row.charging) == "boolean", "device.charging")
            assert(row.approximate == nil or row.approximate == true, "device.approximate")
            if row.parts ~= nil then
                assert(type(row.parts) == "table", "device.parts")
                local part_count = 0
                for k, v in pairs(row.parts) do
                    assert(part_names[k], "unexpected part key: " .. tostring(k))
                    assert(type(v) == "table", "part table: " .. tostring(k))
                    assert(type(v.battery) == "number" and v.battery % 1 == 0
                        and v.battery >= 0 and v.battery <= 100, "part.battery")
                    assert(v.charging == nil or type(v.charging) == "boolean", "part.charging")
                    part_count = part_count + 1
                end
                assert(part_count > 0, "empty device.parts table")
            end
            if changes then
                assert(row.action == (row.connected and "connected" or "disconnected"), "poll action")
            else
                assert(row.connected, "list returned a disconnected device")
            end
        end
        return count
    end
"#;

#[test]
fn standalone_lists_devices_and_polls_without_a_native_api() -> Result {
    let files = module_files()?;
    let lua = vm(&files)?;
    lua.load(CHECK_ROWS).exec()?;
    lua.load(
        r#"
        island = nil
        local devices = require "island.devices"
        for i = 1, 3 do check_rows(assert(devices.list()), false) end
        assert(check_rows(devices.poll(), true) == 0, "initial enumeration queued changes")
        local sub, err = devices.watch()
        assert(sub == nil and err == "missing Island native API", tostring(err))
    "#,
    )
    .exec()?;
    Ok(())
}

const PLUGIN: u64 = (1 << 32) + 7;
const OWNER: u64 = PLUGIN + 1;
const SURVIVOR: u64 = PLUGIN + 2;
const MULTI: u64 = PLUGIN + 3;
const BATTERY: u64 = PLUGIN + 4;

static BAD_POST: AtomicBool = AtomicBool::new(false);

fn event_names(plugin: u64) -> &'static [&'static CStr] {
    match plugin {
        PLUGIN => &[c"island.devices"],
        BATTERY => &[c"island.devices.battery", c"island.devices"],
        OWNER => &[c"devices.owner"],
        SURVIVOR => &[c"devices.survivor"],
        MULTI => &[c"devices.shared", c"设备.变化"],
        _ => &[],
    }
}

unsafe extern "C" fn post(
    plugin: u64,
    event: *const c_char,
    payload: *const c_char,
    len: usize,
) -> c_int {
    // SAFETY: Per island.h a non-null event points to a C string for the duration of post.
    let named = !event.is_null() && event_names(plugin).contains(&unsafe { CStr::from_ptr(event) });
    if named && payload.is_null() && len == 0 {
        0
    } else {
        BAD_POST.store(true, Ordering::Relaxed);
        -1
    }
}

#[test]
fn require_rejects_incompatible_abi_tables_and_invalid_handles() -> Result {
    let files = module_files()?;
    let rejects = |lua: &Lua, case: &str| {
        let err = lua.load("require 'island.devices'").exec().expect_err(case);
        assert!(
            matches!(&err, mlua::Error::RuntimeError(msg) if msg.contains("ABI 2")),
            "{case}: {err}"
        );
    };
    // A failed require leaves a sentinel in package.loaded. Give each case a fresh VM.
    for (case, api) in watch::INVALID_API.iter().chain([&watch::NO_POST]) {
        let lua = mock_vm(&files, api, PLUGIN)?;
        rejects(&lua, case);
    }
    for handle in watch::INVALID_HANDLES.into_iter().chain(["0"]) {
        let lua = mock_vm(&files, &API, PLUGIN)?;
        lua.load(format!(
            "island.native_handle = function() return {handle} end"
        ))
        .exec()?;
        rejects(&lua, &format!("native_handle = {handle}"));
    }
    Ok(())
}

fn wait_for_cached_list(lua: &Lua, plugin: u64) -> Result {
    let probe = lua
        .load(
            r#"
        local rows, err = devices.list()
        if rows == nil then return nil, err end
        return check_rows(rows, false), err
    "#,
        )
        .into_function()?;
    let deadline = Instant::now() + Duration::from_secs(8);
    let mut attempts = 0;
    loop {
        attempts += 1;
        let (rows, err) = probe.call::<(Option<usize>, Option<String>)>(())?;
        let pairs = busy_pairs(plugin, "list while waiting for EnumerationCompleted");
        match (rows, err.as_deref()) {
            (Some(_), None) if pairs == 0 => return Ok(()),
            (Some(_), None) => {}
            // The bounded cold enumeration can time out while the three watchers start.
            (None, Some(e)) if pairs > 0 && e.contains("0x800705B4") => {}
            _ => {
                return Err(format!(
                    "list after GC: rows={rows:?}, error={err:?}, busy pairs={pairs}"
                )
                .into());
            }
        }
        thread::sleep(
            deadline
                .saturating_duration_since(Instant::now())
                .min(Duration::from_millis(50)),
        );
        assert!(
            Instant::now() < deadline,
            "no cached list after GC: Bluetooth, audio render and audio capture must all report EnumerationCompleted; \
             {attempts} fallback probes, last rows={rows:?}, error={err:?}, busy pairs={pairs}"
        );
    }
}

#[test]
fn watch_survives_collection_until_cancel_and_balances_watchdog_calls() -> Result {
    let files = module_files()?;
    let lua = mock_vm(&files, &API, PLUGIN)?;
    lua.load(CHECK_ROWS).exec()?;
    lua.load(
        r#"
        devices = require "island.devices"
        local function invalid(name, reason)
            local ok, err = pcall(devices.watch, name)
            assert(not ok and type(err) == "string", "expected a watch argument error")
            assert(err:lower():find(reason, 1, true), err)
        end
        invalid(7, "string")
        invalid(false, "string")
        invalid({}, "string")
        invalid("", "empty")
        invalid("device\0change", "nul")
        invalid("\xff", "utf-8")
        invalid("\xc3\x28", "utf-8")
        assert(not pcall(devices.list, "false"))
    "#,
    )
    .exec()?;
    assert_eq!(busy_pairs(PLUGIN, "require and argument checks"), 0);
    lua.load(
        r#"
        weak = setmetatable({}, {__mode="v"})
        weak[1] = assert(devices.watch(nil))
    "#,
    )
    .exec()?;
    assert!(
        busy_pairs(PLUGIN, "watch") > 0,
        "watch startup omitted busy_begin"
    );
    lua.load(
        r#"
        for i = 1, 3 do collectgarbage("collect") end
        assert(weak[1], "the active subscription was collected")
    "#,
    )
    .exec()?;
    busy_pairs(PLUGIN, "GC");
    wait_for_cached_list(&lua, PLUGIN)?;
    lua.load(
        r#"
        sub = assert(weak[1])
        assert(type(sub.cancel) == "function", "missing subscription:cancel")
        local ok, err = pcall(sub.cancel)
        assert(not ok and type(err) == "string" and err:find("subscription", 1, true),
            "cancel without self: " .. tostring(err))
        check_rows(devices.poll(), true)
    "#,
    )
    .exec()?;
    busy_pairs(PLUGIN, "poll");
    for operation in ["cancel", "repeated cancel"] {
        lua.load("local _, err = sub:cancel(); assert(err == nil, tostring(err))")
            .exec()?;
        busy_pairs(PLUGIN, operation);
    }
    lua.load(
        r#"
        sub = nil
        collectgarbage("collect")
        assert(weak[1] == nil, "cancelled subscription is still anchored")
        check_rows(devices.poll(), true)
        assert(check_rows(devices.poll(), true) == 0, "poll replayed drained changes")
    "#,
    )
    .exec()?;
    busy_pairs(PLUGIN, "drain");
    lua.load("check_rows(assert(devices.list()), false)")
        .exec()?;
    assert!(
        busy_pairs(PLUGIN, "cold list after cancellation") > 0,
        "cold list omitted busy_begin"
    );
    drop(lua);
    busy_pairs(PLUGIN, "VM close");
    // A quiet machine need not post. Check the ABI of every notification that did arrive.
    assert!(
        !BAD_POST.load(Ordering::Relaxed),
        "invalid device notification"
    );
    Ok(())
}

#[test]
fn cold_battery_refresh_and_receipts_never_wait_for_enumeration() -> Result {
    let files = module_files()?;
    let lua = mock_vm(&files, &API, BATTERY)?;
    lua.load(CHECK_ROWS).exec()?;
    lua.load("devices = require 'island.devices'").exec()?;
    // 不创建 watch，趁第一轮枚举未完成再次请求并读取缓存；不能走同步枚举或看门狗豁免。
    let start = Instant::now();
    lua.load("for i=1,3 do check_rows(assert(devices.list(true)), false); check_rows(assert(devices.list()), false) end").exec()?;
    assert!(start.elapsed() < Duration::from_millis(300));
    assert_eq!(busy_pairs(BATTERY, "cold background refresh"), 0);
    let start = Instant::now();
    drop(lua);
    assert!(start.elapsed() < Duration::from_millis(500));
    busy_pairs(BATTERY, "close while refreshing");
    assert!(!BAD_POST.load(Ordering::Relaxed));
    Ok(())
}

fn watching_vm(files: &Files, plugin: u64) -> Result<Lua> {
    let lua = mock_vm(files, &API, plugin)?;
    lua.globals()
        .set("event", event_names(plugin)[0].to_str()?)?;
    lua.load(CHECK_ROWS).exec()?;
    lua.load(
        r#"
        devices = require "island.devices"
        weak = setmetatable({}, {__mode="v"})
        function subscribe() weak[1] = assert(devices.watch(event)) end
    "#,
    )
    .exec()?;
    busy_pairs(plugin, "load named watch VM");
    lua.load("check_rows(assert(devices.list()), false)")
        .exec()?;
    assert!(
        busy_pairs(plugin, "cold list before watch") > 0,
        "cold list omitted busy_begin"
    );
    lua.load("subscribe()").exec()?;
    assert!(busy_pairs(plugin, "start named watch") > 0);
    wait_for_cached_list(&lua, plugin)?;
    Ok(lua)
}

fn assert_hot_watch(lua: &Lua, plugin: u64, phase: &str) -> mlua::Result<()> {
    lua.load(
        r#"
        collectgarbage("collect")
        assert(weak[1], "active subscription was collected")
        check_rows(assert(devices.list()), false)
    "#,
    )
    .exec()?;
    assert_eq!(busy_pairs(plugin, phase), 0, "{phase}: expected a hot list");
    Ok(())
}

#[test]
fn same_vm_keeps_watching_until_the_last_subscription_is_cancelled() -> Result {
    let files = module_files()?;
    let lua = watching_vm(&files, MULTI)?;
    lua.load(
        r#"
        local duplicate = assert(devices.watch(event))
        other = assert(devices.watch("设备.变化"))
        duplicate:cancel()
        duplicate:cancel()
        other:cancel()
        other:cancel()
    "#,
    )
    .exec()?;
    assert_hot_watch(&lua, MULTI, "original same-name subscription remains")?;

    lua.load(
        r#"
        local original = assert(weak[1])
        weak[1] = assert(devices.watch("设备.变化"))
        original:cancel()
        original:cancel()
        other:cancel()
    "#,
    )
    .exec()?;
    assert_hot_watch(&lua, MULTI, "replacement with a different event remains")?;

    lua.load("local last = assert(weak[1]); last:cancel(); last:cancel()")
        .exec()?;
    busy_pairs(MULTI, "final cancellation");
    lua.load("check_rows(assert(devices.list()), false)")
        .exec()?;
    assert!(busy_pairs(MULTI, "cold list after final cancellation") > 0);
    assert!(
        !BAD_POST.load(Ordering::Relaxed),
        "invalid device notification"
    );
    Ok(())
}

#[test]
fn two_vms_sharing_one_dll_keep_independent_device_watches() -> Result {
    let files = module_files()?;
    let owner = watching_vm(&files, OWNER)?;
    thread::scope(|scope| -> Result {
        let (next, phases) = mpsc::channel::<&'static str>();
        let (checked, ack) = mpsc::channel();
        let shared = &files;
        scope.spawn(move || {
            let lua = watching_vm(shared, SURVIVOR).unwrap();
            for phase in phases {
                assert_hot_watch(&lua, SURVIVOR, phase).unwrap();
                if checked.send(()).is_err() {
                    break;
                }
            }
            drop(lua);
            busy_pairs(SURVIVOR, "survivor VM close");
        });
        let check_survivor = |phase| -> Result {
            next.send(phase)?;
            ack.recv_timeout(Duration::from_secs(20))?;
            Ok(())
        };
        check_survivor("both VMs active")?;
        assert_hot_watch(&owner, OWNER, "both VMs active")?;
        owner.load("weak[1]:cancel()").exec()?;
        busy_pairs(OWNER, "owner cancel");
        owner
            .load("check_rows(assert(devices.list()), false)")
            .exec()?;
        assert!(
            busy_pairs(OWNER, "owner cold list") > 0,
            "owner reused the survivor's cache"
        );
        check_survivor("after owner cancel")?;

        // Close this VM with a live subscription so its finalizer also exercises isolation.
        owner.load("subscribe()").exec()?;
        assert!(busy_pairs(OWNER, "owner resubscribe") > 0);
        wait_for_cached_list(&owner, OWNER)?;
        drop(owner);
        busy_pairs(OWNER, "owner VM close");
        check_survivor("after owner VM close")
    })?;
    assert!(
        !BAD_POST.load(Ordering::Relaxed),
        "invalid device notification"
    );
    watch::remove_unlocked_dll(&files.dir.join("plugins/island/devices.dll"))?;
    Ok(())
}

#[test]
fn plugin_host_unloads_an_active_watch_and_releases_the_dll() -> Result {
    watch::check_unload(
        "devices-test",
        r#"
        local devices = require "island.devices"
        local named = assert(devices.watch("devices-test.changed"))
        named:cancel()
        assert(devices.watch())
        collectgarbage("collect")
        island.on("island.devices.battery", function()
            assert(devices.list())
            -- 在下一轮采集尚未结束时卸载，覆盖正在工作的电量线程。
            assert(devices.list(true))
            island.activity { id = "watch-ready" }
        end)
        assert(devices.list(true))
    "#,
        "watch-ready",
        Duration::from_secs(15),
    )
}
