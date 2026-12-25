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
    public var streaming: Bool
    public var action_hotkey: String
    public var auto_pinyin: Bool
    public var auto_pinyin_delay_ms: UInt32
    public var auto_pinyin_min_chars: UInt32
    public var keychain_account: String

    public static let `default` = LLMConfigDTO(
        enabled: false,
        base_url: "http://127.0.0.1:8117/v1",
        api_key: "",
        model: "group/deepseek-flash-a100",
        temperature: 0.3,
        max_tokens: 512,
        timeout_ms: 15_000,
        streaming: true,
        action_hotkey: LLMActionHotkey.optionReturn.rawValue,
        auto_pinyin: true,
        auto_pinyin_delay_ms: 300,
        auto_pinyin_min_chars: 6,
        keychain_account: ""
    )

    public init(
        enabled: Bool,
        base_url: String,
        api_key: String,
        model: String,
        temperature: Double,
        max_tokens: UInt32,
        timeout_ms: UInt64,
        streaming: Bool = true,
        action_hotkey: String = LLMActionHotkey.optionReturn.rawValue,
        auto_pinyin: Bool = true,
        auto_pinyin_delay_ms: UInt32 = 300,
        auto_pinyin_min_chars: UInt32 = 6,
        keychain_account: String = ""
    ) {
        self.enabled = enabled
        self.base_url = base_url
        self.api_key = api_key
        self.model = model
        self.temperature = temperature
        self.max_tokens = max_tokens
        self.timeout_ms = timeout_ms
        self.streaming = streaming
        self.action_hotkey = action_hotkey
        self.auto_pinyin = auto_pinyin
        self.auto_pinyin_delay_ms = auto_pinyin_delay_ms
        self.auto_pinyin_min_chars = auto_pinyin_min_chars
        self.keychain_account = keychain_account
    }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case base_url
        case api_key
        case model
        case temperature
        case max_tokens
        case timeout_ms
        case streaming
        case action_hotkey
        case auto_pinyin
        case auto_pinyin_delay_ms
        case auto_pinyin_min_chars
        case keychain_account
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = LLMConfigDTO.default
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? fallback.enabled
        self.base_url = try c.decodeIfPresent(String.self, forKey: .base_url) ?? fallback.base_url
        self.api_key = try c.decodeIfPresent(String.self, forKey: .api_key) ?? fallback.api_key
        self.model = try c.decodeIfPresent(String.self, forKey: .model) ?? fallback.model
        self.temperature =
            try c.decodeIfPresent(Double.self, forKey: .temperature) ?? fallback.temperature
        self.max_tokens =
            try c.decodeIfPresent(UInt32.self, forKey: .max_tokens) ?? fallback.max_tokens
        self.timeout_ms =
            try c.decodeIfPresent(UInt64.self, forKey: .timeout_ms) ?? fallback.timeout_ms
        self.streaming = try c.decodeIfPresent(Bool.self, forKey: .streaming) ?? fallback.streaming
        self.action_hotkey =
            try c.decodeIfPresent(String.self, forKey: .action_hotkey)
            ?? fallback.action_hotkey
        self.auto_pinyin =
            try c.decodeIfPresent(Bool.self, forKey: .auto_pinyin)
            ?? fallback.auto_pinyin
        self.auto_pinyin_delay_ms =
            try c.decodeIfPresent(UInt32.self, forKey: .auto_pinyin_delay_ms)
            ?? fallback.auto_pinyin_delay_ms
        self.auto_pinyin_min_chars =
            try c.decodeIfPresent(UInt32.self, forKey: .auto_pinyin_min_chars)
            ?? fallback.auto_pinyin_min_chars
        self.keychain_account =
            try c.decodeIfPresent(String.self, forKey: .keychain_account)
            ?? fallback.keychain_account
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
        try c.encode(streaming, forKey: .streaming)
        try c.encode(action_hotkey, forKey: .action_hotkey)
        try c.encode(auto_pinyin, forKey: .auto_pinyin)
        try c.encode(auto_pinyin_delay_ms, forKey: .auto_pinyin_delay_ms)
        try c.encode(auto_pinyin_min_chars, forKey: .auto_pinyin_min_chars)
        try c.encode(keychain_account, forKey: .keychain_account)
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

    /// Installs or clears the process-local runtime API key override used by the Rust FFI
    /// (avoids spawning `/usr/bin/security` for config_json / apply / save). Passing nil or an
    /// empty/whitespace-only key clears the override. The key is copied by the FFI and never logged.
    public static func setRuntimeAPIKey(_ key: String?, configPath: String? = nil) {
        let normalizedKey: String?
        if let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            normalizedKey = key
        } else {
            normalizedKey = nil
        }
        let normalizedPath: String?
        if let configPath, !configPath.isEmpty {
            normalizedPath = configPath
        } else {
            normalizedPath = nil
        }
        switch (normalizedKey, normalizedPath) {
        case (let key?, let path?):
            key.withCString { keyC in
                path.withCString { pathC in
                    chime_llm_set_runtime_api_key(keyC, pathC)
                }
            }
        case (let key?, nil):
            key.withCString { keyC in
                chime_llm_set_runtime_api_key(keyC, nil)
            }
        case (nil, let path?):
            path.withCString { pathC in
                chime_llm_set_runtime_api_key(nil, pathC)
            }
        case (nil, nil):
            chime_llm_set_runtime_api_key(nil, nil)
        }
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

