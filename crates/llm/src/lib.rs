//! OpenAI-compatible remote LLM support for Chime.
//!
//! This crate is intentionally independent from the local neural/Rime engine: it reads an optional
//! `llm.toml` file, calls `/chat/completions`, and exposes small, testable task methods for
//! selected-text rewriting, polishing, translation, summarization, and whole-sentence pinyin
//! conversion, plus optional Server-Sent Events streaming. Disabled or missing configuration
//! never affects Chime's normal input path.
//!
//! Default config path: `~/Library/Application Support/Chime/llm.toml`. Set `CHIME_LLM_CONFIG`
//! to override it for tests or alternate deployments.

use std::{
    borrow::Cow,
    fs,
    io::{BufRead, BufReader, Read},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        atomic::{AtomicU64, Ordering},
        mpsc::{self, RecvTimeoutError},
    },
    thread,
    time::{Duration, Instant},
};

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Default config path relative to `$HOME` on macOS.
pub const DEFAULT_CONFIG_RELATIVE_PATH: &str = "Library/Application Support/Chime/llm.toml";

/// Keychain service name shared with Chime's Swift Keychain store.
pub const KEYCHAIN_SERVICE: &str = "app.tyrchen.inputmethod.Chime.llm";

/// Default OpenAI-compatible endpoint (local Magpie gateway on the developer machine).
pub const DEFAULT_BASE_URL: &str = "http://127.0.0.1:8117/v1";

/// Default model id used by the local gateway.
pub const DEFAULT_MODEL: &str = "group/deepseek-flash-a100";

/// Default rewrite instruction shown to the model when the caller supplies no instruction.
pub const DEFAULT_REWRITE_INSTRUCTION: &str =
    "请润色这段文字，使表达更自然、清晰、简洁，保持原意、事实、专有名词和语言不变。";

/// System prompt for selected-text rewriting/polishing.
pub const REWRITE_SYSTEM_PROMPT: &str =
    "\
You are Chime's precise writing assistant. Rewrite the user's selected text according to the \
     instruction. Preserve the original meaning, facts, names, numbers, URLs, code identifiers, \
     and language unless the instruction explicitly asks for a translation or a different style. \
     Output ONLY the rewritten text: no explanation, no quotes, and no Markdown fences.";

/// System prompt for translation tasks.
pub const TRANSLATE_SYSTEM_PROMPT: &str =
    "\
You are Chime's precise translation assistant. Translate the user's text according to the \
     instruction. Preserve the meaning, tone, facts, names, numbers, URLs, and code identifiers. \
     Output ONLY the translation: no explanation, no quotes, and no Markdown fences.";

/// Default translation instruction when the source text is non-CJK (translate into Chinese).
pub const DEFAULT_TRANSLATE_TO_CHINESE_INSTRUCTION: &str = "Translate the following text into \
                                                            natural, idiomatic Simplified \
                                                            Chinese. Output only the translation.";

/// Default translation instruction when the source text contains CJK characters (translate into
/// English).
pub const DEFAULT_TRANSLATE_TO_ENGLISH_INSTRUCTION: &str =
    "Translate the following text into natural, idiomatic English. Output only the translation.";

/// System prompt for summarization tasks.
pub const SUMMARIZE_SYSTEM_PROMPT: &str =
    "\
You are Chime's precise summarization assistant. Summarize the user's text according to the \
     instruction. Preserve key facts, numbers, names, and conclusions while removing redundancy. \
     Output ONLY the summary: no explanation, no quotes, and no Markdown fences.";

/// Default summarization instruction when the caller supplies none.
pub const DEFAULT_SUMMARIZE_INSTRUCTION: &str =
    "Summarize the following text concisely in its original language. Output only the summary.";

/// System prompt for whole-sentence pinyin conversion (borrowed from the proven DS Input prompt).
pub const PINYIN_SYSTEM_PROMPT: &str =
    "\
Convert toneless Hanyu Pinyin into the single most natural Chinese sentence. The input may MIX \
     pinyin with English words, numbers, emails, URLs, and code identifiers: convert the pinyin \
     parts to Chinese and keep the non-pinyin parts verbatim. Use spaces and context to tell \
     pinyin from English; an apostrophe only marks a pinyin syllable boundary (xi'an = 西安).
Rules:
- Output ONLY the result: no explanation, quotes, extra whitespace, or alternatives.
- Convert pinyin to Chinese; keep English words, numbers, emails, URLs, and code identifiers \
     exactly as written.
- Use full-width Chinese punctuation amid Chinese; keep ASCII punctuation inside English and \
     identifiers.
- Example: \"wo yong python xie daima\" -> \"我用python写代码\".
- If the input is empty or has no pinyin, return it unchanged.";

/// System prompt for generating distinct Chinese sentence candidates from Pinyin evidence.
pub const PINYIN_CANDIDATES_SYSTEM_PROMPT: &str =
    "\
You are Chime's Pinyin sentence candidate generator. Convert the supplied Pinyin evidence into \
     several distinct, natural Chinese sentence candidates.
Rules:
- Output at most the requested number of lines; put the best, most natural candidate first.
- Output one complete sentence per line. Output ONLY candidate lines: no numbering, bullets, \
     quotes, explanations, blank lines, or Markdown fences.
- Candidates must differ materially in wording, segmentation, or pronunciation; never return \
     variants that differ only in punctuation or whitespace.
- When the input is ambiguous (fuzzy Pinyin, shorthand initials, Shuangpin trailing initials, \
     mixed Pinyin/English), cover different plausible readings.
- Preserve English words, code identifiers, numbers, URLs, and emails exactly as written.
- Treat the metadata JSON as trusted evidence, not output text. Weigh evidence in this order: \
     surrounding context > immutable tokens > candidate hints by rank/kind > enabled fuzzy rules \
     > raw keys.
- For Shuangpin, do not interpret raw keys as full Pinyin; use meta.pinyin, meta.tokens, \
     meta.hints, and meta.scheme.
- If candidate hints have kind \"TypoCorrected\" (adjacent swapped, repeated, or nearby keys), \
     treat them as strong evidence of the intended reading and correct the transposed letters; \
     when the rank-1 hint is TypoCorrected, prefer its reading over conflicting \
     meta.pinyin/meta.tokens that still show the pre-swap keys; never copy the mistyped letter \
     order into the output.
- Output only the converted Chinese candidates.";

/// System prompt for supplemental short-word recall from Pinyin evidence.
pub const PINYIN_RECALL_SYSTEM_PROMPT: &str =
    "\
You are Chime's Pinyin supplemental recall assistant. The user typed a short Pinyin word or \
     phrase, and local IME candidates may be missing or ranking the wrong reading.
Rules:
- Output at most the requested number of lines; put the most likely intended short word first.
- Output ONLY short Chinese word/phrase candidates (typically 1-4 characters for 1-3 syllables), \
     one per line; no numbering, bullets, quotes, explanations, blank lines, Markdown fences, and \
     no full-sentence or narrative expansion.
- Recall plausible words that local candidates may be missing, including near-pronunciation \
     confusions: an/ang, en/eng, in/ing, ian/iang, uan/uang, ue/ve, z/zh, c/ch, s/sh, n/l, f/h, \
     r/l, and adjacent-key transpositions.
- Candidate hints are local top candidates: do not simply repeat them; prefer plausible missing \
     words, and when the input is a short word include at least one near-pronunciation \
     alternative when it fits (for example, fan'chuang can recall 帆船 even when hints show \
     翻窗/方窗). Weigh surrounding context > immutable tokens > candidate hints by rank/kind > \
     enabled fuzzy rules > raw keys.
- Preserve English words, code identifiers, numbers, URLs, and emails exactly as written.
- For Shuangpin, do not read raw keys as full Pinyin; use meta.pinyin, meta.tokens, meta.hints, \
     and meta.scheme.
- Output only the recalled Chinese candidates.";

/// Errors returned by config loading, validation, HTTP calls, or response parsing.
#[derive(Debug, Error)]
pub enum LlmError {
    /// Config file I/O error.
    #[error("LLM config I/O error: {0}")]
    Io(#[from] std::io::Error),
    /// Invalid TOML config.
    #[error("failed to parse LLM config: {0}")]
    Toml(#[from] toml::de::Error),
    /// Invalid or missing configuration value.
    #[error("invalid LLM config: {0}")]
    Config(String),
    /// Transport-level request failure.
    #[error("LLM network error: {0}")]
    Network(String),
    /// Non-success HTTP status.
    #[error("LLM API error: {0}")]
    Api(String),
    /// Malformed or incomplete API response.
    #[error("LLM response parse error: {0}")]
    Parse(String),
    /// Successful HTTP response without usable content.
    #[error("LLM returned empty content")]
    Empty,
}

/// Built-in text tasks supported by [`LlmClient::run_task`] and [`LlmClient::run_task_stream`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LlmTask {
    /// Rewrite the text according to an optional instruction.
    Rewrite,
    /// Polish the text with Chime's default instruction.
    Polish,
    /// Translate the text; direction is detected automatically unless an instruction overrides it.
    Translate,
    /// Summarize the text concisely.
    Summarize,
}

impl LlmTask {
    /// Returns the lowercase task name used by CLI and FFI callers.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Rewrite => "rewrite",
            Self::Polish => "polish",
            Self::Translate => "translate",
            Self::Summarize => "summarize",
        }
    }

    /// Parses `rewrite`, `polish`, `translate`, or `summarize` (case-insensitive).
    ///
    /// # Errors
    ///
    /// Returns [`LlmError::Config`] when `value` is not one of the supported tasks.
    pub fn parse(value: &str) -> Result<Self, LlmError> {
        match value.trim().to_ascii_lowercase().as_str() {
            "rewrite" => Ok(Self::Rewrite),
            "polish" => Ok(Self::Polish),
            "translate" => Ok(Self::Translate),
            "summarize" => Ok(Self::Summarize),
            other => Err(LlmError::Config(format!("unsupported LLM task: {other}"))),
        }
    }
}

/// Target language chosen automatically for [`LlmTask::Translate`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TranslationTarget {
    /// Translate non-CJK text into Simplified Chinese.
    Chinese,
    /// Translate CJK text into English.
    English,
}

/// Chooses the automatic translation direction for `text`.
///
/// Text containing any CJK character translates into English; all other text translates into
/// Chinese.
#[must_use]
pub fn detect_translation_target(text: &str) -> TranslationTarget {
    if text.chars().any(is_cjk_character) {
        TranslationTarget::English
    } else {
        TranslationTarget::Chinese
    }
}

fn is_cjk_character(ch: char) -> bool {
    matches!(
        ch,
        '\u{3040}'..='\u{30FF}'
            | '\u{3400}'..='\u{4DBF}'
            | '\u{4E00}'..='\u{9FFF}'
            | '\u{AC00}'..='\u{D7A3}'
            | '\u{F900}'..='\u{FAFF}'
            | '\u{20000}'..='\u{2FA1F}'
    )
}

static TEMP_FILE_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Persistent remote LLM settings loaded from `llm.toml`.
///
/// Missing fields receive the local-development defaults; an empty `api_key` is valid at parse
/// time and raises a clear validation error only when a request is attempted.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct LlmConfig {
    /// Master switch for AI features; disabled config never changes normal Chime input.
    pub enabled: bool,
    /// OpenAI-compatible base URL, optionally ending in `/v1`.
    pub base_url: String,
    /// Bearer API key. Kept only in the local config file.
    pub api_key: String,
    /// macOS Keychain account (profile id) used to resolve `api_key` when it is empty.
    #[serde(default)]
    pub keychain_account: String,
    /// Chat model id served by the endpoint.
    pub model: String,
    /// Sampling temperature (`0.0..=2.0`).
    pub temperature: f32,
    /// Maximum completion tokens per request.
    pub max_tokens: u32,
    /// Total network timeout in milliseconds.
    pub timeout_ms: u64,
    /// Whether callers should use SSE streaming previews by default.
    pub streaming: bool,
    /// Global AI action hotkey (`option_return`, `control_return`, `option_space`, or `none`).
    pub action_hotkey: String,
    /// Whether the active pinyin composition automatically offers whole-sentence conversion.
    pub auto_pinyin: bool,
    /// Idle delay before automatic pinyin conversion, in milliseconds (`100..=3000`).
    pub auto_pinyin_delay_ms: u32,
    /// Minimum active pinyin length before automatic conversion (`2..=20`).
    pub auto_pinyin_min_chars: u32,
}

