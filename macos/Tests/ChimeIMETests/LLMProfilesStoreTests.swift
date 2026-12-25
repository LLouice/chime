import CChimeFFI
import Foundation
import XCTest

@testable import ChimeIME

// MARK: - Test doubles shared with other LLM tests

final class LLMTestKeychainBackend: LLMKeychainBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var services: Set<String> = []
    private var failSet = false
    private var failGet = false
    private var failDelete = false
    private var _setCalls = 0
    private var _getCalls = 0
    private var _deleteCalls = 0

    func setFailures(set: Bool = false, get: Bool = false, delete: Bool = false) {
        lock.lock()
        failSet = `set`
        failGet = get
        failDelete = delete
        lock.unlock()
    }

    func seed(_ value: String?, for account: String) {
        lock.lock()
        if let value {
            storage[account] = value
        } else {
            storage.removeValue(forKey: account)
        }
        lock.unlock()
    }

    func value(for account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    var storageSnapshot: [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var observedServices: Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return services
    }

    var setCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _setCalls
    }

    var deleteCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _deleteCalls
    }

    var getCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _getCalls
    }

    func set(_ value: String, service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        services.insert(service)
        _setCalls += 1
        if failSet { throw LLMKeychainError(status: -1) }
        storage[account] = value
    }

    func get(service: String, account: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        services.insert(service)
        _getCalls += 1
        if failGet { throw LLMKeychainError(status: -2) }
        return storage[account]
    }

    func delete(service: String, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        services.insert(service)
        _deleteCalls += 1
        if failDelete { throw LLMKeychainError(status: -3) }
        storage.removeValue(forKey: account)
    }
}

struct LLMTestProfilesContext: Sendable {
    let directory: URL
    let fileURL: URL
    let backend: LLMTestKeychainBackend
    let keychain: LLMKeychainStore
    let store: LLMProfilesStore

    init() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chime-llm-profiles-\(UUID().uuidString)", isDirectory: true)
        let file = dir.appendingPathComponent("llm_profiles.json")
        let backend = LLMTestKeychainBackend()
        let keychain = LLMKeychainStore(backend: backend)
        self.directory = dir
        self.fileURL = file
        self.backend = backend
        self.keychain = keychain
        self.store = LLMProfilesStore(fileURL: file, keychain: keychain)
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }

    func readDocument() throws -> LLMProfilesDocument? {
        try store.load()
    }

    func readRawFile() throws -> String {
        try String(contentsOf: fileURL, encoding: .utf8)
    }

    func permissions() throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }
}

func makeLLMTestProfilesContext() -> LLMTestProfilesContext {
    LLMTestProfilesContext()
}

final class LLMProfileTestService: @unchecked Sendable {
    private let lock = NSLock()
    private var fetchConfig: LLMConfigDTO?
    private var fetchError: String?
    private var persistFailure: String?
    private let testResponse: LLMFfiResponse
    private let keychain: LLMKeychainStore?
    private var _fetchCalls = 0
    private var _persistCalls = 0
    private var _testCalls = 0
    private var _persistedJSONs: [String] = []

    init(
        fetchedConfig: LLMConfigDTO? = nil,
        fetchedError: String? = nil,
        persistFailure: String? = nil,
        testResponse: LLMFfiResponse = LLMFfiResponse(ok: true, text: "好", error: nil),
        keychain: LLMKeychainStore? = nil
    ) {
        self.fetchConfig = fetchedConfig
        self.fetchError = fetchedError
        self.persistFailure = persistFailure
        self.testResponse = testResponse
        self.keychain = keychain
    }

    func setFetch(_ config: LLMConfigDTO?, error: String? = nil) {
        lock.lock()
        fetchConfig = config
        fetchError = error
        lock.unlock()
    }

    func setPersistFailure(_ message: String?) {
        lock.lock()
        persistFailure = message
        lock.unlock()
    }

    func fetch() -> (config: LLMConfigDTO?, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        _fetchCalls += 1
        return (fetchConfig, fetchError)
    }

    func persist(_ json: String) -> LLMFfiResponse {
        lock.lock()
        defer { lock.unlock() }
        _persistCalls += 1
        _persistedJSONs.append(json)
        if let persistFailure {
            return LLMFfiResponse(ok: false, text: "", error: persistFailure)
        }
        if let keychain,
            let data = json.data(using: .utf8),
            var saved = try? JSONDecoder().decode(LLMConfigDTO.self, from: data)
        {
            if saved.api_key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                !saved.keychain_account.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                saved.api_key = (try? keychain.get(account: saved.keychain_account)) ?? ""
            }
            fetchConfig = saved
            fetchError = nil
        }
        return LLMFfiResponse(ok: true, text: "saved", error: nil)
    }

    func test() -> LLMFfiResponse {
        lock.lock()
        defer { lock.unlock() }
        _testCalls += 1
        return testResponse
    }

    var fetchCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _fetchCalls
    }

    var persistCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _persistCalls
    }

    var testCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _testCalls
    }

    var persistedJSONs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _persistedJSONs
    }

    var lastPersistedConfig: LLMConfigDTO? {
        lock.lock()
        let json = _persistedJSONs.last
        lock.unlock()
        guard let json, let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(LLMConfigDTO.self, from: data)
    }
}

final class LLMRuntimeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _keys: [String?] = []

    func record(_ event: String) {
        lock.lock()
        _events.append(event)
        lock.unlock()
    }

    func setKey(_ key: String?) {
        lock.lock()
        _events.append("runtime:\(key ?? "<nil>")")
        _keys.append(key)
        lock.unlock()
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _events
    }

    var keys: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return _keys
    }

    func reset() {
        lock.lock()
        _events.removeAll()
        _keys.removeAll()
        lock.unlock()
    }
}

