//! Windows 本机订阅读数。插件线程轮询 CLI 和按需启动的 Token 统计，卸载前回收。

#[allow(dead_code, reason = "复用 Lua 5.1 绑定和宿主 ABI 校验")]
#[path = "../../lua.rs"]
mod lua;
mod tokens;

use base64::{
    Engine,
    engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD},
};
use lua::{Function, Lua};
use serde_json::Value;
use std::{
    env,
    ffi::{CStr, c_char, c_int, c_void},
    fs,
    io::{self, Read, Write},
    os::windows::{io::AsRawHandle, process::CommandExt},
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    ptr,
    time::{Duration, Instant, SystemTime},
};
use windows::Win32::{
    Foundation::HANDLE,
    Security::Cryptography::{
        BCRYPT_AES_ALGORITHM, BCRYPT_ALG_HANDLE, BCRYPT_BLOCK_PADDING, BCRYPT_CHAIN_MODE_CBC,
        BCRYPT_CHAINING_MODE, BCRYPT_HANDLE, BCRYPT_HASH_HANDLE, BCRYPT_KEY_HANDLE,
        BCRYPT_OBJECT_LENGTH, BCRYPT_OPEN_ALGORITHM_PROVIDER_FLAGS, BCRYPT_SHA512_ALGORITHM,
        BCryptCloseAlgorithmProvider, BCryptCreateHash, BCryptDecrypt, BCryptDestroyHash,
        BCryptDestroyKey, BCryptFinishHash, BCryptGenerateSymmetricKey, BCryptGetProperty,
        BCryptHashData, BCryptOpenAlgorithmProvider, BCryptSetProperty,
    },
    System::Pipes::PeekNamedPipe,
};

const LIMIT: usize = 1024 * 1024;
const TIMEOUT: Duration = Duration::from_secs(15);
const NO_WINDOW: u32 = 0x08000000;
// app-server 使用按行分隔的 JSON，初始化成功后才发送读数请求。
const INITIALIZE: &[u8] = br#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"island_quota","version":"0.2.5"}}}
"#;
const READ_LIMITS: &[u8] = br#"{"method":"initialized"}
{"id":2,"method":"account/rateLimits/read","params":null}
"#;
type Result<T> = std::result::Result<T, &'static str>;

fn directory(key: &str) -> Option<PathBuf> {
    env::var_os(key)
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
}

fn home(key: &str, folder: &str) -> Option<PathBuf> {
    directory(key).or_else(|| directory("USERPROFILE").map(|p| p.join(folder)))
}

fn read_json(path: &Path) -> Result<Value> {
    let file = fs::File::open(path).map_err(|e| {
        if e.kind() == io::ErrorKind::NotFound {
            "missing"
        } else {
            "unavailable"
        }
    })?;
    let mut buf = Vec::new();
    file.take(LIMIT as u64 + 1)
        .read_to_end(&mut buf)
        .map_err(|_| "unavailable")?;
    if buf.len() > LIMIT {
        return Err("invalid");
    }
    serde_json::from_slice(&buf).map_err(|_| "invalid")
}

// 登录文件的值会进入 HTTP 请求头，拒绝空值、空白和控制字符。
fn header_value(value: &Value) -> Result<&str> {
    value
        .as_str()
        .filter(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_graphic()))
        .ok_or("invalid")
}

// DeepSeek Harness 的公开平台来源；授权由该来源签发时才使用，令牌也只发往此地址。
const DSH_PLATFORM: &str = "https://platform.deepseek.com";
// byteCrypto.js 的两种头部及 XOR 密钥半边（out-build/vs/base/common/byteCrypto.js）。
const CRYPTO_HEADERS: [([u8; 6], [u8; 64], [u8; 64]); 2] = [
    (
        [116, 99, 5, 16, 0, 0],
        [
            82, 9, 106, 213, 48, 54, 165, 56, 191, 64, 163, 158, 129, 243, 215, 251, 124, 227, 57,
            130, 155, 47, 255, 135, 52, 142, 67, 68, 196, 222, 233, 203, 84, 123, 148, 50, 166,
            194, 35, 61, 238, 76, 149, 11, 66, 250, 195, 78, 8, 46, 161, 102, 40, 217, 36, 178,
            118, 91, 162, 73, 109, 139, 209, 37,
        ],
        [
            31, 221, 168, 51, 136, 7, 199, 49, 177, 18, 16, 89, 39, 128, 236, 95, 96, 81, 127, 169,
            25, 181, 74, 13, 45, 229, 122, 159, 147, 201, 156, 239, 160, 224, 59, 77, 174, 42, 245,
            176, 200, 235, 187, 60, 131, 83, 153, 97, 23, 43, 4, 126, 186, 119, 214, 38, 225, 105,
            20, 99, 85, 33, 12, 125,
        ],
    ),
    (
        [18, 57, 32, 32, 2, 3],
        [
            191, 192, 216, 250, 122, 246, 220, 97, 31, 254, 98, 27, 8, 72, 71, 176, 135, 99, 96,
            18, 127, 101, 203, 104, 211, 102, 191, 125, 37, 72, 150, 156, 51, 229, 121, 35, 17,
            153, 141, 177, 110, 131, 150, 128, 172, 255, 254, 6, 18, 140, 55, 62, 236, 249, 135,
            64, 135, 12, 117, 4, 89, 149, 168, 209,
        ],
        [
            246, 204, 26, 232, 232, 70, 129, 109, 223, 146, 169, 242, 23, 241, 105, 145, 50, 196,
            165, 42, 254, 120, 3, 54, 244, 207, 209, 85, 53, 6, 138, 106, 175, 148, 31, 204, 186,
            186, 165, 182, 87, 142, 49, 10, 39, 110, 26, 154, 86, 56, 173, 125, 18, 64, 198, 225,
            99, 99, 83, 82, 191, 134, 76, 170,
        ],
    ),
];
const TRAE_AUTH_KEY: &str = "iCubeAuthInfo://icube.cloudide";
const TRAE_AUTH_PREFIX: &str = "iCubeAuthInfo://";
const TRAE_EXCLUDED: &[&str] = &["iCubeAuthInfo://usertag"];
const TRAE_DEVICE_PREFIX: &str = "iCubeAuthInfo://icube-dc:";