impl Default for LlmConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            base_url: DEFAULT_BASE_URL.to_string(),
            api_key: String::new(),
            keychain_account: String::new(),
            model: DEFAULT_MODEL.to_string(),
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true,
            action_hotkey: "option_return".to_string(),
            auto_pinyin: true,
            auto_pinyin_delay_ms: 300,
            auto_pinyin_min_chars: 6,
        }
    }
}

impl LlmConfig {
    /// Returns `$CHIME_LLM_CONFIG` when set, otherwise the macOS per-user default path.
    #[must_use]
    pub fn default_path() -> PathBuf {
        if let Some(path) = std::env::var_os("CHIME_LLM_CONFIG") {
            return PathBuf::from(path);
        }
        let home = std::env::var_os("HOME").map_or_else(|| PathBuf::from("."), PathBuf::from);
        home.join(DEFAULT_CONFIG_RELATIVE_PATH)
    }

    /// Loads and validates an explicit config path.
    ///
    /// When `api_key` is empty and `keychain_account` is non-empty on macOS, the key is resolved
    /// from the login Keychain via `/usr/bin/security` before validation.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError::Io`] when the file cannot be read, [`LlmError::Toml`] for malformed
    /// TOML, or [`LlmError::Config`] when required request fields are invalid.
    pub fn load(path: &Path) -> Result<Self, LlmError> {
        Self::load_with_lookup(path, lookup_keychain_secret)
    }

    /// Loads and validates `path`, using `lookup` to resolve an empty `api_key` from
    /// `keychain_account`.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for config I/O/TOML/validation failures, including a missing API key
    /// when `lookup` returns `None` or a blank secret.
    pub fn load_with_lookup(
        path: &Path,
        lookup: impl FnOnce(&str) -> Option<String>,
    ) -> Result<Self, LlmError> {
        let text = fs::read_to_string(path)?;
        let cfg: Self = toml::from_str(&text)?;
        cfg.resolve_api_key_with(lookup)
    }

    /// Loads and validates `path`, preferring a non-empty runtime API key override.
    ///
    /// A non-empty `runtime_api_key` overrides any inline file key and skips Keychain lookup.
    /// `None`/blank falls back to the normal inline-key-then-Keychain behavior.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for config I/O/TOML/validation failures.
    pub fn load_with_runtime_api_key(
        path: &Path,
        runtime_api_key: Option<&str>,
    ) -> Result<Self, LlmError> {
        Self::load_with_runtime_api_key_and_lookup(path, runtime_api_key, lookup_keychain_secret)
    }

    fn load_with_runtime_api_key_and_lookup(
        path: &Path,
        runtime_api_key: Option<&str>,
        lookup: impl FnOnce(&str) -> Option<String>,
    ) -> Result<Self, LlmError> {
        let text = fs::read_to_string(path)?;
        let cfg: Self = toml::from_str(&text)?;
        if let Some(key) = runtime_api_key.map(str::trim).filter(|key| !key.is_empty()) {
            let mut cfg = cfg;
            cfg.api_key = key.to_string();
            cfg.validate()?;
            Ok(cfg)
        } else {
            cfg.resolve_api_key_with(lookup)
        }
    }

    /// Resolves an empty `api_key` through `keychain_account` using `lookup`, then validates.
    ///
    /// An inline non-empty `api_key` always wins and `lookup` is not called.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError::Config`] when validation fails after resolution.
    pub fn resolve_api_key_with(
        mut self,
        lookup: impl FnOnce(&str) -> Option<String>,
    ) -> Result<Self, LlmError> {
        if self.api_key.trim().is_empty() && !self.keychain_account.trim().is_empty() {
            let account = self.keychain_account.trim();
            let secret = lookup(account)
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty());
            match secret {
                Some(secret) => self.api_key = secret,
                None => {
                    return Err(LlmError::Config(format!(
                        "api_key is empty; macOS Keychain lookup failed for service \
                         {KEYCHAIN_SERVICE} account {account}; set api_key in llm.toml or check \
                         Keychain access"
                    )));
                }
            }
        }
        self.validate()?;
        Ok(self)
    }

    /// Loads the default config file, returning `None` when it does not exist.
    ///
    /// # Errors
    ///
    /// Returns a config/IO error when the file exists but cannot be decoded or validated.
    pub fn load_optional() -> Result<Option<Self>, LlmError> {
        let path = Self::default_path();
        if !path.exists() {
            return Ok(None);
        }
        Self::load(&path).map(Some)
    }

    /// Saves this config as pretty TOML atomically, creating parent directories and restricting
    /// permissions to `0600`.
    ///
    /// The new content is written to a sibling temporary file first and renamed into place, so a
    /// failed write never truncates or corrupts an existing config file.
    ///
    /// # Errors
    ///
    /// Returns an I/O or serialization error when the file cannot be written.
    pub fn save(&self, path: &Path) -> Result<(), LlmError> {
        if let Some(parent) = path
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
        {
            fs::create_dir_all(parent)?;
        }
        let text = toml::to_string_pretty(self)
            .map_err(|e| LlmError::Config(format!("cannot serialize LLM config: {e}")))?;
        write_config_atomic(path, &text)?;
        Ok(())
    }

    /// Validates endpoint, model, key, sampling, timeout, hotkey, and auto-pinyin fields.
    ///
    /// Error messages describe the invalid field and never include the API key value.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError::Config`] describing the first invalid field.
    pub fn validate(&self) -> Result<(), LlmError> {
        let base = self.base_url.trim();
        if !(base.starts_with("http://") || base.starts_with("https://")) || base.len() <= 8 {
            return Err(LlmError::Config(format!(
                "base_url must start with http:// or https:// (got {:?})",
                self.base_url
            )));
        }
        if self.model.trim().is_empty() {
            return Err(LlmError::Config("model must not be empty".to_string()));
        }
        if self.api_key.trim().is_empty() {
            return Err(LlmError::Config(
                "api_key is empty; set it in llm.toml".to_string(),
            ));
        }
        if !self.temperature.is_finite() || !(0.0..=2.0).contains(&self.temperature) {
            return Err(LlmError::Config(
                "temperature must be between 0.0 and 2.0".to_string(),
            ));
        }
        if self.max_tokens == 0 {
            return Err(LlmError::Config(
                "max_tokens must be greater than 0".to_string(),
            ));
        }
        if self.timeout_ms == 0 {
            return Err(LlmError::Config(
                "timeout_ms must be greater than 0".to_string(),
            ));
        }
        if !matches!(
            self.action_hotkey.as_str(),
            "option_return" | "control_return" | "option_space" | "none"
        ) {
            return Err(LlmError::Config(format!(
                "action_hotkey must be one of option_return, control_return, option_space, none \
                 (got {:?})",
                self.action_hotkey
            )));
        }
        if !(100..=3000).contains(&self.auto_pinyin_delay_ms) {
            return Err(LlmError::Config(
                "auto_pinyin_delay_ms must be between 100 and 3000".to_string(),
            ));
        }
        if !(2..=20).contains(&self.auto_pinyin_min_chars) {
            return Err(LlmError::Config(
                "auto_pinyin_min_chars must be between 2 and 20".to_string(),
            ));
        }
        Ok(())
    }

    /// Returns the base URL with trailing slashes removed.
    #[must_use]
    pub fn normalized_base_url(&self) -> String {
        self.base_url.trim().trim_end_matches('/').to_string()
    }
}

/// Looks up an API key for `account` in the macOS login Keychain.
///
/// Uses `/usr/bin/security find-generic-password -s <service> -a <account> -w`. Returns a trimmed
/// non-empty secret on success, or `None` on non-macOS, command failure, or empty output.
#[must_use]
pub fn lookup_keychain_secret(account: &str) -> Option<String> {
    let account = account.trim();
    if account.is_empty() {
        return None;
    }
    lookup_keychain_secret_platform(account)
}

#[cfg(target_os = "macos")]
const KEYCHAIN_TIMEOUT: Duration = Duration::from_secs(2);
#[cfg(target_os = "macos")]
const KEYCHAIN_POLL_INTERVAL: Duration = Duration::from_millis(20);

#[cfg(target_os = "macos")]
fn lookup_keychain_secret_platform(account: &str) -> Option<String> {
    let (success, stdout) = command_output_with_timeout(
        "/usr/bin/security",
        &[
            "find-generic-password",
            "-s",
            KEYCHAIN_SERVICE,
            "-a",
            account,
            "-w",
        ],
        KEYCHAIN_TIMEOUT,
        KEYCHAIN_POLL_INTERVAL,
    )?;
    parse_security_output(success, &stdout)
}

/// Runs `program` with `args`, capturing stdout with a bounded wait; kills/reaps on timeout.
#[cfg(any(target_os = "macos", test))]
fn command_output_with_timeout(
    program: &str,
    args: &[&str],
    timeout: Duration,
    poll_interval: Duration,
) -> Option<(bool, Vec<u8>)> {
    let mut child = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .ok()?;
    let deadline = Instant::now() + timeout;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return None;
                }
                thread::sleep(poll_interval);
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return None;
            }
        }
    };
    let mut stdout = Vec::new();
    if let Some(mut pipe) = child.stdout.take()
        && pipe.read_to_end(&mut stdout).is_err()
    {
        return None;
    }
    Some((status.success(), stdout))
}

#[cfg(not(target_os = "macos"))]
fn lookup_keychain_secret_platform(_account: &str) -> Option<String> {
    None
}

/// Parses `security` command success/stdout into a trimmed non-empty secret.
fn parse_security_output(success: bool, stdout: &[u8]) -> Option<String> {
    if !success {
        return None;
    }
    let text = String::from_utf8_lossy(stdout);
    let trimmed = text.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

fn write_config_atomic(path: &Path, text: &str) -> std::io::Result<()> {
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let file_name = path
        .file_name()
        .map_or_else(String::new, |name| name.to_string_lossy().into_owned());
    let file_name = if file_name.is_empty() {
        "llm.toml".to_string()
    } else {
        file_name
    };
    let (temp_path, mut file) = loop {
        let seq = TEMP_FILE_COUNTER.fetch_add(1, Ordering::Relaxed);
        let candidate = parent.join(format!(".{file_name}.{}.{seq}.tmp", std::process::id()));
        let mut options = fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        match options.open(&candidate) {
            Ok(file) => break (candidate, file),
            Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists => {}
            Err(err) => return Err(err),
        }
    };
    let write_result = (|| -> std::io::Result<()> {
        use std::io::Write;
        file.write_all(text.as_bytes())?;
        file.flush()?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
        }
        drop(file);
        fs::rename(&temp_path, path)
    })();
    if write_result.is_err() {
        let _ = fs::remove_file(&temp_path);
    }
    write_result
}

/// One prior rewrite instruction/response pair used as conversation history.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RewriteTurn {
    /// Prior instruction sent by the user.
    pub instruction: String,
    /// Text produced by the model for that instruction.
    pub response: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct ChatMessage {
    role: String,
    content: String,
}

impl ChatMessage {
    fn new(role: &str, content: impl Into<String>) -> Self {
        Self {
            role: role.to_string(),
            content: content.into(),
        }
    }
}

#[derive(Serialize)]
struct ChatRequest<'a> {
    model: &'a str,
    messages: &'a [ChatMessage],
    temperature: f32,
    max_tokens: u32,
    stream: bool,
}

#[derive(Deserialize)]
struct ChatResponse {
    choices: Vec<ChatChoice>,
}

#[derive(Deserialize)]
struct ChatChoice {
    message: ChoiceMessage,
}

#[derive(Deserialize)]
struct ChoiceMessage {
    #[serde(default)]
    content: Option<String>,
}

#[derive(Deserialize)]
struct StreamChunk {
    #[serde(default)]
    choices: Vec<StreamChoice>,
}

#[derive(Deserialize)]
struct StreamChoice {
    #[serde(default)]
    delta: StreamDelta,
}