/// Valid action hotkeys for the one-key AI action capsule (`action_hotkey` in `llm.toml`).
public enum LLMActionHotkey: String, CaseIterable, Sendable, Identifiable {
    case optionReturn = "option_return"
    case controlReturn = "control_return"
    case optionSpace = "option_space"
    case none = "none"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .optionReturn: "Option + Return"
        case .controlReturn: "Control + Return"
        case .optionSpace: "Option + Space"
        case .none: "关闭"
        }
    }

    public var isEnabled: Bool { self != .none }

    public static let validValues: Set<String> = Set(allCases.map(\.rawValue))

    public static func isValid(_ value: String) -> Bool {
        validValues.contains(value)
    }
}

/// Pure client-side validation mirroring the Rust `LlmConfig::validate` rules.
public enum LLMConfigValidator {
    public static let temperatureRange: ClosedRange<Double> = 0.0...2.0
    public static let autoPinyinDelayRange: ClosedRange<UInt32> = 100...3000
    public static let autoPinyinMinCharsRange: ClosedRange<UInt32> = 2...20

    /// Returns a Chinese error message for the first invalid field, or nil when valid.
    /// Never includes the API key value.
    public static func validationError(for config: LLMConfigDTO) -> String? {
        let base = config.base_url.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasValidScheme = base.hasPrefix("http://") || base.hasPrefix("https://")
        guard hasValidScheme, base.utf8.count > 8 else {
            return "Base URL 必须以 http:// 或 https:// 开头"
        }
        guard !config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "模型 ID 不能为空"
        }
        guard !config.api_key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "API Key 不能为空"
        }
        guard config.temperature.isFinite, temperatureRange.contains(config.temperature) else {
            return "Temperature 必须在 0.0 到 2.0 之间"
        }
        guard config.max_tokens > 0 else {
            return "Max Tokens 必须大于 0"
        }
        guard config.timeout_ms > 0 else {
            return "网络超时必须大于 0"
        }
        guard LLMActionHotkey.isValid(config.action_hotkey) else {
            return "动作快捷键无效"
        }
        guard autoPinyinDelayRange.contains(config.auto_pinyin_delay_ms) else {
            return "自动拼音延迟必须在 100 到 3000 ms 之间"
        }
        guard autoPinyinMinCharsRange.contains(config.auto_pinyin_min_chars) else {
            return "自动拼音最少字符数必须在 2 到 20 之间"
        }
        return nil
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

private struct LLMRefreshSnapshot: Sendable {
    let config: LLMConfigDTO?
    let error: String?
    let bootstrap: LLMProfilesBootstrapOutcome?
}

private enum LLMSaveProfileOutcome: Sendable {
    case success(
        profile: LLMProviderProfile, profiles: [LLMProviderProfile], activeProfileID: String)
    case failure(String)
}

private enum LLMProfileOperationOutcome: Sendable {
    case success(key: String, missingKey: Bool)
    case failure(String)
}

private final class LLMRuntimeKeyTracker: @unchecked Sendable {
    var lastKey: String?
}

private struct LLMDraftSavePlan: Sendable {
    let config: LLMConfigDTO
    let profile: LLMProviderProfile
    let profiles: [LLMProviderProfile]
    let document: LLMProfilesDocument
    let materializedJSON: String
}

private enum LLMDraftSavePlanResult: Sendable {
    case success(LLMDraftSavePlan)
    case failure(String)
}

private enum LLMSelectProfileOutcome: Sendable {
    case failureStageA(String)
    case failureStageB(String)
    case switched(
        profile: LLMProviderProfile,
        targetKey: String,
        profiles: [LLMProviderProfile],
        missingKey: Bool
    )
}

/// MainActor settings store for editing/saving `llm.toml` from the SwiftUI settings window.
/// All FFI calls run off the main thread and the API key is never logged.
@MainActor
public final class LLMSettingsStore: ObservableObject {
    public static let shared = LLMSettingsStore()

    typealias ConfigFetcher = @Sendable () -> (config: LLMConfigDTO?, error: String?)
    typealias ConfigPersister = @Sendable (String) -> LLMFfiResponse
    typealias ConnectionTester = @Sendable () -> LLMFfiResponse
    typealias RuntimeKeySetter = @Sendable (String?) -> Void

    @Published public var config: LLMConfigDTO = .default {
        didSet {
            if !isApplyingLoadedConfig, config != oldValue {
                clearTestResult()
            }
        }
    }
    @Published public private(set) var isLoading = false
    @Published public private(set) var isSaving = false
    @Published public private(set) var isLoaded = false
    @Published public private(set) var statusMessage: String?
    @Published public private(set) var statusIsError = false
    @Published public private(set) var isTesting = false
    @Published public private(set) var testSucceeded: Bool?
    @Published public private(set) var testMessage: String?
    @Published public private(set) var profiles: [LLMProviderProfile] = []
    @Published public private(set) var activeProfileID: String = ""
    @Published public var activeProfileName: String = "" {
        didSet {
            if !isApplyingLoadedConfig, activeProfileName != oldValue {
                clearTestResult()
            }
        }
    }
    @Published public private(set) var isManagingProfiles = false

