//! OpenAI-compatible remote LLM support for Chime.
//!
//! This crate is intentionally independent from the local neural/Rime engine: it reads an optional
//! `llm.toml` file, calls `/chat/completions`, and exposes small, testable task methods for
//! selected-text rewriting, polishing, and whole-sentence pinyin conversion. Disabled or missing
//! configuration never affects Chime's normal input path.
//!
//! Default config path: `~/Library/Application Support/Chime/llm.toml`. Set `CHIME_LLM_CONFIG`
//! to override it for tests or alternate deployments.

use std::{
    fs,
    path::{Path, PathBuf},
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

    /// Saves this config as pretty TOML, creating parent directories and restricting permissions.
    ///
    /// # Errors
    ///
    /// Returns an I/O or serialization error when the file cannot be written.
    pub fn save(&self, path: &Path) -> Result<(), LlmError> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let text = toml::to_string_pretty(self)
            .map_err(|e| LlmError::Config(format!("cannot serialize LLM config: {e}")))?;
        fs::write(path, text)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
        }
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

    fn complete(&self, messages: &[ChatMessage]) -> Result<String, LlmError> {
        let url = format!("{}/chat/completions", self.config.normalized_base_url());
        let request = ChatRequest {
            model: self.config.model.trim(),
            messages,
            temperature: self.config.temperature,
            max_tokens: self.config.max_tokens,
            stream: false,
        };
        let body = serde_json::to_string(&request)
            .map_err(|e| LlmError::Parse(format!("cannot encode chat request: {e}")))?;
        let auth = format!("Bearer {}", self.config.api_key.trim());

        let response = self
            .agent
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
            })?;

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
}

fn rewrite_user_prompt(selected_text: &str, instruction: &str) -> String {
    format!(
        "Instruction: {}\n\nSelected text:\n{}",
        instruction.trim(),
        selected_text.trim()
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
}