fn read_text(path: &Path) -> Result<String> {
    let file = fs::File::open(path).map_err(|e| {
        if e.kind() == io::ErrorKind::NotFound {
            "missing"
        } else {
            "unavailable"
        }
    })?;
    let mut buf = Vec::new();
    file.take(LIMIT as u64 + 1)
        .read_to_end(&mut buf)
        .map_err(|_| "unavailable")?;
    if buf.len() > LIMIT {
        return Err("invalid");
    }
    String::from_utf8(buf).map_err(|_| "invalid")
}

// 只解析 DeepSeek Harness 写出的 YAML 块映射：带引号的键、普通/单引号/双引号标量、注释和空行。
// 序列和块标量不需要，遇到时连同更深的行一起跳过。
fn yaml_scalar(value: &str) -> Option<String> {
    let value = value.trim();
    if let Some(inner) = value.strip_prefix('\'') {
        let end = inner.find('\'')?;
        return Some(inner[..end].replace("''", "'"));
    }
    if let Some(inner) = value.strip_prefix('"') {
        let mut out = String::new();
        let mut chars = inner.chars();
        while let Some(c) = chars.next() {
            if c == '"' {
                return Some(out);
            }
            if c != '\\' {
                out.push(c);
                continue;
            }
            out.push(match chars.next()? {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '0' => '\0',
                other => other,
            });
        }
        return None;
    }
    let end = value.find(" #").unwrap_or(value.len());
    Some(value[..end].trim().to_owned())
}

fn yaml_key(content: &str) -> Option<(String, &str)> {
    let (key, rest) = if content.starts_with(['"', '\'']) {
        let quote = content.as_bytes()[0] as char;
        let mut end = None;
        let mut skip = false;
        for (i, c) in content[1..].char_indices() {
            if skip {
                skip = false;
            } else if c == '\\' && quote == '"' {
                skip = true;
            } else if c == quote {
                end = Some(i + 2);
                break;
            }
        }
        let end = end?;
        if !content[end..].starts_with(':') {
            return None;
        }
        (yaml_scalar(&content[..end])?, &content[end + 1..])
    } else {
        let (key, rest) = match content.split_once(": ") {
            Some(pair) => pair,
            None => (content.strip_suffix(':')?, ""),
        };
        (key.trim().to_owned(), rest)
    };
    Some((key, rest.trim()))
}

fn yaml_find(text: &str, path: &[&str]) -> Option<String> {
    if path.is_empty() {
        return None;
    }
    let mut stack: Vec<(usize, String)> = Vec::new();
    let mut skip_below = usize::MAX;
    for raw in text.replace("\r\n", "\n").split('\n') {
        let line = raw.trim_end();
        let content = line.trim_start_matches(' ');
        if content.is_empty() || content.starts_with(['#', '%']) || content.starts_with("---") {
            continue;
        }
        let indent = line.len() - content.len();
        if indent > skip_below {
            continue;
        }
        skip_below = usize::MAX;
        while stack.last().is_some_and(|(at, _)| *at >= indent) {
            stack.pop();
        }
        if content.starts_with('-') {
            skip_below = indent;
            continue;
        }
        let Some((key, rest)) = yaml_key(content) else {
            skip_below = indent;
            continue;
        };
        if rest.is_empty() || rest.starts_with('#') {
            stack.push((indent, key));
        } else if rest.starts_with(['|', '>', '[', '{', '&', '*', '!']) {
            skip_below = indent;
        } else if stack
            .iter()
            .map(|(_, k)| k.as_str())
            .eq(path[..path.len() - 1].iter().copied())
            && key == path[path.len() - 1]
        {
            return yaml_scalar(rest);
        }
    }
    None
}

// 深寻账户的授权与 Models 页保存的 API Key 二选一；两者都为空时视为未登录。
fn dsh_login(home: &Path) -> Result<(String, String)> {
    let text = read_text(&home.join(".credentials.yaml"))?;
    if yaml_find(&text, &["version"]).as_deref() != Some("1") {
        return Err("invalid");
    }
    let mut grant = String::new();
    if yaml_find(
        &text,
        &["records", "deepseek-account-platform/default", "kind"],
    )
    .as_deref()
        == Some("grant")
        && yaml_find(
            &text,
            &[
                "records",
                "deepseek-account-platform/default",
                "payload",
                "issuer",
            ],
        )
        .is_some_and(|issuer| issuer.trim_end_matches('/') == DSH_PLATFORM)
    {
        grant = yaml_find(
            &text,
            &[
                "records",
                "deepseek-account-platform/default",
                "payload",
                "token",
            ],
        )
        .unwrap_or_default()
        .trim()
        .to_owned();
    }
    let key = yaml_find(&text, &["refs", "DEEPSEEK_API_KEY"])
        .unwrap_or_default()
        .trim()
        .to_owned();
    for value in [&grant, &key] {
        if !value.bytes().all(|b| b.is_ascii_graphic()) {
            return Err("invalid");
        }
    }
    if grant.is_empty() && key.is_empty() {
        return Err("missing");
    }
    Ok((grant, key))
}

extern "C-unwind" fn dsh_token(lua: Lua) -> c_int {
    let home = home("DSH_HOME", ".dsh").ok_or("missing");
    let (grant, key) = match home.and_then(|dir| dsh_login(&dir)) {
        Ok(account) => account,
        Err(e) => return lua.failure(e),
    };
    lua.push_bytes(grant.as_bytes());
    lua.push_bytes(key.as_bytes());
    2
}

// SHA-512 与 AES-CBC 解密由系统 CNG 提供，不引入加密依赖；句柄均在函数内释放。
fn object_length(alg: BCRYPT_ALG_HANDLE) -> Result<usize> {
    let mut bytes = [0u8; 4];
    let mut read = 0u32;
    // SAFETY: 提供者句柄由调用方持有；输出缓冲区恰好容纳属性返回的 DWORD。
    let status = unsafe {
        BCryptGetProperty(
            BCRYPT_HANDLE(alg.0),
            BCRYPT_OBJECT_LENGTH,
            Some(&mut bytes),
            &mut read,
            0,
        )
    };
    if !status.is_ok() || read != 4 {
        return Err("unavailable");
    }
    let size = u32::from_le_bytes(bytes) as usize;
    (size > 0 && size <= LIMIT)
        .then_some(size)
        .ok_or("unavailable")
}

