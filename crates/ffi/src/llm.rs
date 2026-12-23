//! C-ABI bridge for optional OpenAI-compatible remote LLM features (`chime_llm_*`).
//!
//! Every entry point returns a heap-allocated JSON object with the unified shape
//! `{"ok": bool, "text": String, "error": String | null}`. Callers own the returned string and
//! must release it via `chime_string_free`. Errors never contain the API key.

use std::{
    ffi::{CStr, c_char},
    path::{Path, PathBuf},
};

use chime_llm::{LlmClient, LlmConfig, LlmError, LlmTask};
use serde::Serialize;

use crate::{encode_json, ffi_guard};

/// Unified JSON payload returned by every `chime_llm_*` function.
#[derive(Debug, Serialize)]
struct LlmFfiResponse {
    ok: bool,
    text: String,
    error: Option<String>,
}

impl LlmFfiResponse {
    fn success(text: impl Into<String>) -> Self {
        Self {
            ok: true,
            text: text.into(),
            error: None,
        }
    }

    fn failure(error: impl Into<String>) -> Self {
        Self {
            ok: false,
            text: String::new(),
            error: Some(error.into()),
        }
    }
}

/// JSON payload returned by [`chime_llm_config_json`], including the full config object.
#[derive(Debug, Serialize)]
struct LlmConfigJsonResponse {
    ok: bool,
    text: String,
    error: Option<String>,
    config: Option<LlmConfig>,
}

impl LlmConfigJsonResponse {
    fn success(config: LlmConfig) -> Self {
        Self {
            ok: true,
            text: String::new(),
            error: None,
            config: Some(config),
        }
    }

    fn failure(error: impl Into<String>) -> Self {
        Self {
            ok: false,
            text: String::new(),
            error: Some(error.into()),
            config: None,
        }
    }
}

/// Reads a nullable C string as an owned UTF-8 string; null or empty yields `None`.
///
/// # Safety
///
/// Caller must pass either null or a valid NUL-terminated UTF-8 C string.
unsafe fn opt_cstr_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Boundary contract requires a valid NUL-terminated string.
    let text = unsafe { CStr::from_ptr(ptr) }
        .to_string_lossy()
        .into_owned();
    if text.is_empty() { None } else { Some(text) }
}

/// Resolves the explicit `--config` path or falls back to the default `llm.toml` location.
///
/// # Safety
///
/// `config_path` must be null or a valid NUL-terminated UTF-8 C string.
unsafe fn resolve_config_path(config_path: *const c_char) -> PathBuf {
    unsafe { opt_cstr_string(config_path) }.map_or_else(LlmConfig::default_path, PathBuf::from)
}

/// Loads `llm.toml`, converting a missing file into an explicit error instead of `load_optional`'s
/// silent `None` so callers can report the exact path to configure.
fn load_config(path: &Path) -> Result<LlmConfig, LlmError> {
    if !path.exists() {
        return Err(LlmError::Io(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            format!("LLM config not found at {}", path.display()),
        )));
    }
    LlmConfig::load(path)
}

/// Loads an enabled config and builds a validated client; disabled configs fail with a clear
/// message instead of silently changing Chime behavior.
fn load_enabled_client(path: &Path) -> Result<LlmClient, LlmError> {
    let cfg = load_config(path)?;
    if !cfg.enabled {
        return Err(LlmError::Config(
            "LLM is disabled in llm.toml (set enabled = true)".to_string(),
        ));
    }
    LlmClient::new(cfg)
}