@MainActor
func waitForLLMCondition(
    timeout: TimeInterval = 3,
    _ condition: @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline {
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}

final class LLMProfilesStoreTests: XCTestCase {
    private func legacyConfig(
        key: String = "sk-legacy",
        base: String = "https://legacy.example/v1",
        model: String = "legacy-model"
    ) -> LLMConfigDTO {
        var config = LLMConfigDTO.default
        config.enabled = true
        config.base_url = base
        config.api_key = key
        config.model = model
        config.temperature = 0.4
        config.max_tokens = 640
        config.timeout_ms = 18_000
        config.streaming = true
        config.action_hotkey = "control_return"
        config.auto_pinyin = false
        config.auto_pinyin_delay_ms = 700
        config.auto_pinyin_min_chars = 9
        return config
    }

    @MainActor
    private func makeStore(
        service: LLMProfileTestService,
        context: LLMTestProfilesContext,
        recorder: LLMRuntimeRecorder? = nil
    ) -> LLMSettingsStore {
        let runtimeSetter: LLMSettingsStore.RuntimeKeySetter?
        if let recorder {
            runtimeSetter = { key in recorder.setKey(key) }
        } else {
            runtimeSetter = nil
        }
        return LLMSettingsStore(
            fetchConfig: {
                recorder?.record("fetch")
                return service.fetch()
            },
            persistConfig: {
                recorder?.record("persist")
                return service.persist($0)
            },
            runConnectionTest: {
                recorder?.record("test")
                return service.test()
            },
            profilesFileURL: context.fileURL,
            keychain: context.keychain,
            runtimeKeySetter: runtimeSetter
        )
    }

    // MARK: - Keychain & profiles store

    func testRuntimeAPIKeyWrapperOverridesConfigJSONWithoutKeychain() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("chime-runtime-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("llm.toml").path
        let account = "missing-account-\(UUID().uuidString)"
        let toml = """
            enabled = true
            base_url = "http://127.0.0.1:8117/v1"
            api_key = ""
            keychain_account = "\(account)"
            model = "group/test"
            temperature = 0.3
            max_tokens = 512
            timeout_ms = 15000
            streaming = true
            action_hotkey = "option_return"
            auto_pinyin = true
            auto_pinyin_delay_ms = 300
            auto_pinyin_min_chars = 6
            """
        try toml.write(toFile: path, atomically: true, encoding: .utf8)
        defer { LLMConfigCodec.setRuntimeAPIKey(nil, configPath: path) }

        LLMConfigCodec.setRuntimeAPIKey("sk-runtime-key", configPath: path)
        let response = LLMConfigCodec.decodeConfig(
            path.withCString { chime_llm_config_json($0) }
        )
        XCTAssertTrue(response.ok)
        XCTAssertEqual(response.config?.api_key, "sk-runtime-key")
        XCTAssertEqual(response.config?.keychain_account, account)

        // Empty string also clears the override, falling back to the missing Keychain account.
        LLMConfigCodec.setRuntimeAPIKey("", configPath: path)
        let without = LLMConfigCodec.decodeConfig(
            path.withCString { chime_llm_config_json($0) }
        )
        XCTAssertFalse(without.ok)
    }

    func testKeychainStoreUsesFrozenServiceAndRoundTrips() throws {
        XCTAssertEqual(LLMKeychainStore.service, "app.tyrchen.inputmethod.Chime.llm")
        let backend = LLMTestKeychainBackend()
        let store = LLMKeychainStore(backend: backend)
        try store.set("sk-test-1", account: "account-1")
        XCTAssertEqual(try store.get(account: "account-1"), "sk-test-1")
        XCTAssertEqual(backend.observedServices, [LLMKeychainStore.service])

        try store.set("sk-test-2", account: "account-1")
        XCTAssertEqual(try store.get(account: "account-1"), "sk-test-2")
        try store.delete(account: "account-1")
        XCTAssertNil(try store.get(account: "account-1"))

        backend.setFailures(set: true)
        XCTAssertThrowsError(try store.set("sk-fail", account: "account-2"))
        backend.setFailures(get: true)
        XCTAssertThrowsError(try store.get(account: "account-2"))
        backend.setFailures(delete: true)
        XCTAssertThrowsError(try store.delete(account: "account-2"))
    }

    func testProfilesJSONRoundTripHasNoKeyAnd0600Permissions() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.2,
            max_tokens: 256,
            timeout_ms: 9_000,
            streaming: false
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.9,
            max_tokens: 1024,
            timeout_ms: 25_000,
            streaming: true
        )
        let document = LLMProfilesDocument(
            active_profile_id: "profile-a",
            profiles: [profileA, profileB]
        )
        try ctx.store.save(document)

        XCTAssertEqual(try ctx.readDocument(), document)
        XCTAssertEqual(try ctx.permissions(), 0o600)
        let raw = try ctx.readRawFile()
        XCTAssertFalse(raw.contains("api_key"))
        XCTAssertFalse(raw.contains("sk-"))

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        )
        XCTAssertEqual(Set(object.keys), ["active_profile_id", "profiles"])
        let profiles = try XCTUnwrap(object["profiles"] as? [[String: Any]])
        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(
            Set(profiles[0].keys),
            Set([
                "id", "name", "base_url", "model", "temperature", "max_tokens",
                "timeout_ms", "streaming",
            ])
        )
    }

    // MARK: - Bootstrap / migration pure logic

    func testBootstrapMigratesLegacyPlaintextToKeychainAndProfiles() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService()
        let loaded = legacyConfig()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) }
        )

        XCTAssertTrue(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(outcome.profiles.count, 1)
        XCTAssertEqual(outcome.activeProfileName, "默认配置")
        let activeID = outcome.activeProfileID
        XCTAssertFalse(activeID.isEmpty)
        XCTAssertEqual(outcome.profiles[0].id, activeID)
        XCTAssertEqual(outcome.profiles[0].base_url, loaded.base_url)
        XCTAssertEqual(outcome.profiles[0].model, loaded.model)
        XCTAssertEqual(outcome.profiles[0].temperature, loaded.temperature, accuracy: 0.0001)
        XCTAssertEqual(outcome.profiles[0].max_tokens, loaded.max_tokens)
        XCTAssertEqual(outcome.profiles[0].timeout_ms, loaded.timeout_ms)
        XCTAssertEqual(outcome.profiles[0].streaming, loaded.streaming)

        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")
        XCTAssertEqual(outcome.config.api_key, "sk-legacy")
        XCTAssertEqual(outcome.config.keychain_account, activeID)
        XCTAssertEqual(outcome.config.enabled, true)
        XCTAssertEqual(outcome.config.action_hotkey, "control_return")
        XCTAssertEqual(outcome.config.auto_pinyin, false)
        XCTAssertEqual(outcome.config.auto_pinyin_delay_ms, 700)
        XCTAssertEqual(outcome.config.auto_pinyin_min_chars, 9)

        let document = try XCTUnwrap(try ctx.readDocument())
        XCTAssertEqual(document.active_profile_id, activeID)
        XCTAssertEqual(document.profiles, outcome.profiles)
        let raw = try ctx.readRawFile()
        XCTAssertFalse(raw.contains("api_key"))
        XCTAssertFalse(raw.contains("sk-legacy"))
        XCTAssertEqual(try ctx.permissions(), 0o600)

        XCTAssertEqual(service.persistCalls, 1)
        let persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, activeID)
        XCTAssertEqual(persisted.base_url, loaded.base_url)
        XCTAssertEqual(persisted.model, loaded.model)
        XCTAssertEqual(persisted.enabled, true)
        XCTAssertEqual(persisted.action_hotkey, "control_return")
        XCTAssertEqual(persisted.auto_pinyin, false)
        XCTAssertEqual(persisted.auto_pinyin_delay_ms, 700)
        XCTAssertEqual(persisted.auto_pinyin_min_chars, 9)
    }

    func testBootstrapKeychainFailureKeepsPlaintextFallbackWithWarning() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        ctx.backend.setFailures(set: true)
        let service = LLMProfileTestService()
        let loaded = legacyConfig()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) }
        )

        XCTAssertEqual(outcome.config.api_key, "sk-legacy")
        XCTAssertEqual(outcome.config.keychain_account, outcome.activeProfileID)
        XCTAssertNotNil(outcome.warning)
        XCTAssertTrue(outcome.warning?.contains("Keychain") == true)
        XCTAssertEqual(service.persistCalls, 0)
        XCTAssertNil(ctx.backend.value(for: outcome.activeProfileID))
        XCTAssertNotNil(try ctx.readDocument())
    }

    func testBootstrapMigrationReusesExistingKeychainAccountAndResolvesKey() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        ctx.backend.seed("sk-existing-keychain", for: "existing-account")
        var loaded = legacyConfig(key: "")
        loaded.keychain_account = "existing-account"
        let service = LLMProfileTestService()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) }
        )

        XCTAssertEqual(outcome.activeProfileID, "existing-account")
        XCTAssertEqual(outcome.profiles.map(\.id), ["existing-account"])
        XCTAssertEqual(outcome.config.api_key, "sk-existing-keychain")
        XCTAssertEqual(outcome.config.keychain_account, "existing-account")
        XCTAssertTrue(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(service.persistCalls, 1)
        let persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, "existing-account")
    }

    func testBootstrapExistingProfilesAppliesConnectionAndKeychainPreservingGlobals() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.2,
            max_tokens: 256,
            timeout_ms: 9_000,
            streaming: false
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.9,
            max_tokens: 1024,
            timeout_ms: 25_000,
            streaming: true
        )
        let document = LLMProfilesDocument(
            active_profile_id: "profile-a",
            profiles: [profileA, profileB]
        )
        try ctx.store.save(document)
        ctx.backend.seed("sk-keychain-a", for: "profile-a")

        var loaded = legacyConfig(
            key: "sk-stale-plaintext", base: "https://stale/v1", model: "stale")
        loaded.keychain_account = "legacy-account"
        let recorder = LLMRuntimeRecorder()
        let service = LLMProfileTestService(keychain: ctx.keychain)
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: {
                recorder.record("persist")
                return service.persist($0)
            },
            setRuntimeKey: { recorder.setKey($0) }
        )

        XCTAssertTrue(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(outcome.profiles, [profileA, profileB])
        XCTAssertEqual(outcome.activeProfileID, "profile-a")
        XCTAssertEqual(outcome.activeProfileName, "方案 A")
        XCTAssertEqual(outcome.config.base_url, profileA.base_url)
        XCTAssertEqual(outcome.config.model, profileA.model)
        XCTAssertEqual(outcome.config.temperature, profileA.temperature, accuracy: 0.0001)
        XCTAssertEqual(outcome.config.max_tokens, profileA.max_tokens)
        XCTAssertEqual(outcome.config.timeout_ms, profileA.timeout_ms)
        XCTAssertEqual(outcome.config.streaming, profileA.streaming)
        XCTAssertEqual(outcome.config.api_key, "sk-keychain-a")
        XCTAssertEqual(outcome.config.keychain_account, "profile-a")
        // Global fields from llm.toml are preserved.
        XCTAssertEqual(outcome.config.enabled, true)
        XCTAssertEqual(outcome.config.action_hotkey, "control_return")
        XCTAssertEqual(outcome.config.auto_pinyin, false)
        XCTAssertEqual(outcome.config.auto_pinyin_delay_ms, 700)
        XCTAssertEqual(outcome.config.auto_pinyin_min_chars, 9)
        XCTAssertEqual(service.persistCalls, 1)
        let persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, "profile-a")
        XCTAssertEqual(persisted.base_url, profileA.base_url)
        XCTAssertEqual(persisted.model, profileA.model)
        XCTAssertEqual(persisted.temperature, profileA.temperature, accuracy: 0.0001)
        XCTAssertEqual(persisted.max_tokens, profileA.max_tokens)
        XCTAssertEqual(persisted.timeout_ms, profileA.timeout_ms)
        XCTAssertEqual(persisted.streaming, profileA.streaming)
        XCTAssertEqual(persisted.enabled, true)
        XCTAssertEqual(persisted.action_hotkey, "control_return")
        XCTAssertEqual(persisted.auto_pinyin, false)
        XCTAssertEqual(persisted.auto_pinyin_delay_ms, 700)
        XCTAssertEqual(persisted.auto_pinyin_min_chars, 9)
        XCTAssertEqual(recorder.events, ["runtime:sk-keychain-a", "persist"])

        // Re-running against the repaired materialized file is consistent and does not persist.
        var resolved = persisted
        resolved.api_key = "sk-keychain-a"
        let service2 = LLMProfileTestService(keychain: ctx.keychain)
        let outcome2 = LLMProfilesBootstrapper.bootstrap(
            loaded: resolved,
            store: ctx.store,
            persist: { service2.persist($0) }
        )
        XCTAssertFalse(outcome2.migrated)
        XCTAssertNil(outcome2.warning)
        XCTAssertEqual(service2.persistCalls, 0)
    }

    func testBootstrapExistingProfilesUsesKeychainWhenLLMTomlHasNoKey() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profile = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profile]))
        ctx.backend.seed("sk-keychain-a", for: "profile-a")
        var loaded = legacyConfig(key: "", base: profile.base_url, model: profile.model)
        loaded.temperature = profile.temperature
        loaded.max_tokens = profile.max_tokens
        loaded.timeout_ms = profile.timeout_ms
        loaded.streaming = profile.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) }
        )
        XCTAssertEqual(outcome.config.api_key, "sk-keychain-a")
        XCTAssertEqual(outcome.config.keychain_account, "profile-a")
        XCTAssertEqual(service.persistCalls, 0)
    }

    func testBootstrapExistingProfilesPrefersInlineKeyWithoutTouchingKeychain() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profile = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://legacy.example/v1",
            model: "legacy-model",
            temperature: 0.4,
            max_tokens: 640,
            timeout_ms: 18_000,
            streaming: true
        )
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profile]))
        // Any Keychain access would fail or prompt on a locked/ad-hoc item; inline key must win
        // and skip SecItemCopyMatching entirely.
        ctx.backend.seed("sk-keychain-stale", for: "profile-a")
        ctx.backend.setFailures(get: true)
        var loaded = legacyConfig(key: "sk-inline-valid")
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) },
            setRuntimeKey: { _ in }
        )
        XCTAssertEqual(outcome.config.api_key, "sk-inline-valid")
        XCTAssertEqual(outcome.config.keychain_account, "profile-a")
        XCTAssertFalse(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(ctx.backend.getCalls, 0)
        XCTAssertEqual(service.persistCalls, 0)
    }

    // MARK: - Settings store integration

    @MainActor
    func testSettingsStoreMigrationClearsFileKeyAndPersistsProfiles() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let loaded = legacyConfig()
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }

        XCTAssertTrue(store.isLoaded)
        XCTAssertEqual(store.profiles.count, 1)
        XCTAssertEqual(store.activeProfileName, "默认配置")
        let activeID = store.activeProfileID
        XCTAssertFalse(activeID.isEmpty)
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")
        XCTAssertEqual(store.config.api_key, "sk-legacy")
        XCTAssertEqual(store.config.keychain_account, activeID)
        XCTAssertFalse(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "API Key 已迁移到 macOS Keychain，并同步 llm.toml")

        let persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, activeID)
        let document = try XCTUnwrap(try ctx.readDocument())
        XCTAssertEqual(document.active_profile_id, activeID)
        XCTAssertFalse(try ctx.readRawFile().contains("api_key"))
        XCTAssertFalse(try ctx.readRawFile().contains("sk-legacy"))
        XCTAssertEqual(try ctx.permissions(), 0o600)
    }

    @MainActor
    func testSettingsStoreMigrationKeychainFailureWarningThenRecovery() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        ctx.backend.setFailures(set: true)
        let loaded = legacyConfig()
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.profiles.count == 1 }

        let activeID = store.activeProfileID
        XCTAssertEqual(store.config.api_key, "sk-legacy")
        XCTAssertNil(ctx.backend.value(for: activeID))
        XCTAssertEqual(service.persistCalls, 0)
        XCTAssertTrue(store.statusIsError)
        XCTAssertTrue(store.statusMessage?.contains("Keychain") == true)
        XCTAssertNotNil(try ctx.readDocument())

        // Recover on the next explicit save.
        ctx.backend.setFailures()
        let before = service.persistCalls
        store.save()
        await waitForLLMCondition {
            !store.isBusy && service.persistCalls == before + 1
        }
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")
        let persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, activeID)
        XCTAssertFalse(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "AI 配置已保存并生效")
    }

    @MainActor
    func testSettingsStoreMultiProfileLifecycleAndReload() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let loaded = legacyConfig()
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        let profileA = store.activeProfileID

        // Rename + save.
        store.activeProfileName = "方案 A"
        var before = service.persistCalls
        store.save()
        await waitForLLMCondition { !store.isBusy && service.persistCalls == before + 1 }
        XCTAssertEqual(store.profiles[0].name, "方案 A")
        XCTAssertEqual(try ctx.readDocument()?.profiles[0].name, "方案 A")
        var persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, profileA)

        // Duplicate active profile: copies key, switches to new profile, materializes llm.toml.
        before = service.persistCalls
        store.duplicateActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 2 && service.persistCalls == before + 1
        }
        let profileB = store.activeProfileID
        XCTAssertNotEqual(profileB, profileA)
        XCTAssertEqual(store.profiles[1].id, profileB)
        XCTAssertEqual(store.profiles[1].name, "方案 A 副本")
        XCTAssertEqual(ctx.backend.value(for: profileB), "sk-legacy")
        XCTAssertEqual(ctx.backend.value(for: profileA), "sk-legacy")
        persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, profileB)
        XCTAssertEqual(store.config.api_key, "sk-legacy")
        XCTAssertEqual(store.config.keychain_account, profileB)
        XCTAssertEqual(try ctx.readDocument()?.active_profile_id, profileB)

        // Edit profile B fields + key, rename, save.
        var configB = store.config
        configB.base_url = "https://b.example/v1"
        configB.model = "model-b"
        configB.temperature = 0.8
        configB.max_tokens = 900
        configB.timeout_ms = 22_000
        configB.streaming = false
        configB.api_key = "sk-B"
        store.config = configB
        store.activeProfileName = "方案 B"
        before = service.persistCalls
        store.save()
        await waitForLLMCondition { !store.isBusy && service.persistCalls == before + 1 }
        XCTAssertEqual(ctx.backend.value(for: profileB), "sk-B")
        let docAfterB = try XCTUnwrap(try ctx.readDocument())
        XCTAssertEqual(docAfterB.active_profile_id, profileB)
        XCTAssertEqual(docAfterB.profiles[1].name, "方案 B")
        XCTAssertEqual(docAfterB.profiles[1].base_url, "https://b.example/v1")
        XCTAssertEqual(docAfterB.profiles[1].model, "model-b")
        XCTAssertEqual(docAfterB.profiles[1].temperature, 0.8, accuracy: 0.0001)
        XCTAssertEqual(docAfterB.profiles[1].max_tokens, 900)
        XCTAssertEqual(docAfterB.profiles[1].timeout_ms, 22_000)
        XCTAssertEqual(docAfterB.profiles[1].streaming, false)
        XCTAssertFalse(try ctx.readRawFile().contains("sk-B"))
        persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, profileB)
        XCTAssertEqual(persisted.base_url, "https://b.example/v1")
        XCTAssertEqual(persisted.model, "model-b")

        // Edit global fields in draft, then switch back to A preserving globals.
        var globalDraft = store.config
        globalDraft.enabled = false
        globalDraft.action_hotkey = "option_space"
        globalDraft.auto_pinyin = true
        globalDraft.auto_pinyin_delay_ms = 450
        globalDraft.auto_pinyin_min_chars = 12
        store.config = globalDraft
        before = service.persistCalls
        store.selectProfile(id: profileA)
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == profileA && service.persistCalls == before + 2
        }
        XCTAssertEqual(store.config.base_url, loaded.base_url)
        XCTAssertEqual(store.config.model, loaded.model)
        XCTAssertEqual(store.config.temperature, loaded.temperature, accuracy: 0.0001)
        XCTAssertEqual(store.config.api_key, "sk-legacy")
        XCTAssertEqual(store.config.keychain_account, profileA)
        XCTAssertEqual(store.config.enabled, false)
        XCTAssertEqual(store.config.action_hotkey, "option_space")
        XCTAssertEqual(store.config.auto_pinyin, true)
        XCTAssertEqual(store.config.auto_pinyin_delay_ms, 450)
        XCTAssertEqual(store.config.auto_pinyin_min_chars, 12)
        persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, profileA)
        XCTAssertEqual(persisted.enabled, false)
        XCTAssertEqual(persisted.action_hotkey, "option_space")
        XCTAssertEqual(persisted.auto_pinyin_delay_ms, 450)
        XCTAssertEqual(persisted.auto_pinyin_min_chars, 12)
        let docAfterSwitch = try XCTUnwrap(try ctx.readDocument())
        XCTAssertEqual(docAfterSwitch.active_profile_id, profileA)
        XCTAssertEqual(docAfterSwitch.profiles.count, 2)
        XCTAssertEqual(docAfterSwitch.profiles[1].name, "方案 B")
        XCTAssertEqual(ctx.backend.value(for: profileB), "sk-B")

        // Reload from profiles file + Keychain into a fresh store.
        let resolvedAfterSwitch: LLMConfigDTO = {
            var config = persisted
            config.api_key = "sk-legacy"
            return config
        }()
        let service2 = LLMProfileTestService(
            fetchedConfig: resolvedAfterSwitch,
            keychain: ctx.keychain
        )
        let store2 = makeStore(service: service2, context: ctx)
        store2.ensureLoaded()
        await waitForLLMCondition {
            !store2.isBusy && store2.isLoaded && store2.profiles.count == 2
        }
        XCTAssertEqual(service2.persistCalls, 0)
        XCTAssertEqual(store2.activeProfileID, profileA)
        XCTAssertEqual(store2.activeProfileName, "方案 A")
        XCTAssertEqual(store2.profiles.map(\.name), ["方案 A", "方案 B"])
        XCTAssertEqual(store2.config.api_key, "sk-legacy")
        XCTAssertEqual(store2.config.keychain_account, profileA)
        XCTAssertEqual(store2.config.base_url, loaded.base_url)
        XCTAssertEqual(store2.config.enabled, false)
        XCTAssertEqual(store2.config.action_hotkey, "option_space")
        XCTAssertEqual(store2.config.auto_pinyin_delay_ms, 450)

        // Rename persists through save/reload.
        store2.activeProfileName = "方案 A 改名"
        before = service2.persistCalls
        store2.save()
        await waitForLLMCondition { !store2.isBusy && service2.persistCalls == before + 1 }
        XCTAssertEqual(try ctx.readDocument()?.profiles[0].name, "方案 A 改名")

        // Switch to B and delete it: deletes its Keychain key, keeps A, materializes A.
        before = service2.persistCalls
        store2.selectProfile(id: profileB)
        await waitForLLMCondition {
            !store2.isBusy && store2.activeProfileID == profileB
                && service2.persistCalls == before + 2
        }
        XCTAssertEqual(store2.config.api_key, "sk-B")
        XCTAssertEqual(store2.config.keychain_account, profileB)
        XCTAssertEqual(store2.config.base_url, "https://b.example/v1")
        before = service2.persistCalls
        store2.deleteActiveProfile()
        await waitForLLMCondition {
            !store2.isBusy && store2.profiles.count == 1 && service2.persistCalls == before + 1
        }
        XCTAssertEqual(store2.profiles.map(\.id), [profileA])
        XCTAssertEqual(store2.profiles.map(\.name), ["方案 A 改名"])
        XCTAssertEqual(store2.activeProfileID, profileA)
        XCTAssertEqual(store2.activeProfileName, "方案 A 改名")
        XCTAssertNil(ctx.backend.value(for: profileB))
        XCTAssertEqual(ctx.backend.value(for: profileA), "sk-legacy")
        XCTAssertEqual(store2.config.api_key, "sk-legacy")
        XCTAssertEqual(store2.config.keychain_account, profileA)
        XCTAssertEqual(store2.config.base_url, loaded.base_url)
        XCTAssertEqual(store2.config.enabled, false)
        XCTAssertEqual(store2.config.auto_pinyin_delay_ms, 450)
        let finalDoc = try XCTUnwrap(try ctx.readDocument())
        XCTAssertEqual(finalDoc.active_profile_id, profileA)
        XCTAssertEqual(finalDoc.profiles.count, 1)
        persisted = try XCTUnwrap(service2.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, profileA)

        // Delete last profile keeps it and reports an error.
        let persistCountBeforeLastDelete = service2.persistCalls
        store2.deleteActiveProfile()
        XCTAssertEqual(store2.profiles.count, 1)
        XCTAssertEqual(store2.activeProfileID, profileA)
        XCTAssertEqual(service2.persistCalls, persistCountBeforeLastDelete)
        XCTAssertTrue(store2.statusIsError)
        XCTAssertEqual(store2.statusMessage, "至少保留一个配置方案")
    }

    @MainActor
    func testProfileOperationRollbackOnPersistFailure() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        let profileA = store.activeProfileID
        let before = service.persistCalls
        store.duplicateActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 2 && service.persistCalls == before + 1
        }
        let profileB = store.activeProfileID
        XCTAssertNotEqual(profileB, profileA)
        let baselineConfig = store.config
        let baselineDoc = try XCTUnwrap(try ctx.readDocument())
        let baselineKeys = ctx.backend.storageSnapshot

        // Select failure rolls back profiles file.
        service.setPersistFailure("切换失败")
        store.selectProfile(id: profileA)
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "切换失败" }
        XCTAssertEqual(store.activeProfileID, profileB)
        XCTAssertEqual(store.config, baselineConfig)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)
        XCTAssertEqual(ctx.backend.storageSnapshot, baselineKeys)
        XCTAssertTrue(store.statusIsError)

        // Delete failure restores deleted key + profiles file.
        service.setPersistFailure("删除失败")
        store.deleteActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "删除失败" }
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertEqual(store.activeProfileID, profileB)
        XCTAssertEqual(store.config, baselineConfig)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)
        XCTAssertEqual(ctx.backend.storageSnapshot, baselineKeys)

        // Duplicate failure removes the newly created Keychain account + profiles file change.
        service.setPersistFailure("复制失败")
        store.duplicateActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "复制失败" }
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertEqual(store.activeProfileID, profileB)
        XCTAssertEqual(store.config, baselineConfig)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)
        XCTAssertEqual(ctx.backend.storageSnapshot, baselineKeys)

        // After clearing the failure, switching works normally.
        service.setPersistFailure(nil)
        let beforeSwitch = service.persistCalls
        store.selectProfile(id: profileA)
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == profileA
                && service.persistCalls == beforeSwitch + 2
        }
        XCTAssertEqual(store.config.api_key, "sk-legacy")
        XCTAssertEqual(store.config.keychain_account, profileA)
    }

    @MainActor
    func testSaveKeychainFailureKeepsDraftAndDoesNotPersist() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        let activeID = store.activeProfileID
        let baselineConfig = store.config
        let baselineDoc = try XCTUnwrap(try ctx.readDocument())
        let persistBefore = service.persistCalls
        let setCallsBefore = ctx.backend.setCalls

        var draft = store.config
        draft.api_key = "sk-new-draft"
        store.config = draft
        ctx.backend.setFailures(set: true)
        store.save()
        await waitForLLMCondition { !store.isBusy && store.statusIsError }

        XCTAssertTrue(store.statusMessage?.contains("Keychain") == true)
        XCTAssertEqual(store.config.api_key, "sk-new-draft")
        XCTAssertEqual(service.persistCalls, persistBefore)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)
        XCTAssertEqual(ctx.backend.setCalls, setCallsBefore + 1)
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")
        XCTAssertEqual(baselineConfig.api_key, "sk-legacy")
    }

    // MARK: - Runtime API key synchronization order

    @MainActor
    func testRuntimeKeyPrimedBeforeFetchAndBootstrapPersist() async throws {
        // Existing profiles: Keychain key is installed before config_json fetch.
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        try ctx.store.save(
            LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profileA]))
        ctx.backend.seed("sk-key-a", for: "profile-a")
        var loaded = legacyConfig(key: "", base: profileA.base_url, model: profileA.model)
        loaded.temperature = profileA.temperature
        loaded.max_tokens = profileA.max_tokens
        loaded.timeout_ms = profileA.timeout_ms
        loaded.streaming = profileA.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.isLoaded && store.profiles.count == 1
        }
        XCTAssertEqual(recorder.events, ["runtime:<nil>", "fetch", "runtime:sk-key-a"])
        XCTAssertEqual(recorder.keys, [nil, "sk-key-a"])
        XCTAssertEqual(store.config.api_key, "sk-key-a")
        XCTAssertEqual(store.config.keychain_account, "profile-a")

        // First migration: resolved plaintext key is installed before materializing llm.toml.
        let ctx2 = makeLLMTestProfilesContext()
        defer { ctx2.cleanup() }
        let service2 = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx2.keychain)
        let recorder2 = LLMRuntimeRecorder()
        let store2 = makeStore(service: service2, context: ctx2, recorder: recorder2)
        store2.ensureLoaded()
        await waitForLLMCondition {
            !store2.isBusy && store2.profiles.count == 1 && service2.persistCalls == 1
        }
        XCTAssertEqual(
            recorder2.events,
            ["runtime:<nil>", "fetch", "runtime:sk-legacy", "persist"]
        )
        XCTAssertEqual(recorder2.keys, [nil, "sk-legacy"])
    }

    @MainActor
    func testRuntimeKeySyncedBeforeTestConnection() async {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        recorder.reset()

        store.testConnection()
        await waitForLLMCondition { !store.isBusy && service.testCalls == 1 }
        XCTAssertEqual(recorder.events, ["runtime:sk-legacy", "test"])
        XCTAssertEqual(recorder.keys, ["sk-legacy"])

        // Draft key empty: fall back to the active profile's Keychain key before testing.
        var emptied = store.config
        emptied.api_key = ""
        store.config = emptied
        recorder.reset()
        store.testConnection()
        await waitForLLMCondition { !store.isBusy && service.testCalls == 2 }
        XCTAssertEqual(recorder.events, ["runtime:sk-legacy", "test"])
        XCTAssertEqual(recorder.keys, ["sk-legacy"])
    }

    @MainActor
    func testRuntimeKeyOrderOnSaveFailureAndSuccess() async {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        let activeID = store.activeProfileID
        recorder.reset()

        var draft = store.config
        draft.api_key = "sk-new"
        store.config = draft
        service.setPersistFailure("保存失败")
        store.save()
        await waitForLLMCondition { !store.isBusy && store.statusIsError }
        XCTAssertEqual(recorder.events, ["runtime:sk-new", "persist", "runtime:sk-legacy"])
        XCTAssertEqual(recorder.keys, ["sk-new", "sk-legacy"])
        XCTAssertEqual(store.config.api_key, "sk-new")
        XCTAssertEqual(store.statusMessage, "保存失败")
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")

        // Success keeps the new key through persist + refresh priming/fetch.
        service.setPersistFailure(nil)
        recorder.reset()
        let before = service.persistCalls
        store.save()
        await waitForLLMCondition { !store.isBusy && service.persistCalls == before + 1 }
        XCTAssertEqual(
            recorder.events,
            ["runtime:sk-new", "persist", "runtime:<nil>", "fetch", "runtime:sk-new"]
        )
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-new")
        XCTAssertEqual(store.config.api_key, "sk-new")
    }

    @MainActor
    func testRuntimeKeyOrderOnSwitchDuplicateDeleteAndRollback() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.2,
            max_tokens: 256,
            timeout_ms: 9_000,
            streaming: false
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.8,
            max_tokens: 900,
            timeout_ms: 22_000,
            streaming: true
        )
        try ctx.store.save(
            LLMProfilesDocument(active_profile_id: "profile-b", profiles: [profileA, profileB])
        )
        ctx.backend.seed("sk-A", for: "profile-a")
        ctx.backend.seed("sk-B", for: "profile-b")
        var loaded = legacyConfig(key: "sk-B", base: profileB.base_url, model: profileB.model)
        loaded.keychain_account = "profile-b"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.isLoaded && store.profiles.count == 2
        }
        recorder.reset()

        // Select success: new profile key installed before persist.
        var before = service.persistCalls
        store.selectProfile(id: "profile-a")
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == "profile-a"
                && service.persistCalls == before + 2
        }
        XCTAssertEqual(
            recorder.events,
            ["runtime:sk-B", "persist", "runtime:sk-A", "persist"]
        )
        XCTAssertEqual(recorder.keys, ["sk-B", "sk-A"])
        XCTAssertEqual(store.config.api_key, "sk-A")

        // Select failure: current draft autosave persist fails, restoring the saved key.
        recorder.reset()
        service.setPersistFailure("切换失败")
        store.selectProfile(id: "profile-b")
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "切换失败" }
        XCTAssertEqual(recorder.events, ["runtime:sk-A", "persist", "runtime:sk-A"])
        XCTAssertEqual(recorder.keys, ["sk-A", "sk-A"])
        XCTAssertEqual(store.activeProfileID, "profile-a")
        XCTAssertEqual(store.config.api_key, "sk-A")

        // Delete failure restores deleted key + previous runtime key.
        recorder.reset()
        service.setPersistFailure("删除失败")
        store.deleteActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "删除失败" }
        XCTAssertEqual(recorder.events, ["runtime:sk-B", "persist", "runtime:sk-A"])
        XCTAssertEqual(recorder.keys, ["sk-B", "sk-A"])
        XCTAssertEqual(store.activeProfileID, "profile-a")
        XCTAssertEqual(store.profiles.count, 2)
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-A")

        // Delete success: next profile key installed before persist.
        recorder.reset()
        service.setPersistFailure(nil)
        before = service.persistCalls
        store.deleteActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == "profile-b" && store.profiles.count == 1
                && service.persistCalls == before + 1
        }
        XCTAssertEqual(recorder.events, ["runtime:sk-B", "persist"])
        XCTAssertEqual(recorder.keys, ["sk-B"])
        XCTAssertNil(ctx.backend.value(for: "profile-a"))
        XCTAssertEqual(store.config.api_key, "sk-B")
        XCTAssertEqual(store.config.keychain_account, "profile-b")

        // Duplicate success: copied key installed before persist.
        recorder.reset()
        before = service.persistCalls
        store.duplicateActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 2 && service.persistCalls == before + 1
        }
        XCTAssertEqual(recorder.events, ["runtime:sk-B", "persist"])
        XCTAssertEqual(recorder.keys, ["sk-B"])
        let duplicatedID = store.activeProfileID
        XCTAssertNotEqual(duplicatedID, "profile-b")
        XCTAssertEqual(ctx.backend.value(for: duplicatedID), "sk-B")
        XCTAssertEqual(store.config.api_key, "sk-B")
        XCTAssertEqual(store.config.keychain_account, duplicatedID)
    }

    // MARK: - Load consistency, migration retry, corrupt backup

    func testBootstrapExistingProfilesRetriesPlaintextKeychainAndClearsPlaintext() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profile = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profile]))
        var loaded = legacyConfig(
            key: "sk-plain-fallback", base: profile.base_url, model: profile.model)
        loaded.temperature = profile.temperature
        loaded.max_tokens = profile.max_tokens
        loaded.timeout_ms = profile.timeout_ms
        loaded.streaming = profile.streaming
        loaded.keychain_account = ""
        let recorder = LLMRuntimeRecorder()
        let service = LLMProfileTestService(keychain: ctx.keychain)
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: {
                recorder.record("persist")
                return service.persist($0)
            },
            setRuntimeKey: { recorder.setKey($0) }
        )

        XCTAssertTrue(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(outcome.config.api_key, "sk-plain-fallback")
        XCTAssertEqual(outcome.config.keychain_account, "profile-a")
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-plain-fallback")
        XCTAssertEqual(service.persistCalls, 1)
        XCTAssertEqual(recorder.events, ["runtime:sk-plain-fallback", "persist"])
        let persisted = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, "profile-a")
        XCTAssertEqual(persisted.base_url, profile.base_url)
        XCTAssertEqual(persisted.model, profile.model)
        XCTAssertEqual(persisted.enabled, true)
        XCTAssertEqual(persisted.action_hotkey, "control_return")

        // Next load sees a consistent materialized file + Keychain key and does not persist.
        var resolved = persisted
        resolved.api_key = "sk-plain-fallback"
        let service2 = LLMProfileTestService(keychain: ctx.keychain)
        let outcome2 = LLMProfilesBootstrapper.bootstrap(
            loaded: resolved,
            store: ctx.store,
            persist: { service2.persist($0) }
        )
        XCTAssertFalse(outcome2.migrated)
        XCTAssertNil(outcome2.warning)
        XCTAssertEqual(service2.persistCalls, 0)
        XCTAssertEqual(outcome2.config.api_key, "sk-plain-fallback")
    }

    func testBootstrapExistingProfilesRetryKeychainFailureWarnsThenRecovers() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profile = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profile]))
        var loaded = legacyConfig(
            key: "sk-plain-fallback", base: profile.base_url, model: profile.model)
        loaded.temperature = profile.temperature
        loaded.max_tokens = profile.max_tokens
        loaded.timeout_ms = profile.timeout_ms
        loaded.streaming = profile.streaming
        // Empty account selects the legacy Keychain-retry migration path (a matching non-empty
        // account with an inline key now intentionally keeps the inline key without Keychain).
        loaded.keychain_account = ""

        ctx.backend.setFailures(set: true)
        let service = LLMProfileTestService(keychain: ctx.keychain)
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) }
        )
        XCTAssertFalse(outcome.migrated)
        XCTAssertTrue(outcome.warning?.contains("Keychain") == true)
        XCTAssertEqual(outcome.config.api_key, "sk-plain-fallback")
        XCTAssertEqual(service.persistCalls, 0)
        XCTAssertNil(ctx.backend.value(for: "profile-a"))

        // Next load retries the Keychain migration and clears the plaintext once it succeeds.
        ctx.backend.setFailures()
        let service2 = LLMProfileTestService(keychain: ctx.keychain)
        let outcome2 = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service2.persist($0) }
        )
        XCTAssertTrue(outcome2.migrated)
        XCTAssertNil(outcome2.warning)
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-plain-fallback")
        XCTAssertEqual(service2.persistCalls, 1)
        let persisted = try XCTUnwrap(service2.lastPersistedConfig)
        XCTAssertEqual(persisted.api_key, "")
        XCTAssertEqual(persisted.keychain_account, "profile-a")
    }

    @MainActor
    func testConsistentProfilesLoadDoesNotPersistAndReloadMessage() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profile = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profile]))
        ctx.backend.seed("sk-a", for: "profile-a")
        var loaded = legacyConfig(key: "sk-a", base: profile.base_url, model: profile.model)
        loaded.temperature = profile.temperature
        loaded.max_tokens = profile.max_tokens
        loaded.timeout_ms = profile.timeout_ms
        loaded.streaming = profile.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.load(showReloadMessage: true)
        await waitForLLMCondition { !store.isBusy && store.isLoaded && store.profiles.count == 1 }
        XCTAssertEqual(service.persistCalls, 0)
        XCTAssertEqual(store.statusMessage, "已重新载入配置方案并同步 llm.toml")
        XCTAssertFalse(store.statusIsError)
        XCTAssertEqual(store.config.api_key, "sk-a")
        XCTAssertEqual(store.config.keychain_account, "profile-a")
        XCTAssertEqual(store.activeProfileName, "方案 A")
    }

    @MainActor
    func testCorruptProfilesFileBacksUpWarnsAndClearsRuntimeKeyBeforeFetch() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        try FileManager.default.createDirectory(
            at: ctx.directory, withIntermediateDirectories: true)
        let corruptText = "{ not valid json"
        try corruptText.write(to: ctx.fileURL, atomically: true, encoding: .utf8)
        let service = LLMProfileTestService(
            fetchedConfig: legacyConfig(key: ""), keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.profiles.count == 1 }

        XCTAssertTrue(store.isLoaded)
        XCTAssertTrue(store.statusIsError)
        XCTAssertTrue(store.statusMessage?.contains("配置方案文件损坏，已备份为") == true)
        XCTAssertEqual(recorder.events.first, "runtime:<nil>")
        XCTAssertEqual(recorder.events.dropFirst().first, "fetch")
        let backups = try FileManager.default.contentsOfDirectory(atPath: ctx.directory.path)
            .filter { $0.hasPrefix("llm_profiles.json.corrupt-") }
        XCTAssertEqual(backups.count, 1)
        let backupURL = ctx.directory.appendingPathComponent(backups[0])
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), corruptText)
        let attrs = try FileManager.default.attributesOfItem(atPath: backupURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try ctx.readDocument()?.profiles.count, 1)
    }

    // MARK: - Select autosave, validation, keyless flows, rollback errors

    @MainActor
    func testSelectProfileAutosavesEditedDraftBeforeSwitch() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.8,
            max_tokens: 900,
            timeout_ms: 22_000,
            streaming: false
        )
        try ctx.store.save(
            LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profileA, profileB])
        )
        ctx.backend.seed("sk-A", for: "profile-a")
        ctx.backend.seed("sk-B", for: "profile-b")
        var loaded = legacyConfig(key: "sk-A", base: profileA.base_url, model: profileA.model)
        loaded.temperature = profileA.temperature
        loaded.max_tokens = profileA.max_tokens
        loaded.timeout_ms = profileA.timeout_ms
        loaded.streaming = profileA.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded && store.profiles.count == 2 }

        var draft = store.config
        draft.base_url = "https://a.edited/v1"
        draft.model = "model-a-edited"
        draft.temperature = 0.55
        draft.max_tokens = 700
        draft.timeout_ms = 18_000
        draft.streaming = false
        draft.api_key = "sk-A-edited"
        draft.enabled = false
        draft.action_hotkey = "option_space"
        draft.auto_pinyin = true
        draft.auto_pinyin_delay_ms = 480
        draft.auto_pinyin_min_chars = 11
        store.config = draft
        store.activeProfileName = "方案 A 修改"

        let before = service.persistCalls
        store.selectProfile(id: "profile-b")
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == "profile-b"
                && service.persistCalls == before + 2
        }

        // A was saved first (profile, Keychain, profiles JSON, llm.toml).
        let document = try XCTUnwrap(try ctx.readDocument())
        XCTAssertEqual(document.active_profile_id, "profile-b")
        XCTAssertEqual(document.profiles[0].name, "方案 A 修改")
        XCTAssertEqual(document.profiles[0].base_url, "https://a.edited/v1")
        XCTAssertEqual(document.profiles[0].model, "model-a-edited")
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-A-edited")
        XCTAssertEqual(service.persistedJSONs.count, before + 2)
        let savedAJSON = try XCTUnwrap(
            try JSONDecoder().decode(
                LLMConfigDTO.self,
                from: Data(service.persistedJSONs[before].utf8)
            )
        )
        XCTAssertEqual(savedAJSON.api_key, "")
        XCTAssertEqual(savedAJSON.keychain_account, "profile-a")
        XCTAssertEqual(savedAJSON.base_url, "https://a.edited/v1")
        XCTAssertEqual(savedAJSON.action_hotkey, "option_space")

        // Final state is B with globals preserved from the edited draft.
        let persistedB = try XCTUnwrap(service.lastPersistedConfig)
        XCTAssertEqual(persistedB.api_key, "")
        XCTAssertEqual(persistedB.keychain_account, "profile-b")
        XCTAssertEqual(persistedB.base_url, profileB.base_url)
        XCTAssertEqual(persistedB.enabled, false)
        XCTAssertEqual(persistedB.action_hotkey, "option_space")
        XCTAssertEqual(persistedB.auto_pinyin_delay_ms, 480)
        XCTAssertEqual(store.config.base_url, profileB.base_url)
        XCTAssertEqual(store.config.api_key, "sk-B")
        XCTAssertEqual(store.config.keychain_account, "profile-b")
        XCTAssertEqual(store.config.enabled, false)
        XCTAssertEqual(store.config.auto_pinyin_min_chars, 11)
        XCTAssertEqual(store.activeProfileName, "方案 B")
    }

    @MainActor
    func testSelectProfileAbortsOnInvalidDraftAndDuplicateName() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.8,
            max_tokens: 900,
            timeout_ms: 22_000,
            streaming: false
        )
        try ctx.store.save(
            LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profileA, profileB])
        )
        ctx.backend.seed("sk-A", for: "profile-a")
        ctx.backend.seed("sk-B", for: "profile-b")
        var loaded = legacyConfig(key: "sk-A", base: profileA.base_url, model: profileA.model)
        loaded.temperature = profileA.temperature
        loaded.max_tokens = profileA.max_tokens
        loaded.timeout_ms = profileA.timeout_ms
        loaded.streaming = profileA.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded && store.profiles.count == 2 }
        let baselineDoc = try XCTUnwrap(try ctx.readDocument())
        let baselinePersist = service.persistCalls

        // Duplicate name rejects both save and select preflight.
        store.activeProfileName = "方案 B"
        store.selectProfile(id: "profile-b")
        XCTAssertEqual(store.statusMessage, "方案名称已存在")
        XCTAssertTrue(store.statusIsError)
        XCTAssertEqual(store.activeProfileID, "profile-a")
        XCTAssertEqual(store.activeProfileName, "方案 B")
        XCTAssertEqual(service.persistCalls, baselinePersist)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)

        store.save()
        XCTAssertEqual(store.statusMessage, "方案名称已存在")
        XCTAssertEqual(service.persistCalls, baselinePersist)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)

        // Invalid draft (empty api_key) aborts switch and keeps the draft intact.
        store.activeProfileName = "方案 A"
        var invalid = store.config
        invalid.api_key = ""
        invalid.model = "draft-model"
        store.config = invalid
        store.selectProfile(id: "profile-b")
        XCTAssertEqual(store.statusMessage, "API Key 不能为空")
        XCTAssertEqual(store.activeProfileID, "profile-a")
        XCTAssertEqual(store.config, invalid)
        XCTAssertEqual(store.activeProfileName, "方案 A")
        XCTAssertEqual(service.persistCalls, baselinePersist)
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)
    }

    @MainActor
    func testDuplicateAutoUniqueNamesAndSaveRejectsDuplicate() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        let profileA = store.activeProfileID
        store.activeProfileName = "方案 A"
        var before = service.persistCalls
        store.save()
        await waitForLLMCondition { !store.isBusy && service.persistCalls == before + 1 }

        before = service.persistCalls
        store.duplicateActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 2 && service.persistCalls == before + 1
        }
        let firstCopyID = store.activeProfileID
        XCTAssertEqual(store.profiles[1].name, "方案 A 副本")

        // Switch back to A (auto-saves B), then duplicate A again: gets a unique suffix.
        store.selectProfile(id: profileA)
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == profileA
        }
        XCTAssertEqual(store.profiles.map(\.name), ["方案 A", "方案 A 副本"])
        XCTAssertNotEqual(firstCopyID, profileA)
        before = service.persistCalls
        store.duplicateActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 3 && service.persistCalls == before + 1
        }
        XCTAssertEqual(store.profiles.map(\.name), ["方案 A", "方案 A 副本", "方案 A 副本 2"])
        XCTAssertEqual(Set(store.profiles.map(\.name)).count, 3)

        // Saving with a duplicate name is rejected without persisting.
        let persistBefore = service.persistCalls
        store.activeProfileName = "方案 A"
        store.save()
        XCTAssertEqual(store.statusMessage, "方案名称已存在")
        XCTAssertTrue(store.statusIsError)
        XCTAssertEqual(service.persistCalls, persistBefore)
    }

    @MainActor
    func testKeylessTargetSwitchDuplicateDeleteSkipMaterializeAndWarn() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.8,
            max_tokens: 900,
            timeout_ms: 22_000,
            streaming: false
        )
        try ctx.store.save(
            LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profileA, profileB])
        )
        ctx.backend.seed("sk-A", for: "profile-a")
        var loaded = legacyConfig(key: "sk-A", base: profileA.base_url, model: profileA.model)
        loaded.temperature = profileA.temperature
        loaded.max_tokens = profileA.max_tokens
        loaded.timeout_ms = profileA.timeout_ms
        loaded.streaming = profileA.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded && store.profiles.count == 2 }
        recorder.reset()

        // Switch to keyless B: Stage A saves A, Stage B skips llm.toml materialize.
        var before = service.persistCalls
        store.selectProfile(id: "profile-b")
        await waitForLLMCondition {
            !store.isBusy && store.activeProfileID == "profile-b"
        }
        XCTAssertEqual(service.persistCalls, before + 1)
        XCTAssertTrue(store.statusIsError)
        XCTAssertTrue(store.statusMessage?.contains("方案缺少 API Key") == true)
        XCTAssertEqual(store.config.base_url, profileB.base_url)
        XCTAssertEqual(store.config.api_key, "")
        XCTAssertEqual(store.config.keychain_account, "profile-b")
        XCTAssertNil(recorder.keys.last ?? nil)
        XCTAssertEqual(try ctx.readDocument()?.active_profile_id, "profile-b")
        XCTAssertEqual(service.lastPersistedConfig?.keychain_account, "profile-a")

        // Duplicate keyless active profile: no FFI persist.
        before = service.persistCalls
        store.duplicateActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 3
        }
        XCTAssertEqual(service.persistCalls, before)
        XCTAssertTrue(store.statusIsError)
        XCTAssertTrue(store.statusMessage?.contains("方案缺少 API Key") == true)
        let createdID = store.activeProfileID
        XCTAssertEqual(store.config.base_url, profileB.base_url)
        XCTAssertEqual(store.config.api_key, "")
        XCTAssertEqual(store.config.keychain_account, createdID)
        XCTAssertNil(ctx.backend.value(for: createdID))
        XCTAssertEqual(store.profiles.last?.name, "方案 B 副本")

        // Delete keyless active profile to keyless next profile: no FFI persist.
        before = service.persistCalls
        store.deleteActiveProfile()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 2
        }
        XCTAssertEqual(service.persistCalls, before)
        XCTAssertTrue(store.statusIsError)
        XCTAssertTrue(store.statusMessage?.contains("方案缺少 API Key") == true)
        XCTAssertEqual(store.activeProfileID, "profile-b")
        XCTAssertEqual(store.config.api_key, "")
        XCTAssertEqual(store.config.keychain_account, "profile-b")
        XCTAssertEqual(service.lastPersistedConfig?.keychain_account, "profile-a")
    }

    @MainActor
    func testKeychainReadErrorAbortsWithoutDeletingOldKeyAndProfilesReadError() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMProfileTestService(fetchedConfig: legacyConfig(), keychain: ctx.keychain)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition {
            !store.isBusy && store.profiles.count == 1 && service.persistCalls == 1
        }
        let activeID = store.activeProfileID
        let baselineDoc = try XCTUnwrap(try ctx.readDocument())
        let persistBefore = service.persistCalls

        var draft = store.config
        draft.api_key = "sk-new-draft"
        store.config = draft
        ctx.backend.setFailures(get: true)
        service.setPersistFailure("不应到达的 persist")
        store.save()
        await waitForLLMCondition { !store.isBusy && store.statusIsError }
        XCTAssertTrue(store.statusMessage?.contains("读取 Keychain 失败") == true)
        XCTAssertEqual(store.config.api_key, "sk-new-draft")
        XCTAssertEqual(service.persistCalls, persistBefore)
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)

        // Profiles file read error aborts without overwriting or deleting it.
        ctx.backend.setFailures()
        let corrupt = "{ corrupt profiles"
        try corrupt.write(to: ctx.fileURL, atomically: true, encoding: .utf8)
        store.save()
        await waitForLLMCondition { !store.isBusy && store.statusIsError }
        XCTAssertEqual(try ctx.readRawFile(), corrupt)
        XCTAssertEqual(service.persistCalls, persistBefore)
        XCTAssertEqual(ctx.backend.value(for: activeID), "sk-legacy")
    }

    @MainActor
    func testProfileOperationFailureRestoresSavedKeyNotDraftKey() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let profileA = LLMProviderProfile(
            id: "profile-a",
            name: "方案 A",
            base_url: "https://a.example/v1",
            model: "model-a",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        let profileB = LLMProviderProfile(
            id: "profile-b",
            name: "方案 B",
            base_url: "https://b.example/v1",
            model: "model-b",
            temperature: 0.8,
            max_tokens: 900,
            timeout_ms: 22_000,
            streaming: false
        )
        try ctx.store.save(
            LLMProfilesDocument(active_profile_id: "profile-a", profiles: [profileA, profileB])
        )
        ctx.backend.seed("sk-saved-A", for: "profile-a")
        ctx.backend.seed("sk-saved-B", for: "profile-b")
        var loaded = legacyConfig(key: "sk-saved-A", base: profileA.base_url, model: profileA.model)
        loaded.temperature = profileA.temperature
        loaded.max_tokens = profileA.max_tokens
        loaded.timeout_ms = profileA.timeout_ms
        loaded.streaming = profileA.streaming
        loaded.keychain_account = "profile-a"
        let service = LLMProfileTestService(fetchedConfig: loaded, keychain: ctx.keychain)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded && store.profiles.count == 2 }
        let baselineDoc = try XCTUnwrap(try ctx.readDocument())

        // Unsaved draft key differs from the saved active profile key.
        var draft = store.config
        draft.api_key = "sk-draft-A"
        store.config = draft

        recorder.reset()
        service.setPersistFailure("复制失败")
        store.duplicateActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "复制失败" }
        XCTAssertEqual(
            recorder.events,
            ["runtime:sk-draft-A", "persist", "runtime:sk-saved-A"]
        )
        XCTAssertEqual(recorder.keys.last, "sk-saved-A")
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-saved-A")
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)

        recorder.reset()
        service.setPersistFailure("删除失败")
        store.deleteActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "删除失败" }
        XCTAssertEqual(
            recorder.events,
            ["runtime:sk-saved-B", "persist", "runtime:sk-saved-A"]
        )
        XCTAssertEqual(recorder.keys.last, "sk-saved-A")
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-saved-A")
        XCTAssertEqual(ctx.backend.value(for: "profile-b"), "sk-saved-B")
        XCTAssertEqual(try ctx.readDocument(), baselineDoc)

        recorder.reset()
        service.setPersistFailure("切换失败")
        store.selectProfile(id: "profile-b")
        await waitForLLMCondition { !store.isBusy && store.statusMessage == "切换失败" }
        XCTAssertEqual(
            recorder.events,
            ["runtime:sk-draft-A", "persist", "runtime:sk-saved-A"]
        )
        XCTAssertEqual(recorder.keys.last, "sk-saved-A")
        XCTAssertEqual(store.activeProfileID, "profile-a")
        XCTAssertEqual(store.config.api_key, "sk-draft-A")
        XCTAssertEqual(ctx.backend.value(for: "profile-a"), "sk-saved-A")
    }

    func testDeleteHelpersAndProfileLabels() {
        XCTAssertFalse(LLMSettingsStore.canDeleteProfile(profileCount: 1))
        XCTAssertTrue(LLMSettingsStore.canDeleteProfile(profileCount: 2))
        XCTAssertEqual(LLMSettingsStore.lastProfileDeleteHelp, "至少保留一个配置方案")

        let unnamed = LLMProviderProfile(
            id: "1",
            name: "   ",
            base_url: "https://host.example/v1",
            model: "model-x",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        XCTAssertEqual(unnamed.displayName, "默认配置")
        XCTAssertEqual(unnamed.pickerLabel, "默认配置 · model-x")
        let otherModel = LLMProviderProfile(
            id: "2",
            name: "   ",
            base_url: "https://other.example/v1",
            model: "model-y",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        XCTAssertNotEqual(unnamed.pickerLabel, otherModel.pickerLabel)
        let hostOnly = LLMProviderProfile(
            id: "3",
            name: "Host",
            base_url: "https://api.example.com/v1",
            model: "  ",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true
        )
        XCTAssertEqual(hostOnly.pickerLabel, "Host · api.example.com")
    }
}
