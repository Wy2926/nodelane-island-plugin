//! 原生监听模块的发行 DLL、LuaJIT 模拟宿主与真实宿主生命周期检查。
#[path = "cdylib.rs"]
mod cdylib;
#[path = "files.rs"]
mod files;

use crate::{MODULE, post};
pub use files::Files;
use files::temp::transient;
use island_core::activity::HostCommand;
use island_script::{PluginEvent, PluginHost, UnloadResult, discover, trusted_vm};
use mlua::{LightUserData, Lua, Table};
use std::{
    ffi::{c_char, c_int},
    fs, io,
    os::windows::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::{LazyLock, Mutex},
    thread::{self, ThreadId},
    time::{Duration, Instant},
};
use windows::{
    Win32::{Foundation::ERROR_MOD_NOT_FOUND, System::LibraryLoader::GetModuleHandleW},
    core::HSTRING,
};

pub type Result<T = ()> = std::result::Result<T, Box<dyn std::error::Error>>;

fn install(files: &Files) -> io::Result<PathBuf> {
    // 每个联测程序只构建自己的发行模块，各用例加载独立副本。
    static DLL: LazyLock<PathBuf> =
        LazyLock::new(|| cdylib::build(&[MODULE], false).join(format!("island_{MODULE}.dll")));
    let dir = files.dir.join("plugins/island");
    fs::create_dir_all(&dir)?;
    let dll = dir.join(format!("{MODULE}.dll"));
    fs::copy(&*DLL, &dll)?;
    Ok(dll)
}

pub fn module_files() -> io::Result<Files> {
    let files = Files::in_temp(&format!("Island {MODULE}"))?;
    install(&files)?;
    Ok(files)
}

pub fn vm(files: &Files) -> mlua::Result<Lua> {
    // SAFETY: 仅执行测试内嵌脚本，模块搜索路径限定在本次构建的 DLL 所在目录。
    let lua = unsafe { trusted_vm() };
    let package = lua.globals().get::<Table>("package")?;
    package.set("path", "")?;
    package.set("cpath", files.dir.join("plugins/?.dll").to_str().unwrap())?;
    Ok(lua)
}

// 对应 island.h 的 ABI 2 前缀；可空函数指针用于逐个验证缺失的回调。
#[repr(C)]
pub struct Api {
    version: u32,
    size: u32,
    post: Option<unsafe extern "C" fn(u64, *const c_char, *const c_char, usize) -> c_int>,
    log: Option<extern "C" fn(u64, c_int, *const c_char)>,
    busy_begin: Option<extern "C" fn(u64)>,
    busy_end: Option<extern "C" fn(u64)>,
}

pub const API: Api = Api {
    version: 2,
    size: size_of::<Api>() as u32,
    post: Some(post),
    log: Some(log),
    busy_begin: Some(busy_begin),
    busy_end: Some(busy_end),
};

// 截断末槽时保留实际回调，确保模块检查的是声明的大小。
pub const INVALID_API: &[(&str, Api)] = &[
    ("ABI 1", Api { version: 1, ..API }),
    (
        "truncated busy_end",
        Api {
            size: API.size - 1,
            ..API
        },
    ),
    (
        "missing busy_begin",
        Api {
            busy_begin: None,
            ..API
        },
    ),
    (
        "missing busy_end",
        Api {
            busy_end: None,
            ..API
        },
    ),
];
pub const NO_POST: (&str, Api) = ("missing post", Api { post: None, ..API });
pub const INVALID_HANDLES: [&str; 8] = [
    "nil",
    "false",
    "'7'",
    "-1",
    "1.5",
    "0/0",
    "math.huge",
    "2^64",
];

pub fn address<T>(api: &'static T) -> LightUserData {
    LightUserData(std::ptr::from_ref(api).cast_mut().cast())
}

pub fn mock_vm(files: &Files, api: &'static Api, plugin: u64) -> mlua::Result<Lua> {
    let lua = vm(files)?;
    let island = lua.create_table()?;
    island.set(
        "native_api",
        lua.create_function(move |_, ()| Ok(address(api)))?,
    )?;
    island.set(
        "native_handle",
        lua.create_function(move |_, ()| Ok(plugin))?,
    )?;
    lua.globals().set("island", island)?;
    Ok(lua)
}

static BUSY: Mutex<Vec<(ThreadId, u64, i32)>> = Mutex::new(Vec::new());

extern "C" fn log(_: u64, _: c_int, _: *const c_char) {}
extern "C" fn busy_begin(plugin: u64) {
    BUSY.lock()
        .unwrap()
        .push((thread::current().id(), plugin, 1));
}
extern "C" fn busy_end(plugin: u64) {
    BUSY.lock()
        .unwrap()
        .push((thread::current().id(), plugin, -1));
}

