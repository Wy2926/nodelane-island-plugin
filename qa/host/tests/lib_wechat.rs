//! 验证 island.wechat 原生 DLL 的 ABI 校验、看门狗配对、多 VM 隔离、Lua 封装与卸载释放。
#[allow(dead_code)]
#[path = "common/watch.rs"]
mod watch;

use mlua::{Lua, Table};
use std::{
    ffi::{CStr, c_char, c_int},
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};
use watch::{API, Api, Files, Result, busy_pairs, module_files};

const MODULE: &str = "wechat";
const PLUGIN: u64 = (1 << 33) + 11;
const OWNER: u64 = PLUGIN + 1;
const SURVIVOR: u64 = PLUGIN + 2;

static BAD_POST: AtomicBool = AtomicBool::new(false);

unsafe extern "C" fn post(
    _plugin: u64,
    event: *const c_char,
    payload: *const c_char,
    len: usize,
) -> c_int {
    // SAFETY: 按 island.h 契约，非空 event 在调用期内指向以 NUL 结尾的 C 字符串。
    let valid = !event.is_null()
        && unsafe { CStr::from_ptr(event) } == c"island.wechat.changed"
        && payload.is_null()
        && len == 0;
    if valid {
        0
    } else {
        BAD_POST.store(true, Ordering::Relaxed);
        -1
    }
}

fn mock_vm(files: &Files, api: &'static Api, plugin: u64) -> mlua::Result<Lua> {
    let lua = watch::mock_vm(files, api, plugin)?;
    lua.globals().get::<Table>("island")?.set(
        "on",
        lua.create_function(|_, (_ev, _fn): (String, mlua::Function)| Ok(()))?,
    )?;
    Ok(lua)
}

#[test]
fn require_rejects_incompatible_abi_tables_and_invalid_handles() -> Result {
    let files = module_files()?;
    for (case, api) in watch::INVALID_API {
        let lua = mock_vm(&files, api, PLUGIN)?;
        let err = lua.load("require 'island.wechat'").exec().expect_err(case);
        assert!(
            err.to_string().contains("ABI 2") || err.to_string().contains("watchdog"),
            "{case}: {err}"
        );
    }
    for handle in watch::INVALID_HANDLES {
        let lua = mock_vm(&files, &API, PLUGIN)?;
        lua.load(format!(
            "island.native_handle = function() return {handle} end"
        ))
        .exec()?;
        assert!(
            lua.load("require 'island.wechat'").exec().is_err(),
            "{handle}"
        );
    }
    Ok(())
}

#[test]
fn lua_wrapper_delivers_batches_validates_arguments_and_masks_callback_errors() {
    let lua = Lua::new();
    let wrapper = lua
        .load(include_str!("../../../libs/island-wechat/src/wechat.lua"))
        .into_function()
        .unwrap();
    lua.load(
        r#"
        local callbacks = {}
        island = setmetatable({
          on = function(ev, fn) callbacks[ev] = fn end,
        }, {
          __index = function(_, key) error("unexpected island." .. tostring(key)) end,
        })
        local started, stopped, last_activated = 0, 0, nil
        local next_batch, activate_result = nil, true
        local w = (...)({
          start = function() started = started + 1; return { id = started } end,
          cancel = function() stopped = stopped + 1 end,
          poll = function()
            local out = next_batch
            next_batch = nil
            return out
          end,
          activate = function(_, id)
            last_activated = id
            return activate_result
          end,
        }, "changed")

        assert(not pcall(w.watch, 123))
        assert(not pcall(w.activate, ""))
        assert(not pcall(w.activate, 42))
        assert(not pcall(w.activate, "bad\0id"))
        assert(w.activate("before-watch") == false)

        local received = {}
        local cancel = assert(w.watch(function(batch) received[#received + 1] = batch end))
        assert(started == 1)
        -- 同一实例不能重复启动第二个监听。
        local dup, err = w.watch(function() end)
        assert(dup == nil and err == "unavailable")

        next_batch = {
          added = { { id = "wxid_1", kind = "message", title = "小林", body = "私人正文不外泄" } },
          updated = {},
          removed = {},
        }
        callbacks.changed()
        assert(#received == 1 and received[1].added[1].id == "wxid_1")
        assert(w.activate() == true and last_activated == nil)
        assert(w.activate("wxid_1") == true and last_activated == "wxid_1")
        activate_result = false
        assert(w.activate("wxid_2") == false and last_activated == "wxid_2")

        -- 幂等取消后可重新监听。
        cancel()
        cancel()
        assert(stopped == 1 and w.activate("wxid_1") == false)

        local cancel2 = assert(w.watch(function(batch) error(batch.added[1].body) end))
        next_batch = { added = { { body = "敏感聊天摘要" } }, updated = {}, removed = {} }
        local ok, msg = pcall(callbacks.changed)
        assert(not ok and not tostring(msg):find("敏感聊天摘要", 1, true))

        callbacks.unload()
        cancel2()
        assert(stopped == 2 and not w.watch(function() end))
    "#,
    )
    .call::<()>(wrapper)
    .unwrap();
}

#[test]
fn two_vms_and_plugin_host_unload_cleanly_within_budget() -> Result {
    let files = module_files()?;
    let owner = mock_vm(&files, &API, OWNER)?;
    let survivor = mock_vm(&files, &API, SURVIVOR)?;

    owner
        .load(
            r#"
        w = require "island.wechat"
        stop = assert(w.watch(function() end))
        -- 来源已失效的通知必须在投递前失败，不能转交默认微信。
        assert(not w.activate("session:4294967295:wxid_1"))
        assert(not w.activate("flash:4294967295:1"))
    "#,
        )
        .exec()?;
    assert!(busy_pairs(OWNER, "owner start") > 0);

    survivor
        .load(
            r#"
        w = require "island.wechat"
        stop = assert(w.watch(function() end))
    "#,
        )
        .exec()?;
    assert!(busy_pairs(SURVIVOR, "survivor start") > 0);

    owner.load("stop(); stop()").exec()?;
    assert!(busy_pairs(OWNER, "owner cancel") > 0);
    drop(owner);
    busy_pairs(OWNER, "owner drop");

    drop(survivor);
    busy_pairs(SURVIVOR, "survivor GC finalizer");
    assert!(!BAD_POST.load(Ordering::Relaxed));

    // 在真实 PluginHost 中加载、重启监听并在 500 ms 内完成卸载与 DLL 释放。
    watch::check_unload(
        "wechat-lib-test",
        r#"
        local w = require "island.wechat"
        local sink = function() end
        local first = assert(w.watch(sink))
        assert(not w.watch(sink))
        first()
        first()
        assert(w.watch(sink))
        island.activity { id = "ready" }
    "#,
        "ready",
        Duration::from_secs(5),
    )
}
