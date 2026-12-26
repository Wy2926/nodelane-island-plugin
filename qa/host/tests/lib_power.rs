//! island.power DLL 及各 VM 独立订阅的黑盒测试。
#[allow(dead_code)]
#[path = "common/watch.rs"]
mod watch;

use mlua::LightUserData;
use std::ffi::{c_char, c_int};
use watch::{API, Result, address, busy_pairs, expect_handle, mock_vm, module_files, vm};

const MODULE: &str = "power";

const MISSING_API: &str = r##"
    local function missing(...)
        local sub, err = ...
        assert(select("#", ...) == 2 and sub == nil and err == "missing Island native API", tostring(err))
    end
    missing(power.watch())
    missing(power.watch(nil))
    missing(power.watch("custom.power"))
    for _, event in ipairs({"", false, 7, "a\0b", "\xff"}) do
        assert(not pcall(power.watch, event), "missing API masked invalid event " .. tostring(event))
    end
"##;

#[test]
fn standalone_status_and_missing_api() -> Result {
    let files = module_files()?;
    let lua = vm(&files)?;
    lua.load(r#"
        assert(island == nil)
        power = require "island.power"
        local ffi = require "ffi"
        ffi.cdef [[
            typedef struct {
                uint8_t ACLineStatus, BatteryFlag, BatteryLifePercent, SystemStatusFlag;
                uint32_t BatteryLifeTime, BatteryFullLifeTime;
            } SYSTEM_POWER_STATUS;
            int GetSystemPowerStatus(SYSTEM_POWER_STATUS *status);
        ]]
        local function system_status()
            local raw = ffi.new("SYSTEM_POWER_STATUS")
            assert(ffi.C.GetSystemPowerStatus(raw) ~= 0, "GetSystemPowerStatus failed")
            return raw
        end
        local function integer(n, lo, hi)
            return type(n) == "number" and n == math.floor(n) and n >= lo and n <= hi
        end
        local before = system_status()
        local s = assert(power.status())
        local after = system_status()
        assert(type(s) == "table")
        for _, field in ipairs({"has_battery", "plugged", "charging", "saver"}) do
            assert(type(s[field]) == "boolean", field)
        end
        local states = {not_present=true, discharging=true, idle=true, charging=true}
        assert(states[s.status], tostring(s.status))
        assert(s.has_battery == (s.status ~= "not_present"), "has_battery")
        assert(s.charging == (s.status == "charging"), "charging")
        if s.percent ~= nil then
            assert(s.has_battery and integer(s.percent, 0, 100), "percent")
        end
        if s.remaining_seconds ~= nil then
            assert(s.status == "discharging" and not s.plugged, "unexpected remaining_seconds")
            assert(integer(s.remaining_seconds, 1, 604800), "remaining_seconds")
        end

        -- Compare facts that Win32 alone can establish across the snapshot.
        if before.BatteryFlag ~= 255 and after.BatteryFlag ~= 255
            and bit.band(before.BatteryFlag, after.BatteryFlag, 128) ~= 0 then
            assert(not s.has_battery, "Win32 reports no battery")
        end
        if before.ACLineStatus == 1 and after.ACLineStatus == 1 then
            assert(s.plugged, "Win32 reports AC power")
        end
        if before.SystemStatusFlag == 1 and after.SystemStatusFlag == 1 then
            assert(s.saver, "Win32 reports energy saver")
        end
        if s.has_battery and before.BatteryLifePercent <= 100 and after.BatteryLifePercent <= 100 then
            assert(s.percent ~= nil, "known battery percentage")
        end
        if s.status == "discharging" and not s.plugged
            and integer(before.BatteryLifeTime, 1, 604800) and integer(after.BatteryLifeTime, 1, 604800) then
            assert(s.remaining_seconds ~= nil, "known discharge time")
        end
    "#).exec()?;
    lua.load(MISSING_API).exec()?;
    Ok(())
}

extern "C" fn post(_: u64, _: *const c_char, _: *const c_char, _: usize) -> c_int {
    0
}

#[test]
fn require_rejects_each_invalid_host_with_an_abi_2_error() -> Result {
    #[repr(C, align(8))]
    struct Header {
        version: u32,
        size: u32,
    }
    const _: () = assert!(size_of::<Header>() == 8);
    static SHORT: Header = Header {
        version: 2,
        size: 8,
    };
    let files = module_files()?;
    let lua = mock_vm(&files, &API, 1)?;
    let invalid = lua.create_table()?;
    invalid.set("eight-byte header", address(&SHORT))?;
    for (case, api) in watch::INVALID_API.iter().chain([&watch::NO_POST]) {
        invalid.set(*case, address(api))?;
    }
    invalid.set("null pointer", LightUserData(std::ptr::null_mut()))?;
    invalid.set(
        "misaligned pointer",
        LightUserData(address(&API).0.wrapping_byte_add(1)),
    )?;
    lua.globals().set("invalid", invalid)?;
    lua.load(r#"
        local name, good = "island.power", island
        local function reject(label, host)
            island = host
            package.loaded[name] = nil
            local ok, err = pcall(require, name)
            assert(not ok and tostring(err):find("ABI 2", 1, true), label .. ": " .. tostring(err))
        end
        local function bad_api(label, value)
            reject(label, {native_api=function() return value end, native_handle=good.native_handle})
        end
        local function bad_handle(value)
            reject("handle " .. tostring(value), {native_api=good.native_api, native_handle=function() return value end})
        end
        reject("non-table island", false)
        reject("missing native_api", {native_handle=good.native_handle})
        reject("missing native_handle", {native_api=good.native_api})
        reject("non-function native_api", {native_api=good.native_api(), native_handle=good.native_handle})
        reject("non-function native_handle", {native_api=good.native_api, native_handle=1})
        local function raises() error("accessor failed") end
        reject("native_api error", {native_api=raises, native_handle=good.native_handle})
        reject("native_handle error", {native_api=good.native_api, native_handle=raises})
        for label, api in pairs(invalid) do bad_api(label, api) end
        bad_api("nil API", nil)
        bad_api("FFI pointer", require("ffi").cast("void*", good.native_api()))
        for _, value in ipairs({false, 1, "1", {}}) do bad_api("API " .. type(value), value) end
        bad_handle(nil)
        for _, value in ipairs({false, "1", {}, -1, 1.5, 0/0, math.huge, 2^64}) do bad_handle(value) end
        -- The largest Lua number below 2^64 is 2^64 - 2048.
        for _, handle in ipairs({0, 2^64 - 2048}) do
            island = {native_api=good.native_api, native_handle=function() return handle end}
            package.loaded[name] = nil
            assert(type(require(name).watch) == "function")
        end
    "#).exec()?;
    Ok(())
}

#[test]
fn watch_validates_event_names_and_anchors_each_subscription_until_cancel() -> Result {
    let files = module_files()?;
    let lua = mock_vm(&files, &API, 1)?;
    lua.load(
        r#"
        local power = require "island.power"
        for _, event in ipairs({false, true, 42, {}, function() end, "", "\0", "prefix\0suffix", "\xff"}) do
            assert(not pcall(power.watch, event), "accepted event " .. tostring(event))
        end
        local weak = setmetatable({}, {__mode="v"})
        local function subscribe(slot, ...)
            weak[slot] = assert(power.watch(...))
        end
        local function collect()
            for _ = 1, 3 do collectgarbage("collect") end
        end
        local function cancel_twice(slot)
            local sub = assert(weak[slot], "active subscription was collected")
            assert(getmetatable(sub) == false)
            assert(not pcall(sub.cancel))
            assert(not pcall(sub.cancel, {}))
            sub:cancel()
            sub:cancel()
        end
        local function check_cancelled(slot)
            cancel_twice(slot)
            collect()
            assert(weak[slot] == nil, "cancelled subscription is still anchored")
        end
        subscribe(1)
        subscribe(2, "custom.电源")
        collect()
        check_cancelled(1)
        check_cancelled(2)
        subscribe(1, nil)
        collect()
        check_cancelled(1)
    "#,
    )
    .exec()?;
    Ok(())
}

#[test]
fn same_dll_keeps_the_native_api_local_to_each_vm() -> Result {
    let files = module_files()?;
    let first = mock_vm(&files, &API, 11)?;
    let second = mock_vm(&files, &API, 22)?;
    let standalone = vm(&files)?;
    for (lua, handle) in [(&first, 11), (&second, 22)] {
        lua.load(r#"power = require "island.power""#).exec()?;
        busy_pairs(handle, "require");
    }
    standalone
        .load(r#"power = require "island.power""#)
        .exec()?;
    // 独立 VM 不能借用其他 VM 的回调，也不能让加载记录混入下一次状态查询。
    assert_eq!(busy_pairs(11, "standalone require"), 0);
    first
        .load("assert(type(assert(power.status())) == 'table')")
        .exec()?;
    expect_handle(11);
    first.load("sub = assert(power.watch())").exec()?;
    expect_handle(11);
    second
        .load(r#"sub = assert(power.watch("second.power"))"#)
        .exec()?;
    expect_handle(22);
    standalone.load(MISSING_API).exec()?;
    drop(first);
    expect_handle(11);
    second
        .load("sub:cancel(); sub = assert(power.watch())")
        .exec()?;
    expect_handle(22);
    drop(second);
    expect_handle(22);
    standalone.load(MISSING_API).exec()?;
    Ok(())
}

#[test]
fn plugin_host_joins_and_unmaps_the_active_watch_on_every_reload_and_unload() -> Result {
    watch::check_reloads(
        "power-probe",
        r#"
        local generation = tostring(island.native_handle())
        island.on("start-probe", function()
            local power = require "island.power"
            local weak = setmetatable({}, {__mode="v"})
            weak[1] = assert(power.watch())
            collectgarbage("collect")
            assert(weak[1], "watch was collected before reload")
            island.activity {id="watching-" .. generation}
        end)
        island.activity {id="ready-" .. generation}
    "#,
        2,
    )
}
