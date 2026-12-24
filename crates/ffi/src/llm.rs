//! C-ABI bridge for optional OpenAI-compatible remote LLM features (`chime_llm_*`).
//!
//! Every entry point returns a heap-allocated JSON object with the unified shape
//! `{"ok": bool, "text": String, "error": String | null}`. Callers own the returned string and
//! must release it via `chime_string_free`. Errors never contain the API key.

use std::{
    collections::HashMap,
    ffi::{CStr, CString, c_char, c_void},
    path::{Path, PathBuf},
    sync::{
        Arc, LazyLock, Mutex, MutexGuard,
        atomic::{AtomicBool, AtomicU64, Ordering},
    },
    thread,
};

use chime_llm::{
    KEYCHAIN_SERVICE, LlmClient, LlmConfig, LlmError, LlmTask, lookup_keychain_secret,
};
use serde::Serialize;

use crate::{encode_json, ffi_guard};

/// Callback invoked for each streaming LLM request.
///
/// `kind` is `0` for an incremental delta and `1` for the final event, which is delivered exactly
/// once per request. `status` is `0` for success, `1` for error, and `2` for cancellation.
/// `text` is a delta chunk for kind `0`, or the cleaned final result / Chinese error message for
/// kind `1`; the pointer is valid only for the duration of the callback.
pub type ChimeLlmStreamCallback = unsafe extern "C" fn(
    user_data: *mut c_void,
    request_id: u64,
    kind: i32,
    status: i32,
    text: *const c_char,
);

const STREAM_KIND_DELTA: i32 = 0;
const STREAM_KIND_FINAL: i32 = 1;
const STREAM_STATUS_OK: i32 = 0;
const STREAM_STATUS_ERROR: i32 = 1;
const STREAM_STATUS_CANCELLED: i32 = 2;

#[derive(Debug, Default)]
struct StreamRequest {
    cancelled: AtomicBool,
}

impl StreamRequest {
    fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

#[derive(Clone, Copy)]
struct StreamSink {
    callback: ChimeLlmStreamCallback,
    user_data: *mut c_void,
}

// SAFETY: `user_data` is an opaque caller-owned pointer that is only passed back to `callback`.
unsafe impl Send for StreamSink {}

struct StreamOutcome {
    status: i32,
    text: String,
}

impl StreamOutcome {
    fn ok(text: impl Into<String>) -> Self {
        Self {
            status: STREAM_STATUS_OK,
            text: text.into(),
        }
    }

    fn error(message: impl Into<String>) -> Self {
        Self {
            status: STREAM_STATUS_ERROR,
            text: message.into(),
        }
    }

    fn cancelled(text: impl Into<String>) -> Self {
        Self {
            status: STREAM_STATUS_CANCELLED,
            text: text.into(),
        }
    }
}

static STREAM_REGISTRY: LazyLock<Mutex<HashMap<u64, Arc<StreamRequest>>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));
static NEXT_STREAM_REQUEST_ID: AtomicU64 = AtomicU64::new(1);

fn lock_stream_registry() -> MutexGuard<'static, HashMap<u64, Arc<StreamRequest>>> {
    STREAM_REGISTRY
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

static RUNTIME_API_KEYS: LazyLock<Mutex<HashMap<PathBuf, String>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

fn lock_runtime_api_keys() -> MutexGuard<'static, HashMap<PathBuf, String>> {
    RUNTIME_API_KEYS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

fn runtime_api_key_for(path: &Path) -> Option<String> {
    lock_runtime_api_keys().get(path).cloned()
}

fn next_stream_request_id() -> u64 {
    loop {
        let id = NEXT_STREAM_REQUEST_ID.fetch_add(1, Ordering::Relaxed);
        if id != 0 {
            return id;
        }
    }
}

fn emit_stream_event(sink: StreamSink, request_id: u64, kind: i32, status: i32, text: &str) {
    let c_text = CString::new(text.replace('\0', "")).unwrap_or_else(|_| CString::default());
    ffi_guard((), || {
        // SAFETY: Callback and user_data are supplied by the caller and valid for the request.
        unsafe {
            (sink.callback)(sink.user_data, request_id, kind, status, c_text.as_ptr());
        }
    });
}

fn finish_stream_request(
    request_id: u64,
    request: &StreamRequest,
    sink: StreamSink,
    outcome: StreamOutcome,
) {
    let cancelled = {
        let mut registry = lock_stream_registry();
        registry.remove(&request_id);
        request.is_cancelled()
    };
    if cancelled {
        let text = if outcome.status == STREAM_STATUS_OK {
            outcome.text
        } else {
            String::new()
        };
        emit_stream_event(
            sink,
            request_id,
            STREAM_KIND_FINAL,
            STREAM_STATUS_CANCELLED,
            &text,
        );
    } else {
        emit_stream_event(
            sink,
            request_id,
            STREAM_KIND_FINAL,
            outcome.status,
            &outcome.text,
        );
    }
}

fn start_stream_request(
    callback: ChimeLlmStreamCallback,
    user_data: *mut c_void,
    job: impl FnOnce(u64, Arc<StreamRequest>, StreamSink) -> StreamOutcome + Send + 'static,
) -> u64 {
    let request_id = next_stream_request_id();
    let request = Arc::new(StreamRequest::default());
    lock_stream_registry().insert(request_id, Arc::clone(&request));
    let sink = StreamSink {
        callback,
        user_data,
    };
    let spawn_result = thread::Builder::new()
        .name(format!("chime-llm-stream-{request_id}"))
        .spawn(move || {
            let outcome = ffi_guard(StreamOutcome::error("AI 内部错误"), || {
                job(request_id, Arc::clone(&request), sink)
            });
            finish_stream_request(request_id, &request, sink, outcome);
        });
    if let Err(err) = spawn_result {
        lock_stream_registry().remove(&request_id);
        emit_stream_event(
            sink,
            request_id,
            STREAM_KIND_FINAL,
            STREAM_STATUS_ERROR,
            &format!("AI 请求线程启动失败：{err}"),
        );
    }
    request_id
}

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

/// JSON payload returned by candidate streaming success finals.
#[derive(Debug, Serialize)]
struct LlmCandidatesPayload<'a> {
    candidates: &'a [String],
}

fn encode_candidates_payload(candidates: &[String]) -> String {
    serde_json::to_string(&LlmCandidatesPayload { candidates })
        .unwrap_or_else(|_| "{\"candidates\":[]}".to_string())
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
    let runtime_key = runtime_api_key_for(path);
    LlmConfig::load_with_runtime_api_key(path, runtime_key.as_deref())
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
                "尚未配置 AI 润色：请创建 {}（参考 docs/llm.toml.example，权限 0600；API key \
                 可写入 api_key 或使用 macOS Keychain）",
                path.display()
            )
        }
        LlmError::Io(io) => format!("读取 AI 配置失败：{io}"),
        LlmError::Toml(parse) => format!("AI 配置格式错误：{parse}"),
        LlmError::Config(message) if message.contains("disabled") => {
            "AI 润色未启用：请在 llm.toml 中设置 enabled = true".to_string()
        }
        LlmError::Config(message)
            if message.contains("api_key") && message.contains("Keychain") =>
        {
            format!(
                "无法从 macOS Keychain 读取 API key：请检查系统 Keychain 授权及 \
                 {KEYCHAIN_SERVICE} 对应条目，或在 {} 中填写 api_key 作为回退",
                path.display()
            )
        }
        LlmError::Config(message) if message.contains("api_key") => {
            format!(
                "尚未配置 API key：请在 {} 中设置 api_key，或确认 macOS Keychain 中存在 \
                 keychain_account 对应条目",
                path.display()
            )
        }
        LlmError::Config(message) => format!("AI 配置无效：{message}"),
        LlmError::Network(message) => format!("AI 网络请求失败：{message}"),
        LlmError::Api(message) => format!("AI 服务返回错误：{message}"),
        LlmError::Parse(message) => format!("AI 响应解析失败：{message}"),
        LlmError::Empty => "AI 返回了空内容".to_string(),
    };
    redact_api_key(&message, path)
}

fn toml_config_strings(text: &str, field: &str) -> Vec<String> {
    let mut values = Vec::new();
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        if key.trim() != field {
            continue;
        }
        let value = value
            .trim()
            .trim_matches(|ch| ch == '"' || ch == '\'')
            .trim();
        if !value.is_empty() {
            values.push(value.to_string());
        }
    }
    values
}

