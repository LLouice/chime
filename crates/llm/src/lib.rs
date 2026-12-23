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
    fs,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};

use serde::{Deserialize, Serialize};
use thiserror::Error;

/// Default config path relative to `$HOME` on macOS.
pub const DEFAULT_CONFIG_RELATIVE_PATH: &str = "Library/Application Support/Chime/llm.toml";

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
    /// Chat model id served by the endpoint.
    pub model: String,
    /// Sampling temperature (`0.0..=2.0`).
    pub temperature: f32,
    /// Maximum completion tokens per request.
    pub max_tokens: u32,
    /// Total network timeout in milliseconds.
    pub timeout_ms: u64,
}

impl Default for LlmConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            base_url: DEFAULT_BASE_URL.to_string(),
            api_key: String::new(),
            model: DEFAULT_MODEL.to_string(),
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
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
    /// # Errors
    ///
    /// Returns [`LlmError::Io`] when the file cannot be read, [`LlmError::Toml`] for malformed
    /// TOML, or [`LlmError::Config`] when required request fields are invalid.
    pub fn load(path: &Path) -> Result<Self, LlmError> {
        let text = fs::read_to_string(path)?;
        let cfg: Self = toml::from_str(&text)?;
        cfg.validate()?;
        Ok(cfg)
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

    /// Validates endpoint, model, key, sampling, and timeout fields.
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
        Ok(())
    }

    /// Returns the base URL with trailing slashes removed.
    #[must_use]
    pub fn normalized_base_url(&self) -> String {
        self.base_url.trim().trim_end_matches('/').to_string()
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

/// Synchronous client for an OpenAI-compatible `/chat/completions` endpoint.
///
/// The client is cheap to reuse: one pooled `ureq` agent is kept per instance.
#[derive(Debug)]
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
        let messages = build_task_messages(task, text, instruction.unwrap_or_default())?;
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

    /// Converts a whole-sentence pinyin buffer into natural Chinese.
    ///
    /// # Errors
    ///
    /// Returns [`LlmError`] for empty input or any network/API/parse failure.
    pub fn convert_pinyin(&self, pinyin: &str) -> Result<String, LlmError> {
        if pinyin.trim().is_empty() {
            return Err(LlmError::Config("pinyin input is empty".to_string()));
        }
        let messages = [
            ChatMessage::new("system", PINYIN_SYSTEM_PROMPT),
            ChatMessage::new("user", pinyin.trim()),
        ];
        self.complete(&messages)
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
        let response = self.send_chat_request(messages, true)?;
        let mut reader = BufReader::new(response.into_reader());
        let mut accumulated = String::new();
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
                continue;
            };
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
        if cleaned.is_empty() {
            return Err(LlmError::Empty);
        }
        Ok(cleaned)
    }
}

fn build_task_messages(
    task: LlmTask,
    text: &str,
    instruction: &str,
) -> Result<Vec<ChatMessage>, LlmError> {
    if text.trim().is_empty() {
        return Err(LlmError::Config("input text is empty".to_string()));
    }
    let instruction = instruction.trim();
    let messages = match task {
        LlmTask::Rewrite => {
            let effective = if instruction.is_empty() {
                DEFAULT_REWRITE_INSTRUCTION
            } else {
                instruction
            };
            vec![
                ChatMessage::new("system", REWRITE_SYSTEM_PROMPT),
                ChatMessage::new("user", rewrite_user_prompt(text, effective)),
            ]
        }
        LlmTask::Polish => vec![
            ChatMessage::new("system", REWRITE_SYSTEM_PROMPT),
            ChatMessage::new(
                "user",
                rewrite_user_prompt(text, DEFAULT_REWRITE_INSTRUCTION),
            ),
        ],
        LlmTask::Translate => {
            let effective = if instruction.is_empty() {
                match detect_translation_target(text) {
                    TranslationTarget::Chinese => DEFAULT_TRANSLATE_TO_CHINESE_INSTRUCTION,
                    TranslationTarget::English => DEFAULT_TRANSLATE_TO_ENGLISH_INSTRUCTION,
                }
            } else {
                instruction
            };
            vec![
                ChatMessage::new("system", TRANSLATE_SYSTEM_PROMPT),
                ChatMessage::new("user", task_user_prompt(text, effective)),
            ]
        }
        LlmTask::Summarize => {
            let effective = if instruction.is_empty() {
                DEFAULT_SUMMARIZE_INSTRUCTION
            } else {
                instruction
            };
            vec![
                ChatMessage::new("system", SUMMARIZE_SYSTEM_PROMPT),
                ChatMessage::new("user", task_user_prompt(text, effective)),
            ]
        }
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
            model: "test-model".to_string(),
            temperature: 0.3,
            max_tokens: 128,
            timeout_ms: 5_000,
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
    fn missing_api_key_is_clear_validation_error() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("llm.toml");
        fs::write(&path, "base_url = \"http://127.0.0.1:8117/v1\"\n").expect("write");
        let err = LlmConfig::load(&path).expect_err("empty key");
        assert!(err.to_string().contains("api_key"));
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
}
