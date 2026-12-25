import Darwin
import Foundation

// MARK: - Profiles model

/// Connection fields + API key for one provider profile. Global behavior fields (enabled /
/// hotkey / auto-pinyin) stay on `LLMConfigDTO` and are shared across profiles.
/// API keys are stored in `llm_profiles.json` (0600) and materialized inline into `llm.toml`
/// (0600); no macOS Keychain is used.
public struct LLMProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var base_url: String
    public var model: String
    public var temperature: Double
    public var max_tokens: UInt32
    public var timeout_ms: UInt64
    public var streaming: Bool
    /// Per-profile API key (plaintext, 0600 profiles file).
    public var api_key: String

    public init(
        id: String = UUID().uuidString,
        name: String,
        base_url: String,
        model: String,
        temperature: Double,
        max_tokens: UInt32,
        timeout_ms: UInt64,
        streaming: Bool,
        api_key: String = ""
    ) {
        self.id = id
        self.name = name
        self.base_url = base_url
        self.model = model
        self.temperature = temperature
        self.max_tokens = max_tokens
        self.timeout_ms = timeout_ms
        self.streaming = streaming
        self.api_key = api_key
    }

    public init(id: String = UUID().uuidString, name: String, config: LLMConfigDTO) {
        self.init(
            id: id,
            name: name,
            base_url: config.base_url,
            model: config.model,
            temperature: config.temperature,
            max_tokens: config.max_tokens,
            timeout_ms: config.timeout_ms,
            streaming: config.streaming,
            api_key: config.api_key
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, base_url, model, temperature, max_tokens, timeout_ms, streaming, api_key
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.base_url = try c.decode(String.self, forKey: .base_url)
        self.model = try c.decode(String.self, forKey: .model)
        self.temperature = try c.decode(Double.self, forKey: .temperature)
        self.max_tokens = try c.decode(UInt32.self, forKey: .max_tokens)
        self.timeout_ms = try c.decode(UInt64.self, forKey: .timeout_ms)
        self.streaming = try c.decode(Bool.self, forKey: .streaming)
        // Backward compatible with legacy profiles.json files that stored no key.
        self.api_key = try c.decodeIfPresent(String.self, forKey: .api_key) ?? ""
    }

    /// Consistent user-facing display name for empty/missing names.
    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "默认配置" : trimmed
    }

    /// Picker label combining the display name with model (or host fallback).
    public var pickerLabel: String {
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !model.isEmpty {
            return "\(displayName) · \(model)"
        }
        if let host = URL(string: base_url)?.host, !host.isEmpty {
            return "\(displayName) · \(host)"
        }
        return displayName
    }

    /// Copies connection fields and the profile API key onto a config, leaving global fields
    /// (enabled / hotkey / auto-pinyin) untouched.
    public func applying(to config: inout LLMConfigDTO) {
        config.base_url = base_url
        config.model = model
        config.temperature = temperature
        config.max_tokens = max_tokens
        config.timeout_ms = timeout_ms
        config.streaming = streaming
        config.api_key = api_key
    }

    public func withAPIKey(_ key: String) -> LLMProviderProfile {
        var copy = self
        copy.api_key = key
        return copy
    }
}

public struct LLMProfilesDocument: Codable, Sendable, Equatable {
    public var active_profile_id: String
    public var profiles: [LLMProviderProfile]

    public init(active_profile_id: String, profiles: [LLMProviderProfile]) {
        self.active_profile_id = active_profile_id
        self.profiles = profiles
    }

    /// Returns a Chinese validation message for a corrupt/inconsistent document.
    public func validationError() -> String? {
        guard !profiles.isEmpty else {
            return "配置方案文件至少需要一个方案"
        }
        let ids = profiles.map(\.id)
        guard ids.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return "配置方案缺少有效标识"
        }
        guard Set(ids).count == ids.count else {
            return "配置方案标识重复"
        }
        guard profiles.contains(where: { $0.id == active_profile_id }) else {
            return "当前配置方案不存在"
        }
        return nil
    }
}

public enum LLMProfilesError: Error, LocalizedError, Equatable, Sendable {
    case invalidDocument(String)
    case io(String)

    public var errorDescription: String? {
        switch self {
        case .invalidDocument(let message), .io(let message):
            return message
        }
    }
}