/// Maps crate errors to short, user-facing Chinese messages for the Swift preview panel.
///
/// Only the config path and server message are included; `api_key` is never interpolated.
fn friendly_error(err: &LlmError, path: &Path) -> String {
    let message = match err {
        LlmError::Io(io) if io.kind() == std::io::ErrorKind::NotFound => {
            format!(
                "尚未配置 AI 润色：请创建 {}（参考 docs/llm.toml.example，权限 0600）",
                path.display()
            )
        }
        LlmError::Io(io) => format!("读取 AI 配置失败：{io}"),
        LlmError::Toml(parse) => format!("AI 配置格式错误：{parse}"),
        LlmError::Config(message) if message.contains("disabled") => {
            "AI 润色未启用：请在 llm.toml 中设置 enabled = true".to_string()
        }
        LlmError::Config(message) if message.contains("api_key") => {
            format!("尚未配置 API key：请在 {} 中设置 api_key", path.display())
        }
        LlmError::Config(message) => format!("AI 配置无效：{message}"),
        LlmError::Network(message) => format!("AI 网络请求失败：{message}"),
        LlmError::Api(message) => format!("AI 服务返回错误：{message}"),
        LlmError::Parse(message) => format!("AI 响应解析失败：{message}"),
        LlmError::Empty => "AI 返回了空内容".to_string(),
    };
    redact_api_key(&message, path)
}

/// Masks the configured `api_key` if a TOML parser error echoed the offending file line.
fn redact_api_key(message: &str, path: &Path) -> String {
    let Ok(text) = std::fs::read_to_string(path) else {
        return message.to_string();
    };
    let mut redacted = message.to_string();
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if key.trim() != "api_key" {
            continue;
        }
        let secret = value
            .trim()
            .trim_matches(|ch| ch == '"' || ch == '\'')
            .trim();
        if !secret.is_empty() && redacted.contains(secret) {
            redacted = redacted.replace(secret, "***");
        }
    }
    redacted
}

fn status_response(path: &Path) -> LlmFfiResponse {
    match load_config(path) {
        Ok(cfg) if cfg.enabled => LlmFfiResponse::success("ready"),
        Ok(_) => LlmFfiResponse::failure("AI 润色未启用：请在 llm.toml 中设置 enabled = true"),
        Err(err) => LlmFfiResponse::failure(friendly_error(&err, path)),
    }
}

/// Runs `build` inside the FFI panic boundary and serializes its response. The fallback is
/// allocated only after a panic, so the happy path performs exactly one heap allocation.
fn guarded_json_with<T: Serialize>(
    build: impl FnOnce() -> T,
    panic_fallback: impl FnOnce() -> T,
) -> *mut c_char {
    let ptr = ffi_guard(std::ptr::null_mut(), || encode_json(&build()));
    if ptr.is_null() {
        encode_json(&panic_fallback())
    } else {
        ptr
    }
}

fn guarded_json(build: impl FnOnce() -> LlmFfiResponse) -> *mut c_char {
    guarded_json_with(build, || LlmFfiResponse::failure("AI 内部错误"))
}

/// Reports whether `llm.toml` exists, is valid, and has `enabled = true`.
///
/// `config_path` may be null to use `~/Library/Application Support/Chime/llm.toml`.
/// Returned JSON `{"ok": true, "text": "ready", "error": null}` is safe to display; the API key is
/// never included. The returned pointer must be freed with [`crate::chime_string_free`].
///
/// # Safety
///
/// `config_path` must be null or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_status_json(config_path: *const c_char) -> *mut c_char {
    guarded_json(|| {
        // SAFETY: Caller passes null or a valid C string.
        let path = unsafe { resolve_config_path(config_path) };
        status_response(&path)
    })
}

/// Reads `llm.toml` and returns the full configuration as JSON.
///
/// Response shape: `{"ok": true, "text": "", "error": null, "config": {...}}`. A missing file
/// yields the default [`LlmConfig`] with `ok = true`; malformed or invalid TOML yields
/// `{"ok": false, "text": "", "error": "...", "config": null}` with a Chinese error. The
/// returned `config.api_key` is intended for the settings UI; error messages never include the
/// key. The returned pointer must be freed with [`crate::chime_string_free`].
///
/// # Safety
///
/// `config_path` must be null or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_config_json(config_path: *const c_char) -> *mut c_char {
    guarded_json_with(
        || {
            // SAFETY: Caller passes null or a valid C string.
            let path = unsafe { resolve_config_path(config_path) };
            if !path.exists() {
                return LlmConfigJsonResponse::success(LlmConfig::default());
            }
            match LlmConfig::load(&path) {
                Ok(config) => LlmConfigJsonResponse::success(config),
                Err(err) => LlmConfigJsonResponse::failure(friendly_error(&err, &path)),
            }
        },
        || LlmConfigJsonResponse::failure("AI 内部错误"),
    )
}