fn redact_secret(redacted: &mut String, secret: &str) {
    let secret = secret.trim();
    if !secret.is_empty() && redacted.contains(secret) {
        *redacted = redacted.replace(secret, "***");
    }
}

/// Masks runtime, inline, or Keychain API keys if an error echoed them.
///
/// A non-empty runtime override replaces runtime and every inline `api_key` line without probing
/// Keychain. Keychain lookup only runs when there is no runtime key and no inline `api_key`.
fn redact_api_key_with(
    message: &str,
    path: &Path,
    mut lookup: impl FnMut(&str) -> Option<String>,
) -> String {
    let runtime = runtime_api_key_for(path);
    let mut redacted = message.to_string();
    if let Some(runtime) = runtime.as_deref() {
        redact_secret(&mut redacted, runtime);
    }
    let text = std::fs::read_to_string(path).ok();
    let inline_values = match text.as_deref() {
        Some(text) => toml_config_strings(text, "api_key"),
        None => Vec::new(),
    };
    for secret in &inline_values {
        redact_secret(&mut redacted, secret);
    }
    if runtime.is_none()
        && inline_values.is_empty()
        && let Some(text) = text.as_deref()
    {
        for account in toml_config_strings(text, "keychain_account") {
            if let Some(secret) = lookup(account.trim()) {
                redact_secret(&mut redacted, &secret);
            }
        }
    }
    redacted
}

/// Masks the configured `api_key` if a TOML parser error echoed the offending file line.
fn redact_api_key(message: &str, path: &Path) -> String {
    redact_api_key_with(message, path, lookup_keychain_secret)
}

/// Validates a save request, resolving an empty `api_key` from a runtime override or Keychain.
fn validate_for_save_with(
    config: &LlmConfig,
    path: &Path,
    runtime_api_key: Option<&str>,
    lookup: impl FnOnce(&str) -> Option<String>,
) -> Result<(), LlmFfiResponse> {
    let mut resolved = config.clone();
    if resolved.api_key.trim().is_empty() {
        if let Some(runtime) = runtime_api_key.map(str::trim).filter(|key| !key.is_empty()) {
            resolved.api_key = runtime.to_string();
        } else if !resolved.keychain_account.trim().is_empty() {
            let account = resolved.keychain_account.trim();
            let Some(secret) = lookup(account) else {
                return Err(LlmFfiResponse::failure(format!(
                    "无法从 macOS Keychain 读取 API key（account: {account}）：请检查系统 \
                     Keychain 授权及条目是否存在，或在 {} 中填写 api_key 作为回退",
                    path.display()
                )));
            };
            let secret = secret.trim();
            if secret.is_empty() {
                return Err(LlmFfiResponse::failure(format!(
                    "macOS Keychain 中的 API key 为空（account: {account}）：请检查系统 Keychain \
                     授权及条目，或在 {} 中填写 api_key 作为回退",
                    path.display()
                )));
            }
            resolved.api_key = secret.to_string();
        }
    }
    resolved
        .validate()
        .map_err(|err| LlmFfiResponse::failure(friendly_error(&err, path)))
}

fn status_response(path: &Path) -> LlmFfiResponse {
    match load_config(path) {
        Ok(cfg) if cfg.enabled => LlmFfiResponse::success("ready"),
        Ok(_) => LlmFfiResponse::failure("AI 润色未启用：请在 llm.toml 中设置 enabled = true"),
        Err(err) => LlmFfiResponse::failure(friendly_error(&err, path)),
    }
}

fn parse_apply_inputs(task_raw: &str, text: &str) -> Result<(LlmTask, String), String> {
    if task_raw.trim().is_empty() {
        return Err("任务类型为空".to_string());
    }
    let Ok(task) = LlmTask::parse(task_raw) else {
        return Err(format!(
            "不支持的任务类型：{}（支持 rewrite、polish、translate、summarize）",
            task_raw.trim()
        ));
    };
    if text.trim().is_empty() {
        let message = match task {
            LlmTask::Translate => "请先选中要翻译的文本",
            LlmTask::Summarize => "请先选中要总结的文本",
            LlmTask::Rewrite | LlmTask::Polish => "请先选中要润色的文本",
        };
        return Err(message.to_string());
    }
    Ok((task, text.to_string()))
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

/// Sets or clears an in-process runtime API key for the resolved `config_path`.
///
/// A null or blank `api_key` clears the override for that path. `config_path` may be null to use
/// the default `llm.toml` location. The runtime key overrides inline/Keychain keys in memory and
/// is never written to disk or logged. Thread-safe for the lifetime of the process.
///
/// # Safety
///
/// `api_key` and `config_path` must each be null or a valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_set_runtime_api_key(
    api_key: *const c_char,
    config_path: *const c_char,
) {
    ffi_guard((), || {
        // SAFETY: Caller passes null or a valid C string.
        let path = unsafe { resolve_config_path(config_path) };
        // SAFETY: Caller passes null or a valid C string.
        let key = unsafe { opt_cstr_string(api_key) }
            .map(|value| value.trim().to_string())
            .filter(|value| !value.is_empty());
        let mut keys = lock_runtime_api_keys();
        if let Some(key) = key {
            keys.insert(path, key);
        } else {
            keys.remove(&path);
        }
    });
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
                let mut config = LlmConfig::default();
                if let Some(runtime) = runtime_api_key_for(&path) {
                    config.api_key = runtime;
                }
                return LlmConfigJsonResponse::success(config);
            }
            match load_config(&path) {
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
        let runtime_key = runtime_api_key_for(&path);
        if let Err(response) = validate_for_save_with(
            &config,
            &path,
            runtime_key.as_deref(),
            lookup_keychain_secret,
        ) {
            return response;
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
    // SAFETY: All pointers are forwarded unchanged under the caller's C-string contract.
    unsafe { chime_llm_apply_with_extra(task, text, instruction, std::ptr::null(), config_path) }
}

/// Applies a built-in LLM task to `text` with an optional extra instruction.
///
/// `extra_instruction` is appended after the task's default or explicit `instruction` without
/// replacing it; null or empty leaves the request unchanged. Returns the unified
/// `{"ok": bool, "text": String, "error": String | null}` JSON. The returned pointer must be freed
/// with [`crate::chime_string_free`].
///
/// # Safety
///
/// `task`, `text`, `instruction`, `extra_instruction`, and `config_path` must each be null or a
/// valid NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_apply_with_extra(
    task: *const c_char,
    text: *const c_char,
    instruction: *const c_char,
    extra_instruction: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    guarded_json(|| {
        // SAFETY: Caller passes null or a valid C string.
        let task_raw = unsafe { opt_cstr_string(task) }.unwrap_or_default();
        // SAFETY: Caller passes null or a valid C string.
        let text = unsafe { opt_cstr_string(text) }.unwrap_or_default();
        let (task, text) = match parse_apply_inputs(&task_raw, &text) {
            Ok(parsed) => parsed,
            Err(message) => return LlmFfiResponse::failure(message),
        };
        // SAFETY: Caller passes null or a valid C string.
        let instruction = unsafe { opt_cstr_string(instruction) };
        // SAFETY: Caller passes null or a valid C string.
        let extra_instruction = unsafe { opt_cstr_string(extra_instruction) };
        // SAFETY: Caller passes null or a valid C string.
        let path = unsafe { resolve_config_path(config_path) };
        match load_enabled_client(&path).and_then(|client| {
            client.run_task_with_extra(
                task,
                &text,
                instruction.as_deref(),
                extra_instruction.as_deref(),
            )
        }) {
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
    // SAFETY: All pointers are forwarded unchanged under the caller's C-string contract.
    unsafe {
        chime_llm_convert_pinyin_with_extra(pinyin, std::ptr::null(), std::ptr::null(), config_path)
    }
}

/// Converts a whole-sentence pinyin buffer into natural Chinese, using optional surrounding
/// context for disambiguation.
///
/// `context` may be null or empty; only the pinyin input is converted and returned. The
/// returned pointer must be freed with [`crate::chime_string_free`].
///
/// # Safety
///
/// `pinyin`, `context`, and `config_path` must each be null or a valid NUL-terminated UTF-8 C
/// string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_convert_pinyin_context(
    pinyin: *const c_char,
    context: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    // SAFETY: All pointers are forwarded unchanged under the caller's C-string contract.
    unsafe { chime_llm_convert_pinyin_with_extra(pinyin, context, std::ptr::null(), config_path) }
}

/// Converts a whole-sentence pinyin buffer into natural Chinese with optional context and an
/// extra instruction appended after the base prompt instruction.
///
/// `context` and `extra_instruction` may be null or empty. The returned pointer must be freed
/// with [`crate::chime_string_free`].
///
/// # Safety
///
/// `pinyin`, `context`, `extra_instruction`, and `config_path` must each be null or a valid
/// NUL-terminated UTF-8 C string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_convert_pinyin_with_extra(
    pinyin: *const c_char,
    context: *const c_char,
    extra_instruction: *const c_char,
    config_path: *const c_char,
) -> *mut c_char {
    guarded_json(|| {
        let text = unsafe { opt_cstr_string(pinyin) }.unwrap_or_default();
        if text.trim().is_empty() {
            return LlmFfiResponse::failure("拼音输入为空");
        }
        let context = unsafe { opt_cstr_string(context) };
        let extra_instruction = unsafe { opt_cstr_string(extra_instruction) };
        let path = unsafe { resolve_config_path(config_path) };
        match load_enabled_client(&path).and_then(|client| {
            client.convert_pinyin_with_context_and_extra(
                &text,
                context.as_deref(),
                extra_instruction.as_deref(),
            )
        }) {
            Ok(output) => LlmFfiResponse::success(output),
            Err(err) => LlmFfiResponse::failure(friendly_error(&err, &path)),
        }
    })
}

/// Applies a built-in LLM task asynchronously using SSE streaming callbacks.
///
/// Input strings are copied before returning. Deltas are emitted with `kind = 0` and exactly one
/// final event is emitted with `kind = 1` and `status` `0` (ok), `1` (error), or `2` (cancelled),
/// even when loading config or starting the worker thread fails. Returns the monotonic, non-zero
/// `request_id` accepted by [`chime_llm_cancel`], or `0` when `callback` is null.
///
/// # Safety
///
/// `task`, `text`, `instruction`, and `config_path` must each be null or a valid NUL-terminated
/// UTF-8 C string. `callback` must be null or remain callable until the final callback; `user_data`
/// is passed through unchanged.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_apply_stream(
    task: *const c_char,
    text: *const c_char,
    instruction: *const c_char,
    config_path: *const c_char,
    callback: Option<ChimeLlmStreamCallback>,
    user_data: *mut c_void,
) -> u64 {
    // SAFETY: All pointers are forwarded unchanged under the caller's C-string contract.
    unsafe {
        chime_llm_apply_stream_with_extra(
            task,
            text,
            instruction,
            std::ptr::null(),
            config_path,
            callback,
            user_data,
        )
    }
}