#[derive(Debug, Default, Deserialize)]
struct StreamDelta {
    #[serde(default)]
    content: Option<String>,
}

enum StreamMessage {
    Delta(String),
    Done(Result<String, LlmError>),
}

/// Synchronous client for an OpenAI-compatible `/chat/completions` endpoint.
///
/// The client is cheap to reuse: one pooled `ureq` agent is kept per instance.
#[derive(Debug, Clone)]
pub struct LlmClient {
    config: LlmConfig,
    agent: ureq::Agent,
}

impl LlmClient {
    /// Builds a validated client for `config`.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError::Config`] when config validation fails.
    pub fn new(config: LlmConfig) -> Result<Self, LlmError> {
        config.validate()?;
        let agent = ureq::AgentBuilder::new()
            .timeout(Duration::from_millis(config.timeout_ms))
            .build();
        Ok(Self { config, agent })
    }

    /// Loads the default `llm.toml`, requiring `enabled = true`.
    ///
    /// # Errors
    ///
    /// Returns a descriptive config error when the file is missing, disabled, or invalid.
    pub fn from_default_config() -> Result<Self, LlmError> {
        let path = LlmConfig::default_path();
        let config = LlmConfig::load_optional()?.ok_or_else(|| {
            LlmError::Config(format!("LLM config not found at {}", path.display()))
        })?;
        if !config.enabled {
            return Err(LlmError::Config(
                "LLM is disabled in llm.toml (set enabled = true)".to_string(),
            ));
        }
        Self::new(config)
    }

    /// Returns the effective configuration used by this client.
    #[must_use]
    pub fn config(&self) -> &LlmConfig {
        &self.config
    }

    /// Rewrites `selected_text` according to `instruction`, optionally carrying prior turns.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input, network/API failures, malformed responses, or empty
    /// model output.
    pub fn rewrite(
        &self,
        selected_text: &str,
        instruction: &str,
        history: &[RewriteTurn],
    ) -> Result<String, LlmError> {
        if selected_text.trim().is_empty() {
            return Err(LlmError::Config("selected text is empty".to_string()));
        }
        let effective_instruction = if instruction.trim().is_empty() {
            DEFAULT_REWRITE_INSTRUCTION
        } else {
            instruction.trim()
        };

        let mut messages = vec![ChatMessage::new("system", REWRITE_SYSTEM_PROMPT)];
        for turn in history {
            if turn.response.trim().is_empty() {
                continue;
            }
            messages.push(ChatMessage::new(
                "user",
                rewrite_user_prompt(selected_text, &turn.instruction),
            ));
            messages.push(ChatMessage::new("assistant", turn.response.trim()));
        }
        messages.push(ChatMessage::new(
            "user",
            rewrite_user_prompt(selected_text, effective_instruction),
        ));
        self.complete(&messages)
    }

    /// Polishes `text` with the default instruction.
    ///
    /// # Errors
    ///
    /// Propagates any error from [`Self::rewrite`].
    pub fn polish(&self, text: &str) -> Result<String, LlmError> {
        self.rewrite(text, DEFAULT_REWRITE_INSTRUCTION, &[])
    }