fn sha512(data: &[u8]) -> Result<[u8; 64]> {
    // SAFETY: 只打开系统提供者；所有句柄在本函数内按成功路径逐一关闭。
    unsafe {
        let mut alg = BCRYPT_ALG_HANDLE(ptr::null_mut());
        let status = BCryptOpenAlgorithmProvider(
            &mut alg,
            BCRYPT_SHA512_ALGORITHM,
            windows::core::PCWSTR::null(),
            BCRYPT_OPEN_ALGORITHM_PROVIDER_FLAGS(0),
        );
        if !status.is_ok() {
            return Err("unavailable");
        }
        let size = object_length(alg);
        if size.is_err() {
            let _ = BCryptCloseAlgorithmProvider(alg, 0);
            return Err("unavailable");
        }
        let mut object = vec![0u8; size.unwrap_or(0)];
        let mut hash = BCRYPT_HASH_HANDLE(ptr::null_mut());
        let status = BCryptCreateHash(alg, &mut hash, Some(&mut object), None, 0);
        if !status.is_ok() {
            let _ = BCryptCloseAlgorithmProvider(alg, 0);
            return Err("unavailable");
        }
        let mut out = [0u8; 64];
        let status = BCryptHashData(hash, data, 0);
        let status = if status.is_ok() {
            BCryptFinishHash(hash, &mut out, 0)
        } else {
            status
        };
        let _ = BCryptDestroyHash(hash);
        let _ = BCryptCloseAlgorithmProvider(alg, 0);
        status.is_ok().then_some(out).ok_or("unavailable")
    }
}

fn aes_cbc_decrypt(key: &[u8], iv: &[u8], input: &[u8]) -> Result<Vec<u8>> {
    // SAFETY: 提供者、密钥和 IV 缓冲区均在本函数内有效；IV 每次调用前重新复制，输出按 CNG 返回的长度截取。
    unsafe {
        let mut alg = BCRYPT_ALG_HANDLE(ptr::null_mut());
        let status = BCryptOpenAlgorithmProvider(
            &mut alg,
            BCRYPT_AES_ALGORITHM,
            windows::core::PCWSTR::null(),
            BCRYPT_OPEN_ALGORITHM_PROVIDER_FLAGS(0),
        );
        if !status.is_ok() {
            return Err("unavailable");
        }
        let mode: Vec<u8> = BCRYPT_CHAIN_MODE_CBC
            .as_wide()
            .iter()
            .copied()
            .chain([0])
            .flat_map(u16::to_le_bytes)
            .collect();
        let status = BCryptSetProperty(BCRYPT_HANDLE(alg.0), BCRYPT_CHAINING_MODE, &mode, 0);
        let size = if status.is_ok() {
            object_length(alg)
        } else {
            Err("unavailable")
        };
        if size.is_err() {
            let _ = BCryptCloseAlgorithmProvider(alg, 0);
            return Err("unavailable");
        }
        let mut object = vec![0u8; size.unwrap_or(0)];
        let mut handle = BCRYPT_KEY_HANDLE(ptr::null_mut());
        let status = BCryptGenerateSymmetricKey(alg, &mut handle, Some(&mut object), key, 0);
        if !status.is_ok() {
            let _ = BCryptCloseAlgorithmProvider(alg, 0);
            return Err("unavailable");
        }
        let mut result = 0u32;
        let mut chain = iv.to_vec();
        let status = BCryptDecrypt(
            handle,
            Some(input),
            None,
            Some(&mut chain),
            None,
            &mut result,
            BCRYPT_BLOCK_PADDING,
        );
        let mut out = vec![0u8; result as usize];
        let status = if status.is_ok() && result > 0 && result <= LIMIT as u32 {
            chain.copy_from_slice(iv);
            BCryptDecrypt(
                handle,
                Some(input),
                None,
                Some(&mut chain),
                Some(&mut out),
                &mut result,
                BCRYPT_BLOCK_PADDING,
            )
        } else if status.is_ok() {
            windows::Win32::Foundation::STATUS_INVALID_PARAMETER
        } else {
            status
        };
        let _ = BCryptDestroyKey(handle);
        let _ = BCryptCloseAlgorithmProvider(alg, 0);
        if !status.is_ok() || result as usize > out.len() {
            return Err("unavailable");
        }
        out.truncate(result as usize);
        Ok(out)
    }
}

// 解密 byteCrypto.js 的 base64 容器，校验 SHA-512 摘要；旧版明文 JSON 原样返回。
fn trae_decrypt(value: &str) -> Result<String> {
    let trimmed = value.trim();
    if trimmed.starts_with('{') {
        return Ok(trimmed.to_owned());
    }
    let raw = STANDARD.decode(trimmed).map_err(|_| "invalid")?;
    if raw.len() < 38 + 16 || (raw.len() - 38) % 16 != 0 {
        return Err("invalid");
    }
    let (_, left, right) = CRYPTO_HEADERS
        .iter()
        .find(|(header, _, _)| raw.starts_with(header))
        .ok_or("invalid")?;
    let mut buf = [0u8; 128];
    buf[..64].copy_from_slice(&sha512(&raw[6..38])?);
    for (i, slot) in buf[64..].iter_mut().enumerate() {
        *slot = left[i] ^ right[i];
    }
    let derived = sha512(&buf)?;
    // 密文损坏（含填充校验失败）属于凭据格式问题，不是本机加密服务故障。
    let plain =
        aes_cbc_decrypt(&derived[..16], &derived[16..32], &raw[38..]).map_err(|_| "invalid")?;
    if plain.len() < 64 {
        return Err("invalid");
    }
    let digest = sha512(&plain[64..])?;
    let mut diff = 0u8;
    for (a, b) in digest.iter().zip(&plain[..64]) {
        diff |= a ^ b;
    }
    if diff != 0 {
        return Err("invalid");
    }
    String::from_utf8(plain[64..].to_vec()).map_err(|_| "invalid")
}