/// Applies a built-in LLM task asynchronously using SSE streaming callbacks with an optional extra
/// instruction appended after the task's default or explicit instruction.
///
/// Callback, cancellation, error-redaction, and final-event semantics match
/// [`chime_llm_apply_stream`]; null or empty `extra_instruction` leaves the request unchanged.
///
/// # Safety
///
/// `task`, `text`, `instruction`, `extra_instruction`, and `config_path` must each be null or a
/// valid NUL-terminated UTF-8 C string. `callback` must be null or remain callable until the final
/// callback; `user_data` is passed through unchanged.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_apply_stream_with_extra(
    task: *const c_char,
    text: *const c_char,
    instruction: *const c_char,
    extra_instruction: *const c_char,
    config_path: *const c_char,
    callback: Option<ChimeLlmStreamCallback>,
    user_data: *mut c_void,
) -> u64 {
    let Some(callback) = callback else {
        return 0;
    };
    let task_raw = unsafe { opt_cstr_string(task) }.unwrap_or_default();
    let text = unsafe { opt_cstr_string(text) }.unwrap_or_default();
    let instruction = unsafe { opt_cstr_string(instruction) };
    let extra_instruction = unsafe { opt_cstr_string(extra_instruction) };
    let path = unsafe { resolve_config_path(config_path) };
    start_stream_request(callback, user_data, move |request_id, request, sink| {
        let (task, text) = match parse_apply_inputs(&task_raw, &text) {
            Ok(parsed) => parsed,
            Err(message) => return StreamOutcome::error(message),
        };
        if request.is_cancelled() {
            return StreamOutcome::cancelled(String::new());
        }
        let client = match load_enabled_client(&path) {
            Ok(client) => client,
            Err(err) => return StreamOutcome::error(friendly_error(&err, &path)),
        };
        let cancel_check = Arc::clone(&request);
        let result = client.run_task_stream_with_extra_and_cancel(
            task,
            &text,
            instruction.as_deref(),
            extra_instruction.as_deref(),
            |delta| {
                if cancel_check.is_cancelled() {
                    return false;
                }
                emit_stream_event(sink, request_id, STREAM_KIND_DELTA, STREAM_STATUS_OK, delta);
                !cancel_check.is_cancelled()
            },
            || cancel_check.is_cancelled(),
        );
        match result {
            Ok(output) => StreamOutcome::ok(output),
            Err(err) => StreamOutcome::error(friendly_error(&err, &path)),
        }
    })
}

/// Converts pinyin asynchronously using SSE streaming callbacks.
///
/// `context` may be null or empty and is used only for disambiguation. Deltas are emitted with
/// `kind = 0` and exactly one final event with `kind = 1` and `status` `0` (ok), `1` (error), or
/// `2` (cancelled). Returns the non-zero `request_id`, or `0` when `callback` is null.
///
/// # Safety
///
/// `pinyin`, `context`, and `config_path` must each be null or a valid NUL-terminated UTF-8 C
/// string. `callback` must be null or remain callable until the final callback; `user_data` is
/// passed through unchanged.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_convert_pinyin_stream(
    pinyin: *const c_char,
    context: *const c_char,
    config_path: *const c_char,
    callback: Option<ChimeLlmStreamCallback>,
    user_data: *mut c_void,
) -> u64 {
    // SAFETY: All pointers are forwarded unchanged under the caller's C-string contract.
    unsafe {
        chime_llm_convert_pinyin_stream_with_extra(
            pinyin,
            context,
            std::ptr::null(),
            config_path,
            callback,
            user_data,
        )
    }
}

/// Converts pinyin into up to three distinct Chinese sentence candidates asynchronously using
/// SSE streaming callbacks.
///
/// Deltas are emitted raw with `kind = 0`; the single final event has `kind = 1` and `status`
/// `0` (ok), `1` (error), or `2` (cancelled). On success, final `text` is JSON
/// `{"candidates":[...]}` containing at most three non-empty unique candidates. `max_candidates`
/// `0` means three and values are capped at three; `meta_json` may be null/empty/invalid and is
/// then ignored. Returns the non-zero `request_id`, or `0` when `callback` is null.
///
/// # Safety
///
/// `pinyin`, `context`, `meta_json`, `extra_instruction`, and `config_path` must each be null or
/// a valid NUL-terminated UTF-8 C string. `callback` must be null or remain callable until the
/// final callback; `user_data` is passed through unchanged.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn chime_llm_convert_pinyin_candidates_stream(
    pinyin: *const c_char,
    context: *const c_char,
    meta_json: *const c_char,
    max_candidates: u32,
    extra_instruction: *const c_char,
    config_path: *const c_char,
    callback: Option<ChimeLlmStreamCallback>,
    user_data: *mut c_void,
) -> u64 {
    let Some(callback) = callback else {
        return 0;
    };
    let pinyin = unsafe { opt_cstr_string(pinyin) }.unwrap_or_default();
    let context = unsafe { opt_cstr_string(context) };
    let meta_json = unsafe { opt_cstr_string(meta_json) };
    let limit = usize::try_from(max_candidates).unwrap_or(3);
    let limit = if limit == 0 { 3 } else { limit.min(3) };
    let extra_instruction = unsafe { opt_cstr_string(extra_instruction) };
    let path = unsafe { resolve_config_path(config_path) };
    start_stream_request(callback, user_data, move |request_id, request, sink| {
        if pinyin.trim().is_empty() {
            return StreamOutcome::error("拼音输入为空");
        }
        if request.is_cancelled() {
            return StreamOutcome::cancelled(String::new());
        }
        let client = match load_enabled_client(&path) {
            Ok(client) => client,
            Err(err) => return StreamOutcome::error(friendly_error(&err, &path)),
        };
        let cancel_check = Arc::clone(&request);
        let result = client.convert_pinyin_candidates_stream_with_cancel(
            &pinyin,
            context.as_deref(),
            meta_json.as_deref(),
            limit,
            extra_instruction.as_deref(),
            |delta| {
                if cancel_check.is_cancelled() {
                    return false;
                }
                emit_stream_event(sink, request_id, STREAM_KIND_DELTA, STREAM_STATUS_OK, delta);
                !cancel_check.is_cancelled()
            },
            || cancel_check.is_cancelled(),
        );
        match result {
            Ok(candidates) => StreamOutcome::ok(encode_candidates_payload(&candidates)),
            Err(err) => StreamOutcome::error(friendly_error(&err, &path)),
        }
    })
}

