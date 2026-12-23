import CChimeFFI
import Combine
import Foundation

/// Unified JSON payload returned by `chime_llm_*` operations (`{"ok", "text", "error"}`).
public struct LLMFfiResponse: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let text: String
    public let error: String?

    public init(ok: Bool, text: String, error: String?) {
        self.ok = ok
        self.text = text
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ok, text, error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decode(Bool.self, forKey: .ok)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    /// Non-empty error string, or nil when the payload has no error detail.
    public var errorMessage: String? {
        guard let error, !error.isEmpty else { return nil }
        return error
    }
}

/// Persistent remote LLM settings mirrored from `~/Library/Application Support/Chime/llm.toml`.
///
/// Field names mirror the C-ABI JSON (`chime_llm_config_json` / `chime_llm_save_config_json`).
/// The API key is stored on this DTO only for the settings form and saving; it is never logged.
public struct LLMConfigDTO: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var base_url: String
    public var api_key: String
    public var model: String
    public var temperature: Double
    public var max_tokens: UInt32
    public var timeout_ms: UInt64

    public static let `default` = LLMConfigDTO(
        enabled: false,
        base_url: "http://127.0.0.1:8117/v1",
        api_key: "",
        model: "group/deepseek-flash-a100",
        temperature: 0.3,
        max_tokens: 512,
        timeout_ms: 15_000
    )

    public init(
        enabled: Bool,
        base_url: String,
        api_key: String,
        model: String,
        temperature: Double,
        max_tokens: UInt32,
        timeout_ms: UInt64
    ) {
        self.enabled = enabled
        self.base_url = base_url
        self.api_key = api_key
        self.model = model
        self.temperature = temperature
        self.max_tokens = max_tokens
        self.timeout_ms = timeout_ms
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case base_url
        case api_key
        case model
        case temperature
        case max_tokens
        case timeout_ms
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = LLMConfigDTO.default
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        self.base_url = try c.decodeIfPresent(String.self, forKey: .base_url) ?? fallback.base_url
        self.api_key = try c.decodeIfPresent(String.self, forKey: .api_key) ?? fallback.api_key
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? fallback.model
        self.temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? fallback.temperature
        self.max_tokens = try c.decodeIfPresent(UInt32.self, forKey: .max_tokens) ?? fallback.max_tokens
        self.timeout_ms = try c.decodeIfPresent(UInt64.self, forKey: .timeout_ms) ?? fallback.timeout_ms
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(base_url, forKey: .base_url)
        try c.encode(api_key, forKey: .api_key)
        try c.encode(model, forKey: .model)
        try c.encode(temperature, forKey: .temperature)
        try c.encode(max_tokens, forKey: .max_tokens)
        try c.encode(timeout_ms, forKey: .timeout_ms)
    }
}

/// Decoded `chime_llm_config_json` payload:
/// `{"ok", "text", "error", "config": { ... } | null}`.
public struct LLMConfigResponse: Decodable, Sendable, Equatable {
    public let ok: Bool
    public let text: String
    public let error: String?
    public let config: LLMConfigDTO?

    public init(ok: Bool, text: String, error: String?, config: LLMConfigDTO?) {
        self.ok = ok
        self.text = text
        self.error = error
        self.config = config
    }

    private enum CodingKeys: String, CodingKey {
        case ok, text, error, config
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decode(Bool.self, forKey: .ok)
        self.text = try c.decodeIfPresent(String.self, forKey: .text) ?? ""
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.config = try c.decodeIfPresent(LLMConfigDTO.self, forKey: .config)
    }

    public var errorMessage: String? {
        guard let error, !error.isEmpty else { return nil }
        return error
    }
}