fn trae_values(data: &Value) -> Vec<&str> {
    let mut values = Vec::new();
    if let Some(root) = data.as_object() {
        if let Some(preferred) = root.get(TRAE_AUTH_KEY).and_then(Value::as_str) {
            values.push(preferred);
        }
        for (key, value) in root {
            if key.starts_with(TRAE_AUTH_PREFIX)
                && key.len() > TRAE_AUTH_PREFIX.len()
                && key != TRAE_AUTH_KEY
                && !TRAE_EXCLUDED.contains(&key.as_str())
                && !key.starts_with(TRAE_DEVICE_PREFIX)
                && let Some(text) = value.as_str()
            {
                values.push(text);
            }
        }
    }
    values
}

// 只读当前用户 %APPDATA% 下 TRAE / TRAE SOLO（或 CN 版）的登录，按文件更新时间取最新的有效登录。
// SaaS 团队登录没有个人额度接口，不作为额度来源。
fn trae_login() -> Result<(String, &'static str)> {
    let roaming = directory("APPDATA").ok_or("missing")?;
    let editions = [
        ("cn", ["Trae CN", "TRAE SOLO CN"]),
        ("intl", ["Trae", "TRAE SOLO"]),
    ];
    let mut files: Vec<(SystemTime, PathBuf, &'static str)> = Vec::new();
    for (edition, folders) in editions {
        for folder in folders {
            let path = roaming.join(folder).join("User/globalStorage/storage.json");
            let modified = fs::metadata(&path)
                .and_then(|m| m.modified())
                .unwrap_or(SystemTime::UNIX_EPOCH);
            files.push((modified, path, edition));
        }
    }
    files.sort_by_key(|entry| std::cmp::Reverse(entry.0));
    for (_, path, edition) in files {
        let Ok(data) = read_json(&path) else { continue };
        for value in trae_values(&data) {
            let Ok(text) = trae_decrypt(value) else {
                continue;
            };
            let Ok(auth) = serde_json::from_str::<Value>(&text) else {
                continue;
            };
            let Ok(token) = header_value(&auth["token"]) else {
                continue;
            };
            if auth["account"]["scope"].as_str() == Some("saas") {
                continue;
            }
            return Ok((token.to_owned(), edition));
        }
    }
    Err("missing")
}

extern "C-unwind" fn trae_token(lua: Lua) -> c_int {
    let (token, edition) = match trae_login() {
        Ok(login) => login,
        Err(e) => return lua.failure(e),
    };
    lua.push_bytes(token.as_bytes());
    lua.push_bytes(edition.as_bytes());
    2
}

// 读取当前用户的 Windows 系统代理：只解析显式代理地址，不执行 PAC 脚本。
fn normalize_proxy(value: &str, default_scheme: &str) -> Option<String> {
    let value = value.trim();
    if value.is_empty() || value.len() > 256 || !value.bytes().all(|b| (0x21..=0x7e).contains(&b)) {
        return None;
    }
    let (scheme, rest) = match value.split_once("://") {
        Some((scheme, rest)) => {
            let scheme = scheme.to_ascii_lowercase();
            if !matches!(scheme.as_str(), "http" | "https" | "socks5" | "socks5h") {
                return None;
            }
            (format!("{scheme}://"), rest)
        }
        None => (default_scheme.to_owned(), value),
    };
    if rest.is_empty() || rest.contains(['@', '/', '\\', '?', '#']) {
        return None;
    }
    Some(format!("{scheme}{rest}"))
}

fn parse_proxy_server(raw: &str) -> Option<String> {
    let raw = raw.trim();
    if raw.is_empty() || raw.len() > 512 {
        return None;
    }
    let (mut http, mut https, mut socks, mut bare) = (None, None, None, None);
    for part in raw.split(';') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        if let Some((scheme, value)) = part.split_once('=') {
            match scheme.trim().to_ascii_lowercase().as_str() {
                "http" => http = Some(value),
                "https" => https = Some(value),
                "socks" => socks = Some(value),
                _ => {}
            }
        } else {
            bare = Some(part);
        }
    }
    if let Some(value) = https {
        return normalize_proxy(value, "http://");
    }
    if let Some(value) = http {
        return normalize_proxy(value, "http://");
    }
    if let Some(value) = bare {
        return normalize_proxy(value, "http://");
    }
    socks.and_then(|value| normalize_proxy(value, "socks5h://"))
}

fn system_proxy() -> String {
    use windows::Win32::System::Registry::{
        HKEY_CURRENT_USER, RRF_RT_REG_DWORD, RRF_RT_REG_SZ, RegGetValueW,
    };
    const SETTINGS: &str = "Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings";
    let path: Vec<u16> = SETTINGS.encode_utf16().chain([0]).collect();
    let enable_name: Vec<u16> = "ProxyEnable".encode_utf16().chain([0]).collect();
    let mut enabled = 0u32;
    let mut bytes = 4u32;
    // SAFETY: 注册表路径、值名和输出缓冲区均在调用期间有效；只读当前用户设置。
    let status = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            windows::core::PCWSTR(path.as_ptr()),
            windows::core::PCWSTR(enable_name.as_ptr()),
            RRF_RT_REG_DWORD,
            None,
            Some(&mut enabled as *mut u32 as *mut c_void),
            Some(&mut bytes),
        )
    };
    if status.0 != 0 || enabled == 0 {
        return String::new();
    }
    let server_name: Vec<u16> = "ProxyServer".encode_utf16().chain([0]).collect();
    let mut buf = [0u16; 1024];
    let mut bytes = (buf.len() * 2) as u32;
    // SAFETY: 缓冲区在调用期间独占且长度以字节传入。
    let status = unsafe {
        RegGetValueW(
            HKEY_CURRENT_USER,
            windows::core::PCWSTR(path.as_ptr()),
            windows::core::PCWSTR(server_name.as_ptr()),
            RRF_RT_REG_SZ,
            None,
            Some(buf.as_mut_ptr() as *mut c_void),
            Some(&mut bytes),
        )
    };
    if status.0 != 0 || bytes < 2 {
        return String::new();
    }
    let units = ((bytes as usize) / 2).min(buf.len());
    let text = String::from_utf16_lossy(&buf[..units]);
    parse_proxy_server(text.trim_end_matches('\0')).unwrap_or_default()
}