/// Recalls up to five supplemental short Chinese word/phrase candidates asynchronously using
/// SSE streaming callbacks.
///
/// Callback, cancellation, metadata, candidate cap, error-redaction, and final-event semantics
/// match [`chime_llm_convert_pinyin_candidates_stream`], but the request uses the short-word
/// recall prompt instead of whole-sentence generation. Returns the non-zero `request_id`, or `0`
/// when `callback` is null.
///
/// # Safety
///
/// `pinyin`, `context`, `meta_json`, `extra_instruction`, and `config_path` must each be null or
/// a valid NUL-terminated UTF-8 C string. `callback` must be null or remain callable until the
/// final callback; `user_data` is passed through unchanged.
#[unsafe(no_mangle)]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn chime_llm_convert_pinyin_recall_stream(
    pinyin: *const c_char,
    context: *const c_char,
    meta_json: *const c_char,
    max_candidates: u32,
    extra_instruction: *const c_char,
    config_path: *const c_char,
    callback: Option<ChimeLlmStreamCallback>,
    user_data: *mut c_void,
) -> u64 {
    let Some(callback) = callback else {
        return 0;
    };
    let pinyin = unsafe { opt_cstr_string(pinyin) }.unwrap_or_default();
    let context = unsafe { opt_cstr_string(context) };
    let meta_json = unsafe { opt_cstr_string(meta_json) };
    let limit = usize::try_from(max_candidates).unwrap_or(5);
    let limit = if limit == 0 { 5 } else { limit.min(5) };
    let extra_instruction = unsafe { opt_cstr_string(extra_instruction) };
    let path = unsafe { resolve_config_path(config_path) };
    start_stream_request(callback, user_data, move |request_id, request, sink| {
        if pinyin.trim().is_empty() {
            return StreamOutcome::error("拼音输入为空");
        }
        if request.is_cancelled() {
            return StreamOutcome::cancelled(String::new());
        }
        let client = match load_enabled_client(&path) {
            Ok(client) => client,
            Err(err) => return StreamOutcome::error(friendly_error(&err, &path)),
        };
        let cancel_check = Arc::clone(&request);
        let result = client.convert_pinyin_recall_stream_with_cancel(
            &pinyin,
            context.as_deref(),
            meta_json.as_deref(),
            limit,
            extra_instruction.as_deref(),
            |delta| {
                if cancel_check.is_cancelled() {
                    return false;
                }
                emit_stream_event(sink, request_id, STREAM_KIND_DELTA, STREAM_STATUS_OK, delta);
                !cancel_check.is_cancelled()
            },
            || cancel_check.is_cancelled(),
        );
        match result {
            Ok(candidates) => StreamOutcome::ok(encode_candidates_payload(&candidates)),
            Err(err) => StreamOutcome::error(friendly_error(&err, &path)),
        }
    })
}

/// Converts pinyin asynchronously using SSE streaming callbacks with optional context and an
/// extra instruction appended after the base prompt instruction.
///
/// Callback, cancellation, error-redaction, and final-event semantics match
/// [`chime_llm_convert_pinyin_stream`]; null or empty `extra_instruction` leaves the request
/// unchanged.
///
/// # Safety
///
/// `pinyin`, `context`, `extra_instruction`, and `config_path` must each be null or a valid
/// NUL-terminated UTF-8 C string. `callback` must be null or remain callable until the final
/// callback; `user_data` is passed through unchanged.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn chime_llm_convert_pinyin_stream_with_extra(
    pinyin: *const c_char,
    context: *const c_char,
    extra_instruction: *const c_char,
    config_path: *const c_char,
    callback: Option<ChimeLlmStreamCallback>,
    user_data: *mut c_void,
) -> u64 {
    let Some(callback) = callback else {
        return 0;
    };
    let pinyin = unsafe { opt_cstr_string(pinyin) }.unwrap_or_default();
    let context = unsafe { opt_cstr_string(context) };
    let extra_instruction = unsafe { opt_cstr_string(extra_instruction) };
    let path = unsafe { resolve_config_path(config_path) };
    start_stream_request(callback, user_data, move |request_id, request, sink| {
        if pinyin.trim().is_empty() {
            return StreamOutcome::error("拼音输入为空");
        }
        if request.is_cancelled() {
            return StreamOutcome::cancelled(String::new());
        }
        let client = match load_enabled_client(&path) {
            Ok(client) => client,
            Err(err) => return StreamOutcome::error(friendly_error(&err, &path)),
        };
        let cancel_check = Arc::clone(&request);
        let result = client.convert_pinyin_stream_with_context_and_extra(
            &pinyin,
            context.as_deref(),
            extra_instruction.as_deref(),
            |delta| {
                if cancel_check.is_cancelled() {
                    return false;
                }
                emit_stream_event(sink, request_id, STREAM_KIND_DELTA, STREAM_STATUS_OK, delta);
                !cancel_check.is_cancelled()
            },
            || cancel_check.is_cancelled(),
        );
        match result {
            Ok(output) => StreamOutcome::ok(output),
            Err(err) => StreamOutcome::error(friendly_error(&err, &path)),
        }
    })
}

/// Cancels an in-flight streaming request by `request_id`.
///
/// Thread-safe; unknown, zero, or already-finished ids are ignored. The cancelled request still
/// receives its single final callback with `status = 2`.
#[unsafe(no_mangle)]
pub extern "C" fn chime_llm_cancel(request_id: u64) {
    if request_id == 0 {
        return;
    }
    ffi_guard((), || {
        let registry = lock_stream_registry();
        if let Some(request) = registry.get(&request_id) {
            request.cancel();
        }
    });
}

#[cfg(test)]
mod tests {
    use std::{
        ffi::CString,
        io::{Read, Write},
        net::{TcpListener, TcpStream},
        sync::mpsc,
        thread::{self, JoinHandle},
        time::{Duration, Instant},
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
    fn mock_chat_server(body: &'static str) -> (String, JoinHandle<String>) {
        mock_chat_server_status(200, body)
    }

    fn mock_chat_server_status(status: u16, body: &'static str) -> (String, JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().expect("mock addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let request = read_http_request(&mut stream);
            let reason = if status == 200 { "OK" } else { "Error" };
            let response = format!(
                "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: \
                 {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            stream
                .write_all(response.as_bytes())
                .expect("write response");
            request
        });
        (format!("http://{addr}/v1"), handle)
    }

    fn frame_chunk(stream: &mut TcpStream, bytes: &[u8]) -> std::io::Result<()> {
        stream.write_all(format!("{:x}\r\n", bytes.len()).as_bytes())?;
        stream.write_all(bytes)?;
        stream.write_all(b"\r\n")
    }

    fn write_sse_body(stream: &mut TcpStream, body: &str) -> std::io::Result<()> {
        for piece in body.as_bytes().chunks(7) {
            frame_chunk(stream, piece)?;
        }
        stream.write_all(b"0\r\n\r\n")
    }