    public var activeProfile: LLMProviderProfile? {
        profiles.first(where: { $0.id == activeProfileID })
    }

    public var activeProfileDisplayName: String {
        let trimmed = activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let activeProfile { return activeProfile.displayName }
        return "默认配置"
    }

    public var isBusy: Bool {
        isLoading || isSaving || isTesting || isManagingProfiles
    }

    public nonisolated static let lastProfileDeleteHelp = "至少保留一个配置方案"

    public nonisolated static func canDeleteProfile(profileCount: Int) -> Bool {
        profileCount > 1
    }

    private let fetchConfigImpl: ConfigFetcher
    private let persistConfigImpl: ConfigPersister
    private let runConnectionTestImpl: ConnectionTester
    private let profilesStore: LLMProfilesStore
    private let injectedRuntimeKeySetter: RuntimeKeySetter?
    private let usesRealFFI: Bool
    private let fetchConfigWasInjected: Bool
    private let runtimeKeySetterWasInjected: Bool

    private var loadTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var testTask: Task<Void, Never>?
    private var pendingTestAfterSave = false
    private var isApplyingLoadedConfig = false
    private var testResultGeneration = 0

    init(
        fetchConfig: ConfigFetcher? = nil,
        persistConfig: ConfigPersister? = nil,
        runConnectionTest: ConnectionTester? = nil,
        profilesFileURL: URL = LLMProfilesStore.defaultFileURL,
        keychain: LLMKeychainStore = LLMKeychainStore(),
        runtimeKeySetter: RuntimeKeySetter? = nil
    ) {
        self.fetchConfigImpl = fetchConfig ?? { Self.fetchConfig() }
        self.persistConfigImpl = persistConfig ?? { Self.persist(configJSON: $0) }
        self.runConnectionTestImpl = runConnectionTest ?? { Self.runConnectionTest() }
        self.profilesStore = LLMProfilesStore(fileURL: profilesFileURL, keychain: keychain)
        self.injectedRuntimeKeySetter = runtimeKeySetter
        self.usesRealFFI = fetchConfig == nil || persistConfig == nil || runConnectionTest == nil
        self.fetchConfigWasInjected = fetchConfig != nil
        self.runtimeKeySetterWasInjected = runtimeKeySetter != nil
    }

    /// Clears the previous connection-test result (called on edits, save, and reload).
    public func clearTestResult() {
        testResultGeneration &+= 1
        if testSucceeded != nil { testSucceeded = nil }
        if testMessage != nil { testMessage = nil }
    }

    /// Lazily loads `llm.toml` once so hotkey/auto-pinyin settings can be read after activation
    /// without blocking typing. Safe to call repeatedly (e.g. on every activateServer).
    /// A failed load leaves `isLoaded == false` so the next call retries.
    public func ensureLoaded() {
        guard !isLoaded, !isBusy else { return }
        refresh(successMessage: nil)
    }

    /// Loads `llm.toml` via `chime_llm_config_json(nil)` on a background thread.
    /// `showReloadMessage` is used by the explicit reload button and after a successful save.
    public func load(showReloadMessage: Bool = false) {
        guard !isBusy else { return }
        refresh(successMessage: showReloadMessage ? "已重新载入配置方案并同步 llm.toml" : nil)
    }