extern "C-unwind" fn system_proxy_lua(lua: Lua) -> c_int {
    let proxy = system_proxy();
    lua.push_bytes(proxy.as_bytes());
    1
}

// 只打开 WorkBuddy 官网的登录页；其他地址和含空白、控制字符的输入一律拒绝。
const WORKBUDDY_LOGIN: &str = "https://www.workbuddy.cn/login?";

fn workbuddy_login_url(url: &str) -> Result<()> {
    if url.len() > 1024
        || !url.starts_with(WORKBUDDY_LOGIN)
        || !url.bytes().all(|b| (0x21..=0x7e).contains(&b))
    {
        return Err("invalid");
    }
    Ok(())
}

extern "C-unwind" fn open_url(lua: Lua) -> c_int {
    let Ok(url) = lua.text(1) else {
        return lua.failure("invalid");
    };
    if let Err(e) = workbuddy_login_url(&url) {
        return lua.failure(e);
    }
    let target = windows::core::HSTRING::from(url);
    // SAFETY: HSTRING 在同步 Shell 调用期间保持有效的 UTF-16 地址；不传额外参数或目录。
    let status = unsafe {
        windows::Win32::UI::Shell::ShellExecuteW(
            None,
            windows::core::w!("open"),
            &target,
            windows::core::PCWSTR::null(),
            None,
            windows::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL,
        )
    };
    if status.0 as isize > 32 {
        lua.push_integer(1);
        1
    } else {
        lua.failure("unavailable")
    }
}

fn claude_login(dir: &Path) -> Result<(String, Option<String>)> {
    let data = read_json(&dir.join(".credentials.json"))?;
    let oauth = &data["claudeAiOauth"];
    // expiresAt 是访问令牌有效期，不是订阅到期日。
    let token = header_value(&oauth["accessToken"])?;
    let plan = match (
        oauth["subscriptionType"].as_str(),
        oauth["rateLimitTier"].as_str(),
    ) {
        (Some("max"), Some("default_claude_max_5x")) => Some("Max 5x"),
        (Some("max"), Some("default_claude_max_20x")) => Some("Max 20x"),
        (plan, _) => plan,
    };
    Ok((token.to_owned(), plan.map(str::to_owned)))
}

extern "C-unwind" fn claude_token(lua: Lua) -> c_int {
    let dir = home("CLAUDE_CONFIG_DIR", ".claude").ok_or("missing");
    let (token, plan) = match dir.and_then(|p| claude_login(&p)) {
        Ok(login) => login,
        Err(e) => return lua.failure(e),
    };
    lua.push_bytes(token.as_bytes());
    if let Some(plan) = plan {
        lua.push_bytes(plan.as_bytes());
        2
    } else {
        1
    }
}

fn codex_auth() -> Result<Value> {
    let dir = home("CODEX_HOME", ".codex").ok_or("missing")?;
    read_json(&dir.join("auth.json"))
}

fn codex_login(auth: &Value) -> Result<(&str, &str)> {
    // 旧版登录文件可能没有 auth_mode；API Key 登录不代表 ChatGPT 订阅。
    let legacy = auth["auth_mode"].is_null() && auth["OPENAI_API_KEY"].is_null();
    if auth["auth_mode"] != "chatgpt" && !legacy {
        return Err("missing");
    }
    let tokens = &auth["tokens"];
    Ok((
        header_value(&tokens["access_token"])?,
        header_value(&tokens["account_id"])?,
    ))
}

fn codex_subscription(auth: &Value, account: &str) -> Option<(String, String)> {
    // ID token 仅提供同一账户的套餐和到期日，查询方还须核对实际套餐。
    let payload = auth["tokens"]["id_token"].as_str()?.split('.').nth(1)?;
    let claims: Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(payload).ok()?).ok()?;
    let profile = &claims["https://api.openai.com/auth"];
    if profile["chatgpt_account_id"].as_str()? != account {
        return None;
    }
    Some((
        profile["chatgpt_plan_type"].as_str()?.to_owned(),
        profile["chatgpt_subscription_active_until"]
            .as_str()?
            .to_owned(),
    ))
}

extern "C-unwind" fn codex_token(lua: Lua) -> c_int {
    let auth = match codex_auth() {
        Ok(auth) => auth,
        Err(e) => return lua.failure(e),
    };
    let (token, account) = match codex_login(&auth) {
        Ok(login) => login,
        Err(e) => return lua.failure(e),
    };
    lua.push_bytes(token.as_bytes());
    lua.push_bytes(account.as_bytes());
    if let Some((plan, until)) = codex_subscription(&auth, account) {
        lua.push_bytes(plan.as_bytes());
        lua.push_bytes(until.as_bytes());
        4
    } else {
        2
    }
}

fn codex_expiry(result: &Value, auth: &Value) -> Option<String> {
    let (expected, until) = codex_subscription(auth, result["accountId"].as_str()?)?;
    let plan = result["rateLimitsByLimitId"]["codex"]["planType"]
        .as_str()
        .or_else(|| result["rateLimits"]["planType"].as_str())?;
    (expected == plan).then_some(until)
}

fn valid_page(key: &str) -> bool {
    matches!(
        key,
        "overview" | "agy" | "dsh" | "trae" | "workbuddy" | "wallets"
    )
}

// 页名独立于账号、额度和安装目录；重启时只恢复一个短标识。
extern "C-unwind" fn page(lua: Lua) -> c_int {
    let Some(dir) = directory("LOCALAPPDATA").map(|p| p.join("Island/state")) else {
        return lua.failure("unavailable");
    };
    let file = dir.join("quota-page");
    if lua.kind(1) <= 0 {
        let mut key = String::new();
        if let Ok(f) = fs::File::open(file)
            && f.take(33).read_to_string(&mut key).is_ok()
            && valid_page(&key)
        {
            lua.push_bytes(key.as_bytes());
            return 1;
        }
        return 0;
    }
    let Some(key) = lua.text(1).ok().filter(|s| valid_page(s)) else {
        return lua.failure("invalid");
    };
    if fs::create_dir_all(&dir)
        .and_then(|()| fs::write(file, &key))
        .is_err()
    {
        return lua.failure("unavailable");
    }
    lua.push_bytes(key.as_bytes());
    1
}