/// Pure JSON encode/decode helpers shared by the LLM controller and settings store.
public enum LLMConfigCodec {
    /// Decodes a unified FFI payload from its raw JSON string (unit-testable without FFI).
    public static func decodeResponse(_ raw: String) -> LLMFfiResponse? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LLMFfiResponse.self, from: data)
    }

    /// Decodes a config-response payload from its raw JSON string (unit-testable without FFI).
    public static func decodeConfigResponse(_ raw: String) -> LLMConfigResponse? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LLMConfigResponse.self, from: data)
    }

    /// Encodes a config DTO for `chime_llm_save_config_json` with deterministic key ordering.
    public static func encodeConfig(_ config: LLMConfigDTO) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(config) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Consumes an owned C string returned by `chime_llm_*` into a unified response.
    public static func decode(_ pointer: UnsafeMutablePointer<CChar>?) -> LLMFfiResponse {
        guard let pointer else {
            return LLMFfiResponse(ok: false, text: "", error: "AI 服务无响应")
        }
        defer { chime_string_free(pointer) }
        let raw = String(cString: pointer)
        guard let decoded = decodeResponse(raw) else {
            return LLMFfiResponse(ok: false, text: "", error: "AI 返回数据无法解析")
        }
        return decoded
    }

    /// Consumes an owned C string returned by `chime_llm_config_json` into a config response.
    public static func decodeConfig(_ pointer: UnsafeMutablePointer<CChar>?) -> LLMConfigResponse {
        guard let pointer else {
            return LLMConfigResponse(ok: false, text: "", error: "AI 配置服务无响应", config: nil)
        }
        defer { chime_string_free(pointer) }
        let raw = String(cString: pointer)
        guard let decoded = decodeConfigResponse(raw) else {
            return LLMConfigResponse(ok: false, text: "", error: "AI 配置返回数据无法解析", config: nil)
        }
        return decoded
    }
}

/// User-triggerable AI writing tasks surfaced in the input menu and preview panel.
public enum LLMTask: String, CaseIterable, Sendable {
    case rewrite
    case polish
    case translate
    case summarize
    case convertPinyin = "convert-pinyin"

    /// Task name passed to `chime_llm_apply`; nil means the dedicated pinyin entry point.
    public var ffiTask: String? {
        switch self {
        case .convertPinyin: nil
        case .rewrite, .polish, .translate, .summarize: rawValue
        }
    }

    public var usesConvertPinyinFFI: Bool { self == .convertPinyin }

    public var menuTitle: String {
        switch self {
        case .rewrite: "AI 改写选中文本"
        case .polish: "AI 润色选中文本"
        case .translate: "AI 翻译选中文本"
        case .summarize: "AI 摘要选中文本"
        case .convertPinyin: "AI 整句拼音转换"
        }
    }

    public var panelTitle: String {
        switch self {
        case .rewrite: "AI 改写"
        case .polish: "AI 润色"
        case .translate: "AI 翻译"
        case .summarize: "AI 摘要"
        case .convertPinyin: "AI 整句拼音转换"
        }
    }

    public var statusText: String {
        switch self {
        case .rewrite: "正在调用 AI 改写…"
        case .polish: "正在调用 AI 润色…"
        case .translate: "正在调用 AI 翻译…"
        case .summarize: "正在调用 AI 摘要…"
        case .convertPinyin: "正在调用 AI 转换拼音…"
        }
    }

    public var failureTitle: String {
        switch self {
        case .rewrite: "AI 改写失败"
        case .polish: "AI 润色失败"
        case .translate: "AI 翻译失败"
        case .summarize: "AI 摘要失败"
        case .convertPinyin: "AI 拼音转换失败"
        }
    }

    public var emptySelectionBadge: String {
        switch self {
        case .rewrite: "请先选中要改写的文本"
        case .polish: "请先选中要润色的文本"
        case .translate: "请先选中要翻译的文本"
        case .summarize: "请先选中要摘要的文本"
        case .convertPinyin: "请先选中要转换的 ASCII 拼音"
        }
    }

    public var appliedBadge: String {
        switch self {
        case .rewrite: "已应用 AI 改写"
        case .polish: "已应用 AI 润色"
        case .translate: "已应用 AI 翻译"
        case .summarize: "已应用 AI 摘要"
        case .convertPinyin: "已应用 AI 拼音转换"
        }
    }

    public var copiedBadge: String {
        switch self {
        case .rewrite: "已复制 AI 改写结果"
        case .polish: "已复制 AI 润色结果"
        case .translate: "已复制 AI 翻译结果"
        case .summarize: "已复制 AI 摘要结果"
        case .convertPinyin: "已复制 AI 拼音转换结果"
        }
    }