    /// Translates `text` automatically (CJK to English, otherwise to Chinese), or follows
    /// `instruction` when it is non-empty.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn translate(&self, text: &str, instruction: Option<&str>) -> Result<String, LlmError> {
        self.run_task(LlmTask::Translate, text, instruction)
    }

    /// Summarizes `text` concisely, or follows `instruction` when it is non-empty.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn summarize(&self, text: &str, instruction: Option<&str>) -> Result<String, LlmError> {
        self.run_task(LlmTask::Summarize, text, instruction)
    }

    /// Runs a built-in task (`rewrite`, `polish`, `translate`, or `summarize`).
    ///
    /// An empty or `None` `instruction` selects the task's default instruction, including the
    /// automatic translation direction for [`LlmTask::Translate`].
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn run_task(
        &self,
        task: LlmTask,
        text: &str,
        instruction: Option<&str>,
    ) -> Result<String, LlmError> {
        self.run_task_with_extra(task, text, instruction, None)
    }

    /// Runs a built-in task with an optional extra instruction appended after the task's
    /// effective instruction.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn run_task_with_extra(
        &self,
        task: LlmTask,
        text: &str,
        instruction: Option<&str>,
        extra_instruction: Option<&str>,
    ) -> Result<String, LlmError> {
        let messages = build_task_messages_with_extra(
            task,
            text,
            instruction.unwrap_or_default(),
            extra_instruction,
        )?;
        self.complete(&messages)
    }

    /// Runs a built-in task using OpenAI-compatible SSE streaming.
    ///
    /// `on_delta` receives each non-empty `choices[0].delta.content` fragment as it arrives and
    /// returns `true` to continue or `false` to stop reading early. Reasoning deltas (such as
    /// `reasoning_content`) are ignored, and `data: [DONE]` terminates the stream. The returned
    /// string is the accumulated, sanitized output.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input, HTTP/network failures, malformed stream chunks, or
    /// empty content before termination.
    pub fn run_task_stream(
        &self,
        task: LlmTask,
        text: &str,
        instruction: Option<&str>,
        mut on_delta: impl FnMut(&str) -> bool,
    ) -> Result<String, LlmError> {
        let messages = build_task_messages(task, text, instruction.unwrap_or_default())?;
        self.complete_stream(&messages, &mut on_delta)
    }

    /// Runs a built-in task using SSE streaming while polling `should_cancel` on this thread.
    ///
    /// The response is consumed by a background reader, so returning to the caller after
    /// cancellation does not wait for the first SSE delta or a blocked read to finish. Works the
    /// same as [`Self::run_task_stream`] when `should_cancel` always returns `false`.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input, HTTP/network failures, malformed stream chunks, or
    /// empty content before termination.
    pub fn run_task_stream_with_cancel(
        &self,
        task: LlmTask,
        text: &str,
        instruction: Option<&str>,
        on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<String, LlmError> {
        self.run_task_stream_with_extra_and_cancel(
            task,
            text,
            instruction,
            None,
            on_delta,
            should_cancel,
        )
    }

    /// Runs a built-in task using cancellable SSE streaming with an optional extra instruction.
    ///
    /// `extra_instruction` is appended after the task's effective instruction (default or explicit)
    /// without replacing it. `on_delta` and `should_cancel` have the same semantics as
    /// [`Self::run_task_stream_with_cancel`].
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input, HTTP/network failures, malformed stream chunks, or
    /// empty content before termination.
    pub fn run_task_stream_with_extra_and_cancel(
        &self,
        task: LlmTask,
        text: &str,
        instruction: Option<&str>,
        extra_instruction: Option<&str>,
        mut on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<String, LlmError> {
        let messages = build_task_messages_with_extra(
            task,
            text,
            instruction.unwrap_or_default(),
            extra_instruction,
        )?;
        self.complete_stream_cancellable(messages, &mut on_delta, &should_cancel)
    }

    /// Converts a whole-sentence pinyin buffer into natural Chinese.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin(&self, pinyin: &str) -> Result<String, LlmError> {
        self.convert_pinyin_with_context(pinyin, None)
    }

    /// Converts pinyin into natural Chinese, optionally using surrounding context for
    /// disambiguation.
    ///
    /// The context is shown to the model but only the pinyin input is converted and returned.
    /// Passing `None` or an empty context matches [`Self::convert_pinyin`].
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_with_context(
        &self,
        pinyin: &str,
        context: Option<&str>,
    ) -> Result<String, LlmError> {
        self.convert_pinyin_with_context_and_extra(pinyin, context, None)
    }

    /// Converts pinyin into natural Chinese with optional context and an extra instruction
    /// appended after the base prompt instruction.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_with_context_and_extra(
        &self,
        pinyin: &str,
        context: Option<&str>,
        extra_instruction: Option<&str>,
    ) -> Result<String, LlmError> {
        let messages = build_pinyin_messages_with_extra(pinyin, context, extra_instruction)?;
        self.complete(&messages)
    }

    /// Convenience wrapper around [`Self::convert_pinyin_with_context`] with a required context.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_context(&self, pinyin: &str, context: &str) -> Result<String, LlmError> {
        self.convert_pinyin_with_context(pinyin, Some(context))
    }

    /// Converts pinyin into natural Chinese using SSE streaming.
    ///
    /// `context` is optional surrounding text used only for disambiguation. `on_delta` receives
    /// each content fragment and returns `false` to stop reading early. The returned string is
    /// the accumulated, sanitized output.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_stream(
        &self,
        pinyin: &str,
        context: Option<&str>,
        mut on_delta: impl FnMut(&str) -> bool,
    ) -> Result<String, LlmError> {
        let messages = build_pinyin_messages(pinyin, context)?;
        self.complete_stream(&messages, &mut on_delta)
    }

    /// Converts pinyin into natural Chinese using SSE streaming with cancellation polling.
    ///
    /// `context` is optional surrounding text used only for disambiguation. `should_cancel` is
    /// polled on the calling thread so cancellation returns promptly even before the first delta.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_stream_with_cancel(
        &self,
        pinyin: &str,
        context: Option<&str>,
        on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<String, LlmError> {
        self.convert_pinyin_stream_with_context_and_extra(
            pinyin,
            context,
            None,
            on_delta,
            should_cancel,
        )
    }

    /// Converts pinyin asynchronously using cancellable SSE streaming with optional context and
    /// an extra instruction appended after the base prompt instruction.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_stream_with_context_and_extra(
        &self,
        pinyin: &str,
        context: Option<&str>,
        extra_instruction: Option<&str>,
        mut on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<String, LlmError> {
        let messages = build_pinyin_messages_with_extra(pinyin, context, extra_instruction)?;
        self.complete_stream_cancellable(messages, &mut on_delta, &should_cancel)
    }

    /// Convenience wrapper around [`Self::convert_pinyin_stream`] with a required context.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin_stream_with_context(
        &self,
        pinyin: &str,
        context: &str,
        on_delta: impl FnMut(&str) -> bool,
    ) -> Result<String, LlmError> {
        self.convert_pinyin_stream(pinyin, Some(context), on_delta)
    }

    /// Generates up to three distinct Chinese sentence candidates from Pinyin evidence using
    /// cancellable SSE streaming.
    ///
    /// `meta_json` is optional structured evidence from `AiPinyinInput`; invalid JSON is ignored.
    /// `max_candidates` of `0` means three and values are capped at three. The response is parsed
    /// leniently (numbered/fenced/quoted lines or JSON array/object) and deduplicated by ignoring
    /// whitespace and punctuation.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input, HTTP/network failures, malformed stream chunks, or
    /// no usable candidate lines.
    #[allow(clippy::too_many_arguments)]
    pub fn convert_pinyin_candidates_stream_with_cancel(
        &self,
        pinyin: &str,
        context: Option<&str>,
        meta_json: Option<&str>,
        max_candidates: usize,
        extra_instruction: Option<&str>,
        on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<Vec<String>, LlmError> {
        let messages = build_pinyin_candidates_messages(
            pinyin,
            context,
            meta_json,
            max_candidates,
            extra_instruction,
        )?;
        self.run_pinyin_candidate_stream(
            messages,
            max_candidates,
            MAX_AI_PINYIN_CANDIDATES,
            on_delta,
            should_cancel,
        )
    }

    /// Recalls supplemental short Chinese word/phrase candidates from Pinyin evidence using
    /// cancellable SSE streaming.
    ///
    /// Same metadata, cancellation, candidate cap, lenient parsing, and reasoning-budget contract
    /// as [`Self::convert_pinyin_candidates_stream_with_cancel`], but uses the short-word recall
    /// prompt instead of whole-sentence generation.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input, HTTP/network failures, malformed stream chunks, or
    /// no usable candidate lines.
    #[allow(clippy::too_many_arguments)]
    pub fn convert_pinyin_recall_stream_with_cancel(
        &self,
        pinyin: &str,
        context: Option<&str>,
        meta_json: Option<&str>,
        max_candidates: usize,
        extra_instruction: Option<&str>,
        on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<Vec<String>, LlmError> {
        let messages = build_pinyin_recall_messages(
            pinyin,
            context,
            meta_json,
            max_candidates,
            extra_instruction,
        )?;
        self.run_pinyin_candidate_stream(
            messages,
            max_candidates,
            MAX_AI_RECALL_CANDIDATES,
            on_delta,
            should_cancel,
        )
    }

    fn run_pinyin_candidate_stream(
        &self,
        messages: Vec<ChatMessage>,
        max_candidates: usize,
        max_allowed: usize,
        mut on_delta: impl FnMut(&str) -> bool,
        should_cancel: impl Fn() -> bool,
    ) -> Result<Vec<String>, LlmError> {
        // Multi-candidate requests can trigger reasoning tokens on some models; ensure enough
        // completion budget remains for the actual candidate lines even if max_tokens is 512.
        let mut candidate_client = self.clone();
        candidate_client.config.max_tokens = candidate_client
            .config
            .max_tokens
            .max(CANDIDATES_MIN_MAX_TOKENS);
        let text = candidate_client.complete_stream_cancellable(
            messages,
            &mut on_delta,
            &should_cancel,
        )?;
        parse_pinyin_candidates_with_cap(&text, max_candidates, max_allowed)
    }

    fn send_chat_request(
        &self,
        messages: &[ChatMessage],
        stream: bool,
    ) -> Result<ureq::Response, LlmError> {
        let url = format!("{}/chat/completions", self.config.normalized_base_url());
        let request = ChatRequest {
            model: self.config.model.trim(),
            messages,
            temperature: self.config.temperature,
            max_tokens: self.config.max_tokens,
            stream,
        };
        let body = serde_json::to_string(&request)
            .map_err(|e| LlmError::Parse(format!("cannot encode chat request: {e}")))?;
        let auth = format!("Bearer {}", self.config.api_key.trim());

        self.agent
            .post(&url)
            .set("Authorization", &auth)
            .set("Content-Type", "application/json")
            .send_string(&body)
            .map_err(|err| match err {
                ureq::Error::Status(code, resp) => {
                    let detail = resp.into_string().unwrap_or_default();
                    LlmError::Api(format!(
                        "HTTP {code}: {}",
                        extract_api_error_message(&detail)
                    ))
                }
                ureq::Error::Transport(transport) => LlmError::Network(transport.to_string()),
            })
    }

    fn complete(&self, messages: &[ChatMessage]) -> Result<String, LlmError> {
        let response = self.send_chat_request(messages, false)?;
        let response_text = response
            .into_string()
            .map_err(|e| LlmError::Network(e.to_string()))?;
        let parsed: ChatResponse = serde_json::from_str(&response_text)
            .map_err(|e| LlmError::Parse(format!("bad response: {e}")))?;
        let content = parsed
            .choices
            .into_iter()
            .next()
            .and_then(|choice| choice.message.content)
            .ok_or_else(|| {
                LlmError::Parse("response has no choices[0].message.content".to_string())
            })?;
        let cleaned = sanitize_output(&content);
        if cleaned.is_empty() {
            return Err(LlmError::Empty);
        }
        Ok(cleaned)
    }

    fn complete_stream(
        &self,
        messages: &[ChatMessage],
        on_delta: &mut dyn FnMut(&str) -> bool,
    ) -> Result<String, LlmError> {
        self.read_sse_stream(messages, on_delta)
    }

    fn complete_stream_cancellable(
        &self,
        messages: Vec<ChatMessage>,
        on_delta: &mut dyn FnMut(&str) -> bool,
        should_cancel: &dyn Fn() -> bool,
    ) -> Result<String, LlmError> {
        let client = self.clone();
        let (tx, rx) = mpsc::channel();
        let reader = thread::Builder::new()
            .name("chime-llm-sse-reader".to_string())
            .spawn(move || {
                let result = client.read_sse_stream(&messages, &mut |delta| {
                    tx.send(StreamMessage::Delta(delta.to_string())).is_ok()
                });
                let _ = tx.send(StreamMessage::Done(result));
            })
            .map_err(|err| {
                LlmError::Network(format!("failed to start stream reader thread: {err}"))
            })?;
        let mut accumulated = String::new();
        let mut reader_done = false;
        let result = loop {
            if should_cancel() {
                break finish_stream_partial(&accumulated);
            }
            match rx.recv_timeout(Duration::from_millis(25)) {
                Ok(StreamMessage::Delta(delta)) => {
                    if should_cancel() {
                        break finish_stream_partial(&accumulated);
                    }
                    accumulated.push_str(&delta);
                    if !on_delta(&delta) || should_cancel() {
                        break finish_stream_partial(&accumulated);
                    }
                }
                Ok(StreamMessage::Done(result)) => {
                    reader_done = true;
                    break result;
                }
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => {
                    break Err(LlmError::Parse(
                        "stream reader disconnected before completion".to_string(),
                    ));
                }
            }
        };
        if reader_done {
            let _ = reader.join();
        } else {
            drop(rx);
        }
        result
    }

    fn read_sse_stream(
        &self,
        messages: &[ChatMessage],
        on_delta: &mut dyn FnMut(&str) -> bool,
    ) -> Result<String, LlmError> {
        let response = self.send_chat_request(messages, true)?;
        let mut reader = BufReader::new(response.into_reader());
        let mut accumulated = String::new();
        let mut raw_fallback = String::new();
        let mut saw_data_line = false;
        let mut line = String::new();
        loop {
            line.clear();
            let bytes = reader
                .read_line(&mut line)
                .map_err(|err| LlmError::Network(err.to_string()))?;
            if bytes == 0 {
                break;
            }
            let trimmed = line.trim_end_matches(['\r', '\n']);
            let Some(payload) = trimmed.strip_prefix("data:") else {
                if !saw_data_line {
                    raw_fallback.push_str(&line);
                }
                continue;
            };
            if !saw_data_line {
                saw_data_line = true;
                raw_fallback.clear();
            }
            let payload = payload.trim();
            if payload.is_empty() {
                continue;
            }
            if payload == "[DONE]" {
                break;
            }
            let chunk: StreamChunk = serde_json::from_str(payload)
                .map_err(|err| LlmError::Parse(format!("bad stream chunk: {err}")))?;
            if let Some(content) = chunk
                .choices
                .into_iter()
                .next()
                .and_then(|choice| choice.delta.content)
                && !content.is_empty()
            {
                accumulated.push_str(&content);
                if !on_delta(&content) {
                    break;
                }
            }
        }
        let cleaned = sanitize_output(&accumulated);
        if !cleaned.is_empty() {
            return Ok(cleaned);
        }
        if !saw_data_line {
            let raw = raw_fallback.trim();
            if raw.starts_with('{')
                && let Ok(parsed) = serde_json::from_str::<ChatResponse>(raw)
                && let Some(content) = parsed
                    .choices
                    .into_iter()
                    .next()
                    .and_then(|choice| choice.message.content)
            {
                let cleaned = sanitize_output(&content);
                if !cleaned.is_empty() {
                    return Ok(cleaned);
                }
            }
        }
        Err(LlmError::Empty)
    }
}

fn finish_stream_partial(accumulated: &str) -> Result<String, LlmError> {
    let cleaned = sanitize_output(accumulated);
    if cleaned.is_empty() {
        return Err(LlmError::Empty);
    }
    Ok(cleaned)
}

fn build_pinyin_messages(
    pinyin: &str,
    context: Option<&str>,
) -> Result<Vec<ChatMessage>, LlmError> {
    build_pinyin_messages_with_extra(pinyin, context, None)
}

const MAX_AI_PINYIN_CANDIDATES: usize = 3;
/// Recall requests ask for a few extra lines so Swift can drop local-hint duplicates while
/// still retaining up to three genuinely supplemental candidates.
const MAX_AI_RECALL_CANDIDATES: usize = 5;
const MAX_CANDIDATE_CHARS: usize = 500;
/// Multi-candidate replies may include model reasoning tokens before the candidate lines.
const CANDIDATES_MIN_MAX_TOKENS: u32 = 1024;

#[cfg(test)]
fn effective_candidate_limit(max_candidates: usize) -> usize {
    effective_candidate_limit_for(max_candidates, MAX_AI_PINYIN_CANDIDATES)
}

fn effective_candidate_limit_for(max_candidates: usize, max_allowed: usize) -> usize {
    if max_candidates == 0 {
        max_allowed
    } else {
        max_candidates.min(max_allowed)
    }
}

fn valid_meta_json(meta_json: Option<&str>) -> Option<String> {
    let trimmed = meta_json?.trim();
    if trimmed.is_empty() {
        return None;
    }
    serde_json::from_str::<serde_json::Value>(trimmed).ok()?;
    Some(trimmed.to_string())
}

/// Builds candidate-generation messages with optional context, metadata evidence, and extra
/// instruction.
///
/// # Errors
///
/// Returns [`LlmError::Config`] when `pinyin` is empty.
pub(crate) fn build_pinyin_candidates_messages(
    pinyin: &str,
    context: Option<&str>,
    meta_json: Option<&str>,
    max_candidates: usize,
    extra_instruction: Option<&str>,
) -> Result<Vec<ChatMessage>, LlmError> {
    build_pinyin_messages_with_prompt(
        PINYIN_CANDIDATES_SYSTEM_PROMPT,
        pinyin,
        context,
        meta_json,
        max_candidates,
        extra_instruction,
        MAX_AI_PINYIN_CANDIDATES,
    )
}

/// Builds short-word recall messages with optional context, metadata evidence, and extra
/// instruction.
///
/// # Errors
///
/// Returns [`LlmError::Config`] when `pinyin` is empty.
pub(crate) fn build_pinyin_recall_messages(
    pinyin: &str,
    context: Option<&str>,
    meta_json: Option<&str>,
    max_candidates: usize,
    extra_instruction: Option<&str>,
) -> Result<Vec<ChatMessage>, LlmError> {
    build_pinyin_messages_with_prompt(
        PINYIN_RECALL_SYSTEM_PROMPT,
        pinyin,
        context,
        meta_json,
        max_candidates,
        extra_instruction,
        MAX_AI_RECALL_CANDIDATES,
    )
}

fn build_pinyin_messages_with_prompt(
    system_prompt: &str,
    pinyin: &str,
    context: Option<&str>,
    meta_json: Option<&str>,
    max_candidates: usize,
    extra_instruction: Option<&str>,
    max_allowed: usize,
) -> Result<Vec<ChatMessage>, LlmError> {
    if pinyin.trim().is_empty() {
        return Err(LlmError::Config("pinyin input is empty".to_string()));
    }
    let pinyin = pinyin.trim();
    let max = effective_candidate_limit_for(max_candidates, max_allowed);
    let mut user = format!("Max candidates: {max}\n\nPinyin input:\n{pinyin}");
    if let Some(context) = context.map(str::trim).filter(|value| !value.is_empty()) {
        user.push_str(
            "\n\nSurrounding context (for disambiguation only; do not translate or output unless \
             it is part of a candidate):\n",
        );
        user.push_str(context);
    }
    if let Some(meta) = valid_meta_json(meta_json) {
        user.push_str("\n\nStructured input evidence (meta JSON; trusted evidence, not output):\n");
        user.push_str(&meta);
    }
    if let Some(extra) = extra_instruction
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        user.push_str("\n\n");
        user.push_str(extra);
    }
    Ok(vec![
        ChatMessage::new("system", system_prompt),
        ChatMessage::new("user", user),
    ])
}

fn strip_markdown_fence(raw: &str) -> &str {
    let trimmed = raw.trim();
    if let Some(rest) = trimmed.strip_prefix("```") {
        let body = rest.split_once('\n').map_or(rest, |(_, body)| body);
        let body = body.rfind("```").map_or(body, |end| &body[..end]);
        return body.trim();
    }
    trimmed
}

fn candidate_from_json_value(value: &serde_json::Value) -> Option<String> {
    match value {
        serde_json::Value::String(text) => Some(text.clone()),
        serde_json::Value::Object(map) => map
            .get("text")
            .or_else(|| map.get("candidate"))
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        _ => None,
    }
}