public enum LLMProfilesLoadResult: Equatable, Sendable {
    case missing
    case document(LLMProfilesDocument)
    case failure(String)
}

/// Persists provider profiles (including per-profile plaintext API keys) as
/// `llm_profiles.json` (atomic, 0600).
public final class LLMProfilesStore: @unchecked Sendable {
    public static var defaultFileURL: URL {
        let home =
            ProcessInfo.processInfo.environment["HOME"]
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? NSHomeDirectory()
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/Chime/llm_profiles.json")
    }

    public let fileURL: URL
    private let fileManager: FileManager

    public init(
        fileURL: URL = LLMProfilesStore.defaultFileURL,
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    public func loadResult() -> LLMProfilesLoadResult {
        guard fileManager.fileExists(atPath: fileURL.path) else { return .missing }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            return .failure("读取配置方案失败：\(error.localizedDescription)")
        }
        let document: LLMProfilesDocument
        do {
            document = try JSONDecoder().decode(LLMProfilesDocument.self, from: data)
        } catch {
            return .failure("解析配置方案失败：\(error.localizedDescription)")
        }
        if let validationError = document.validationError() {
            return .failure(validationError)
        }
        return .document(document)
    }

    public func load() throws -> LLMProfilesDocument? {
        switch loadResult() {
        case .missing:
            return nil
        case .document(let document):
            return document
        case .failure(let message):
            throw LLMProfilesError.invalidDocument(message)
        }
    }