    public var selectionChangedBadge: String {
        switch self {
        case .rewrite: "选区已变化，改写结果已复制到剪贴板"
        case .polish: "选区已变化，润色结果已复制到剪贴板"
        case .translate: "选区已变化，翻译结果已复制到剪贴板"
        case .summarize: "选区已变化，摘要结果已复制到剪贴板"
        case .convertPinyin: "选区已变化，拼音转换结果已复制到剪贴板"
        }
    }

    /// Pure pre-flight validation beyond empty/length checks. Only pinyin conversion restricts
    /// the selection to ASCII pinyin-like text; writing tasks accept any non-empty selection.
    public func validationError(for selection: String) -> String? {
        guard self == .convertPinyin else { return nil }
        let trimmed = selection.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return emptySelectionBadge }
        let allowed = trimmed.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (CharacterSet.letters.contains(scalar)
                    || CharacterSet.decimalDigits.contains(scalar)
                    || CharacterSet.whitespacesAndNewlines.contains(scalar)
                    || scalar == "'"
                    || scalar == "-")
        }
        guard allowed, trimmed.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
        else {
            return "请选中 ASCII 拼音文本（例如 ni hao）"
        }
        return nil
    }
}

/// MainActor settings store for editing/saving `llm.toml` from the SwiftUI settings window.
/// All FFI calls run off the main thread and the API key is never logged.
@MainActor
public final class LLMSettingsStore: ObservableObject {
    public static let shared = LLMSettingsStore()

    @Published public var config: LLMConfigDTO = .default
    @Published public private(set) var isLoading = false
    @Published public private(set) var isSaving = false
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var statusIsError = false

    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?

    private init() {}

    /// Loads `llm.toml` via `chime_llm_config_json(nil)` on a background thread.
    /// `showReloadMessage` is used by the explicit reload button and after a successful save.
    public func load(showReloadMessage: Bool = false) {
        guard !isLoading, !isSaving else { return }
        refresh(successMessage: showReloadMessage ? "已从 llm.toml 重新载入 AI 配置" : nil)
    }

    /// Validates and saves the current draft via `chime_llm_save_config_json` off the main thread.
    /// On failure the draft stays intact so the user can fix it without losing edits; the Rust
    /// layer leaves the existing `llm.toml` untouched on validation errors.
    public func save() {
        guard !isSaving else { return }
        guard let json = LLMConfigCodec.encodeConfig(config) else {
            statusIsError = true
            statusMessage = "无法编码 AI 配置"
            return
        }
        isSaving = true
        statusMessage = nil
        saveTask = Task { [weak self] in
            let response = await Task.detached(priority: .userInitiated) {
                Self.persist(configJSON: json)
            }.value
            guard let self else { return }
            self.isSaving = false
            self.saveTask = nil
            if response.ok {
                self.refresh(successMessage: "AI 配置已保存并生效")
            } else {
                self.statusIsError = true
                self.statusMessage = response.errorMessage ?? "保存 AI 配置失败"
            }
        }
    }

    private func refresh(successMessage: String?) {
        isLoading = true
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Self.fetchConfig()
            }.value
            guard let self else { return }
            self.isLoading = false
            self.loadTask = nil
            if let loaded = result.config {
                self.config = loaded
                if let successMessage {
                    self.statusIsError = false
                    self.statusMessage = successMessage
                }
            } else {
                self.statusIsError = true
                self.statusMessage = result.error ?? "读取 AI 配置失败"
            }
        }
    }

    private nonisolated static func fetchConfig() -> (config: LLMConfigDTO?, error: String?) {
        let response = LLMConfigCodec.decodeConfig(chime_llm_config_json(nil))
        if response.ok, let config = response.config {
            return (config, nil)
        }
        return (nil, response.errorMessage ?? "读取 AI 配置失败")
    }

    private nonisolated static func persist(configJSON: String) -> LLMFfiResponse {
        let pointer = configJSON.withCString { jsonC in
            chime_llm_save_config_json(jsonC, nil)
        }
        return LLMConfigCodec.decode(pointer)
    }
}