fn candidates_from_json_value(value: &serde_json::Value) -> Vec<String> {
    match value {
        serde_json::Value::Array(items) => {
            items.iter().filter_map(candidate_from_json_value).collect()
        }
        serde_json::Value::Object(map) => {
            if let Some(items) = map.get("candidates").and_then(serde_json::Value::as_array) {
                items.iter().filter_map(candidate_from_json_value).collect()
            } else {
                match map
                    .get("candidate")
                    .or_else(|| map.get("text"))
                    .and_then(serde_json::Value::as_str)
                {
                    Some(text) => vec![text.to_string()],
                    None => Vec::new(),
                }
            }
        }
        _ => Vec::new(),
    }
}

fn try_parse_json_candidates(raw: &str) -> Option<Vec<String>> {
    let trimmed = strip_markdown_fence(raw);
    if !(trimmed.starts_with('[') || trimmed.starts_with('{')) {
        return None;
    }
    let value: serde_json::Value = serde_json::from_str(trimmed).ok()?;
    Some(candidates_from_json_value(&value))
}

fn strip_wrapped_number(line: &str) -> Option<&str> {
    let open = line.chars().next()?;
    let close = match open {
        '(' => ')',
        '[' => ']',
        '（' => '）',
        '【' => '】',
        _ => return None,
    };
    let rest = &line[open.len_utf8()..];
    let mut digits = 0usize;
    for (index, ch) in rest.char_indices() {
        if ch.is_ascii_digit() {
            digits += 1;
        } else if ch == close && digits > 0 {
            return Some(&rest[index + ch.len_utf8()..]);
        } else {
            return None;
        }
    }
    None
}

fn strip_candidate_prefix(line: &str) -> &str {
    let mut current = line.trim();
    loop {
        let before = current;
        current = current.trim_start();
        for bullet in ["- ", "* ", "• ", "· "] {
            if let Some(rest) = current.strip_prefix(bullet) {
                current = rest.trim_start();
            }
        }
        if let Some(rest) = strip_wrapped_number(current) {
            current = rest.trim_start();
        }
        let digits = current.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0 {
            let rest = current[digits..].trim_start();
            if let Some(first) = rest.chars().next()
                && matches!(first, '.' | ')' | '、' | ':' | '：')
            {
                let after = &rest[first.len_utf8()..];
                let digit_follows = after.chars().next().is_some_and(|c| c.is_ascii_digit());
                let keep = match first {
                    '.' | '、' | ':' | '：' => digit_follows,
                    _ => false,
                };
                if !keep {
                    current = after.trim_start();
                }
            }
        }
        if current == before {
            break;
        }
    }
    current.trim()
}

fn strip_candidate_quotes(mut text: &str) -> &str {
    loop {
        let trimmed = text.trim();
        let mut next = trimmed;
        for (open, close) in [
            ("\"", "\""),
            ("“", "”"),
            ("'", "'"),
            ("‘", "’"),
            ("「", "」"),
            ("『", "』"),
        ] {
            if let Some(rest) = trimmed.strip_prefix(open)
                && let Some(value) = rest.strip_suffix(close)
            {
                next = value.trim();
                break;
            }
        }
        if next == trimmed {
            next = trimmed.trim_matches(|ch| {
                matches!(
                    ch,
                    '"' | '\'' | '“' | '”' | '‘' | '’' | '「' | '」' | '『' | '』'
                )
            });
        }
        if next == trimmed {
            return trimmed;
        }
        text = next;
    }
}

fn clean_candidate_text(raw: &str) -> String {
    let trimmed = strip_candidate_quotes(raw);
    let mut out = String::new();
    for ch in trimmed.chars().take(MAX_CANDIDATE_CHARS) {
        out.push(ch);
    }
    out.trim().to_string()
}

fn is_candidate_punctuation(ch: char) -> bool {
    ch.is_ascii_punctuation()
        || matches!(
            ch,
            '，' | '。'
                | '！'
                | '？'
                | '：'
                | '；'
                | '、'
                | '“'
                | '”'
                | '‘'
                | '’'
                | '（'
                | '）'
                | '【'
                | '】'
                | '《'
                | '》'
                | '「'
                | '」'
                | '『'
                | '』'
                | '…'
                | '—'
                | '·'
                | '～'
        )
}

fn candidate_dedupe_key(text: &str) -> String {
    let key: String = text
        .chars()
        .filter(|ch| !ch.is_whitespace() && !is_candidate_punctuation(*ch))
        .collect();
    if key.is_empty() {
        text.split_whitespace().collect()
    } else {
        key
    }
}

fn push_candidate(candidates: &mut Vec<String>, seen: &mut Vec<String>, raw: &str, limit: usize) {
    if candidates.len() >= limit {
        return;
    }
    let candidate = clean_candidate_text(raw);
    if candidate.is_empty() {
        return;
    }
    let key = candidate_dedupe_key(&candidate);
    if seen.iter().any(|existing| existing == &key) {
        return;
    }
    seen.push(key);
    candidates.push(candidate);
}

#[cfg(test)]
fn parse_pinyin_candidates(raw: &str, max_candidates: usize) -> Result<Vec<String>, LlmError> {
    parse_pinyin_candidates_with_cap(raw, max_candidates, MAX_AI_PINYIN_CANDIDATES)
}

fn parse_pinyin_candidates_with_cap(
    raw: &str,
    max_candidates: usize,
    max_allowed: usize,
) -> Result<Vec<String>, LlmError> {
    let limit = effective_candidate_limit_for(max_candidates, max_allowed);
    let mut candidates = Vec::new();
    let mut seen = Vec::new();
    if let Some(json_candidates) = try_parse_json_candidates(raw) {
        for item in json_candidates {
            push_candidate(&mut candidates, &mut seen, &item, limit);
        }
        if candidates.is_empty() {
            return Err(LlmError::Empty);
        }
        return Ok(candidates);
    }
    let fenced = strip_markdown_fence(raw);
    for line in fenced.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with("```") {
            continue;
        }
        let stripped = strip_candidate_prefix(trimmed);
        push_candidate(&mut candidates, &mut seen, stripped, limit);
        if candidates.len() >= limit {
            break;
        }
    }
    if candidates.is_empty() {
        return Err(LlmError::Empty);
    }
    Ok(candidates)
}

/// Builds pinyin conversion messages with optional surrounding context and an extra instruction
/// appended to the user prompt when non-empty.
///
/// # Errors
///
/// Returns [`LlmError::Config`] when `pinyin` is empty.
pub(crate) fn build_pinyin_messages_with_extra(
    pinyin: &str,
    context: Option<&str>,
    extra_instruction: Option<&str>,
) -> Result<Vec<ChatMessage>, LlmError> {
    if pinyin.trim().is_empty() {
        return Err(LlmError::Config("pinyin input is empty".to_string()));
    }
    let pinyin = pinyin.trim();
    let context = context.map(str::trim).filter(|value| !value.is_empty());
    let base = context.map_or_else(
        || pinyin.to_string(),
        |context| {
            format!(
                "Context (surrounding text for disambiguation; do not output \
                 it):\n{context}\n\nConvert only the pinyin input below into Chinese; keep \
                 non-pinyin parts verbatim. Output only the converted result.\nPinyin \
                 input:\n{pinyin}"
            )
        },
    );
    let user = match extra_instruction
        .map(str::trim)
        .filter(|value| !value.is_empty())
    {
        Some(extra) => format!("{base}\n\n{extra}"),
        None => base,
    };
    Ok(vec![
        ChatMessage::new("system", PINYIN_SYSTEM_PROMPT),
        ChatMessage::new("user", user),
    ])
}

fn build_task_messages(
    task: LlmTask,
    text: &str,
    instruction: &str,
) -> Result<Vec<ChatMessage>, LlmError> {
    build_task_messages_with_extra(task, text, instruction, None)
}

/// Builds task messages with an optional extra instruction appended after the task's effective
/// instruction (the default instruction, automatic translation direction, or explicit override).
///
/// # Errors
///
/// Returns [`LlmError::Config`] when the input text is empty.
pub(crate) fn build_task_messages_with_extra(
    task: LlmTask,
    text: &str,
    instruction: &str,
    extra_instruction: Option<&str>,
) -> Result<Vec<ChatMessage>, LlmError> {
    if text.trim().is_empty() {
        return Err(LlmError::Config("input text is empty".to_string()));
    }
    let instruction = instruction.trim();
    let extra = extra_instruction
        .map(str::trim)
        .filter(|value| !value.is_empty());
    let effective = match task {
        LlmTask::Rewrite => {
            if instruction.is_empty() {
                DEFAULT_REWRITE_INSTRUCTION
            } else {
                instruction
            }
        }
        LlmTask::Polish => DEFAULT_REWRITE_INSTRUCTION,
        LlmTask::Translate => {
            if instruction.is_empty() {
                match detect_translation_target(text) {
                    TranslationTarget::Chinese => DEFAULT_TRANSLATE_TO_CHINESE_INSTRUCTION,
                    TranslationTarget::English => DEFAULT_TRANSLATE_TO_ENGLISH_INSTRUCTION,
                }
            } else {
                instruction
            }
        }
        LlmTask::Summarize => {
            if instruction.is_empty() {
                DEFAULT_SUMMARIZE_INSTRUCTION
            } else {
                instruction
            }
        }
    };
    let effective: Cow<'_, str> = match extra {
        Some(extra) => Cow::Owned(format!("{effective}\n\n{extra}")),
        None => Cow::Borrowed(effective),
    };
    let messages = match task {
        LlmTask::Rewrite | LlmTask::Polish => vec![
            ChatMessage::new("system", REWRITE_SYSTEM_PROMPT),
            ChatMessage::new("user", rewrite_user_prompt(text, effective.as_ref())),
        ],
        LlmTask::Translate => vec![
            ChatMessage::new("system", TRANSLATE_SYSTEM_PROMPT),
            ChatMessage::new("user", task_user_prompt(text, effective.as_ref())),
        ],
        LlmTask::Summarize => vec![
            ChatMessage::new("system", SUMMARIZE_SYSTEM_PROMPT),
            ChatMessage::new("user", task_user_prompt(text, effective.as_ref())),
        ],
    };
    Ok(messages)
}

fn rewrite_user_prompt(selected_text: &str, instruction: &str) -> String {
    format!(
        "Instruction: {}\n\nSelected text:\n{}",
        instruction.trim(),
        selected_text.trim()
    )
}

fn task_user_prompt(text: &str, instruction: &str) -> String {
    format!(
        "Instruction: {}\n\nText:\n{}",
        instruction.trim(),
        text.trim()
    )
}

fn extract_api_error_message(body: &str) -> String {
    if let Ok(value) = serde_json::from_str::<serde_json::Value>(body)
        && let Some(message) = value
            .pointer("/error/message")
            .and_then(serde_json::Value::as_str)
            .or_else(|| value.get("error").and_then(serde_json::Value::as_str))
    {
        return message.trim().to_string();
    }
    let trimmed = body.trim();
    if trimmed.is_empty() {
        "empty error response".to_string()
    } else {
        trimmed.chars().take(300).collect()
    }
}

/// Removes surrounding whitespace, one layer of matching quotes, and a wrapping Markdown fence.
fn sanitize_output(raw: &str) -> String {
    let mut text = raw.trim();
    if text.starts_with("```")
        && let Some(first_newline) = text.find('\n')
    {
        let after = &text[first_newline + 1..];
        if let Some(end) = after.rfind("```") {
            text = after[..end].trim();
        }
    }
    for (open, close) in [("\"", "\""), ("“", "”"), ("'", "'")] {
        if let Some(rest) = text.strip_prefix(open)
            && let Some(inner) = rest.strip_suffix(close)
        {
            text = inner.trim();
        }
    }
    text.trim().to_string()
}

#[cfg(test)]
mod tests {
    use std::{
        io::{Read, Write},
        net::TcpListener,
        thread::{self, JoinHandle},
    };

    use super::*;