/// Validates a JSON-encoded [`LlmConfig`] and atomically saves it as `llm.toml` (`0600`).
///
/// Missing parent directories are created. Validation and serialization finish before the
/// original file is replaced, so failures never corrupt an existing config. Returns the unified
/// `{"ok": bool, "text": String, "error": String | null}` JSON; on success `text = "saved"`.
/// Error messages are Chinese and never include the API key. The returned pointer must be freed
/// with [`crate::chime_string_free`].
///
/// # Safety
///
/// `config_json` and `config_path` must each be null or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_save_config_json(
    config_json: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    guarded_json(|| {
        // SAFETY: Caller passes null or a valid C string.
        let raw = unsafe { opt_cstr_string(config_json) }.unwrap_or_default();
        if raw.trim().is_empty() {
            return LlmFfiResponse::failure("配置 JSON 为空");
        }
        let config: LlmConfig = match serde_json::from_str(&raw) {
            Ok(config) => config,
            Err(err) => {
                return LlmFfiResponse::failure(format!("AI 配置 JSON 格式错误：{err}"));
            }
        };
        // SAFETY: Caller passes null or a valid C string.
        let path = unsafe { resolve_config_path(config_path) };
        if let Err(err) = config.validate() {
            return LlmFfiResponse::failure(friendly_error(&err, &path));
        }
        if let Err(err) = config.save(&path) {
            let message = match err {
                LlmError::Io(io) => format!("保存 AI 配置失败（{}）：{io}", path.display()),
                LlmError::Config(detail) => format!("AI 配置无效：{detail}"),
                other => friendly_error(&other, &path),
            };
            return LlmFfiResponse::failure(redact_api_key(&message, &path));
        }
        LlmFfiResponse::success("saved")
    })
}

/// Applies a built-in LLM task to `text` through `/chat/completions`.
///
/// `task` must be `"rewrite"`, `"polish"`, `"translate"`, or `"summarize"`. `instruction` may be
/// null or empty to use the task default, including automatic translation direction. Returns the
/// unified `{"ok": bool, "text": String, "error": String | null}` JSON. The returned pointer must
/// be freed with [`crate::chime_string_free`].
///
/// # Safety
///
/// `task`, `text`, `instruction`, and `config_path` must each be null or a valid NUL-terminated
/// UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_apply(
    task: *const c_char,
    text: *const c_char,
    instruction: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    guarded_json(|| {
        // SAFETY: Caller passes null or a valid C string.
        let task_raw = unsafe { opt_cstr_string(task) }.unwrap_or_default();
        if task_raw.trim().is_empty() {
            return LlmFfiResponse::failure("任务类型为空");
        }
        let Ok(task) = LlmTask::parse(&task_raw) else {
            return LlmFfiResponse::failure(format!(
                "不支持的任务类型：{}（支持 rewrite、polish、translate、summarize）",
                task_raw.trim()
            ));
        };
        // SAFETY: Caller passes null or a valid C string.
        let text = unsafe { opt_cstr_string(text) }.unwrap_or_default();
        if text.trim().is_empty() {
            let message = match task {
                LlmTask::Translate => "请先选中要翻译的文本",
                LlmTask::Summarize => "请先选中要总结的文本",
                LlmTask::Rewrite | LlmTask::Polish => "请先选中要润色的文本",
            };
            return LlmFfiResponse::failure(message);
        }
        // SAFETY: Caller passes null or a valid C string.
        let instruction = unsafe { opt_cstr_string(instruction) };
        // SAFETY: Caller passes null or a valid C string.
        let path = unsafe { resolve_config_path(config_path) };
        match load_enabled_client(&path)
            .and_then(|client| client.run_task(task, &text, instruction.as_deref()))
        {
            Ok(output) => LlmFfiResponse::success(output),
            Err(err) => LlmFfiResponse::failure(friendly_error(&err, &path)),
        }
    })
}