fn executable(dir: &Path, name: &str) -> Option<PathBuf> {
    let exe = dir.join(name);
    if exe.is_file() {
        return Some(exe);
    }
    // npm 全局安装仅在 PATH 暴露脚本。直接调用对应的 x64 程序，取消时不会遗留 Node 子进程。
    if name != "codex.exe" || !dir.join("codex.cmd").is_file() {
        return None;
    }
    let package = dir.join("node_modules/@openai/codex");
    [
        package.join("node_modules/@openai/codex-win32-x64"),
        package,
    ]
    .into_iter()
    .flat_map(|root| {
        let vendor = root.join("vendor/x86_64-pc-windows-msvc");
        [vendor.join("bin/codex.exe"), vendor.join("codex/codex.exe")]
    })
    .find(|p| p.is_file())
}

struct Request {
    child: Child,
    started: Instant,
    buffer: Vec<u8>,
    consumed: usize,
}

impl Request {
    fn start(kind: &str) -> Result<Self> {
        let (name, default) = match kind {
            "codex" => ("codex.exe", "Programs/OpenAI/Codex/bin"),
            "agy" => ("agy.exe", "agy/bin"),
            _ => return Err("invalid"),
        };
        // 不通过 shell 或当前工作目录解析可执行文件，兼容安装后尚未更新的 PATH。
        let path = env::var_os("PATH").unwrap_or_default();
        let exe = env::split_paths(&path)
            .filter(|p| p.is_absolute())
            .chain(directory("LOCALAPPDATA").map(|p| p.join(default)))
            .find_map(|p| executable(&p, name))
            .ok_or("missing")?;
        let mut cmd = Command::new(exe);
        if let Some(home) = directory("USERPROFILE") {
            cmd.current_dir(home);
        }
        if kind == "codex" {
            cmd.arg("app-server").stdin(Stdio::piped());
        } else {
            cmd.args(["usage", "--json"]).stdin(Stdio::null());
        }
        let child = cmd
            .creation_flags(NO_WINDOW)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| "unavailable")?;
        Self::new(child)
    }

    fn new(child: Child) -> Result<Self> {
        let mut job = Self {
            child,
            started: Instant::now(),
            buffer: Vec::new(),
            consumed: 0,
        };
        if let Some(input) = &mut job.child.stdin {
            input.write_all(INITIALIZE).map_err(|_| "unavailable")?;
        }
        Ok(job)
    }

    fn poll(&mut self) -> Result<Option<Vec<u8>>> {
        if self.started.elapsed() >= TIMEOUT {
            return Err("timeout");
        }
        let exit = self.child.try_wait().map_err(|_| "unavailable")?;
        let output = self.child.stdout.as_mut().unwrap();
        let pipe = HANDLE(output.as_raw_handle());
        let mut available = 0;
        // 匿名管道可能尚未收到完整行，只读已经到达的字节，不能阻塞插件消息泵。
        // SAFETY: stdout 在调用期间保持打开；只请求可读长度，不传数据缓冲区。
        let peek = unsafe { PeekNamedPipe(pipe, None, 0, None, Some(&mut available), None) };
        if peek.is_err() && exit.is_none() {
            return Ok(None);
        }
        if self.buffer.len() + available as usize > LIMIT {
            return Err("invalid");
        }
        output
            .take(available as u64)
            .read_to_end(&mut self.buffer)
            .map_err(|_| "unavailable")?;
        if let Some(input) = &mut self.child.stdin {
            // App Server 同时发通知。只处理匹配请求 ID 的完整 JSON 行，不返回账户资料。
            for line in self.buffer[self.consumed..].split_inclusive(|&b| b == b'\n') {
                if !line.ends_with(b"\n") {
                    break;
                }
                self.consumed += line.len();
                let Ok(mut msg) = serde_json::from_slice::<Value>(line) else {
                    continue;
                };
                let Some(id @ (1 | 2)) = msg["id"].as_u64() else {
                    continue;
                };
                let result = &mut msg["result"];
                if !result.is_object() {
                    return Err("unavailable");
                }
                if id == 1 {
                    input.write_all(READ_LIMITS).map_err(|_| "unavailable")?;
                    continue;
                }
                if result["accountId"].is_string()
                    && let Ok(auth) = codex_auth()
                    && let Some(until) = codex_expiry(result, &auth)
                {
                    result["subscriptionExpiresAt"] = Value::String(until);
                }
                result.as_object_mut().unwrap().remove("accountId");
                return Ok(Some(result.to_string().into_bytes()));
            }
        } else if exit.is_some_and(|status| status.success()) {
            return Ok(Some(std::mem::take(&mut self.buffer)));
        }
        if exit.is_some() {
            Err("unavailable")
        } else {
            Ok(None)
        }
    }
}