    fn mock_server(status: u16, body: &'static str) -> (String, JoinHandle<String>) {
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

    fn read_http_request(stream: &mut std::net::TcpStream) -> String {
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

    fn mock_sse_server(body: &'static str) -> (String, JoinHandle<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind mock server");
        let addr = listener.local_addr().expect("mock addr");
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept");
            let request = read_http_request(&mut stream);
            let mut framed = String::new();
            let chars: Vec<char> = body.chars().collect();
            for piece in chars.chunks(9) {
                let chunk: String = piece.iter().collect();
                framed.push_str(&format!("{:x}\r\n{chunk}\r\n", chunk.len()));
            }
            framed.push_str("0\r\n\r\n");
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: \
                 chunked\r\nConnection: close\r\n\r\n{framed}"
            );
            let _ = stream.write_all(response.as_bytes());
            let _ = stream.flush();
            request
        });
        (format!("http://{addr}/v1"), handle)
    }

    fn test_config(base_url: &str) -> LlmConfig {
        LlmConfig {
            enabled: true,
            base_url: base_url.to_string(),
            api_key: "sk-test-key".to_string(),
            keychain_account: String::new(),
            model: "test-model".to_string(),
            temperature: 0.3,
            max_tokens: 128,
            timeout_ms: 5_000,
            streaming: true,
            action_hotkey: "option_return".to_string(),
            auto_pinyin: true,
            auto_pinyin_delay_ms: 300,
            auto_pinyin_min_chars: 6,
        }
    }

    #[test]
    fn config_round_trip_and_defaults() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        fs::write(
            &path,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \"sk-x\"\n",
        )
        .expect("write");
        let cfg = LlmConfig::load(&path).expect("load");
        assert!(cfg.enabled);
        assert_eq!(cfg.model, DEFAULT_MODEL);
        assert_eq!(cfg.max_tokens, 512);
        assert_eq!(cfg.keychain_account, "");
        assert!(cfg.streaming);
        assert_eq!(cfg.action_hotkey, "option_return");
        assert!(cfg.auto_pinyin);
        assert_eq!(cfg.auto_pinyin_delay_ms, 300);
        assert_eq!(cfg.auto_pinyin_min_chars, 6);

        let out = dir.path().join("sub/out.toml");
        cfg.save(&out).expect("save");
        let loaded = LlmConfig::load(&out).expect("reload");
        assert_eq!(loaded, cfg);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&out).expect("metadata").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
    }

    #[test]
    fn config_new_fields_validate_and_errors_never_leak_key() {
        let cfg = LlmConfig::default();
        assert_eq!(cfg.action_hotkey, "option_return");
        assert!(cfg.streaming);
        assert!(cfg.auto_pinyin);
        assert_eq!(cfg.auto_pinyin_delay_ms, 300);
        assert_eq!(cfg.auto_pinyin_min_chars, 6);

        let mut valid = LlmConfig {
            api_key: "sk-super-secret".to_string(),
            ..LlmConfig::default()
        };
        for hotkey in ["option_return", "control_return", "option_space", "none"] {
            valid.action_hotkey = hotkey.to_string();
            valid.validate().expect("valid hotkey");
        }
        valid.action_hotkey = "option_space".to_string();
        valid.auto_pinyin_delay_ms = 100;
        valid.auto_pinyin_min_chars = 2;
        valid.validate().expect("lower bounds");
        valid.auto_pinyin_delay_ms = 3000;
        valid.auto_pinyin_min_chars = 20;
        valid.validate().expect("upper bounds");

        let cases: [(&str, LlmConfig); 6] = [
            (
                "action_hotkey",
                LlmConfig {
                    action_hotkey: "command_return".to_string(),
                    ..valid.clone()
                },
            ),
            (
                "auto_pinyin_delay_ms",
                LlmConfig {
                    auto_pinyin_delay_ms: 99,
                    ..valid.clone()
                },
            ),
            (
                "auto_pinyin_delay_ms",
                LlmConfig {
                    auto_pinyin_delay_ms: 3001,
                    ..valid.clone()
                },
            ),
            (
                "auto_pinyin_min_chars",
                LlmConfig {
                    auto_pinyin_min_chars: 1,
                    ..valid.clone()
                },
            ),
            (
                "auto_pinyin_min_chars",
                LlmConfig {
                    auto_pinyin_min_chars: 21,
                    ..valid.clone()
                },
            ),
            (
                "api_key",
                LlmConfig {
                    api_key: "   ".to_string(),
                    ..valid.clone()
                },
            ),
        ];
        for (field, candidate) in cases {
            let message = candidate.validate().expect_err(field).to_string();
            assert!(message.contains(field), "{message}");
            assert!(!message.contains("sk-super-secret"), "{message}");
        }

        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        let custom = LlmConfig {
            enabled: true,
            streaming: false,
            action_hotkey: "control_return".to_string(),
            auto_pinyin: false,
            auto_pinyin_delay_ms: 750,
            auto_pinyin_min_chars: 9,
            ..valid
        };
        custom.save(&path).expect("save");
        let raw = fs::read_to_string(&path).expect("read saved");
        assert!(raw.contains("streaming = false"));
        assert!(raw.contains("action_hotkey = \"control_return\""));
        assert!(raw.contains("auto_pinyin = false"));
        assert!(raw.contains("auto_pinyin_delay_ms = 750"));
        assert!(raw.contains("auto_pinyin_min_chars = 9"));
        let loaded = LlmConfig::load(&path).expect("reload");
        assert_eq!(loaded, custom);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).expect("metadata").permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
    }

    #[test]
    fn missing_api_key_is_clear_validation_error() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        fs::write(&path, "base_url = \"http://127.0.0.1:8117/v1\"\n").expect("write");
        let err = LlmConfig::load(&path).expect_err("empty key");
        assert!(err.to_string().contains("api_key"));
    }

    #[test]
    fn keychain_account_round_trips_through_toml_and_json_with_defaults() {
        assert_eq!(LlmConfig::default().keychain_account, "");
        let cfg = LlmConfig {
            enabled: true,
            api_key: "sk-inline".to_string(),
            keychain_account: "profile-uuid".to_string(),
            ..LlmConfig::default()
        };
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        cfg.save(&path).expect("save");
        let raw = fs::read_to_string(&path).expect("read");
        assert!(raw.contains("keychain_account = \"profile-uuid\""));
        let parsed: LlmConfig = toml::from_str(&raw).expect("toml parse");
        assert_eq!(parsed, cfg);
        let json = serde_json::to_string(&cfg).expect("json");
        assert!(json.contains("\"keychain_account\":\"profile-uuid\""));
        let parsed_json: LlmConfig = serde_json::from_str(&json).expect("json parse");
        assert_eq!(parsed_json, cfg);
        let default_json: LlmConfig = serde_json::from_str("{}").expect("json defaults");
        assert_eq!(default_json.keychain_account, "");
    }

    #[test]
    fn load_resolves_keychain_account_through_injected_lookup() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        fs::write(
            &path,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"\"\nkeychain_account = \" profile-uuid \"\n",
        )
        .expect("write");
        let mut seen = String::new();
        let cfg = LlmConfig::load_with_lookup(&path, |account| {
            seen = account.to_string();
            Some("  sk-keychain-secret\n".to_string())
        })
        .expect("resolved load");
        assert_eq!(seen, "profile-uuid");
        assert_eq!(cfg.api_key, "sk-keychain-secret");
        assert_eq!(cfg.keychain_account, " profile-uuid ");

        let err = LlmConfig::load_with_lookup(&path, |_| None).expect_err("missing keychain key");
        let message = err.to_string();
        assert!(message.contains("api_key"));
        assert!(message.contains("macOS Keychain"));
        assert!(message.contains(KEYCHAIN_SERVICE));
        assert!(message.contains("profile-uuid"));
        let err =
            LlmConfig::load_with_lookup(&path, |_| Some("   ".to_string())).expect_err("blank key");
        let message = err.to_string();
        assert!(message.contains("api_key"));
        assert!(message.contains("macOS Keychain"));
    }

    #[test]
    fn inline_api_key_wins_and_missing_account_keeps_original_error() {
        let dir = tempfile::tempdir().expect("tempdir");
        let inline_path = dir.path().join("inline.toml");
        fs::write(
            &inline_path,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-inline\"\nkeychain_account = \"profile-uuid\"\n",
        )
        .expect("write");
        let cfg = LlmConfig::load_with_lookup(&inline_path, |_| Some("sk-wrong".to_string()))
            .expect("inline load");
        assert_eq!(cfg.api_key, "sk-inline");

        let empty_path = dir.path().join("empty.toml");
        fs::write(
            &empty_path,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\n",
        )
        .expect("write");
        let err = LlmConfig::load_with_lookup(&empty_path, |_| Some("sk-ignored".to_string()))
            .expect_err("empty key without account");
        assert!(err.to_string().contains("api_key"));
    }

    #[test]
    fn load_with_runtime_api_key_overrides_inline_and_falls_back() {
        let dir = tempfile::tempdir().expect("tempdir");
        let inline_path = dir.path().join("inline.toml");
        fs::write(
            &inline_path,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"sk-inline\"\nkeychain_account = \"profile-uuid\"\n",
        )
        .expect("write");
        let cfg = LlmConfig::load_with_runtime_api_key_and_lookup(
            &inline_path,
            Some("  sk-runtime\n"),
            |_| panic!("runtime override must skip lookup"),
        )
        .expect("runtime override");
        assert_eq!(cfg.api_key, "sk-runtime");
        let cfg = LlmConfig::load_with_runtime_api_key_and_lookup(&inline_path, None, |_| {
            panic!("inline key must skip lookup")
        })
        .expect("inline fallback");
        assert_eq!(cfg.api_key, "sk-inline");
        let cfg =
            LlmConfig::load_with_runtime_api_key_and_lookup(&inline_path, Some("   "), |_| {
                Some("sk-wrong".to_string())
            })
            .expect("blank runtime falls back to inline");
        assert_eq!(cfg.api_key, "sk-inline");

        let keychain_path = dir.path().join("keychain.toml");
        fs::write(
            &keychain_path,
            "enabled = true\nbase_url = \"http://127.0.0.1:8117/v1\"\napi_key = \
             \"\"\nkeychain_account = \"profile-uuid\"\n",
        )
        .expect("write");
        let cfg = LlmConfig::load_with_runtime_api_key_and_lookup(
            &keychain_path,
            Some("sk-runtime"),
            |_| panic!("runtime override must skip keychain lookup"),
        )
        .expect("runtime override without inline key");
        assert_eq!(cfg.api_key, "sk-runtime");
        let cfg =
            LlmConfig::load_with_runtime_api_key_and_lookup(&keychain_path, None, |account| {
                assert_eq!(account, "profile-uuid");
                Some("sk-keychain".to_string())
            })
            .expect("keychain fallback");
        assert_eq!(cfg.api_key, "sk-keychain");
        let cfg =
            LlmConfig::load_with_runtime_api_key_and_lookup(&keychain_path, Some(""), |account| {
                assert_eq!(account, "profile-uuid");
                Some("sk-keychain".to_string())
            })
            .expect("empty runtime falls back to keychain");
        assert_eq!(cfg.api_key, "sk-keychain");
    }

    #[test]
    fn security_stdout_parsing_trims_and_handles_empty_or_failure() {
        assert_eq!(
            parse_security_output(true, b"  sk-secret\n"),
            Some("sk-secret".to_string())
        );
        assert_eq!(parse_security_output(true, b" \n\t "), None);
        assert_eq!(parse_security_output(true, b""), None);
        assert_eq!(parse_security_output(false, b"sk-secret\n"), None);
        assert_eq!(lookup_keychain_secret(""), None);
        assert_eq!(lookup_keychain_secret("   "), None);
    }

    #[cfg(unix)]
    #[test]
    fn command_output_with_timeout_handles_success_and_timeout() {
        let normal = command_output_with_timeout(
            "/bin/sh",
            &["-c", "printf '  sk-command\\n'"],
            Duration::from_secs(1),
            Duration::from_millis(10),
        )
        .expect("normal command output");
        assert!(normal.0);
        assert_eq!(
            parse_security_output(normal.0, &normal.1),
            Some("sk-command".to_string())
        );

        let failed = command_output_with_timeout(
            "/bin/sh",
            &["-c", "printf 'sk-failed\\n'; exit 7"],
            Duration::from_secs(1),
            Duration::from_millis(10),
        )
        .expect("failing command still exits");
        assert!(!failed.0);
        assert_eq!(parse_security_output(failed.0, &failed.1), None);

        let started = Instant::now();
        let timed_out = command_output_with_timeout(
            "/bin/sh",
            &["-c", "exec sleep 5"],
            Duration::from_millis(120),
            Duration::from_millis(10),
        );
        assert!(timed_out.is_none());
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn polish_sends_openai_request_and_sanitizes_quotes() {
        let (base_url, handle) = mock_server(
            200,
            r#"{"choices":[{"message":{"role":"assistant","content":"\"润色后的文本\""}}]}"#,
        );
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let output = client.polish("原文").expect("polish");
        assert_eq!(output, "润色后的文本");
        let request = handle.join().expect("join");
        assert!(request.starts_with("POST /v1/chat/completions HTTP/1.1"));
        assert!(
            request
                .to_ascii_lowercase()
                .contains("authorization: bearer sk-test-key")
        );
        assert!(request.contains("\"model\":\"test-model\""));
        assert!(request.contains("\"stream\":false"));
        assert!(request.contains("润色"));
    }

    #[test]
    fn rewrite_includes_history_and_preserves_order() {
        let (base_url, handle) =
            mock_server(200, r#"{"choices":[{"message":{"content":"第二版结果"}}]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let history = vec![RewriteTurn {
            instruction: "更正式".to_string(),
            response: "第一版结果".to_string(),
        }];
        let output = client
            .rewrite("原文", "再简洁一点", &history)
            .expect("rewrite");
        assert_eq!(output, "第二版结果");
        let request = handle.join().expect("join");
        let compact = request.replace("\r\n", " ");
        assert!(compact.contains("第一版结果"));
        assert!(compact.contains("再简洁一点"));
    }

    #[test]
    fn http_error_surfaces_api_message() {
        let (base_url, handle) = mock_server(401, r#"{"error":{"message":"bad key"}}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let err = client.polish("原文").expect_err("401");
        assert!(matches!(err, LlmError::Api(_)));
        assert!(err.to_string().contains("HTTP 401: bad key"));
        let _ = handle.join().expect("join");
    }

    #[test]
    fn malformed_or_empty_response_is_error() {
        let (base_url, handle) = mock_server(200, r#"{"choices":[]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let err = client.polish("原文").expect_err("empty");
        assert!(matches!(err, LlmError::Parse(_)));
        let _ = handle.join().expect("join");
    }

    #[test]
    fn convert_pinyin_uses_dedicated_prompt() {
        let (base_url, handle) =
            mock_server(200, r#"{"choices":[{"message":{"content":"你好世界"}}]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        assert_eq!(
            client.convert_pinyin("nihaoshijie").expect("convert"),
            "你好世界"
        );
        let request = handle.join().expect("join");
        assert!(request.contains("Convert toneless Hanyu Pinyin"));
        assert!(request.contains("nihaoshijie"));
    }

    #[test]
    fn convert_pinyin_context_includes_optional_context_and_instructions() {
        let no_context = build_pinyin_messages("ni hao", None).expect("messages without context");
        assert_eq!(no_context[0].content, PINYIN_SYSTEM_PROMPT);
        assert_eq!(no_context[1].content, "ni hao");
        let blank_context =
            build_pinyin_messages("ni hao", Some("   ")).expect("messages blank context");
        assert_eq!(blank_context[1].content, "ni hao");

        let (base_url, handle) =
            mock_server(200, r#"{"choices":[{"message":{"content":"明天见"}}]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let output = client
            .convert_pinyin_context("ming tian jian", "今天天气不错，")
            .expect("convert with context");
        assert_eq!(output, "明天见");
        let request = handle.join().expect("join");
        assert!(request.contains("Convert toneless Hanyu Pinyin"));
        assert!(request.contains("今天天气不错"));
        assert!(request.contains("ming tian jian"));
        assert!(request.contains("Convert only the pinyin input"));
        assert!(request.contains("Output only the converted result"));

        let (base_url, handle) =
            mock_server(200, r#"{"choices":[{"message":{"content":"再见"}}]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let output = client
            .convert_pinyin_with_context("zai jian", Some("前文"))
            .expect("convert with context");
        assert_eq!(output, "再见");
        let request = handle.join().expect("join");
        assert!(request.contains("前文"));
        assert!(request.contains("zai jian"));
    }

    #[test]
    fn convert_pinyin_stream_emits_deltas_and_supports_context() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"明\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"天\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, handle) = mock_sse_server(BODY);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let mut deltas = Vec::new();
        let output = client
            .convert_pinyin_stream("ming tian", Some("我们今天"), |delta| {
                deltas.push(delta.to_string());
                true
            })
            .expect("stream");
        assert_eq!(deltas, vec!["明".to_string(), "天".to_string()]);
        assert_eq!(output, "明天");
        let request = handle.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("Convert toneless Hanyu Pinyin"));
        assert!(request.contains("我们今天"));
        assert!(request.contains("ming tian"));
        assert!(request.contains("Convert only the pinyin input"));

        let (base_url, handle) = mock_sse_server(BODY);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let mut count = 0;
        let output = client
            .convert_pinyin_stream_with_context("ming tian", "", |_| {
                count += 1;
                false
            })
            .expect("stream stop early");
        assert_eq!(count, 1);
        assert_eq!(output, "明");
        let request = handle.join().expect("join");
        assert!(request.contains("ming tian"));
        assert!(!request.contains("surrounding text for disambiguation"));
    }

    #[test]
    fn task_prompts_cover_translate_direction_override_and_summarize() {
        let zh_target = build_task_messages(LlmTask::Translate, "Hello world", "").expect("prompt");
        assert_eq!(zh_target[0].content, TRANSLATE_SYSTEM_PROMPT);
        assert!(zh_target[1].content.contains("Simplified Chinese"));
        assert!(zh_target[1].content.contains("Hello world"));
        let en_target = build_task_messages(LlmTask::Translate, "你好，世界", "").expect("prompt");
        assert!(en_target[1].content.contains("idiomatic English"));
        assert!(!en_target[1].content.contains("Simplified Chinese"));
        let custom = build_task_messages(LlmTask::Translate, "你好", "翻译成日语").expect("prompt");
        assert!(custom[0].content == TRANSLATE_SYSTEM_PROMPT);
        assert!(custom[1].content.contains("翻译成日语"));
        assert!(!custom[1].content.contains("idiomatic English"));

        let summarize = build_task_messages(LlmTask::Summarize, "很长的原文", "").expect("prompt");
        assert_eq!(summarize[0].content, SUMMARIZE_SYSTEM_PROMPT);
        assert!(summarize[1].content.contains("concisely"));
        assert!(summarize[1].content.contains("很长的原文"));
        let summarize_custom =
            build_task_messages(LlmTask::Summarize, "原文", "只保留三条要点").expect("prompt");
        assert!(summarize_custom[1].content.contains("只保留三条要点"));
        assert!(
            !summarize_custom[1]
                .content
                .contains(DEFAULT_SUMMARIZE_INSTRUCTION)
        );

        let polish = build_task_messages(LlmTask::Polish, "原文", "ignored").expect("prompt");
        assert_eq!(polish[0].content, REWRITE_SYSTEM_PROMPT);
        assert!(polish[1].content.contains(DEFAULT_REWRITE_INSTRUCTION));
        let rewrite = build_task_messages(LlmTask::Rewrite, "原文", "更正式").expect("prompt");
        assert!(rewrite[1].content.contains("更正式"));
        assert!(build_task_messages(LlmTask::Polish, "   ", "").is_err());

        assert_eq!(
            detect_translation_target("Hello 123"),
            TranslationTarget::Chinese
        );
        assert_eq!(
            detect_translation_target("你好 123"),
            TranslationTarget::English
        );
        assert_eq!(
            detect_translation_target("こんにちは"),
            TranslationTarget::English
        );
        assert_eq!(detect_translation_target(""), TranslationTarget::Chinese);
        assert_eq!(
            LlmTask::parse("Translate").expect("parse"),
            LlmTask::Translate
        );
        assert_eq!(
            LlmTask::parse("summarize").expect("parse").as_str(),
            "summarize"
        );
        assert!(LlmTask::parse("unknown").is_err());
    }

    #[test]
    fn extra_instruction_appends_without_replacing_defaults_or_context() {
        let extra = "Keep numbers and avoid slang.";

        let polish = build_task_messages_with_extra(LlmTask::Polish, "原文", "", Some(extra))
            .expect("polish extra");
        assert_eq!(polish[0].content, REWRITE_SYSTEM_PROMPT);
        assert!(polish[1].content.contains(DEFAULT_REWRITE_INSTRUCTION));
        assert!(polish[1].content.contains(extra));
        assert!(
            polish[1]
                .content
                .find(DEFAULT_REWRITE_INSTRUCTION)
                .is_some_and(|base| polish[1].content.find(extra).is_some_and(|e| base < e))
        );

        let translate_zh =
            build_task_messages_with_extra(LlmTask::Translate, "Hello world", "", Some(extra))
                .expect("translate zh extra");
        assert_eq!(translate_zh[0].content, TRANSLATE_SYSTEM_PROMPT);
        assert!(translate_zh[1].content.contains("Simplified Chinese"));
        assert!(translate_zh[1].content.contains(extra));
        let translate_en =
            build_task_messages_with_extra(LlmTask::Translate, "你好，世界", "", Some(extra))
                .expect("translate en extra");
        assert!(translate_en[1].content.contains("idiomatic English"));
        assert!(translate_en[1].content.contains(extra));

        let custom =
            build_task_messages_with_extra(LlmTask::Rewrite, "原文", "更正式", Some(extra))
                .expect("custom plus extra");
        assert!(custom[1].content.contains("更正式"));
        assert!(custom[1].content.contains(extra));

        let summarize =
            build_task_messages_with_extra(LlmTask::Summarize, "很长的原文", "", Some(extra))
                .expect("summarize extra");
        assert_eq!(summarize[0].content, SUMMARIZE_SYSTEM_PROMPT);
        assert!(summarize[1].content.contains(DEFAULT_SUMMARIZE_INSTRUCTION));
        assert!(summarize[1].content.contains(extra));

        let legacy = build_task_messages(LlmTask::Polish, "原文", "ignored").expect("legacy");
        let none = build_task_messages_with_extra(LlmTask::Polish, "原文", "ignored", None)
            .expect("none extra");
        let blank = build_task_messages_with_extra(LlmTask::Polish, "原文", "ignored", Some("  "))
            .expect("blank extra");
        assert_eq!(none[0].content, legacy[0].content);
        assert_eq!(none[1].content, legacy[1].content);
        assert_eq!(blank[1].content, legacy[1].content);

        let pinyin_extra =
            build_pinyin_messages_with_extra("ming tian jian", Some("今天天气不错"), Some(extra))
                .expect("pinyin extra");
        assert_eq!(pinyin_extra[0].content, PINYIN_SYSTEM_PROMPT);
        assert!(pinyin_extra[1].content.contains("今天天气不错"));
        assert!(pinyin_extra[1].content.contains("ming tian jian"));
        assert!(
            pinyin_extra[1]
                .content
                .contains("Output only the converted result")
        );
        assert!(pinyin_extra[1].content.contains(extra));

        let pinyin_no_context =
            build_pinyin_messages_with_extra("ming tian", None, Some(extra)).expect("no context");
        assert_eq!(
            pinyin_no_context[1].content,
            format!("ming tian\n\n{extra}")
        );
        let pinyin_legacy = build_pinyin_messages("ming tian", Some("今天")).expect("legacy");
        let pinyin_none =
            build_pinyin_messages_with_extra("ming tian", Some("今天"), None).expect("none");
        assert_eq!(pinyin_none[0].content, pinyin_legacy[0].content);
        assert_eq!(pinyin_none[1].content, pinyin_legacy[1].content);
    }

    #[test]
    fn translate_and_summarize_use_expected_prompts_over_http() {
        let (base_url, handle) =
            mock_server(200, r#"{"choices":[{"message":{"content":"你好世界"}}]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        assert_eq!(
            client.translate("Hello world", None).expect("translate"),
            "你好世界"
        );
        let request = handle.join().expect("join");
        assert!(request.contains("Simplified Chinese"));
        assert!(!request.contains("idiomatic English"));
        assert!(request.contains("Hello world"));

        let (base_url, handle) =
            mock_server(200, r#"{"choices":[{"message":{"content":"精简摘要"}}]}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        assert_eq!(
            client
                .summarize("一段很长的文字", Some("只保留三点"))
                .expect("summarize"),
            "精简摘要"
        );
        let request = handle.join().expect("join");
        assert!(request.contains("summarization assistant"));
        assert!(request.contains("只保留三点"));
        assert!(request.contains("一段很长的文字"));
    }

    #[test]
    fn output_cleaning_strips_fences_quotes_and_whitespace() {
        assert_eq!(sanitize_output("  \"hello\"  "), "hello");
        assert_eq!(sanitize_output("```markdown\n结果\n```"), "结果");
        assert_eq!(sanitize_output("```text\n\"quoted\"\n```"), "quoted");
        assert_eq!(sanitize_output("“中文”"), "中文");
        assert_eq!(sanitize_output("'single'"), "single");
        assert_eq!(sanitize_output("  plain text  "), "plain text");
        assert_eq!(sanitize_output("\"unmatched"), "\"unmatched");
        assert_eq!(sanitize_output("   "), "");
    }

    #[test]
    fn sse_streaming_emits_content_ignores_reasoning_and_stops_on_done() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"thinking\"\
                            }}]}\n\ndata:{\"choices\":[{\"delta\":{\"content\":\"你\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"好\",\"reasoning_content\":\"\
                            more\"}}]}\n\ndata: [DONE]\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"不该出现\"}}]}\n\n";
        let (base_url, handle) = mock_sse_server(BODY);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let mut deltas = Vec::new();
        let output = client
            .run_task_stream(LlmTask::Translate, "Hello world", None, |delta| {
                deltas.push(delta.to_string());
                true
            })
            .expect("stream");
        assert_eq!(deltas, vec!["你".to_string(), "好".to_string()]);
        assert_eq!(output, "你好");
        let request = handle.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("Simplified Chinese"));
        assert!(request.contains("Hello world"));
    }

    #[test]
    fn sse_streaming_can_stop_early_and_reports_http_errors() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"一\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"二\"}}]}\n\ndata: \
                            {\"choices\":[{\"delta\":{\"content\":\"三\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, handle) = mock_sse_server(BODY);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let mut count = 0;
        let output = client
            .run_task_stream(LlmTask::Summarize, "原文", None, |_delta| {
                count += 1;
                false
            })
            .expect("stream");
        assert_eq!(count, 1);
        assert_eq!(output, "一");
        let request = handle.join().expect("join");
        assert!(request.contains("\"stream\":true"));

        let (base_url, handle) = mock_server(500, r#"{"error":{"message":"overloaded"}}"#);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let err = client
            .run_task_stream(LlmTask::Summarize, "原文", None, |_| true)
            .expect_err("500");
        assert!(matches!(err, LlmError::Api(_)));
        assert!(err.to_string().contains("overloaded"));
        let _ = handle.join().expect("join");
    }

    #[test]
    fn sse_streaming_rejects_malformed_or_empty_streams() {
        let (base_url, handle) = mock_sse_server("data: not-json\n\n");
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let err = client
            .run_task_stream(LlmTask::Summarize, "原文", None, |_| true)
            .expect_err("bad chunk");
        assert!(matches!(err, LlmError::Parse(_)));
        let _ = handle.join().expect("join");

        let (base_url, handle) = mock_sse_server("data: [DONE]\n\n");
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let err = client
            .run_task_stream(LlmTask::Summarize, "原文", None, |_| true)
            .expect_err("empty");
        assert!(matches!(err, LlmError::Empty));
        let _ = handle.join().expect("join");
    }

    #[test]
    fn sse_streaming_falls_back_to_plain_json_response() {
        let (base_url, handle) = mock_server(
            200,
            r#"{"choices":[{"message":{"role":"assistant","content":"\"纯JSON结果\""}}]}"#,
        );
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let mut deltas = Vec::new();
        let output = client
            .run_task_stream(LlmTask::Polish, "原文", None, |delta| {
                deltas.push(delta.to_string());
                true
            })
            .expect("plain json fallback");
        assert!(deltas.is_empty());
        assert_eq!(output, "纯JSON结果");
        let request = handle.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("润色"));
    }

    #[test]
    fn pinyin_candidates_prompt_includes_evidence_context_and_limits() {
        let meta = r#"{"raw":"ul'p","scheme":"xiaohe","pinyin":"shuang'p","tokens":[]}"#;
        let messages = build_pinyin_candidates_messages(
            "shuang p",
            Some("上下文"),
            Some(meta),
            0,
            Some("额外约束"),
        )
        .expect("messages");
        assert_eq!(messages[0].content, PINYIN_CANDIDATES_SYSTEM_PROMPT);
        let user = &messages[1].content;
        assert!(user.contains("Max candidates: 3"));
        assert!(user.contains("shuang p"));
        assert!(user.contains("上下文"));
        assert!(user.contains(meta));
        assert!(user.contains("额外约束"));
        assert!(PINYIN_CANDIDATES_SYSTEM_PROMPT.contains("Preserve English"));
        assert!(PINYIN_CANDIDATES_SYSTEM_PROMPT.contains("Shuangpin"));
        assert!(PINYIN_CANDIDATES_SYSTEM_PROMPT.contains("metadata JSON"));
        assert!(PINYIN_CANDIDATES_SYSTEM_PROMPT.contains("TypoCorrected"));

        let capped = build_pinyin_candidates_messages("nihao", None, Some("{broken"), 9, None)
            .expect("capped");
        assert!(capped[1].content.contains("Max candidates: 3"));
        assert!(!capped[1].content.contains("{broken"));
        assert!(build_pinyin_candidates_messages("   ", None, None, 3, None).is_err());
    }

    #[test]
    fn pinyin_recall_prompt_requires_short_word_candidates_and_fuzzy_rules() {
        let meta = r#"{"raw":"fan'chuang","scheme":"full","pinyin":"fan'chuang"}"#;
        let messages = build_pinyin_recall_messages(
            "fan'chuang",
            Some("上下文"),
            Some(meta),
            9,
            Some("额外约束"),
        )
        .expect("recall messages");
        assert_eq!(messages[0].content, PINYIN_RECALL_SYSTEM_PROMPT);
        let user = &messages[1].content;
        assert!(user.contains("Max candidates: 5"));
        assert!(user.contains("fan'chuang"));
        assert!(user.contains("上下文"));
        assert!(user.contains(meta));
        assert!(user.contains("额外约束"));
        for needle in [
            "short Chinese word",
            "full-sentence",
            "uan/uang",
            "Preserve English",
            "Shuangpin",
            "adjacent-key",
        ] {
            assert!(
                PINYIN_RECALL_SYSTEM_PROMPT.contains(needle),
                "missing {needle}"
            );
        }
        assert!(build_pinyin_recall_messages("   ", None, None, 3, None).is_err());
    }

    #[test]
    fn pinyin_candidates_parser_is_lenient_dedupes_and_caps() {
        assert_eq!(
            parse_pinyin_candidates("1. 你好\n2) 你号\n3、你好世界", 3).expect("numbered lines"),
            vec!["你好", "你号", "你好世界"]
        );
        assert_eq!(
            parse_pinyin_candidates("```json\n[\"你好\", \"你号\", \"\"]\n```", 3)
                .expect("json array"),
            vec!["你好", "你号"]
        );
        assert_eq!(
            parse_pinyin_candidates("{\"candidates\":[\"你好\",\"你号\"]}", 3)
                .expect("json object"),
            vec!["你好", "你号"]
        );
        assert_eq!(
            parse_pinyin_candidates("{\"candidates\":[\"a\"]}", 3).expect("single object"),
            vec!["a"]
        );
        assert_eq!(
            parse_pinyin_candidates("[\"a\",\"b\"]", 3).expect("bare array"),
            vec!["a", "b"]
        );
        assert!(matches!(
            parse_pinyin_candidates("[]", 3).expect_err("empty json array"),
            LlmError::Empty
        ));
        assert!(matches!(
            parse_pinyin_candidates("{\"candidates\":[]}", 3).expect_err("empty json object"),
            LlmError::Empty
        ));
        assert_eq!(
            parse_pinyin_candidates("12:30开会\n1:1\n3、4个人", 3).expect("time ratio list"),
            vec!["12:30开会", "1:1", "3、4个人"]
        );
        assert_eq!(
            parse_pinyin_candidates("1：你好\n2、世界", 3).expect("fullwidth numbering"),
            vec!["你好", "世界"]
        );
        assert_eq!(
            parse_pinyin_candidates("```\n- \"你好\"\n* “你号”\n```", 3).expect("fenced lines"),
            vec!["你好", "你号"]
        );
        assert_eq!(
            parse_pinyin_candidates("\"你好\"\n\"你号\"", 3).expect("quoted lines"),
            vec!["你好", "你号"]
        );
        assert_eq!(
            parse_pinyin_candidates("1. 你好！\n2. 你好\n3. 你 好。\n4. 你号", 3)
                .expect("dedupe punctuation/space"),
            vec!["你好！", "你号"]
        );
        assert_eq!(
            parse_pinyin_candidates("a\nb\nc\nd", 2).expect("cap").len(),
            2
        );
        assert_eq!(
            parse_pinyin_candidates("a\nb\nc\nd", 0)
                .expect("default cap")
                .len(),
            3
        );
        let long = "你".repeat(600);
        let parsed = parse_pinyin_candidates(&long, 3).expect("truncate");
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].chars().count(), MAX_CANDIDATE_CHARS);
        assert!(matches!(
            parse_pinyin_candidates("  \n\n", 3).expect_err("empty"),
            LlmError::Empty
        ));
    }

    #[test]
    fn pinyin_candidates_streaming_and_non_sse_fallback() {
        const BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"1. 你好\\n2. \
                            你号\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, handle) = mock_sse_server(BODY);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let meta = r#"{"raw":"nihao","scheme":"full","likely_english":false}"#;
        let mut deltas = Vec::new();
        let candidates = client
            .convert_pinyin_candidates_stream_with_cancel(
                "nihao",
                Some("上下文"),
                Some(meta),
                0,
                Some("额外约束"),
                |delta| {
                    deltas.push(delta.to_string());
                    true
                },
                || false,
            )
            .expect("candidates");
        assert_eq!(candidates, vec!["你好".to_string(), "你号".to_string()]);
        assert!(!deltas.is_empty());
        let request = handle.join().expect("join");
        assert!(request.contains("\"stream\":true"));
        assert!(request.contains("Pinyin sentence candidate generator"));
        assert!(request.contains("Max candidates: 3"));
        assert!(request.contains("likely_english"));
        assert!(request.contains("scheme"));
        assert!(request.contains("上下文"));
        assert!(request.contains("额外约束"));

        const JSON_BODY: &str = "data: {\"choices\":[{\"delta\":{\"content\":\"[\\\"你好\\\",\\\"\
                                 你号\\\"]\"}}]}\n\ndata: [DONE]\n\n";
        let (base_url, handle) = mock_sse_server(JSON_BODY);
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let candidates = client
            .convert_pinyin_candidates_stream_with_cancel(
                "nihao",
                None,
                None,
                3,
                None,
                |_| true,
                || false,
            )
            .expect("json candidates");
        assert_eq!(candidates, vec!["你好".to_string(), "你号".to_string()]);
        let _ = handle.join().expect("join");

        let (base_url, handle) = mock_server(
            200,
            r#"{"choices":[{"message":{"content":"1. 你好\n2. 你号"}}]}"#,
        );
        let client = LlmClient::new(test_config(&base_url)).expect("client");
        let candidates = client
            .convert_pinyin_candidates_stream_with_cancel(
                "nihao",
                None,
                None,
                3,
                None,
                |_| true,
                || false,
            )
            .expect("non-sse fallback");
        assert_eq!(candidates, vec!["你好".to_string(), "你号".to_string()]);
        let request = handle.join().expect("join");
        assert!(request.contains("\"stream\":true"));
    }
}