/// Polishes `selected_text` through `/chat/completions`.
///
/// An empty/null `instruction` uses Chime's built-in polish prompt. `config_path` may be null to
/// use the default `llm.toml`. Blocking network I/O runs on the caller's thread (Swift invokes it
/// off the main thread). The returned JSON pointer must be freed with [`crate::chime_string_free`].
///
/// # Safety
///
/// `selected_text`, `instruction`, and `config_path` must each be null or a valid NUL-terminated
/// UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_rewrite(
    selected_text: *const c_char,
    instruction: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    guarded_json(|| {
        let text = unsafe { opt_cstr_string(selected_text) }.unwrap_or_default();
        if text.trim().is_empty() {
            return LlmFfiResponse::failure("请先选中要润色的文本");
        }
        let instruction = unsafe { opt_cstr_string(instruction) }.unwrap_or_default();
        let path = unsafe { resolve_config_path(config_path) };
        match load_enabled_client(&path).and_then(|client| {
            if instruction.trim().is_empty() {
                client.polish(&text)
            } else {
                client.rewrite(&text, &instruction, &[])
            }
        }) {
            Ok(output) => LlmFfiResponse::success(output),
            Err(err) => LlmFfiResponse::failure(friendly_error(&err, &path)),
        }
    })
}

/// Converts a whole-sentence pinyin buffer into natural Chinese through `/chat/completions`.
///
/// `config_path` may be null to use the default `llm.toml`. The returned JSON pointer must be
/// freed with [`crate::chime_string_free`].
///
/// # Safety
///
/// `pinyin` and `config_path` must each be null or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_convert_pinyin(
    pinyin: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    guarded_json(|| {
        let text = unsafe { opt_cstr_string(pinyin) }.unwrap_or_default();
        if text.trim().is_empty() {
            return LlmFfiResponse::failure("拼音输入为空");
        }
        let path = unsafe { resolve_config_path(config_path) };
        match load_enabled_client(&path).and_then(|client| client.convert_pinyin(&text)) {
            Ok(output) => LlmFfiResponse::success(output),
            Err(err) => LlmFfiResponse::failure(friendly_error(&err, &path)),
        }
    })
}

#[cfg(test)]
mod tests {
    use std::{
        ffi::CString,
        io::{Read, Write},
        net::TcpListener,
        thread::{self, JoinHandle},
    };

    use super::*;

    fn temp_config(contents: &str) -> (tempfile::TempDir, CString) {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        std::fs::write(&path, contents).expect("write llm.toml");
        let c_path = CString::new(path.to_string_lossy().into_owned()).expect("c path");
        (dir, c_path)
    }