    /// Copies a corrupt/unreadable profiles file to `llm_profiles.json.corrupt-<timestamp>`
    /// with 0600 permissions. Returns the backup URL, or nil when backup fails.
    public func backupCorruptFile() -> URL? {
        guard fileManager.fileExists(atPath: fileURL.path) else { return nil }
        let directory = fileURL.deletingLastPathComponent()
        let baseName = "\(fileURL.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))"
        var candidate = directory.appendingPathComponent(baseName)
        var suffix = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(suffix)")
            suffix += 1
        }
        do {
            try fileManager.copyItem(at: fileURL, to: candidate)
            try? fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: candidate.path
            )
            return candidate
        } catch {
            return nil
        }
    }

    public func save(_ document: LLMProfilesDocument) throws {
        if let validationError = document.validationError() {
            throw LLMProfilesError.invalidDocument(validationError)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
        let data: Data
        do {
            data = try encoder.encode(document)
        } catch {
            throw LLMProfilesError.io("编码配置方案失败：\(error.localizedDescription)")
        }

        let directory = fileURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LLMProfilesError.io("创建配置方案目录失败：\(error.localizedDescription)")
        }
        let tempURL = directory.appendingPathComponent(
            ".\(fileURL.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp"
        )
        var payload = data
        payload.append(0x0A)
        do {
            try payload.write(to: tempURL, options: [])
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: tempURL.path
            )
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw LLMProfilesError.io("写入配置方案失败：\(error.localizedDescription)")
        }
        if rename(tempURL.path, fileURL.path) != 0 {
            let code = errno
            try? fileManager.removeItem(at: tempURL)
            throw LLMProfilesError.io("保存配置方案失败：\(String(cString: strerror(code)))")
        }
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func delete() throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        do {
            try fileManager.removeItem(at: fileURL)
        } catch {
            throw LLMProfilesError.io("删除配置方案失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - Bootstrap / migration

public struct LLMProfilesBootstrapOutcome: Sendable, Equatable {
    public let config: LLMConfigDTO
    public let profiles: [LLMProviderProfile]
    public let activeProfileID: String
    public let activeProfileName: String
    public let warning: String?
    public let migrated: Bool

    public init(
        config: LLMConfigDTO,
        profiles: [LLMProviderProfile],
        activeProfileID: String,
        activeProfileName: String,
        warning: String?,
        migrated: Bool
    ) {
        self.config = config
        self.profiles = profiles
        self.activeProfileID = activeProfileID
        self.activeProfileName = activeProfileName
        self.warning = warning
        self.migrated = migrated
    }
}

public enum LLMProfilesBootstrapper {
    /// Loads profiles and syncs the active profile's connection fields + inline API key into
    /// `llm.toml`. Plaintext only: no Keychain lookup or SecItem access is performed.
    public static func bootstrap(
        loaded: LLMConfigDTO,
        store: LLMProfilesStore,
        persist: @Sendable (String) -> LLMFfiResponse,
        setRuntimeKey: (@Sendable (String?) -> Void)? = nil
    ) -> LLMProfilesBootstrapOutcome {
        let loadResult = store.loadResult()
        var warning: String?
        if case .failure(let message) = loadResult {
            if let backup = store.backupCorruptFile() {
                warning = "配置方案文件损坏，已备份为 \(backup.lastPathComponent)（\(message)）"
            } else {
                warning = "配置方案文件损坏：\(message)"
            }
        }

        // Existing profiles file is the source of truth for connection fields and profile keys.
        if case .document(var doc) = loadResult,
            let activeIndex = doc.profiles.firstIndex(where: { $0.id == doc.active_profile_id })
                ?? doc.profiles.indices.first
        {
            var active = doc.profiles[activeIndex]
            var config = loaded
            active.applying(to: &config)

            let loadedKeyTrimmed = loaded.api_key.trimmingCharacters(in: .whitespacesAndNewlines)
            let originalActiveKey = active.api_key
            let activeKeyTrimmed = active.api_key.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedKey = activeKeyTrimmed.isEmpty ? loaded.api_key : active.api_key
            config.api_key = resolvedKey
            let profilesChanged = originalActiveKey != resolvedKey
            if profilesChanged {
                active.api_key = resolvedKey
                doc.profiles[activeIndex] = active
            }

            let fieldsMatch = Self.connectionFieldsMatch(active, config: loaded)
            let keyMatches =
                loadedKeyTrimmed
                == resolvedKey.trimmingCharacters(
                    in: .whitespacesAndNewlines)
            let consistent = fieldsMatch && keyMatches && !profilesChanged
            var migrated = false

            if profilesChanged {
                do {
                    try store.save(doc)
                    migrated = true
                } catch {
                    warning = Self.mergeWarning(warning, "保存配置方案失败：\(error.localizedDescription)")
                }
            }

            if !consistent, let json = LLMConfigCodec.encodeConfig(config) {
                setRuntimeKey?(
                    resolvedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? nil : resolvedKey)
                let response = persist(json)
                if response.ok {
                    migrated = true
                } else {
                    warning = Self.mergeWarning(
                        warning,
                        response.errorMessage ?? "同步 llm.toml 失败"
                    )
                }
            }
            config.api_key = resolvedKey
            return LLMProfilesBootstrapOutcome(
                config: config,
                profiles: doc.profiles,
                activeProfileID: active.id,
                activeProfileName: active.displayName,
                warning: warning,
                migrated: migrated
            )
        }

        // First run / missing or corrupt profiles file: create a profile from llm.toml. The
        // inline api_key stays in both files (0600); no Keychain migration is needed.
        let accountID = UUID().uuidString
        let profile = LLMProviderProfile(
            id: accountID,
            name: "默认配置",
            base_url: loaded.base_url,
            model: loaded.model,
            temperature: loaded.temperature,
            max_tokens: loaded.max_tokens,
            timeout_ms: loaded.timeout_ms,
            streaming: loaded.streaming,
            api_key: loaded.api_key
        )
        let document = LLMProfilesDocument(active_profile_id: accountID, profiles: [profile])
        var config = loaded
        config.api_key = loaded.api_key
        var profilesSaved = false
        do {
            try store.save(document)
            profilesSaved = true
        } catch {
            warning = Self.mergeWarning(warning, "保存配置方案失败：\(error.localizedDescription)")
        }
        if profilesSaved, !loaded.api_key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            setRuntimeKey?(loaded.api_key)
        }
        let hasKey = !loaded.api_key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return LLMProfilesBootstrapOutcome(
            config: config,
            profiles: [profile],
            activeProfileID: accountID,
            activeProfileName: "默认配置",
            warning: warning,
            migrated: profilesSaved && hasKey
        )
    }

    private static func connectionFieldsMatch(
        _ profile: LLMProviderProfile,
        config: LLMConfigDTO
    ) -> Bool {
        profile.base_url == config.base_url
            && profile.model == config.model
            && abs(profile.temperature - config.temperature) < 0.0001
            && profile.max_tokens == config.max_tokens
            && profile.timeout_ms == config.timeout_ms
            && profile.streaming == config.streaming
    }

    private static func mergeWarning(_ existing: String?, _ new: String) -> String {
        guard let existing, !existing.isEmpty else { return new }
        return "\(existing)；\(new)"
    }
}
