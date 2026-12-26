//! island.ime 原生模块的参数校验、多 VM 隔离、MTA 插件线程实测及热重载/卸载 DLL 释放测试。
#[allow(dead_code)]
#[path = "common/watch.rs"]
mod watch;

use std::ffi::{c_char, c_int};
use watch::{API, Result, busy_pairs, expect_handle, mock_vm, module_files, vm};

const MODULE: &str = "ime";

extern "C" fn post(_: u64, _: *const c_char, _: *const c_char, _: usize) -> c_int {
    0
}

#[test]
fn standalone_status_argument_validation_and_multi_vm_isolation() -> Result {
    let files = module_files()?;
    let standalone = vm(&files)?;
    standalone
        .load(
            r#"
        local ime = require "island.ime"
        local ffi = require "ffi"
        ffi.cdef [[ short __stdcall GetKeyState(int nVirtKey); ]]
        local c1 = bit.band(ffi.C.GetKeyState(0x14), 1) ~= 0
        local s = ime.status()
        local c2 = bit.band(ffi.C.GetKeyState(0x14), 1) ~= 0
        assert(type(s) == "table" and type(s.name) == "string" and #s.name > 0)
        assert(type(s.source_id) == "string" and #s.source_id > 0)
        assert(type(s.lang) == "string" and #s.lang >= 2 and type(s.window) == "number")
        for _, k in ipairs({"chinese", "caps_lock", "full_shape", "chinese_punctuation", "controllable", "convertible", "shape_available", "shape_controllable"}) do
            assert(type(s[k]) == "boolean", k)
        end
        if not s.controllable then assert(not s.convertible) end
        if not s.convertible then assert(not s.shape_available) end
        if not s.shape_available then assert(not s.shape_controllable) end
        if c1 == c2 then assert(s.caps_lock == c1) end
        assert(not pcall(ime.set_wetype_shape_hotkey))
        ime.set_wetype_shape_hotkey(true)
        ime.set_wetype_shape_hotkey(false)

        local sub, err = ime.watch()
        assert(sub == nil and err == "missing Island native API")
        for _, bad in ipairs({"", false, 9, {}, "a\0b", "\xff"}) do
            assert(not pcall(ime.watch, bad))
        end
        for _, bad in ipairs({"true", 1, {}}) do
            assert(not pcall(ime.toggle_mode, bad))
            assert(not pcall(ime.toggle_caps, bad))
            assert(not pcall(ime.toggle_shape, bad))
            assert(not pcall(ime.set_wetype_shape_hotkey, bad))
            assert(not pcall(ime.toggle_punctuation, bad))
        end
        assert(not pcall(ime.open_settings, "typing"))
    "#,
        )
        .exec()?;

    let first = mock_vm(&files, &API, 101)?;
    let second = mock_vm(&files, &API, 202)?;
    for (lua, handle) in [(&first, 101), (&second, 202)] {
        lua.load(r#"ime = require "island.ime""#).exec()?;
        busy_pairs(handle, "require");
    }

    first.load("assert(ime.status())").exec()?;
    expect_handle(101);
    first.load("sub = assert(ime.watch())").exec()?;
    expect_handle(101);
    second
        .load(
            r#"
        weak = setmetatable({}, { __mode = "v" })
        weak[1] = assert(ime.watch("second.ime"))
        -- 同 VM 重新加载模块不得破坏在场订阅的元表指针或锚定
        package.loaded["island.ime"] = nil
        ime = require "island.ime"
        for _ = 1, 3 do collectgarbage("collect") end
        assert(weak[1] ~= nil)
    "#,
        )
        .exec()?;
    expect_handle(202);

    // first 直接销毁 VM 由 __gc 触发回收，second 显式重复 :cancel()
    drop(first);
    expect_handle(101);
    second
        .load(
            r#"
        weak[1]:cancel()
        weak[1]:cancel()
        for _ = 1, 3 do collectgarbage("collect") end
        assert(weak[1] == nil)
    "#,
        )
        .exec()?;
    expect_handle(202);
    Ok(())
}

#[test]
fn mta_plugin_host_reads_status_joins_watcher_and_unmaps_dll_across_reloads() -> Result {
    watch::check_reloads(
        "ime-probe",
        r#"
        local gen = tostring(island.native_handle())
        island.on("start-probe", function()
            local ime = require "island.ime"
            local before = ime.status()
            assert(type(before.name) == "string" and #before.name > 0)
            local weak = setmetatable({}, { __mode = "v" })
            weak[1] = assert(ime.watch())
            local after = ime.status()
            assert(type(after.name) == "string" and #after.name > 0)
            collectgarbage("collect")
            assert(weak[1] ~= nil)
            island.activity { id = "watching-" .. gen }
        end)
        island.activity { id = "ready-" .. gen }
    "#,
        1,
    )
}