    /// Minimal one-shot OpenAI-compatible server so FFI tests exercise the real HTTP + JSON path
    /// without external network access.
    fn mock_chat_server(body: &'static str) -> (String, JoinHandle<()>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().expect("mock addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            read_http_request(&mut stream);
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \
                 {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream
                .write_all(response.as_bytes())
                .expect("write response");
        });
        (format!("http://{addr}/v1"), handle)
    }

    fn read_http_request(stream: &mut std::net::TcpStream) {
        let mut bytes = Vec::new();
        let mut buf = [0_u8; 4096];
        loop {
            let n = stream.read(&mut buf).expect("read request");
            if n == 0 {
                break;
            }
            bytes.extend_from_slice(&buf[..n]);
            let text = String::from_utf8_lossy(&bytes);
            if let Some(pos) = text.find("\r\n\r\n") {
                let header = &text[..pos];
                let content_len = header
                    .lines()
                    .find_map(|line| {
                        let (name, value) = line.split_once(':')?;
                        if name.eq_ignore_ascii_case("content-length") {
                            value.trim().parse::<usize>().ok()
                        } else {
                            None
                        }
                    })
                    .unwrap_or(0);
                if bytes.len() >= pos + 4 + content_len {
                    break;
                }
            }
        }
    }

    fn call_json(ptr: *mut c_char) -> serde_json::Value {
        assert!(!ptr.is_null());
        // SAFETY: FFI return is a valid NUL-terminated JSON string.
        let raw = unsafe { CStr::from_ptr(ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { crate::chime_string_free(ptr) };
        serde_json::from_str(&raw).expect("valid JSON")
    }

    #[test]
    fn status_missing_config_returns_friendly_error_json() {
        let dir = tempfile::tempdir().expect("tempdir");
        let missing = dir.path().join("missing.toml");
        let c_path = CString::new(missing.to_string_lossy().into_owned()).expect("c path");
        let value = call_json(unsafe { chime_llm_status_json(c_path.as_ptr()) });
        assert_eq!(value["ok"], false);
        assert_eq!(value["text"], "");
        assert!(
            value["error"]
                .as_str()
                .is_some_and(|e| e.contains("尚未配置 AI"))
        );
        // Null config path must be safe (reads default path or reports missing cleanly).
        let value = call_json(unsafe { chime_llm_status_json(std::ptr::null()) });
        assert!(value.get("ok").is_some());
        assert!(value.get("text").is_some());
        assert!(value.get("error").is_some());
    }

    #[test]
    fn status_disabled_and_valid_never_leak_key() {
        let (_dir, c_path) = temp_config("enabled = false\napi_key = \"sk-secret-key\"\n");
        let value = call_json(unsafe { chime_llm_status_json(c_path.as_ptr()) });
        assert_eq!(value["ok"], false);
        assert!(
            value["error"]
                .as_str()
                .is_some_and(|e| e.contains("未启用"))
        );

        let (_dir, c_path) = temp_config(
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-secret-key\"\n",
        );
        // SAFETY: Valid test C string.
        let ptr = unsafe { chime_llm_status_json(c_path.as_ptr()) };
        assert!(!ptr.is_null());
        let raw = unsafe { CStr::from_ptr(ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { crate::chime_string_free(ptr) };
        assert!(!raw.contains("sk-secret-key"));
        let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "ready");
        assert!(value["error"].is_null());
    }

    #[test]
    fn rewrite_polish_and_convert_pinyin_return_unified_json() {
        let (base_url, server) =
            mock_chat_server(r#"{"choices":[{"message":{"content":"润色后的文本"}}]}"#);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let text = CString::new("这个方案我觉得还行").expect("text");
        let ptr = unsafe { chime_llm_rewrite(text.as_ptr(), std::ptr::null(), c_path.as_ptr()) };
        server.join().expect("join");
        let value = call_json(ptr);
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "润色后的文本");
        assert!(value["error"].is_null());

        let (base_url, server) =
            mock_chat_server(r#"{"choices":[{"message":{"content":"你好世界"}}]}"#);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("ni hao shi jie").expect("pinyin");
        let ptr = unsafe { chime_llm_convert_pinyin(pinyin.as_ptr(), c_path.as_ptr()) };
        server.join().expect("join");
        let value = call_json(ptr);
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "你好世界");
        assert!(value["error"].is_null());
    }

    #[test]
    fn null_and_empty_inputs_are_safe_errors() {
        let value = call_json(unsafe {
            chime_llm_rewrite(std::ptr::null(), std::ptr::null(), std::ptr::null())
        });
        assert_eq!(value["ok"], false);
        assert!(value["error"].as_str().is_some_and(|e| e.contains("选中")));

        let value =
            call_json(unsafe { chime_llm_convert_pinyin(std::ptr::null(), std::ptr::null()) });
        assert_eq!(value["ok"], false);
        assert!(value["error"].as_str().is_some_and(|e| e.contains("拼音")));
    }

    #[test]
    fn config_json_missing_file_returns_default_config() {
        let dir = tempfile::tempdir().expect("tempdir");
        let missing = dir.path().join("missing.toml");
        let c_path = CString::new(missing.to_string_lossy().into_owned()).expect("c path");
        let value = call_json(unsafe { chime_llm_config_json(c_path.as_ptr()) });
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "");
        assert!(value["error"].is_null());
        let config = &value["config"];
        assert_eq!(config["enabled"], false);
        assert_eq!(config["base_url"], "http://127.0.0.1:8117/v1");
        assert_eq!(config["api_key"], "");
        assert_eq!(config["model"], "group/deepseek-flash-a100");
        let temperature = config["temperature"].as_f64().expect("temperature");
        assert!((temperature - 0.3).abs() < 1e-6);
        assert_eq!(config["max_tokens"], 512);
        assert_eq!(config["timeout_ms"], 15_000);
    }

    #[test]
    fn config_json_loads_valid_and_redacts_key_from_toml_error() {
        let (_dir, c_path) = temp_config(
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-secret-key\"\nmodel = \"custom-model\"\ntemperature = 0.7\nmax_tokens = \
             1024\ntimeout_ms = 20000\n",
        );
        let value = call_json(unsafe { chime_llm_config_json(c_path.as_ptr()) });
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "");
        assert!(value["error"].is_null());
        assert_eq!(value["config"]["enabled"], true);
        assert_eq!(value["config"]["api_key"], "sk-secret-key");
        assert_eq!(value["config"]["model"], "custom-model");
        assert_eq!(value["config"]["max_tokens"], 1024);
        assert_eq!(value["config"]["timeout_ms"], 20000);

        let (_dir, c_path) =
            temp_config("enabled = true\napi_key = \"sk-secret-key\"\nbase_url = [\n");
        let ptr = unsafe { chime_llm_config_json(c_path.as_ptr()) };
        assert!(!ptr.is_null());
        let raw = unsafe { CStr::from_ptr(ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { crate::chime_string_free(ptr) };
        assert!(!raw.contains("sk-secret-key"));
        let value: serde_json::Value = serde_json::from_str(&raw).expect("json");
        assert_eq!(value["ok"], false);
        assert!(value["config"].is_null());
        assert_eq!(value["text"], "");
        assert!(
            value["error"]
                .as_str()
                .is_some_and(|e| e.contains("格式错误"))
        );
    }

    #[test]
    fn save_config_writes_0600_and_preserves_original_on_failure() {
        use std::os::unix::fs::PermissionsExt;

        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("nested/deep/llm.toml");
        let c_path = CString::new(path.to_string_lossy().into_owned()).expect("c path");
        let config_json = CString::new(
            r#"{"enabled":true,"base_url":"http://127.0.0.1:8117/v1","api_key":"sk-saved-key","model":"saved-model","temperature":0.3,"max_tokens":512,"timeout_ms":15000}"#,
        )
        .expect("json");
        let value =
            call_json(unsafe { chime_llm_save_config_json(config_json.as_ptr(), c_path.as_ptr()) });
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "saved");
        assert!(value["error"].is_null());
        let mode = std::fs::metadata(&path)
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
        let loaded = call_json(unsafe { chime_llm_config_json(c_path.as_ptr()) });
        assert_eq!(loaded["ok"], true);
        assert_eq!(loaded["config"]["api_key"], "sk-saved-key");
        assert_eq!(loaded["config"]["model"], "saved-model");
        let original_toml = std::fs::read_to_string(&path).expect("read");

        let invalid_json = CString::new(
            r#"{"enabled":true,"base_url":"not-a-url","api_key":"sk-new-key","model":"m","temperature":0.3,"max_tokens":512,"timeout_ms":15000}"#,
        )
        .expect("json");
        let value = call_json(unsafe {
            chime_llm_save_config_json(invalid_json.as_ptr(), c_path.as_ptr())
        });
        assert_eq!(value["ok"], false);
        let error = value["error"].as_str().expect("error");
        assert!(error.contains("base_url"));
        assert!(!error.contains("sk-new-key"));
        assert_eq!(std::fs::read_to_string(&path).expect("read"), original_toml);

        let malformed = CString::new("{not json").expect("json");
        let value =
            call_json(unsafe { chime_llm_save_config_json(malformed.as_ptr(), c_path.as_ptr()) });
        assert_eq!(value["ok"], false);
        assert!(
            value["error"]
                .as_str()
                .is_some_and(|e| e.contains("格式错误"))
        );
        assert_eq!(std::fs::read_to_string(&path).expect("read"), original_toml);

        let parent = path.parent().expect("parent");
        std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o555))
            .expect("chmod read-only");
        let new_json = CString::new(
            r#"{"enabled":true,"base_url":"http://127.0.0.1:9999/v1","api_key":"sk-other-key","model":"other-model","temperature":0.3,"max_tokens":512,"timeout_ms":15000}"#,
        )
        .expect("json");
        let value =
            call_json(unsafe { chime_llm_save_config_json(new_json.as_ptr(), c_path.as_ptr()) });
        std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))
            .expect("chmod restore");
        assert_eq!(value["ok"], false);
        assert!(value["error"].as_str().is_some_and(|e| e.contains("保存")));
        assert_eq!(std::fs::read_to_string(&path).expect("read"), original_toml);
        let mode = std::fs::metadata(&path)
            .expect("metadata")
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
    }

    fn apply_once(
        task: &str,
        text: &str,
        instruction: Option<&str>,
        response: &'static str,
    ) -> serde_json::Value {
        let (base_url, server) = mock_chat_server(response);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let c_task = CString::new(task).expect("task");
        let c_text = CString::new(text).expect("text");
        let c_instruction = instruction.map(|value| CString::new(value).expect("instruction"));
        let instruction_ptr = c_instruction
            .as_ref()
            .map_or(std::ptr::null(), |value| value.as_ptr());
        let ptr = unsafe {
            chime_llm_apply(
                c_task.as_ptr(),
                c_text.as_ptr(),
                instruction_ptr,
                c_path.as_ptr(),
            )
        };
        server.join().expect("join");
        call_json(ptr)
    }

    #[test]
    fn apply_supports_all_tasks_and_rejects_invalid_inputs() {
        let value = apply_once(
            "polish",
            "原文",
            None,
            r#"{"choices":[{"message":{"content":"润色结果"}}]}"#,
        );
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "润色结果");
        assert!(value["error"].is_null());

        let value = apply_once(
            "rewrite",
            "原文",
            Some("更正式"),
            r#"{"choices":[{"message":{"content":"改写结果"}}]}"#,
        );
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "改写结果");

        let value = apply_once(
            "translate",
            "Hello world",
            None,
            r#"{"choices":[{"message":{"content":"你好世界"}}]}"#,
        );
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "你好世界");

        let value = apply_once(
            "summarize",
            "一段很长的原文",
            None,
            r#"{"choices":[{"message":{"content":"精简摘要"}}]}"#,
        );
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "精简摘要");

        let dir = tempfile::tempdir().expect("tempdir");
        let missing = dir.path().join("missing.toml");
        let c_path = CString::new(missing.to_string_lossy().into_owned()).expect("c path");
        let task = CString::new("unknown").expect("task");
        let text = CString::new("原文").expect("text");
        let value = call_json(unsafe {
            chime_llm_apply(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
            )
        });
        assert_eq!(value["ok"], false);
        assert!(
            value["error"]
                .as_str()
                .is_some_and(|e| e.contains("不支持的任务"))
        );

        let value = call_json(unsafe {
            chime_llm_apply(
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
            )
        });
        assert_eq!(value["ok"], false);
        assert!(value["error"].as_str().is_some_and(|e| e.contains("任务")));

        let task = CString::new("summarize").expect("task");
        let value = call_json(unsafe {
            chime_llm_apply(
                task.as_ptr(),
                CString::new(" ").expect("text").as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
            )
        });
        assert_eq!(value["ok"], false);
        assert!(value["error"].as_str().is_some_and(|e| e.contains("总结")));
    }
}
