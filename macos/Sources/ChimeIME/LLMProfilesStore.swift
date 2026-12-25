import Darwin
import Foundation
import Security

// MARK: - Keychain

public struct LLMKeychainError: Error, LocalizedError, Equatable, Sendable {
    public let status: Int32

    public init(status: Int32) {
        self.status = status
    }

    public var errorDescription: String? {
        let message = SecCopyErrorMessageString(OSStatus(status), nil) as String?
        if let message {
            return "Keychain 操作失败：\(message)"
        }
        return "Keychain 操作失败（\(status)）"
    }
}

public protocol LLMKeychainBackend: Sendable {
    func set(_ value: String, service: String, account: String) throws
    func get(service: String, account: String) throws -> String?
    func delete(service: String, account: String) throws
}

/// Security.framework generic-password backend using the frozen Chime service name.
public struct SecurityKeychainBackend: LLMKeychainBackend, Sendable {
    public init() {}

    public func set(_ value: String, service: String, account: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return
            }
            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
                if retryStatus == errSecSuccess {
                    return
                }
                throw LLMKeychainError(status: retryStatus)
            }
            throw LLMKeychainError(status: addStatus)
        }
        throw LLMKeychainError(status: updateStatus)
    }

    public func get(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            // Read-only fallback paths must return promptly when the login keychain is
            // locked instead of opening SecurityAgent over the host app.
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw LLMKeychainError(status: status)
        }
        guard let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public func delete(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw LLMKeychainError(status: status)
    }
}

public enum LLMKeychainReadResult: Equatable, Sendable {
    case missing
    case value(String)
    case failure(String)

    public var value: String? {
        if case .value(let value) = self { return value }
        return nil
    }
}

public struct LLMKeychainStore: Sendable {
    public static let service = "app.tyrchen.inputmethod.Chime.llm"

    public let backend: any LLMKeychainBackend

    public init(backend: any LLMKeychainBackend = SecurityKeychainBackend()) {
        self.backend = backend
    }

    public func set(_ value: String, account: String) throws {
        try backend.set(value, service: Self.service, account: account)
    }

    public func get(account: String) throws -> String? {
        try backend.get(service: Self.service, account: account)
    }

    public func delete(account: String) throws {
        try backend.delete(service: Self.service, account: account)
    }

    /// Distinguishes a missing entry from a Keychain read error.
    public func readResult(account: String) -> LLMKeychainReadResult {
        do {
            guard let value = try get(account: account),
                !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                return .missing
            }
            return .value(value)
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}

// MARK: - Profiles model

/// Connection fields for one provider profile. Global behavior fields (enabled / hotkey /
/// auto-pinyin) stay on `LLMConfigDTO` and are shared across profiles.
public struct LLMProviderProfile: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var base_url: String
    public var model: String
    public var temperature: Double
    public var max_tokens: UInt32
    public var timeout_ms: UInt64
    public var streaming: Bool

    public init(
        id: String = UUID().uuidString,
        name: String,
        base_url: String,
        model: String,
        temperature: Double,
        max_tokens: UInt32,
        timeout_ms: UInt64,
        streaming: Bool
    ) {
        self.id = id
        self.name = name
        self.base_url = base_url
        self.model = model
        self.temperature = temperature
        self.max_tokens = max_tokens
        self.timeout_ms = timeout_ms
        self.streaming = streaming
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
            streaming: config.streaming
        )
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