impl Drop for Request {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

enum Job {
    Cli(Request),
    Tokens(tokens::Scan),
}

type Slot = Option<Job>;
const TYPE: &CStr = c"island.quota.request";
const _: () = assert!(align_of::<Slot>() <= 8);

#[link(name = "lua51", kind = "raw-dylib")]
unsafe extern "C-unwind" {
    fn lua_newuserdata(l: Lua, bytes: usize) -> *mut c_void;
    fn luaL_newmetatable(l: Lua, name: *const c_char) -> c_int;
    fn luaL_checkudata(l: Lua, index: c_int, name: *const c_char) -> *mut c_void;
    fn lua_setmetatable(l: Lua, index: c_int) -> c_int;
    fn lua_pushvalue(l: Lua, index: c_int);
    fn lua_pushcclosure(l: Lua, f: Function, upvalues: c_int);
    fn lua_pushboolean(l: Lua, value: c_int);
}

extern "C-unwind" fn start(lua: Lua) -> c_int {
    spawn(lua, |kind| Request::start(kind).map(Job::Cli))
}

extern "C-unwind" fn token_usage(lua: Lua) -> c_int {
    spawn(lua, |kind| tokens::Scan::start(kind).map(Job::Tokens))
}

fn spawn(lua: Lua, launch: impl FnOnce(&str) -> Result<Job>) -> c_int {
    let Ok(kind) = lua.text(1) else {
        return lua.failure("invalid");
    };
    // SAFETY: 先为本 VM 的完整 userdata 安装终结器，再启动查询。
    let slot = unsafe {
        let slot = lua_newuserdata(lua, size_of::<Slot>()).cast::<Slot>();
        slot.write(None);
        luaL_newmetatable(lua, TYPE.as_ptr());
        lua_setmetatable(lua, -2);
        slot
    };
    match launch(&kind) {
        Ok(job) => {
            // SAFETY: 新槽仍由栈顶持有。
            unsafe { slot.write(Some(job)) };
            1
        }
        Err(e) => lua.failure(e),
    }
}

extern "C-unwind" fn cancel(lua: Lua) -> c_int {
    let _busy = lua::BusyGuard::enter(lua);
    finalize(lua)
}

extern "C-unwind" fn finalize(lua: Lua) -> c_int {
    // SAFETY: 元表校验后取走请求；取消与 GC 可重复执行。
    unsafe { (*luaL_checkudata(lua, 1, TYPE.as_ptr()).cast::<Slot>()).take() };
    0
}

extern "C-unwind" fn poll(lua: Lua) -> c_int {
    // SAFETY: 首参持有已校验的槽，返回 Lua 前结束借用。
    let slot = unsafe { &mut *luaL_checkudata(lua, 1, TYPE.as_ptr()).cast::<Slot>() };
    let Some(job) = slot else {
        return lua.failure("closed");
    };
    let result = match job {
        Job::Cli(cli) => cli.poll(),
        Job::Tokens(scan) => scan.poll(),
    };
    let Some(result) = result.transpose() else {
        return 0;
    };
    {
        let _busy = lua::BusyGuard::enter(lua);
        slot.take();
    }
    match result {
        Ok(body) => {
            lua.push_bytes(&body);
            1
        }
        Err(e) => lua.failure(e),
    }
}

#[unsafe(no_mangle)]
extern "C-unwind" fn luaopen_island_quota(lua: Lua) -> c_int {
    lua.module(&[(c"poll", poll), (c"cancel", cancel)]);
    // SAFETY: 元表仅本模块可见，方法表在其下方。
    unsafe {
        luaL_newmetatable(lua, TYPE.as_ptr());
        lua_pushvalue(lua, -2);
        lua.set(c"__index");
        lua_pushcclosure(lua, finalize, 0);
        lua.set(c"__gc");
        lua_pushboolean(lua, 0);
        lua.set(c"__metatable");
    }
    lua.module(&[
        (c"start", start),
        (c"tokens", token_usage),
        (c"codex_token", codex_token),
        (c"claude_token", claude_token),
        (c"dsh_token", dsh_token),
        (c"trae_token", trae_token),
        (c"open_url", open_url),
        (c"system_proxy", system_proxy_lua),
        (c"page", page),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    const DSH_CREDENTIALS: &str = "version: 1\nrecords:\n  deepseek-account-platform/default:\n    kind: grant\n    payload:\n      version: 1\n      token: aaaa\n      issuer: https://platform.deepseek.com\nrefs:\n  DEEPSEEK_API_KEY: bbbb\n";

    #[test]
    fn dsh_grant_is_only_used_with_the_public_issuer() {
        let dir = env::temp_dir().join(format!("Island dsh {}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join(".credentials.yaml");
        fs::write(&file, DSH_CREDENTIALS).unwrap();
        assert_eq!(dsh_login(&dir), Ok(("aaaa".into(), "bbbb".into())));
        assert_eq!(
            yaml_find(DSH_CREDENTIALS, &["refs", "DEEPSEEK_API_KEY"]).as_deref(),
            Some("bbbb")
        );
        for issuer in [
            "https://evil.example/",
            "https://platform.deepseek.com/other",
        ] {
            fs::write(&file, DSH_CREDENTIALS.replace(DSH_PLATFORM, issuer)).unwrap();
            assert_eq!(dsh_login(&dir), Ok((String::new(), "bbbb".into())));
        }
        fs::write(&file, "version: 2\n").unwrap();
        assert_eq!(dsh_login(&dir), Err("invalid"));
        fs::write(&file, DSH_CREDENTIALS.replace("grant", "other")).unwrap();
        assert_eq!(dsh_login(&dir), Ok((String::new(), "bbbb".into())));
        fs::write(&file, "version: 1\n").unwrap();
        assert_eq!(dsh_login(&dir), Err("missing"));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn trae_auth_blob_is_decrypted_and_checksum_checked() {
        const BLOB: &str = "dGMFEAAAAAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+MWLjRaR3FMhKaQOga+ILpwVcMPIWwW882qUF+KelTnF6xH4OXu4bFlVgm9w+gj1G9gQQv6B0Yyjr7Y2UGOq1F3X3C3MHUKK5AlGPX3+OtyvnfDdh8I3I0clBEl6/gZuCLH4UV+KQqMcGky7kqYOWb/oRpumMv94o3GTwCoPne+IP/nZiPiUERvmOHD/+UN6o=";
        let text = trae_decrypt(BLOB).unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&text).unwrap()["token"],
            "fixture-token"
        );
        assert_eq!(
            trae_decrypt(r#"{"token":"plain"}"#).unwrap(),
            r#"{"token":"plain"}"#
        );
        assert_eq!(trae_decrypt("not-base64"), Err("invalid"));
        let mut bytes = STANDARD.decode(BLOB).unwrap();
        let last = bytes.len() - 1;
        bytes[last] ^= 1;
        assert_eq!(trae_decrypt(&STANDARD.encode(&bytes)), Err("invalid"));
    }

    #[test]
    fn system_proxy_parses_windows_proxy_server_forms() {
        for (raw, expected) in [
            ("127.0.0.1:7890", Some("http://127.0.0.1:7890")),
            (
                "http=127.0.0.1:7891;https=127.0.0.1:7892",
                Some("http://127.0.0.1:7892"),
            ),
            ("http=127.0.0.1:7891", Some("http://127.0.0.1:7891")),
            ("socks=127.0.0.1:1080", Some("socks5h://127.0.0.1:1080")),
            (
                "https=socks5h://127.0.0.1:1080",
                Some("socks5h://127.0.0.1:1080"),
            ),
            ("", None),
            ("user:pass@127.0.0.1:7890", None),
            ("ftp://127.0.0.1:21", None),
            ("http=127.0.0.1:1;https=bad value", None),
        ] {
            assert_eq!(parse_proxy_server(raw).as_deref(), expected, "{raw:?}");
        }
    }

    #[test]
    fn open_url_only_accepts_workbuddy_login_pages() {
        assert_eq!(
            workbuddy_login_url("https://www.workbuddy.cn/login?platform=brimdeck&state=a-b_c"),
            Ok(())
        );
        for bad in [
            "http://www.workbuddy.cn/login?state=x",
            "https://www.workbuddy.cn/login?state=x\r\n",
            "https://evil.example/login?state=x",
            "https://www.workbuddy.cn/login?state=a b",
            "https://www.workbuddy.cn/login",
        ] {
            assert_eq!(workbuddy_login_url(bad), Err("invalid"));
        }
    }

    #[test]
    fn only_sign_in_keys_are_scanned() {
        let data = serde_json::json!({
            TRAE_AUTH_KEY: "encrypted",
            "iCubeAuthInfo://other": "fallback",
            "iCubeAuthInfo://usertag": "ignored",
            "iCubeAuthInfo://icube-dc:1": "ignored",
            "other": "ignored"
        });
        assert_eq!(trae_values(&data), ["encrypted", "fallback"]);
    }

    #[test]
    fn npm_shim_resolves_to_the_native_cli() {
        let dir = env::temp_dir().join(format!("Island npm {}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("codex.cmd"), "exit 1").unwrap();
        assert_eq!(executable(&dir, "codex.exe"), None);
        let bin = dir.join("node_modules/@openai/codex/node_modules/@openai/codex-win32-x64/vendor/x86_64-pc-windows-msvc/bin");
        fs::create_dir_all(&bin).unwrap();
        let exe = bin.join("codex.exe");
        fs::write(&exe, []).unwrap();
        assert_eq!(executable(&dir, "codex.exe"), Some(exe));
        assert_eq!(executable(&dir, "agy.exe"), None);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn only_the_current_claude_access_token_is_accepted() {
        let dir = env::temp_dir().join(format!("Island 额度 {}", std::process::id()));
        fs::create_dir(&dir).unwrap();
        assert_eq!(claude_login(&dir), Err("missing"));
        let path = dir.join(".credentials.json");
        for (token, expected) in [
            ("selected", Ok("selected")),
            (r"bad\r\nheader", Err("invalid")),
        ] {
            let bytes = format!(
                r#"{{"claudeAiOauth":{{"accessToken":"{token}","refreshToken":"ignored","subscriptionType":"max","rateLimitTier":"default_claude_max_5x","expiresAt":1800000000}}}}"#
            );
            fs::write(&path, &bytes).unwrap();
            assert_eq!(
                claude_login(&dir),
                expected.map(|t: &str| (t.to_owned(), Some("Max 5x".into())))
            );
            assert_eq!(fs::read_to_string(&path).unwrap(), bytes);
        }
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn codex_login_requires_chatgpt_credentials_and_safe_headers() {
        let mut auth = serde_json::json!({"tokens":{
            "access_token":"login","account_id":"a","refresh_token":"ignore"
        }});
        assert_eq!(codex_login(&auth), Ok(("login", "a")));
        auth["OPENAI_API_KEY"] = "key".into();
        assert_eq!(codex_login(&auth), Err("missing"));
        auth["auth_mode"] = "apikey".into();
        assert_eq!(codex_login(&auth), Err("missing"));
        auth["auth_mode"] = "chatgpt".into();
        assert_eq!(codex_login(&auth), Ok(("login", "a")));
        for field in ["account_id", "access_token"] {
            for bad in ["", "a\r\nX: y"] {
                let mut invalid = auth.clone();
                invalid["tokens"][field] = bad.into();
                assert_eq!(codex_login(&invalid), Err("invalid"));
            }
        }
    }

    #[test]
    fn codex_expiry_belongs_to_the_current_subscription() {
        let until = "2027-01-15T08:00:00Z";
        let claims = serde_json::json!({"exp":123, "https://api.openai.com/auth":{
            "chatgpt_account_id":"a","chatgpt_plan_type":"plus","chatgpt_subscription_active_until":until
        }});
        let payload = URL_SAFE_NO_PAD.encode(claims.to_string());
        let auth = serde_json::json!({"tokens":{"id_token":format!("header.{payload}.sig")}});
        for (account, plan, expected) in [
            ("a", Some("plus"), Some(until)),
            ("a", None, None),
            ("a", Some("free"), None),
            ("b", Some("plus"), None),
        ] {
            let result = serde_json::json!({"accountId":account,"rateLimits":{"planType":plan}});
            assert_eq!(codex_expiry(&result, &auth).as_deref(), expected);
        }
    }

    fn app_server_fixture() {
        let mut lines = io::stdin().lines();
        for method in ["initialize", "initialized", "account/rateLimits/read"] {
            let msg: Value = serde_json::from_str(&lines.next().unwrap().unwrap()).unwrap();
            assert_eq!(msg["method"], method);
            if method == "initialize" {
                println!("\n{}", serde_json::json!({"id":1,"result":{}}));
            }
        }
        println!("{}", serde_json::json!({"method":"account/updated"}));
        println!("{}", serde_json::json!({"id":2,"result":{"rateLimits":{}}}));
        // 模拟收到结果后仍在等待下一条命令的常驻服务。
        let _ = lines.next();
    }

    #[test]
    fn poll_filters_notifications_and_reaps_the_server() {
        if env::var_os("ISLAND_QUOTA_FIXTURE").is_some() {
            return app_server_fixture();
        }
        let child = Command::new(env::current_exe().unwrap())
            .args([
                "--exact",
                std::thread::current().name().unwrap(),
                "--nocapture",
            ])
            .env("ISLAND_QUOTA_FIXTURE", "1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut job = Request::new(child).unwrap();
        loop {
            if let Some(body) = job.poll().unwrap() {
                assert_eq!(body, br#"{"rateLimits":{}}"#);
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        job.started -= TIMEOUT;
        assert_eq!(job.poll(), Err("timeout"));
        assert!(job.child.try_wait().unwrap().is_none());
        drop(job);
    }
}