#[track_caller]
pub fn busy_pairs(plugin: u64, operation: &str) -> usize {
    let caller = thread::current().id();
    // 同线程的错误句柄和同句柄的错误线程都要捕获，其他并发用例的记录留给各自检查。
    let calls: Vec<_> = BUSY
        .lock()
        .unwrap()
        .extract_if(.., |(id, handle, _)| *id == caller || *handle == plugin)
        .collect();
    let pairs = calls.len() / 2;
    let mut depth = 0;
    for (thread, handle, delta) in calls {
        assert_eq!(thread, caller, "{operation}: plugin thread");
        assert_eq!(handle, plugin, "{operation}: plugin handle");
        depth += delta;
        assert!(depth >= 0, "{operation}: busy_end before busy_begin");
    }
    assert_eq!(depth, 0, "{operation}: unmatched busy_begin");
    pairs
}

#[track_caller]
pub fn expect_handle(handle: u64) {
    assert!(
        busy_pairs(handle, "VM isolation") > 0,
        "missing watchdog calls for {handle}"
    );
}

fn mapped(path: &Path) -> windows::core::Result<bool> {
    // SAFETY: 按绝对路径查询，不增持引用，也不使用借来的句柄。
    match unsafe { GetModuleHandleW(&HSTRING::from(path)) } {
        Ok(_) => Ok(true),
        Err(e) if e.code() == ERROR_MOD_NOT_FOUND.to_hresult() => Ok(false),
        Err(e) => Err(e),
    }
}

pub fn remove_unlocked_dll(dll: &Path) -> io::Result<()> {
    transient(|| fs::File::options().write(true).share_mode(0).open(dll))?;
    transient(|| fs::remove_file(dll))
}

pub fn check_unload(plugin: &str, body: &'static str, ready: &str, timeout: Duration) -> Result {
    let files = Files::shadow();
    let dll = install(&files)?;
    let path = dll.canonicalize()?;
    files.plugin(plugin, body);
    // SAFETY: 临时目录仅包含测试脚本和刚编译的工作区 DLL。
    let mut host = unsafe { PluginHost::open(&files.dir) }?;
    let output = host.recv_timeout(timeout);
    let loaded = mapped(&path);
    let start = Instant::now();
    let unload = host.unload(plugin);
    let elapsed = start.elapsed();
    assert!(
        matches!(&output, Some(HostCommand::Upsert(s))
            if s.id.plugin.as_ref() == plugin && s.id.id.as_ref() == ready),
        "expected {plugin}/{ready}, got {output:?}"
    );
    assert!(loaded?, "{plugin} did not load {path:?}");
    assert_eq!(unload, UnloadResult::Exited);
    assert!(
        elapsed < Duration::from_millis(500),
        "unloading {plugin} took {elapsed:?}"
    );
    remove_unlocked_dll(&dll)?;
    Ok(())
}

pub fn check_reloads(plugin: &str, body: &'static str, cycles: usize) -> Result {
    let files = Files::shadow();
    let dll = install(&files)?.canonicalize()?;
    files.plugin(plugin, body);
    let spec = discover(&files.dir)?.plugins.pop().expect("probe plugin");
    let expect_activity = |host: &PluginHost, id: String| {
        let command = host
            .recv_timeout(Duration::from_secs(5))
            .expect("probe Activity");
        assert!(
            matches!(&command, HostCommand::Upsert(s) if s.id.plugin.as_ref() == plugin && s.id.id.as_ref() == id),
            "expected {plugin}/{id}, got {command:?}"
        );
    };
    for _ in 0..cycles {
        let mut host = PluginHost::new()?;
        // SAFETY: 仅加载隔离夹具中的测试脚本及工作区 DLL。
        unsafe { host.load(spec.clone(), None) }?;
        for generation in 0..3 {
            if generation > 0 {
                // SAFETY: 新一代仍使用同一份受信任的脚本与 DLL。
                let previous = unsafe { host.reload(spec.clone(), None) }?;
                assert_eq!(previous, UnloadResult::Exited);
            }
            let handle = host.generation(plugin).unwrap().handle;
            expect_activity(&host, format!("ready-{handle}"));
            // 新一代收到探针后才加载 DLL，因此此时仍有映射就表示上一代泄漏。
            assert!(!mapped(&dll)?, "a retired generation still holds the DLL");
            assert!(host.send(
                plugin,
                PluginEvent::Custom {
                    name: "start-probe".into(),
                    payload: None
                }
            ));
            expect_activity(&host, format!("watching-{handle}"));
            assert!(mapped(&dll)?, "the running plugin must hold this exact DLL");
        }
        assert_eq!(host.unload(plugin), UnloadResult::Exited);
        assert!(!mapped(&dll)?, "unload retained the DLL");
    }
    Ok(())
}