    /// Validates and saves the current draft via `chime_llm_save_config_json` off the main thread.
    /// The active profile's API Key is stored in Keychain; `llm.toml` receives an empty `api_key`
    /// plus `keychain_account = <profile id>`. On failure the draft and previous profiles/keychain
    /// state stay intact so the user can fix it without losing edits.
    public func save() {
        guard !isBusy else { return }
        clearTestResult()
        let plan: LLMDraftSavePlan
        switch makeDraftSavePlan() {
        case .failure(let message):
            statusIsError = true
            statusMessage = message
            return
        case .success(let value):
            plan = value
        }
        let savedPlan = plan
        let shouldTestAfterSave = pendingTestAfterSave
        pendingTestAfterSave = false
        isSaving = true
        statusMessage = nil

        let profilesStore = self.profilesStore
        let persister = persistConfigImpl
        let runtimeSet = makeRuntimeKeySetter()
        saveTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> LLMSaveProfileOutcome in
                Self.performDraftSave(
                    plan: savedPlan,
                    store: profilesStore,
                    persist: persister,
                    runtimeSet: runtimeSet
                )
            }.value
            guard let self else { return }
            self.isSaving = false
            self.saveTask = nil
            switch outcome {
            case .success(let profile, let newProfiles, let activeID):
                self.isApplyingLoadedConfig = true
                self.profiles = newProfiles
                self.activeProfileID = activeID
                self.activeProfileName = profile.name
                self.isApplyingLoadedConfig = false
                let message = shouldTestAfterSave ? "AI 配置已保存" : "AI 配置已保存并生效"
                self.refresh(successMessage: message, testAfterLoad: shouldTestAfterSave)
            case .failure(let message):
                self.statusIsError = true
                self.statusMessage = message
            }
        }
    }

    /// Saves the current draft and, only when local validation and the save succeed, runs a live
    /// connection test against the freshly saved config. Failures show the save error and skip
    /// the test, keeping the draft intact.
    public func saveAndTest() {
        guard !isBusy else { return }
        pendingTestAfterSave = true
        save()
        if !isSaving {
            pendingTestAfterSave = false
        }
    }

    /// Switches the active provider profile: applies its connection fields + Keychain key to the
    /// draft (preserving global fields), updates profiles JSON, and materializes `llm.toml`.
    /// Rolls back profiles file/keychain on failure.
    public func selectProfile(id: String) {
        guard !isBusy else { return }
        guard let target = profiles.first(where: { $0.id == id }) else {
            statusIsError = true
            statusMessage = "配置方案不存在"
            return
        }
        guard target.id != activeProfileID else { return }
        clearTestResult()

        // Save the current draft first; invalid draft aborts the switch without losing edits.
        let plan: LLMDraftSavePlan
        switch makeDraftSavePlan() {
        case .failure(let message):
            statusIsError = true
            statusMessage = message
            return
        case .success(let value):
            plan = value
        }
        let targetProfile = plan.profiles.first(where: { $0.id == target.id }) ?? target
        let targetDocument = LLMProfilesDocument(
            active_profile_id: targetProfile.id,
            profiles: plan.profiles
        )
        guard
            let targetMaterializedJSON = Self.materializedConfigJSON(
                config: plan.config,
                profile: targetProfile,
                keychainAccount: targetProfile.id
            )
        else {
            statusIsError = true
            statusMessage = "无法编码 AI 配置"
            return
        }

        isManagingProfiles = true
        statusIsError = false
        statusMessage = nil
        let profilesStore = self.profilesStore
        let persister = persistConfigImpl
        let runtimeSet = makeRuntimeKeySetter()
        let savePlan = plan
        let selectedTarget = targetProfile
        let targetDoc = targetDocument
        let targetJSON = targetMaterializedJSON

        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> LLMSelectProfileOutcome in
                let saved = Self.performDraftSave(
                    plan: savePlan,
                    store: profilesStore,
                    persist: persister,
                    runtimeSet: runtimeSet
                )
                if case .failure(let message) = saved {
                    return .failureStageA(message)
                }

                let targetKeyResult = Self.readKeychainResult(
                    profilesStore, account: selectedTarget.id)
                let targetKey: String?
                switch targetKeyResult {
                case .value(let value):
                    targetKey = value
                case .missing:
                    targetKey = nil
                case .failure(let message):
                    return .failureStageB("读取 Keychain 失败：\(message)")
                }

                do {
                    try profilesStore.save(targetDoc)
                } catch {
                    return .failureStageB(error.localizedDescription)
                }

                guard let targetKey else {
                    runtimeSet(nil)
                    return .switched(
                        profile: selectedTarget,
                        targetKey: "",
                        profiles: savePlan.profiles,
                        missingKey: true
                    )
                }

                runtimeSet(targetKey)
                let response = persister(targetJSON)
                guard response.ok else {
                    Self.rollbackProfilesFile(profilesStore, previous: .document(savePlan.document))
                    runtimeSet(savePlan.config.api_key)
                    return .failureStageB(response.errorMessage ?? "切换配置方案失败")
                }
                return .switched(
                    profile: selectedTarget,
                    targetKey: targetKey,
                    profiles: savePlan.profiles,
                    missingKey: false
                )
            }.value
            guard let self else { return }
            self.isManagingProfiles = false
            switch outcome {
            case .failureStageA(let message):
                self.statusIsError = true
                self.statusMessage = message
            case .failureStageB(let message):
                self.isApplyingLoadedConfig = true
                self.profiles = savePlan.profiles
                self.activeProfileID = savePlan.profile.id
                self.activeProfileName = savePlan.profile.name
                var savedConfig = savePlan.config
                savedConfig.keychain_account = savePlan.profile.id
                self.config = savedConfig
                self.isApplyingLoadedConfig = false
                self.clearTestResult()
                self.statusIsError = true
                self.statusMessage = message
            case .switched(let profile, let targetKey, let newProfiles, let missingKey):
                var newConfig = savePlan.config
                profile.applying(to: &newConfig)
                newConfig.api_key = targetKey
                newConfig.keychain_account = profile.id
                self.isApplyingLoadedConfig = true
                self.profiles = newProfiles
                self.activeProfileID = profile.id
                self.activeProfileName = profile.displayName
                self.config = newConfig
                self.isApplyingLoadedConfig = false
                self.clearTestResult()
                if missingKey {
                    self.statusIsError = true
                    self.statusMessage = "已切换到配置方案：\(profile.displayName)（方案缺少 API Key，请填写后保存）"
                } else {
                    self.statusIsError = false
                    self.statusMessage = "已切换到配置方案：\(profile.displayName)"
                }
            }
        }
    }

    /// Duplicates the active draft as a new profile (copying its Keychain API Key to a fresh
    /// account), switches to it, persists profiles JSON, and materializes `llm.toml`.
    public func duplicateActiveProfile() {
        guard !isBusy else { return }
        clearTestResult()
        isManagingProfiles = true
        statusIsError = false
        statusMessage = nil

        let currentConfig = config
        let existingActive = profiles.first(where: { $0.id == activeProfileID })
        let baseName = resolvedActiveProfileName(fallback: existingActive?.name ?? "默认配置")
        var baseProfiles = profiles
        let baseID: String
        if let existingActive {
            baseID = existingActive.id
        } else {
            let account = currentConfig.keychain_account
                .trimmingCharacters(in: .whitespacesAndNewlines)
            baseID = account.isEmpty ? UUID().uuidString : account
            if !baseProfiles.contains(where: { $0.id == baseID }) {
                baseProfiles.append(
                    LLMProviderProfile(id: baseID, name: baseName, config: currentConfig)
                )
            }
        }
        var newID = UUID().uuidString
        while baseProfiles.contains(where: { $0.id == newID }) {
            newID = UUID().uuidString
        }
        let createdID = newID
        let newName = Self.nextCopyProfileName(
            base: baseName,
            existing: baseProfiles.map(\.displayName)
        )
        let newProfile = LLMProviderProfile(id: createdID, name: newName, config: currentConfig)
        let newProfiles = baseProfiles + [newProfile]
        let newDocument = LLMProfilesDocument(
            active_profile_id: createdID,
            profiles: newProfiles
        )
        guard
            let materializedJSON = Self.materializedConfigJSON(
                config: currentConfig,
                profile: newProfile,
                keychainAccount: createdID
            )
        else {
            isManagingProfiles = false
            statusIsError = true
            statusMessage = "无法编码 AI 配置"
            return
        }
        let draftKey = currentConfig.api_key
        let hasDraftKey = !draftKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let profilesStore = self.profilesStore
        let persister = persistConfigImpl
        let runtimeSet = makeRuntimeKeySetter()
        let copiedID = createdID
        let copiedProfile = newProfile
        let copiedProfiles = newProfiles
        let copiedName = newName
        let copiedDocument = newDocument
        let baseAccountID = baseID

        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> LLMProfileOperationOutcome in
                let previousFile = profilesStore.loadResult()
                if case .failure(let message) = previousFile {
                    return .failure(message)
                }
                let previousSavedKeyResult = Self.readKeychainResult(
                    profilesStore,
                    account: baseAccountID
                )
                let previousSavedKey: String?
                switch previousSavedKeyResult {
                case .value(let value):
                    previousSavedKey = value
                case .missing:
                    previousSavedKey = nil
                case .failure(let message):
                    return .failure("读取 Keychain 失败：\(message)")
                }
                let copiedKey = hasDraftKey ? draftKey : (previousSavedKey ?? "")
                let wroteKey = !copiedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if wroteKey {
                    do {
                        try profilesStore.keychain.set(copiedKey, account: copiedID)
                    } catch {
                        return .failure("API Key 写入 Keychain 失败：\(error.localizedDescription)")
                    }
                }
                do {
                    try profilesStore.save(copiedDocument)
                } catch {
                    if wroteKey {
                        Self.restoreKeychain(profilesStore, account: copiedID, previous: nil)
                    }
                    return .failure(error.localizedDescription)
                }
                guard wroteKey else {
                    runtimeSet(nil)
                    return .success(key: "", missingKey: true)
                }
                runtimeSet(copiedKey)
                let response = persister(materializedJSON)
                guard response.ok else {
                    Self.rollbackProfilesFile(profilesStore, previous: previousFile)
                    Self.restoreKeychain(profilesStore, account: copiedID, previous: nil)
                    runtimeSet(previousSavedKey)
                    return .failure(response.errorMessage ?? "复制配置方案失败")
                }
                return .success(key: copiedKey, missingKey: false)
            }.value
            guard let self else { return }
            self.isManagingProfiles = false
            switch outcome {
            case .success(let copiedKey, let missingKey):
                var newConfig = currentConfig
                copiedProfile.applying(to: &newConfig)
                newConfig.api_key = copiedKey
                newConfig.keychain_account = copiedID
                self.isApplyingLoadedConfig = true
                self.profiles = copiedProfiles
                self.activeProfileID = copiedID
                self.activeProfileName = copiedName
                self.config = newConfig
                self.isApplyingLoadedConfig = false
                self.clearTestResult()
                if missingKey {
                    self.statusIsError = true
                    self.statusMessage = "已复制为配置方案：\(copiedName)（方案缺少 API Key，请填写后保存）"
                } else {
                    self.statusIsError = false
                    self.statusMessage = "已复制为配置方案：\(copiedName)"
                }
            case .failure(let message):
                self.statusIsError = true
                self.statusMessage = message
            }
        }
    }

    /// Deletes the active profile (keeping at least one), removes its Keychain item, switches to
    /// an adjacent profile, and materializes `llm.toml`. Rolls back on failure.
    public func deleteActiveProfile() {
        guard !isBusy else { return }
        guard Self.canDeleteProfile(profileCount: profiles.count) else {
            statusIsError = true
            statusMessage = Self.lastProfileDeleteHelp
            return
        }
        guard let index = profiles.firstIndex(where: { $0.id == activeProfileID }) else {
            statusIsError = true
            statusMessage = "当前配置方案不存在"
            return
        }
        clearTestResult()
        isManagingProfiles = true
        statusIsError = false
        statusMessage = nil

        let currentConfig = config
        let oldProfiles = profiles
        let deletedProfile = oldProfiles[index]
        var remaining = oldProfiles
        remaining.remove(at: index)
        let remainingProfiles = remaining
        let nextIndex = min(index, remainingProfiles.count - 1)
        let nextProfile = remainingProfiles[nextIndex]
        let newDocument = LLMProfilesDocument(
            active_profile_id: nextProfile.id,
            profiles: remainingProfiles
        )
        guard
            let materializedJSON = Self.materializedConfigJSON(
                config: currentConfig,
                profile: nextProfile,
                keychainAccount: nextProfile.id
            )
        else {
            isManagingProfiles = false
            statusIsError = true
            statusMessage = "无法编码 AI 配置"
            return
        }
        let profilesStore = self.profilesStore
        let persister = persistConfigImpl
        let runtimeSet = makeRuntimeKeySetter()
        let deleted = deletedProfile
        let next = nextProfile
        let nextProfiles = remainingProfiles
        let nextDocument = newDocument

        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> LLMProfileOperationOutcome in
                let previousFile = profilesStore.loadResult()
                if case .failure(let message) = previousFile {
                    return .failure(message)
                }
                let nextKey: String?
                switch Self.readKeychainResult(profilesStore, account: next.id) {
                case .value(let value):
                    nextKey = value
                case .missing:
                    nextKey = nil
                case .failure(let message):
                    return .failure("读取 Keychain 失败：\(message)")
                }
                let previousOldKey: String?
                switch Self.readKeychainResult(profilesStore, account: deleted.id) {
                case .value(let value):
                    previousOldKey = value
                case .missing:
                    previousOldKey = nil
                case .failure(let message):
                    return .failure("读取 Keychain 失败：\(message)")
                }
                do {
                    try profilesStore.keychain.delete(account: deleted.id)
                } catch {
                    Self.restoreKeychain(
                        profilesStore,
                        account: deleted.id,
                        previous: previousOldKey
                    )
                    return .failure("删除 Keychain 记录失败：\(error.localizedDescription)")
                }
                do {
                    try profilesStore.save(nextDocument)
                } catch {
                    Self.restoreKeychain(
                        profilesStore,
                        account: deleted.id,
                        previous: previousOldKey
                    )
                    return .failure(error.localizedDescription)
                }
                guard let nextKey else {
                    runtimeSet(nil)
                    return .success(key: "", missingKey: true)
                }
                runtimeSet(nextKey)
                let response = persister(materializedJSON)
                guard response.ok else {
                    Self.rollbackProfilesFile(profilesStore, previous: previousFile)
                    Self.restoreKeychain(
                        profilesStore,
                        account: deleted.id,
                        previous: previousOldKey
                    )
                    runtimeSet(previousOldKey)
                    return .failure(response.errorMessage ?? "删除配置方案失败")
                }
                return .success(key: nextKey, missingKey: false)
            }.value
            guard let self else { return }
            self.isManagingProfiles = false
            switch outcome {
            case .success(let nextKey, let missingKey):
                var newConfig = currentConfig
                next.applying(to: &newConfig)
                newConfig.api_key = nextKey
                newConfig.keychain_account = next.id
                self.isApplyingLoadedConfig = true
                self.profiles = nextProfiles
                self.activeProfileID = next.id
                self.activeProfileName = next.displayName
                self.config = newConfig
                self.isApplyingLoadedConfig = false
                self.clearTestResult()
                if missingKey {
                    self.statusIsError = true
                    self.statusMessage =
                        "已删除配置方案「\(deleted.displayName)」，当前：\(next.displayName)（方案缺少 API Key，请填写后保存）"
                } else {
                    self.statusIsError = false
                    self.statusMessage = "已删除配置方案「\(deleted.displayName)」，当前：\(next.displayName)"
                }
            case .failure(let message):
                self.statusIsError = true
                self.statusMessage = message
            }
        }
    }

    /// Tests the saved `llm.toml` configuration via a tiny polish request on a background thread.
    /// Displays success + elapsed time or a Chinese error; the API key is never logged.
    public func testConnection() {
        guard !isBusy else { return }
        isTesting = true
        clearTestResult()
        let generation = testResultGeneration
        testTask?.cancel()
        let tester = runConnectionTestImpl
        let runtimeSet = makeRuntimeKeySetter()
        let profilesStore = self.profilesStore
        let draftKey = config.api_key
        let activeID = activeProfileID
        testTask = Task { [weak self] in
            let startedAt = CFAbsoluteTimeGetCurrent()
            let response = await Task.detached(priority: .userInitiated) {
                var effectiveKey = draftKey
                if Self.normalizedRuntimeKey(effectiveKey) == nil,
                    !activeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    let stored = Self.readKeychain(profilesStore, account: activeID)
                {
                    effectiveKey = stored
                }
                runtimeSet(effectiveKey)
                return tester()
            }.value
            let elapsedMs = UInt64(
                max(0, ((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
            )
            guard let self else { return }
            self.isTesting = false
            self.testTask = nil
            guard self.testResultGeneration == generation else { return }
            let outcome = Self.connectionTestOutcome(response: response, elapsedMs: elapsedMs)
            self.testSucceeded = outcome.ok
            self.testMessage = outcome.message
        }
    }

    private func refresh(successMessage: String?, testAfterLoad: Bool = false) {
        isLoading = true
        clearTestResult()
        let fetcher = fetchConfigImpl
        let persister = persistConfigImpl
        let profilesStore = self.profilesStore
        let runtimeSet = makeRuntimeKeySetter()
        let shouldPrimeRuntime = !fetchConfigWasInjected || runtimeKeySetterWasInjected
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> LLMRefreshSnapshot in
                let tracker = LLMRuntimeKeyTracker()
                let trackedSet: @Sendable (String?) -> Void = { key in
                    let normalized = Self.normalizedRuntimeKey(key)
                    runtimeSet(normalized)
                    tracker.lastKey = normalized
                }
                if shouldPrimeRuntime {
                    Self.primeRuntimeKeyBeforeFetch(
                        store: profilesStore,
                        setRuntimeKey: trackedSet
                    )
                }
                let loaded = fetcher()
                guard let config = loaded.config else {
                    return LLMRefreshSnapshot(config: nil, error: loaded.error, bootstrap: nil)
                }
                let bootstrap = LLMProfilesBootstrapper.bootstrap(
                    loaded: config,
                    store: profilesStore,
                    persist: persister,
                    setRuntimeKey: trackedSet
                )
                if shouldPrimeRuntime {
                    let desired = Self.normalizedRuntimeKey(bootstrap.config.api_key)
                    if tracker.lastKey != desired {
                        trackedSet(desired)
                    }
                }
                return LLMRefreshSnapshot(
                    config: bootstrap.config,
                    error: nil,
                    bootstrap: bootstrap
                )
            }.value
            guard let self else { return }
            self.isLoading = false
            self.loadTask = nil
            if let bootstrap = result.bootstrap {
                self.isApplyingLoadedConfig = true
                self.profiles = bootstrap.profiles
                self.activeProfileID = bootstrap.activeProfileID
                self.activeProfileName = bootstrap.activeProfileName
                self.config = bootstrap.config
                self.isApplyingLoadedConfig = false
                self.isLoaded = true
                if let warning = bootstrap.warning {
                    self.statusIsError = true
                    self.statusMessage = warning
                } else if let successMessage {
                    self.statusIsError = false
                    self.statusMessage = successMessage
                } else if bootstrap.migrated {
                    self.statusIsError = false
                    self.statusMessage = "API Key 已迁移到 macOS Keychain，并同步 llm.toml"
                } else {
                    self.statusIsError = false
                    self.statusMessage = nil
                }
            } else {
                self.isLoaded = false
                self.statusIsError = true
                self.statusMessage = result.error ?? "读取 AI 配置失败"
            }
            if testAfterLoad {
                self.testConnection()
            }
        }
    }

    private func makeRuntimeKeySetter() -> RuntimeKeySetter {
        let injected = injectedRuntimeKeySetter
        let real = usesRealFFI
        return { key in
            let normalized = Self.normalizedRuntimeKey(key)
            if let injected {
                injected(normalized)
            }
            if real {
                LLMConfigCodec.setRuntimeAPIKey(normalized)
            }
        }
    }

    private nonisolated static func normalizedRuntimeKey(_ key: String?) -> String? {
        guard let key else { return nil }
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : key
    }

    private nonisolated static func primeRuntimeKeyBeforeFetch(
        store _: LLMProfilesStore,
        setRuntimeKey: @Sendable (String?) -> Void
    ) {
        // Do not touch Keychain before `llm.toml` is fetched: the bootstrap step resolves an
        // inline api_key without SecItem access (avoiding SecurityAgent on locked/ad-hoc items)
        // and syncs the resolved runtime key immediately afterwards.
        setRuntimeKey(nil)
    }

    private func resolvedActiveProfileName(fallback: String) -> String {
        let trimmed = activeProfileName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let fallbackTrimmed = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallbackTrimmed.isEmpty ? "默认配置" : fallbackTrimmed
    }

    private static func duplicateProfileNameError(
        name: String,
        excludingID: String?,
        profiles: [LLMProviderProfile]
    ) -> String? {
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines)
        for profile in profiles where profile.id != excludingID {
            if profile.displayName == normalized {
                return "方案名称已存在"
            }
        }
        return nil
    }

    private static func nextCopyProfileName(base: String, existing: [String]) -> String {
        let stem = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedStem = stem.isEmpty ? "默认配置" : stem
        let names = Set(existing.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        let first = "\(resolvedStem) 副本"
        if !names.contains(first) { return first }
        var index = 2
        while names.contains("\(first) \(index)") {
            index += 1
        }
        return "\(first) \(index)"
    }

    private nonisolated static func readKeychain(_ store: LLMProfilesStore, account: String)
        -> String?
    {
        store.keychain.readResult(account: account).value
    }

    private nonisolated static func readKeychainResult(
        _ store: LLMProfilesStore,
        account: String
    ) -> LLMKeychainReadResult {
        store.keychain.readResult(account: account)
    }

    private nonisolated static func restoreKeychain(
        _ store: LLMProfilesStore,
        account: String,
        previous: String?
    ) {
        if let previous {
            try? store.keychain.set(previous, account: account)
        } else {
            try? store.keychain.delete(account: account)
        }
    }

    private nonisolated static func rollbackProfilesFile(
        _ store: LLMProfilesStore,
        previous: LLMProfilesLoadResult
    ) {
        switch previous {
        case .document(let document):
            try? store.save(document)
        case .missing:
            try? store.delete()
        case .failure:
            // Unreadable/corrupt file: do not overwrite or delete during rollback.
            break
        }
    }

    private nonisolated static func materializedConfigJSON(
        config: LLMConfigDTO,
        profile: LLMProviderProfile,
        keychainAccount: String
    ) -> String? {
        var materialized = config
        profile.applying(to: &materialized)
        materialized.api_key = ""
        materialized.keychain_account = keychainAccount
        return LLMConfigCodec.encodeConfig(materialized)
    }

    private func makeDraftSavePlan() -> LLMDraftSavePlanResult {
        if let validationError = LLMConfigValidator.validationError(for: config) {
            return .failure(validationError)
        }
        let currentConfig = config
        let existingProfiles = profiles
        let existingActiveID = activeProfileID
        let profileName: String
        let profileID: String
        var updatedProfiles: [LLMProviderProfile]
        if let index = existingProfiles.firstIndex(where: { $0.id == existingActiveID }) {
            profileName = resolvedActiveProfileName(fallback: existingProfiles[index].name)
            profileID = existingProfiles[index].id
            if let error = Self.duplicateProfileNameError(
                name: profileName,
                excludingID: profileID,
                profiles: existingProfiles
            ) {
                return .failure(error)
            }
            var list = existingProfiles
            list[index] = LLMProviderProfile(
                id: profileID, name: profileName, config: currentConfig)
            updatedProfiles = list
        } else {
            profileName = resolvedActiveProfileName(fallback: "默认配置")
            let account = currentConfig.keychain_account
                .trimmingCharacters(in: .whitespacesAndNewlines)
            profileID = account.isEmpty ? UUID().uuidString : account
            if let error = Self.duplicateProfileNameError(
                name: profileName,
                excludingID: profileID,
                profiles: existingProfiles
            ) {
                return .failure(error)
            }
            let profile = LLMProviderProfile(
                id: profileID, name: profileName, config: currentConfig)
            if let index = existingProfiles.firstIndex(where: { $0.id == profileID }) {
                var list = existingProfiles
                list[index] = profile
                updatedProfiles = list
            } else {
                updatedProfiles = existingProfiles + [profile]
            }
        }
        guard let profile = updatedProfiles.first(where: { $0.id == profileID }) else {
            return .failure("无法更新配置方案")
        }
        let document = LLMProfilesDocument(active_profile_id: profileID, profiles: updatedProfiles)
        guard
            let json = Self.materializedConfigJSON(
                config: currentConfig,
                profile: profile,
                keychainAccount: profileID
            )
        else {
            return .failure("无法编码 AI 配置")
        }
        return .success(
            LLMDraftSavePlan(
                config: currentConfig,
                profile: profile,
                profiles: updatedProfiles,
                document: document,
                materializedJSON: json
            )
        )
    }

    private nonisolated static func performDraftSave(
        plan: LLMDraftSavePlan,
        store: LLMProfilesStore,
        persist: ConfigPersister,
        runtimeSet: RuntimeKeySetter
    ) -> LLMSaveProfileOutcome {
        let previousFile = store.loadResult()
        if case .failure(let message) = previousFile {
            return .failure(message)
        }
        let previousKeyResult = readKeychainResult(store, account: plan.profile.id)
        let previousKey: String?
        switch previousKeyResult {
        case .value(let value):
            previousKey = value
        case .missing:
            previousKey = nil
        case .failure(let message):
            return .failure("读取 Keychain 失败：\(message)")
        }
        do {
            try store.keychain.set(plan.config.api_key, account: plan.profile.id)
        } catch {
            return .failure("API Key 写入 Keychain 失败：\(error.localizedDescription)")
        }
        runtimeSet(plan.config.api_key)
        do {
            try store.save(plan.document)
        } catch {
            restoreKeychain(store, account: plan.profile.id, previous: previousKey)
            runtimeSet(previousKey)
            return .failure(error.localizedDescription)
        }
        let response = persist(plan.materializedJSON)
        guard response.ok else {
            rollbackProfilesFile(store, previous: previousFile)
            restoreKeychain(store, account: plan.profile.id, previous: previousKey)
            runtimeSet(previousKey)
            return .failure(response.errorMessage ?? "保存 AI 配置失败")
        }
        return .success(
            profile: plan.profile,
            profiles: plan.profiles,
            activeProfileID: plan.profile.id
        )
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

    private nonisolated static func runConnectionTest() -> LLMFfiResponse {
        "polish".withCString { taskC in
            "你好".withCString { textC in
                LLMConfigCodec.decode(chime_llm_apply(taskC, textC, nil, nil))
            }
        }
    }

    /// Pure formatting for the connection-test result (unit-testable without FFI).
    static func connectionTestOutcome(response: LLMFfiResponse, elapsedMs: UInt64)
        -> (ok: Bool, message: String)
    {
        if response.ok {
            return (true, "连接成功 · \(elapsedMs) ms")
        }
        let detail = response.errorMessage ?? "连接失败"
        return (false, detail)
    }
}