    /// Copies only connection fields onto a config, leaving global fields untouched.
    public func applying(to config: inout LLMConfigDTO) {
        config.base_url = base_url
        config.model = model
        config.temperature = temperature
        config.max_tokens = max_tokens
        config.timeout_ms = timeout_ms
        config.streaming = streaming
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

/// Persists non-secret provider profiles as `llm_profiles.json` (atomic, 0600).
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
    public let keychain: LLMKeychainStore
    private let fileManager: FileManager

    public init(
        fileURL: URL = LLMProfilesStore.defaultFileURL,
        keychain: LLMKeychainStore = LLMKeychainStore(),
        fileManager: FileManager = .default
    ) {
        self.fileURL = fileURL
        self.keychain = keychain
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
    /// Loads profiles / migrates legacy plaintext `llm.toml` config into Keychain + profiles.
    ///
    /// Runs off the main thread. Never logs or returns the API key in error messages.
    public static func bootstrap(
        loaded: LLMConfigDTO,
        store: LLMProfilesStore,
        persist: @Sendable (String) -> LLMFfiResponse,
        setRuntimeKey: (@Sendable (String?) -> Void)? = nil
    ) -> LLMProfilesBootstrapOutcome {
        let loadedAccount = loaded.keychain_account.trimmingCharacters(in: .whitespacesAndNewlines)
        let loadedKey = loaded.api_key
        let hasLoadedKey = !loadedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let loadResult = store.loadResult()
        var corruptWarning: String?
        if case .failure(let message) = loadResult {
            if let backup = store.backupCorruptFile() {
                corruptWarning = "配置方案文件损坏，已备份为 \(backup.lastPathComponent)"
            } else {
                corruptWarning = "配置方案文件损坏：\(message)"
            }
        }

        // Existing profiles file is the source of truth: apply active connection fields + key,
        // preserve global fields, and materialize/repair llm.toml when it diverges.
        if case .document(let doc) = loadResult,
            let activeIndex = doc.profiles.firstIndex(where: { $0.id == doc.active_profile_id })
                ?? doc.profiles.indices.first
        {
            let active = doc.profiles[activeIndex]
            var config = loaded
            active.applying(to: &config)

            var warning: String?
            let loadedMatchesActiveAccount = loadedAccount.isEmpty || loadedAccount == active.id
            let plaintextFallbackKey: String? =
                (loadedMatchesActiveAccount && hasLoadedKey)
                ? loadedKey
                : nil

            // When `llm.toml` already carries an inline key for the active profile, use it
            // directly and skip SecItemCopyMatching: a locked/ad-hoc-signed Keychain item would
            // otherwise pop SecurityAgent on every launch/build. Keychain lookup remains the
            // fallback for the legacy empty-api_key mode.
            let usePlaintextKey =
                !loadedAccount.isEmpty && loadedAccount == active.id && hasLoadedKey
            let activeKeyResult: LLMKeychainReadResult =
                usePlaintextKey
                ? .value(loadedKey)
                : store.keychain.readResult(account: active.id)
            let activeKey: String?
            switch activeKeyResult {
            case .value(let value):
                activeKey = value
            case .missing:
                activeKey = nil
            case .failure:
                activeKey = nil
                warning = "读取 Keychain 失败：已使用 llm.toml 回退"
            }

            let resolvedKey = activeKey ?? plaintextFallbackKey ?? ""
            var keychainReady = activeKey != nil && !usePlaintextKey
            var migrated = false

            if activeKey == nil, case .missing = activeKeyResult,
                let fallback = plaintextFallbackKey
            {
                do {
                    try store.keychain.set(fallback, account: active.id)
                    keychainReady = true
                    migrated = true
                } catch {
                    warning = Self.mergeWarning(
                        warning,
                        "API Key 写入 Keychain 失败：已保留 llm.toml 明文回退"
                    )
                }
            }

            config.api_key = resolvedKey
            config.keychain_account = active.id

            let loadedKeyTrimmed = loadedKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let fieldsMatch = Self.connectionFieldsMatch(active, config: loaded)
            let accountMatches = loadedAccount == active.id
            let keyFileConsistent: Bool
            if let activeKey, activeKey == resolvedKey {
                keyFileConsistent = loadedKeyTrimmed.isEmpty || loadedKey == activeKey
            } else {
                keyFileConsistent = false
            }
            let consistent = fieldsMatch && accountMatches && keyFileConsistent && !migrated

            if !consistent, keychainReady,
                !resolvedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                var materialized = config
                materialized.api_key = ""
                materialized.keychain_account = active.id
                if let json = LLMConfigCodec.encodeConfig(materialized) {
                    setRuntimeKey?(resolvedKey)
                    let response = persist(json)
                    if response.ok {
                        migrated = true
                    } else {
                        warning = Self.mergeWarning(
                            warning,
                            response.errorMessage ?? "同步 llm.toml 失败"
                        )
                    }
                } else {
                    warning = Self.mergeWarning(warning, "无法编码 AI 配置")
                }
            }

            return LLMProfilesBootstrapOutcome(
                config: config,
                profiles: doc.profiles,
                activeProfileID: active.id,
                activeProfileName: active.displayName,
                warning: warning,
                migrated: migrated
            )
        }

        // First run / missing or corrupt profiles file: create the default profile.
        let accountID = loadedAccount.isEmpty ? UUID().uuidString : loadedAccount
        var resolvedKey = hasLoadedKey ? loadedKey : ""
        var warning = corruptWarning
        if resolvedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            switch store.keychain.readResult(account: accountID) {
            case .value(let stored):
                resolvedKey = stored
            case .missing:
                break
            case .failure:
                warning = Self.mergeWarning(warning, "读取 Keychain 失败：已保留 llm.toml 明文回退")
            }
        }

        let name = "默认配置"
        let profile = LLMProviderProfile(id: accountID, name: name, config: loaded)
        let profiles = [profile]
        let document = LLMProfilesDocument(active_profile_id: accountID, profiles: profiles)

        var config = loaded
        config.keychain_account = accountID
        config.api_key = resolvedKey

        var keychainReady = false
        if !resolvedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            do {
                try store.keychain.set(resolvedKey, account: accountID)
                keychainReady = true
            } catch {
                warning = Self.mergeWarning(
                    warning,
                    "API Key 写入 Keychain 失败：已保留 llm.toml 明文回退"
                )
            }
        }

        var profilesSaved = false
        do {
            try store.save(document)
            profilesSaved = true
        } catch {
            warning = Self.mergeWarning(warning, "保存配置方案失败：\(error.localizedDescription)")
        }

        // Materialize llm.toml with empty api_key + keychain_account only once the key is safely
        // in Keychain and the profiles file exists; FFI validates using the Keychain secret.
        var didMigrateKey = false
        if keychainReady, profilesSaved {
            var materialized = config
            materialized.api_key = ""
            materialized.keychain_account = accountID
            if let json = LLMConfigCodec.encodeConfig(materialized) {
                setRuntimeKey?(resolvedKey)
                let response = persist(json)
                if !response.ok {
                    warning = Self.mergeWarning(
                        warning,
                        response.errorMessage ?? "迁移 llm.toml 失败"
                    )
                } else {
                    didMigrateKey = true
                }
            } else {
                warning = Self.mergeWarning(warning, "无法编码 AI 配置")
            }
        }

        // Memory always keeps the resolved key for the form; llm.toml holds the empty-key copy.
        config.api_key = resolvedKey
        config.keychain_account = accountID
        return LLMProfilesBootstrapOutcome(
            config: config,
            profiles: profiles,
            activeProfileID: accountID,
            activeProfileName: name,
            warning: warning,
            migrated: didMigrateKey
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
        if existing.contains(new) { return existing }
        return "\(existing)；\(new)"
    }
}