    fn mock_sse_server(body: &'static str) -> (String, JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().expect("mock addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let request = read_http_request(&mut stream);
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: \
                        chunked\r\nConnection: close\r\n\r\n";
            stream.write_all(head.as_bytes()).expect("write head");
            write_sse_body(&mut stream, body).expect("write sse");
            stream.flush().expect("flush sse");
            request
        });
        (format!("http://{addr}/v1"), handle)
    }

    /// SSE server that sends one delta, waits for `release` before sending the rest, and then
    /// closes. Lets cancellation tests prove the client stops reading without waiting for EOF.
    fn mock_slow_sse_server(
        first_body: &'static str,
        release: mpsc::Receiver<()>,
    ) -> (String, JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().expect("mock addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let request = read_http_request(&mut stream);
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: \
                        chunked\r\nConnection: close\r\n\r\n";
            stream.write_all(head.as_bytes()).expect("write head");
            frame_chunk(&mut stream, first_body.as_bytes()).expect("write first chunk");
            stream.flush().expect("flush first chunk");
            let _ = release.recv_timeout(Duration::from_secs(5));
            let _ = frame_chunk(
                &mut stream,
                b"data: {\"choices\":[{\"delta\":{\"content\":\"\xe4\xba\x8c\"}}]}\n\n",
            );
            let _ = stream.write_all(b"0\r\n\r\n");
            let _ = stream.flush();
            request
        });
        (format!("http://{addr}/v1"), handle)
    }

    /// SSE server that sends response headers and then stays silent until `release`. Exercises
    /// cancellation before the first delta while the client is blocked in `read_line`.
    fn mock_no_delta_sse_server(
        ready_tx: mpsc::Sender<()>,
        release: mpsc::Receiver<()>,
    ) -> (String, JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().expect("mock addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let request = read_http_request(&mut stream);
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: \
                        chunked\r\nConnection: close\r\n\r\n";
            stream.write_all(head.as_bytes()).expect("write head");
            stream.flush().expect("flush head");
            let _ = ready_tx.send(());
            let _ = release.recv_timeout(Duration::from_secs(5));
            let _ = frame_chunk(&mut stream, b"data: [DONE]\n\n");
            let _ = stream.write_all(b"0\r\n\r\n");
            let _ = stream.flush();
            request
        });
        (format!("http://{addr}/v1"), handle)
    }

    fn read_http_request(stream: &mut TcpStream) -> String {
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
        String::from_utf8_lossy(&bytes).into_owned()
    }

    #[derive(Debug, Clone)]
    struct StreamEvent {
        request_id: u64,
        kind: i32,
        status: i32,
        text: String,
    }

    struct CollectorState {
        events: Mutex<Vec<StreamEvent>>,
        done_tx: mpsc::Sender<()>,
        cancel_on_first_delta: bool,
    }

    unsafe extern "C" fn collect_callback(
        user_data: *mut c_void,
        request_id: u64,
        kind: i32,
        status: i32,
        text: *const c_char,
    ) {
        if user_data.is_null() {
            return;
        }
        // SAFETY: The test keeps `CollectorState` alive until the final callback arrives.
        let state = unsafe { &*user_data.cast::<CollectorState>() };
        let message = if text.is_null() {
            String::new()
        } else {
            // SAFETY: Callback text is valid only for the duration of this invocation.
            unsafe { CStr::from_ptr(text) }
                .to_string_lossy()
                .into_owned()
        };
        state.events.lock().expect("events lock").push(StreamEvent {
            request_id,
            kind,
            status,
            text: message,
        });
        if kind == STREAM_KIND_DELTA && state.cancel_on_first_delta {
            chime_llm_cancel(request_id);
        }
        if kind == STREAM_KIND_FINAL {
            let _ = state.done_tx.send(());
        }
    }

    struct StreamCollector {
        state: Box<CollectorState>,
        done_rx: mpsc::Receiver<()>,
    }

    impl StreamCollector {
        fn new(cancel_on_first_delta: bool) -> Self {
            let (done_tx, done_rx) = mpsc::channel();
            Self {
                state: Box::new(CollectorState {
                    events: Mutex::new(Vec::new()),
                    done_tx,
                    cancel_on_first_delta,
                }),
                done_rx,
            }
        }

        fn user_data(&self) -> *mut c_void {
            std::ptr::from_ref(self.state.as_ref()).cast_mut().cast()
        }

        fn wait_for(&self, timeout: Duration) -> Vec<StreamEvent> {
            self.done_rx
                .recv_timeout(timeout)
                .expect("final callback should arrive");
            thread::sleep(Duration::from_millis(20));
            self.state.events.lock().expect("events lock").clone()
        }

        fn wait(&self) -> Vec<StreamEvent> {
            self.wait_for(Duration::from_secs(5))
        }
    }

    fn final_events(events: &[StreamEvent]) -> Vec<&StreamEvent> {
        events
            .iter()
            .filter(|e| e.kind == STREAM_KIND_FINAL)
            .collect()
    }

    fn delta_texts(events: &[StreamEvent]) -> Vec<&str> {
        events
            .iter()
            .filter(|e| e.kind == STREAM_KIND_DELTA)
            .map(|e| e.text.as_str())
            .collect()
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
        // Null config path must be safe (reads default path or reports missing cleanly). A
        // runtime key keeps this hermetic even if the real config uses Keychain lookup.
        let runtime = CString::new("sk-runtime-status").expect("runtime");
        unsafe { chime_llm_set_runtime_api_key(runtime.as_ptr(), std::ptr::null()) };
        let value = call_json(unsafe { chime_llm_status_json(std::ptr::null()) });
        unsafe { chime_llm_set_runtime_api_key(std::ptr::null(), std::ptr::null()) };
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
        assert_eq!(config["keychain_account"], "");
        assert_eq!(config["model"], "group/deepseek-flash-a100");
        let temperature = config["temperature"].as_f64().expect("temperature");
        assert!((temperature - 0.3).abs() < 1e-6);
        assert_eq!(config["max_tokens"], 512);
        assert_eq!(config["timeout_ms"], 15_000);
        assert_eq!(config["streaming"], true);
        assert_eq!(config["action_hotkey"], "option_return");
        assert_eq!(config["auto_pinyin"], true);
        assert_eq!(config["auto_pinyin_delay_ms"], 300);
        assert_eq!(config["auto_pinyin_min_chars"], 6);
    }

    #[test]
    fn config_json_loads_valid_and_redacts_key_from_toml_error() {
        let (_dir, c_path) = temp_config(
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-secret-key\"\nkeychain_account = \"profile-uuid\"\nmodel = \
             \"custom-model\"\ntemperature = 0.7\nmax_tokens = 1024\ntimeout_ms = 20000\n",
        );
        let value = call_json(unsafe { chime_llm_config_json(c_path.as_ptr()) });
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "");
        assert!(value["error"].is_null());
        assert_eq!(value["config"]["enabled"], true);
        assert_eq!(value["config"]["api_key"], "sk-secret-key");
        assert_eq!(value["config"]["keychain_account"], "profile-uuid");
        assert_eq!(value["config"]["model"], "custom-model");
        assert_eq!(value["config"]["max_tokens"], 1024);
        assert_eq!(value["config"]["timeout_ms"], 20000);
        assert_eq!(value["config"]["streaming"], true);
        assert_eq!(value["config"]["action_hotkey"], "option_return");
        assert_eq!(value["config"]["auto_pinyin"], true);
        assert_eq!(value["config"]["auto_pinyin_delay_ms"], 300);
        assert_eq!(value["config"]["auto_pinyin_min_chars"], 6);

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
            r#"{"enabled":true,"base_url":"http://127.0.0.1:8117/v1","api_key":"sk-saved-key","keychain_account":"profile-uuid","model":"saved-model","temperature":0.3,"max_tokens":512,"timeout_ms":15000,"streaming":false,"action_hotkey":"control_return","auto_pinyin":false,"auto_pinyin_delay_ms":750,"auto_pinyin_min_chars":9}"#,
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
        assert_eq!(loaded["config"]["keychain_account"], "profile-uuid");
        assert_eq!(loaded["config"]["model"], "saved-model");
        assert_eq!(loaded["config"]["streaming"], false);
        assert_eq!(loaded["config"]["action_hotkey"], "control_return");
        assert_eq!(loaded["config"]["auto_pinyin"], false);
        assert_eq!(loaded["config"]["auto_pinyin_delay_ms"], 750);
        assert_eq!(loaded["config"]["auto_pinyin_min_chars"], 9);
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

        let invalid_delay = CString::new(
            r#"{"enabled":true,"base_url":"http://127.0.0.1:8117/v1","api_key":"sk-new-key","model":"m","temperature":0.3,"max_tokens":512,"timeout_ms":15000,"auto_pinyin_delay_ms":99}"#,
        )
        .expect("json");
        let value = call_json(unsafe {
            chime_llm_save_config_json(invalid_delay.as_ptr(), c_path.as_ptr())
        });
        assert_eq!(value["ok"], false);
        let error = value["error"].as_str().expect("error");
        assert!(error.contains("auto_pinyin_delay_ms"));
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

    #[test]
    fn redact_api_key_covers_runtime_inline_keychain_and_duplicates() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("keychain.toml");
        std::fs::write(
            &path,
            "api_key = \"\"\nkeychain_account = \"profile-uuid\"\n",
        )
        .expect("write");
        let redacted = redact_api_key_with("error sk-keychain-secret end", &path, |account| {
            assert_eq!(account, "profile-uuid");
            Some(" sk-keychain-secret\n".to_string())
        });
        assert_eq!(redacted, "error *** end");
        let untouched = redact_api_key_with("error without secret", &path, |_| None);
        assert_eq!(untouched, "error without secret");

        let inline = dir.path().join("inline.toml");
        std::fs::write(
            &inline,
            "api_key = \"sk-inline-one\"\napi_key = \"sk-inline-two\"\nkeychain_account = \
             \"profile-uuid\"\n",
        )
        .expect("write");
        let redacted = redact_api_key_with("a sk-inline-one b sk-inline-two", &inline, |_| {
            panic!("inline api_key must skip keychain lookup")
        });
        assert_eq!(redacted, "a *** b ***");

        let inline_c = CString::new(inline.to_string_lossy().into_owned()).expect("c path");
        let runtime = CString::new("sk-runtime-redact").expect("runtime");
        unsafe { chime_llm_set_runtime_api_key(runtime.as_ptr(), inline_c.as_ptr()) };
        let redacted = redact_api_key_with(
            "a sk-runtime-redact b sk-inline-one c sk-inline-two",
            &inline,
            |_| panic!("runtime key must skip keychain lookup"),
        );
        assert_eq!(redacted, "a *** b *** c ***");
        unsafe { chime_llm_set_runtime_api_key(std::ptr::null(), inline_c.as_ptr()) };

        let keychain_multi = dir.path().join("keychain_multi.toml");
        std::fs::write(
            &keychain_multi,
            "api_key = \"\"\nkeychain_account = \"acct-one\"\nkeychain_account = \"acct-two\"\n",
        )
        .expect("write");
        let redacted = redact_api_key_with(
            "a sk-keychain-one b sk-keychain-two",
            &keychain_multi,
            |account| match account {
                "acct-one" => Some("sk-keychain-one".to_string()),
                "acct-two" => Some("sk-keychain-two".to_string()),
                _ => None,
            },
        );
        assert_eq!(redacted, "a *** b ***");
    }

    #[test]
    fn friendly_error_for_keychain_api_key_mentions_service_and_fallback() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        let err = LlmError::Config(format!(
            "api_key is empty; macOS Keychain lookup failed for service {KEYCHAIN_SERVICE} \
             account profile-uuid; set api_key in llm.toml or check Keychain access"
        ));
        let message = friendly_error(&err, &path);
        assert!(message.contains("Keychain"));
        assert!(message.contains("授权"));
        assert!(message.contains(KEYCHAIN_SERVICE));
        assert!(message.contains("llm.toml"));
        assert!(message.contains("api_key"));
    }

    #[test]
    fn save_keychain_account_validates_resolved_clone_and_preserves_empty_key() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        let config = LlmConfig {
            enabled: true,
            base_url: "http://127.0.0.1:8117/v1".to_string(),
            api_key: String::new(),
            keychain_account: "profile-uuid".to_string(),
            ..LlmConfig::default()
        };
        validate_for_save_with(&config, &path, None, |account| {
            assert_eq!(account, "profile-uuid");
            Some("sk-keychain-secret".to_string())
        })
        .expect("resolved clone should validate");
        config.save(&path).expect("save");
        let raw = std::fs::read_to_string(&path).expect("read");
        assert!(raw.contains("api_key = \"\""));
        assert!(raw.contains("keychain_account = \"profile-uuid\""));
        assert!(!raw.contains("sk-keychain-secret"));

        let missing = validate_for_save_with(&config, &path, None, |_| None)
            .expect_err("missing keychain lookup");
        assert!(!missing.ok);
        assert_eq!(missing.text, "");
        let error = missing.error.as_deref().expect("error");
        assert!(error.contains("Keychain"));
        assert!(error.contains("llm.toml") || error.contains(&path.display().to_string()));
        assert!(!error.contains("sk-keychain-secret"));

        let invalid_path = dir.path().join("missing.toml");
        let invalid = LlmConfig {
            base_url: "not-a-url".to_string(),
            ..config.clone()
        };
        let response = validate_for_save_with(&invalid, &invalid_path, None, |_| {
            Some("sk-hidden".to_string())
        })
        .expect_err("invalid base_url");
        let error = response.error.as_deref().expect("error");
        assert!(error.contains("base_url"));
        assert!(!error.contains("sk-hidden"));

        let inline = LlmConfig {
            api_key: "sk-inline".to_string(),
            ..config.clone()
        };
        validate_for_save_with(&inline, &invalid_path, None, |_| {
            panic!("lookup must not run for inline api_key")
        })
        .expect("inline key validates");
    }

    #[test]
    fn runtime_api_key_overrides_and_is_path_isolated() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path_a = dir.path().join("a.toml");
        let path_b = dir.path().join("b.toml");
        let c_path_a = CString::new(path_a.to_string_lossy().into_owned()).expect("c path");
        let c_path_b = CString::new(path_b.to_string_lossy().into_owned()).expect("c path");
        std::fs::write(
            &path_a,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-inline-a\"\nkeychain_account = \"missing-a\"\n",
        )
        .expect("write a");
        std::fs::write(
            &path_b,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-inline-b\"\nkeychain_account = \"missing-b\"\n",
        )
        .expect("write b");
        let runtime_a = CString::new("  sk-runtime-secret  ").expect("runtime");
        unsafe { chime_llm_set_runtime_api_key(runtime_a.as_ptr(), c_path_a.as_ptr()) };

        let value = call_json(unsafe { chime_llm_config_json(c_path_a.as_ptr()) });
        assert_eq!(value["ok"], true);
        assert_eq!(value["config"]["api_key"], "sk-runtime-secret");
        let status = call_json(unsafe { chime_llm_status_json(c_path_a.as_ptr()) });
        assert_eq!(status["ok"], true);
        assert_eq!(status["text"], "ready");
        let value_b = call_json(unsafe { chime_llm_config_json(c_path_b.as_ptr()) });
        assert_eq!(value_b["ok"], true);
        assert_eq!(value_b["config"]["api_key"], "sk-inline-b");

        unsafe { chime_llm_set_runtime_api_key(std::ptr::null(), c_path_a.as_ptr()) };
        let cleared = call_json(unsafe { chime_llm_config_json(c_path_a.as_ptr()) });
        assert_eq!(cleared["ok"], true);
        assert_eq!(cleared["config"]["api_key"], "sk-inline-a");

        let path_c = dir.path().join("c.toml");
        let c_path_c = CString::new(path_c.to_string_lossy().into_owned()).expect("c path");
        std::fs::write(
            &path_c,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"\"\nkeychain_account = \"definitely-missing-runtime-account\"\n",
        )
        .expect("write c");
        let runtime_c = CString::new("sk-runtime-empty").expect("runtime");
        unsafe { chime_llm_set_runtime_api_key(runtime_c.as_ptr(), c_path_c.as_ptr()) };
        let value_c = call_json(unsafe { chime_llm_config_json(c_path_c.as_ptr()) });
        assert_eq!(value_c["ok"], true);
        assert_eq!(value_c["config"]["api_key"], "sk-runtime-empty");
        assert_eq!(
            value_c["config"]["keychain_account"],
            "definitely-missing-runtime-account"
        );
        unsafe { chime_llm_set_runtime_api_key(std::ptr::null(), c_path_c.as_ptr()) };
    }

    #[test]
    fn runtime_api_key_applies_to_apply_and_save_without_keychain_lookup() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("apply.toml");
        let c_path = CString::new(path.to_string_lossy().into_owned()).expect("c path");
        let (base_url, server) =
            mock_chat_server(r#"{"choices":[{"message":{"content":"运行结果"}}]}"#);
        std::fs::write(
            &path,
            format!(
                "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"\"\nkeychain_account = \
                 \"definitely-missing-apply-account\"\n"
            ),
        )
        .expect("write");
        let runtime = CString::new("sk-runtime-apply").expect("runtime");
        unsafe { chime_llm_set_runtime_api_key(runtime.as_ptr(), c_path.as_ptr()) };
        let task = CString::new("polish").expect("task");
        let text = CString::new("原文").expect("text");
        let ptr = unsafe {
            chime_llm_apply(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
            )
        };
        let request = server.join().expect("join");
        let value = call_json(ptr);
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "运行结果");
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer sk-runtime-apply")
        );
        unsafe { chime_llm_set_runtime_api_key(std::ptr::null(), c_path.as_ptr()) };

        let save_path = dir.path().join("save.toml");
        let c_save_path = CString::new(save_path.to_string_lossy().into_owned()).expect("c path");
        let config_json = CString::new(
            r#"{"enabled":true,"base_url":"http://127.0.0.1:8117/v1","api_key":"","keychain_account":"definitely-missing-save-account","model":"m","temperature":0.3,"max_tokens":512,"timeout_ms":15000}"#,
        )
        .expect("json");
        let save_runtime = CString::new("sk-runtime-save").expect("runtime");
        unsafe {
            chime_llm_set_runtime_api_key(save_runtime.as_ptr(), c_save_path.as_ptr());
        }
        let saved = call_json(unsafe {
            chime_llm_save_config_json(config_json.as_ptr(), c_save_path.as_ptr())
        });
        assert_eq!(saved["ok"], true);
        assert_eq!(saved["text"], "saved");
        let raw = std::fs::read_to_string(&save_path).expect("read");
        assert!(raw.contains("api_key = \"\""));
        assert!(raw.contains("keychain_account = \"definitely-missing-save-account\""));
        assert!(!raw.contains("sk-runtime-save"));
        unsafe {
            chime_llm_set_runtime_api_key(std::ptr::null(), c_save_path.as_ptr());
        }

        let redact_path = dir.path().join("redact.toml");
        std::fs::write(
            &redact_path,
            "api_key = \"sk-inline-secret\"\nkeychain_account = \"redact-account\"\n",
        )
        .expect("write redact");
        let c_redact = CString::new(redact_path.to_string_lossy().into_owned()).expect("c path");
        let redact_runtime = CString::new("sk-runtime-redact").expect("runtime");
        unsafe { chime_llm_set_runtime_api_key(redact_runtime.as_ptr(), c_redact.as_ptr()) };
        let redacted = redact_api_key_with(
            "a sk-runtime-redact b sk-inline-secret",
            &redact_path,
            |_| panic!("runtime key must skip keychain lookup"),
        );
        assert_eq!(redacted, "a *** b ***");
        unsafe { chime_llm_set_runtime_api_key(std::ptr::null(), c_redact.as_ptr()) };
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

    #[test]
    fn apply_stream_delivers_deltas_and_one_final() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking\"\
                            }}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"你\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"好\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let task = CString::new("polish").expect("task");
        let text = CString::new("原文").expect("text");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_apply_stream(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("润色"));
        assert_eq!(delta_texts(&events), vec!["你", "好"]);
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(finals[0].text, "你好");
        assert!(events.iter().all(|e| e.request_id == request_id));
    }

    #[test]
    fn apply_stream_error_final_redacts_key_and_ids_are_monotonic() {
        let (base_url, server) = mock_chat_server_status(
            500,
            r#"{"error":{"message":"upstream bad key sk-secret-key"}}"#,
        );
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-secret-key\"\n"
        ));
        let task = CString::new("summarize").expect("task");
        let text = CString::new("一段原文").expect("text");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_apply_stream(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_ERROR);
        assert!(finals[0].text.contains("AI 服务返回错误"));
        assert!(finals[0].text.contains("upstream bad key"));
        assert!(!finals[0].text.contains("sk-secret-key"));
        assert!(delta_texts(&events).is_empty());

        let dir = tempfile::tempdir().expect("tempdir");
        let missing = dir.path().join("missing.toml");
        let missing_path = CString::new(missing.to_string_lossy().into_owned()).expect("c path");
        let bad_task = CString::new("unknown").expect("task");
        let collector = StreamCollector::new(false);
        let second_id = unsafe {
            chime_llm_apply_stream(
                bad_task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                missing_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert!(second_id > request_id);
        let events = collector.wait();
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, second_id);
        assert_eq!(finals[0].status, STREAM_STATUS_ERROR);
        assert!(finals[0].text.contains("不支持的任务"));

        let null_callback_id = unsafe {
            chime_llm_apply_stream(
                bad_task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                missing_path.as_ptr(),
                None,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(null_callback_id, 0);
        let null_pinyin_id = unsafe {
            chime_llm_convert_pinyin_stream(
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                None,
                std::ptr::null_mut(),
            )
        };
        assert_eq!(null_pinyin_id, 0);
    }

    #[test]
    fn apply_stream_cancel_stops_early_and_finalizes_cancelled() {
        const FIRST: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"一\"}}]}\n\n";
        let (release_tx, release_rx) = mpsc::channel();
        let (base_url, server) = mock_slow_sse_server(FIRST, release_rx);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let task = CString::new("polish").expect("task");
        let text = CString::new("原文").expect("text");
        let collector = StreamCollector::new(true);
        let started = Instant::now();
        let request_id = unsafe {
            chime_llm_apply_stream(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait_for(Duration::from_millis(1_500));
        let elapsed = started.elapsed();
        let _ = release_tx.send(());
        let _request = server.join().expect("join");
        assert!(
            elapsed < Duration::from_secs(1),
            "cancel waited {elapsed:?}"
        );
        assert_eq!(delta_texts(&events), vec!["一"]);
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_CANCELLED);
        assert_eq!(finals[0].text, "一");
    }

    #[test]
    fn convert_pinyin_context_and_stream_support_prompt_and_deltas() {
        let (base_url, server) =
            mock_chat_server(r#"{"choices":[{"message":{"content":"明天见"}}]}"#);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("ming tian jian").expect("pinyin");
        let context = CString::new("今天天气不错").expect("context");
        let ptr = unsafe {
            chime_llm_convert_pinyin_context(pinyin.as_ptr(), context.as_ptr(), c_path.as_ptr())
        };
        let request = server.join().expect("join");
        let value = call_json(ptr);
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "明天见");
        assert!(request.contains("Convert toneless Hanyu Pinyin"));
        assert!(request.contains("今天天气不错"));
        assert!(request.contains("ming tian jian"));
        assert!(request.contains("Convert only the pinyin input"));
        assert!(request.contains("Output only the converted result"));

        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"明\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"天\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let context = CString::new("我们今天").expect("context");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_stream(
                pinyin.as_ptr(),
                context.as_ptr(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("Convert toneless Hanyu Pinyin"));
        assert!(request.contains("我们今天"));
        assert!(request.contains("ming tian jian"));
        assert!(request.contains("Convert only the pinyin input"));
        assert_eq!(delta_texts(&events), vec!["明", "天"]);
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(finals[0].text, "明天");
        assert!(events.iter().all(|e| e.request_id == request_id));
    }

    #[test]
    fn apply_stream_external_cancel_before_first_delta_is_fast() {
        let (ready_tx, ready_rx) = mpsc::channel();
        let (release_tx, release_rx) = mpsc::channel();
        let (base_url, server) = mock_no_delta_sse_server(ready_tx, release_rx);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\ntimeout_ms = \
             15000\n"
        ));
        let task = CString::new("polish").expect("task");
        let text = CString::new("原文").expect("text");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_apply_stream(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        ready_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("server should send response headers");
        thread::sleep(Duration::from_millis(100));
        let started = Instant::now();
        chime_llm_cancel(request_id);
        let events = collector.wait_for(Duration::from_millis(1_000));
        let elapsed = started.elapsed();
        let _ = release_tx.send(());
        let _request = server.join().expect("join");
        assert!(
            elapsed < Duration::from_millis(800),
            "cancel final waited {elapsed:?}"
        );
        assert!(delta_texts(&events).is_empty());
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_CANCELLED);
        assert_eq!(finals[0].text, "");
    }

    #[test]
    fn apply_stream_falls_back_to_plain_json_response() {
        let (base_url, server) =
            mock_chat_server(r#"{"choices":[{"message":{"content":"\"纯JSON结果\""}}]}"#);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\nstreaming = true\n"
        ));
        let task = CString::new("polish").expect("task");
        let text = CString::new("原文").expect("text");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_apply_stream(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(delta_texts(&events).is_empty());
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(finals[0].text, "纯JSON结果");
        assert!(events.iter().all(|e| e.request_id == request_id));
    }

    #[test]
    fn apply_with_extra_appends_extra_after_default_instruction() {
        let extra = "不要使用感叹号";
        let (base_url, server) =
            mock_chat_server(r#"{"choices":[{"message":{"content":"润色结果"}}]}"#);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let task = CString::new("polish").expect("task");
        let text = CString::new("原文").expect("text");
        let extra_instruction = CString::new(extra).expect("extra");
        let ptr = unsafe {
            chime_llm_apply_with_extra(
                task.as_ptr(),
                text.as_ptr(),
                std::ptr::null(),
                extra_instruction.as_ptr(),
                c_path.as_ptr(),
            )
        };
        let request = server.join().expect("join");
        let value = call_json(ptr);
        assert_eq!(value["ok"], true);
        assert_eq!(value["text"], "润色结果");
        assert!(request.contains(chime_llm::DEFAULT_REWRITE_INSTRUCTION));
        assert!(request.contains(extra));
    }

    #[test]
    fn apply_stream_with_extra_keeps_instruction_and_extra_in_request() {
        const BODY: &str =
            "data: {\"choices\":[{\"delta\":{\"content\":\"好\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let task = CString::new("rewrite").expect("task");
        let text = CString::new("原文").expect("text");
        let instruction = CString::new("更正式").expect("instruction");
        let extra_instruction = CString::new("保留专有名词").expect("extra");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_apply_stream_with_extra(
                task.as_ptr(),
                text.as_ptr(),
                instruction.as_ptr(),
                extra_instruction.as_ptr(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("更正式"));
        assert!(request.contains("保留专有名词"));
        assert_eq!(delta_texts(&events), vec!["好"]);
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(finals[0].text, "好");
    }

    #[test]
    fn convert_pinyin_stream_with_extra_keeps_context_and_extra_in_request() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"明\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"天\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("ming tian jian").expect("pinyin");
        let context = CString::new("今天天气不错").expect("context");
        let extra_instruction = CString::new("保持简洁").expect("extra");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_stream_with_extra(
                pinyin.as_ptr(),
                context.as_ptr(),
                extra_instruction.as_ptr(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("Convert toneless Hanyu Pinyin"));
        assert!(request.contains("今天天气不错"));
        assert!(request.contains("ming tian jian"));
        assert!(request.contains("Output only the converted result"));
        assert!(request.contains("保持简洁"));
        assert_eq!(delta_texts(&events), vec!["明", "天"]);
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(finals[0].text, "明天");
        assert!(events.iter().all(|e| e.request_id == request_id));
    }

    fn parse_candidates_final(event: &StreamEvent) -> Vec<String> {
        let value: serde_json::Value = serde_json::from_str(&event.text).expect("candidate JSON");
        value["candidates"]
            .as_array()
            .expect("candidates array")
            .iter()
            .map(|item| item.as_str().expect("candidate string").to_string())
            .collect()
    }

    #[test]
    fn convert_pinyin_candidates_stream_numbered_lines_dedupes_and_caps() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"1. 你好\\n2. 你号\\n3. \
                            你好！\\n4. 你好世界\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("nihao").expect("pinyin");
        let context = CString::new("上下文").expect("context");
        let meta =
            CString::new(r#"{"raw":"nihao","scheme":"full","shorthand":false}"#).expect("meta");
        let extra = CString::new("额外约束").expect("extra");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_candidates_stream(
                pinyin.as_ptr(),
                context.as_ptr(),
                meta.as_ptr(),
                0,
                extra.as_ptr(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(
            parse_candidates_final(finals[0]),
            vec!["你好", "你号", "你好世界"]
        );
        assert!(!delta_texts(&events).is_empty());
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("Pinyin sentence candidate generator"));
        assert!(request.contains("Max candidates: 3"));
        assert!(request.contains("上下文"));
        assert!(request.contains("额外约束"));
        assert!(request.contains("shorthand"));
        assert!(events.iter().all(|e| e.request_id == request_id));
    }

    #[test]
    fn convert_pinyin_recall_stream_uses_recall_prompt_and_parses_candidates() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"1. 帆船\\n2. 翻窗\\n3. \
                            方窗\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("fan'chuang").expect("pinyin");
        let meta = CString::new(r#"{"raw":"fan'chuang","scheme":"full"}"#).expect("meta");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_recall_stream(
                pinyin.as_ptr(),
                std::ptr::null(),
                meta.as_ptr(),
                0,
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(
            parse_candidates_final(finals[0]),
            vec!["帆船", "翻窗", "方窗"]
        );
        assert!(request.contains("supplemental recall assistant"));
        assert!(request.contains("short Chinese word"));
        assert!(request.contains("Max candidates: 5"));
        assert!(request.contains("fan'chuang"));
    }

    #[test]
    fn convert_pinyin_candidates_stream_parses_fences_json_and_ignores_bad_meta() {
        const FENCED: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"```\\n1. 你好\\n2. \
                              你号\\n```\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(FENCED);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("nihao").expect("pinyin");
        let bad_meta = CString::new("{not json").expect("meta");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_candidates_stream(
                pinyin.as_ptr(),
                std::ptr::null(),
                bad_meta.as_ptr(),
                9,
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let request = server.join().expect("join");
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(parse_candidates_final(finals[0]), vec!["你好", "你号"]);
        assert!(request.contains("Max candidates: 3"));
        assert!(!request.contains("not json"));

        const JSON_BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"[\\\"你好\\\",\\\"\
                                 你号\\\"]\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, server) = mock_sse_server(JSON_BODY);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_candidates_stream(
                pinyin.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                3,
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let _request = server.join().expect("join");
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].status, STREAM_STATUS_OK);
        assert_eq!(parse_candidates_final(finals[0]), vec!["你好", "你号"]);
    }

    #[test]
    fn convert_pinyin_candidates_stream_errors_are_chinese_and_redacted() {
        let (_dir, c_path) = temp_config(
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \"sk-test\"\n",
        );
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_candidates_stream(
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                3,
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].status, STREAM_STATUS_ERROR);
        assert!(finals[0].text.contains("拼音"));
        assert!(events.iter().all(|e| e.request_id == request_id));

        let (base_url, server) = mock_chat_server_status(
            500,
            r#"{"error":{"message":"upstream bad key sk-secret-key"}}"#,
        );
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-secret-key\"\n"
        ));
        let pinyin = CString::new("nihao").expect("pinyin");
        let collector = StreamCollector::new(false);
        let request_id = unsafe {
            chime_llm_convert_pinyin_candidates_stream(
                pinyin.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                3,
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait();
        let _request = server.join().expect("join");
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].status, STREAM_STATUS_ERROR);
        assert!(finals[0].text.contains("AI 服务返回错误"));
        assert!(!finals[0].text.contains("sk-secret-key"));
    }

    #[test]
    fn convert_pinyin_candidates_stream_cancel_finalizes_once() {
        const FIRST: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"1. 你好\"}}]}\n\n";
        let (release_tx, release_rx) = mpsc::channel();
        let (base_url, server) = mock_slow_sse_server(FIRST, release_rx);
        let (_dir, c_path) = temp_config(&format!(
            "enabled = true\nbase_url = \"{base_url}\"\napi_key = \"sk-test\"\n"
        ));
        let pinyin = CString::new("nihao").expect("pinyin");
        let collector = StreamCollector::new(true);
        let started = Instant::now();
        let request_id = unsafe {
            chime_llm_convert_pinyin_candidates_stream(
                pinyin.as_ptr(),
                std::ptr::null(),
                std::ptr::null(),
                3,
                std::ptr::null(),
                c_path.as_ptr(),
                Some(collect_callback),
                collector.user_data(),
            )
        };
        assert_ne!(request_id, 0);
        let events = collector.wait_for(Duration::from_millis(1_500));
        let elapsed = started.elapsed();
        let _ = release_tx.send(());
        let _request = server.join().expect("join");
        assert!(
            elapsed < Duration::from_secs(1),
            "candidates cancel waited {elapsed:?}"
        );
        let finals = final_events(&events);
        assert_eq!(finals.len(), 1);
        assert_eq!(finals[0].request_id, request_id);
        assert_eq!(finals[0].status, STREAM_STATUS_CANCELLED);
        assert_eq!(delta_texts(&events), vec!["1. 你好"]);
    }
}
