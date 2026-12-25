import CChimeFFI
import Foundation
import XCTest

@testable import ChimeIME

// MARK: - Shared helpers

final class LLMProfileTestService: @unchecked Sendable {
    private let lock = NSLock()
    private var fetchedConfig: LLMConfigDTO?
    private var fetchError: String?
    private let persistResponse: LLMFfiResponse
    private let testResponse: LLMFfiResponse
    private var _persistFailure: String?
    private var _fetchCalls = 0
    private var _persistCalls = 0
    private var _testCalls = 0
    private var _lastSavedJSON: String?

    init(
        fetchedConfig: LLMConfigDTO? = nil,
        fetchError: String? = nil,
        persistResponse: LLMFfiResponse = LLMFfiResponse(ok: true, text: "saved", error: nil),
        testResponse: LLMFfiResponse = LLMFfiResponse(ok: true, text: "好", error: nil)
    ) {
        self.fetchedConfig = fetchedConfig
        self.fetchError = fetchError
        self.persistResponse = persistResponse
        self.testResponse = testResponse
    }

    func fetch() -> (config: LLMConfigDTO?, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        _fetchCalls += 1
        return (fetchedConfig, fetchError)
    }

    func persist(_ json: String) -> LLMFfiResponse {
        lock.lock()
        defer { lock.unlock() }
        _persistCalls += 1
        _lastSavedJSON = json
        if let failure = _persistFailure {
            return LLMFfiResponse(ok: false, text: "", error: failure)
        }
        return persistResponse
    }

    func test() -> LLMFfiResponse {
        lock.lock()
        defer { lock.unlock() }
        _testCalls += 1
        return testResponse
    }

    var fetchCalls: Int { lock.withLock { _fetchCalls } }
    var persistCalls: Int { lock.withLock { _persistCalls } }
    var testCalls: Int { lock.withLock { _testCalls } }
    var lastSavedJSON: String? { lock.withLock { _lastSavedJSON } }
}

final class LLMRuntimeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [String] = []
    private var _keys: [String?] = []

    func record(_ event: String) {
        lock.withLock { _events.append(event) }
    }

    func setKey(_ key: String?) {
        lock.withLock {
            _events.append("runtime:\(key ?? "<nil>")")
            _keys.append(key)
        }
    }

    var events: [String] { lock.withLock { _events } }
    var keys: [String?] { lock.withLock { _keys } }
    func reset() {
        lock.withLock {
            _events.removeAll()
            _keys.removeAll()
        }
    }
}

struct LLMTestProfilesContext {
    let dir: URL
    let fileURL: URL
    let store: LLMProfilesStore

    func cleanup() {
        try? FileManager.default.removeItem(at: dir)
    }
}

func makeLLMTestProfilesContext() -> LLMTestProfilesContext {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("chime-llm-profiles-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let fileURL = dir.appendingPathComponent("llm_profiles.json")
    return LLMTestProfilesContext(
        dir: dir,
        fileURL: fileURL,
        store: LLMProfilesStore(fileURL: fileURL)
    )
}

private func waitForLLMCondition(
    timeout: TimeInterval = 3,
    _ condition: @escaping @MainActor () -> Bool
) async {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await MainActor.run(body: condition) { return }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
}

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

private func profile(
    id: String,
    name: String,
    key: String = "",
    base: String = "https://a.example/v1",
    model: String = "model-a"
) -> LLMProviderProfile {
    LLMProviderProfile(
        id: id,
        name: name,
        base_url: base,
        model: model,
        temperature: 0.3,
        max_tokens: 512,
        timeout_ms: 15_000,
        streaming: true,
        api_key: key
    )
}

@MainActor
private func makeStore(
    service: LLMProfileTestService,
    context: LLMTestProfilesContext,
    recorder: LLMRuntimeRecorder? = nil
) -> LLMSettingsStore {
    let setter: (@Sendable (String?) -> Void)?
    if let recorder {
        setter = { key in recorder.setKey(key) }
    } else {
        setter = nil
    }
    return LLMSettingsStore(
        fetchConfig: { service.fetch() },
        persistConfig: { service.persist($0) },
        runConnectionTest: { service.test() },
        profilesFileURL: context.fileURL,
        runtimeKeySetter: setter
    )
}

/// Decodes a materialized llm.toml JSON string.
private func decodeConfig(_ json: String) throws -> LLMConfigDTO {
    try JSONDecoder().decode(LLMConfigDTO.self, from: Data(json.utf8))
}

// MARK: - Profiles & config tests

final class LLMProfilesStoreTests: XCTestCase {
    func testProfilesRoundTripIncludesKeyAndBackwardCompatibleMissingKey() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let p = profile(id: "p1", name: "方案 A", key: "sk-a")
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "p1", profiles: [p]))
        let loaded = try XCTUnwrap(ctx.store.load())
        XCTAssertEqual(loaded.profiles, [p])
        XCTAssertEqual(loaded.profiles[0].api_key, "sk-a")
        let mode =
            try FileManager.default.attributesOfItem(atPath: ctx.fileURL.path)[.posixPermissions]
            as? Int
        XCTAssertEqual(mode, 0o600)

        let legacyJSON = """
            {"active_profile_id":"p1","profiles":[{"id":"p1","name":"方案 A","base_url":"https://a.example/v1","model":"model-a","temperature":0.3,"max_tokens":512,"timeout_ms":15000,"streaming":true}]}
            """
        let legacy = try JSONDecoder().decode(
            LLMProfilesDocument.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(legacy.profiles[0].api_key, "")
    }

    func testBootstrapMissingProfilesCreatesProfileWithInlineKey() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let loaded = legacyConfig(key: "sk-inline")
        let recorder = LLMRuntimeRecorder()
        let service = LLMProfileTestService()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) },
            setRuntimeKey: { recorder.setKey($0) }
        )
        XCTAssertTrue(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(outcome.config, loaded)
        XCTAssertEqual(outcome.config.api_key, "sk-inline")
        XCTAssertEqual(outcome.profiles.count, 1)
        XCTAssertEqual(outcome.profiles[0].api_key, "sk-inline")
        XCTAssertEqual(recorder.keys, ["sk-inline"])
        XCTAssertEqual(service.persistCalls, 0)
        let saved = try XCTUnwrap(ctx.store.load())
        XCTAssertEqual(saved.profiles[0].api_key, "sk-inline")
    }

    func testBootstrapExistingProfileAppliesFieldsAndKeyAndMaterializesInlineTOML() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let p = profile(id: "p1", name: "方案 A", key: "sk-profile")
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "p1", profiles: [p]))
        var loaded = legacyConfig(key: "sk-stale", base: "https://stale/v1", model: "stale")
        let service = LLMProfileTestService()
        let recorder = LLMRuntimeRecorder()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) },
            setRuntimeKey: { recorder.setKey($0) }
        )
        XCTAssertTrue(outcome.migrated)
        XCTAssertNil(outcome.warning)
        XCTAssertEqual(outcome.config.api_key, "sk-profile")
        XCTAssertEqual(outcome.config.base_url, p.base_url)
        XCTAssertEqual(outcome.config.model, p.model)
        XCTAssertEqual(outcome.config.enabled, true)
        XCTAssertEqual(outcome.config.action_hotkey, "control_return")
        XCTAssertEqual(outcome.config.auto_pinyin, false)
        XCTAssertEqual(recorder.events, ["runtime:sk-profile"])
        XCTAssertEqual(service.persistCalls, 1)
        let persisted = try decodeConfig(try XCTUnwrap(service.lastSavedJSON))
        XCTAssertEqual(persisted.api_key, "sk-profile")
        XCTAssertEqual(persisted.base_url, p.base_url)

        // Re-running with the materialized config is consistent and does not persist.
        loaded = persisted
        let service2 = LLMProfileTestService()
        let outcome2 = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service2.persist($0) }
        )
        XCTAssertFalse(outcome2.migrated)
        XCTAssertEqual(service2.persistCalls, 0)
    }

    func testBootstrapEmptyProfileKeyAdoptsInlineKeyAndPersists() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let p = profile(id: "p1", name: "方案 A", key: "")
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "p1", profiles: [p]))
        var loaded = legacyConfig(key: "sk-inline", base: p.base_url, model: p.model)
        loaded.temperature = p.temperature
        loaded.max_tokens = p.max_tokens
        loaded.timeout_ms = p.timeout_ms
        loaded.streaming = p.streaming
        let service = LLMProfileTestService()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: loaded,
            store: ctx.store,
            persist: { service.persist($0) },
            setRuntimeKey: { _ in }
        )
        XCTAssertEqual(outcome.config.api_key, "sk-inline")
        XCTAssertEqual(outcome.profiles[0].api_key, "sk-inline")
        XCTAssertTrue(outcome.migrated)
        let saved = try XCTUnwrap(ctx.store.load())
        XCTAssertEqual(saved.profiles[0].api_key, "sk-inline")
    }

    func testCorruptProfilesFileBacksUpAndCreatesDefaultProfile() throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        try Data("{bad".utf8).write(to: ctx.fileURL)
        let service = LLMProfileTestService()
        let outcome = LLMProfilesBootstrapper.bootstrap(
            loaded: legacyConfig(key: "sk-x"),
            store: ctx.store,
            persist: { service.persist($0) }
        )
        XCTAssertEqual(outcome.profiles.count, 1)
        XCTAssertEqual(outcome.profiles[0].api_key, "sk-x")
        XCTAssertTrue(outcome.warning?.contains("损坏") == true)
        let backups = try FileManager.default.contentsOfDirectory(atPath: ctx.dir.path)
            .filter { $0.contains(".corrupt-") }
        XCTAssertEqual(backups.count, 1)
    }

    @MainActor
    func testSelectProfileAppliesStoredKeyWithoutRuntimeLookup() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let a = profile(id: "a", name: "A", key: "sk-a")
        let b = profile(
            id: "b", name: "B", key: "sk-b", base: "https://b.example/v1", model: "model-b")
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "a", profiles: [a, b]))
        var loaded = legacyConfig(key: "sk-a", base: a.base_url, model: a.model)
        loaded.temperature = a.temperature
        loaded.max_tokens = a.max_tokens
        loaded.timeout_ms = a.timeout_ms
        loaded.streaming = a.streaming
        let service = LLMProfileTestService(fetchedConfig: loaded)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded }
        XCTAssertEqual(store.config.api_key, "sk-a")

        recorder.reset()
        store.selectProfile(id: "b")
        await waitForLLMCondition { !store.isBusy && store.activeProfileID == "b" }
        XCTAssertEqual(store.config.api_key, "sk-b")
        XCTAssertEqual(store.config.base_url, "https://b.example/v1")
        XCTAssertEqual(store.activeProfileName, "B")
        XCTAssertEqual(recorder.keys.last ?? nil, "sk-b")
        let persisted = try decodeConfig(try XCTUnwrap(service.lastSavedJSON))
        XCTAssertEqual(persisted.api_key, "sk-b")
        XCTAssertEqual(persisted.model, "model-b")
    }

    @MainActor
    func testDuplicateAndDeleteProfileKeepKeysAndMaterializeInlineTOML() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let a = profile(id: "a", name: "A", key: "sk-a")
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "a", profiles: [a]))
        var loaded = legacyConfig(key: "sk-a", base: a.base_url, model: a.model)
        loaded.temperature = a.temperature
        loaded.max_tokens = a.max_tokens
        loaded.timeout_ms = a.timeout_ms
        loaded.streaming = a.streaming
        let service = LLMProfileTestService(fetchedConfig: loaded)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded }

        store.duplicateActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.profiles.count == 2 }
        let copiedID = store.activeProfileID
        XCTAssertNotEqual(copiedID, "a")
        XCTAssertEqual(store.profiles.first(where: { $0.id == copiedID })?.api_key, "sk-a")
        let persistedCopy = try decodeConfig(try XCTUnwrap(service.lastSavedJSON))
        XCTAssertEqual(persistedCopy.api_key, "sk-a")

        store.deleteActiveProfile()
        await waitForLLMCondition { !store.isBusy && store.profiles.count == 1 }
        XCTAssertEqual(store.activeProfileID, "a")
        XCTAssertEqual(store.config.api_key, "sk-a")
        let persistedAfterDelete = try decodeConfig(try XCTUnwrap(service.lastSavedJSON))
        XCTAssertEqual(persistedAfterDelete.api_key, "sk-a")
    }

    @MainActor
    func testSettingsStoreSaveWritesInlineKeyAndTestFailureKeepsDraft() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        var loaded = LLMConfigDTO.default
        loaded.enabled = true
        loaded.api_key = "sk-initial"
        let service = LLMProfileTestService(fetchedConfig: loaded)
        let store = makeStore(service: service, context: ctx)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded }

        var draft = store.config
        draft.api_key = "sk-new"
        draft.model = "new-model"
        store.config = draft
        service.recordPersistFailure("保存失败")
        store.save()
        await waitForLLMCondition { !store.isBusy && store.statusIsError }
        XCTAssertEqual(store.statusMessage, "保存失败")
        XCTAssertEqual(store.config.api_key, "sk-new")

        service.clearPersistFailure()
        store.save()
        await waitForLLMCondition { !store.isBusy && !store.statusIsError }
        let saved = try decodeConfig(try XCTUnwrap(service.lastSavedJSON))
        XCTAssertEqual(saved.api_key, "sk-new")
        XCTAssertEqual(saved.model, "new-model")
    }

    @MainActor
    func testRuntimeKeyOrderOnLoadAndFailedSave() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let a = profile(id: "a", name: "A", key: "sk-a")
        try ctx.store.save(LLMProfilesDocument(active_profile_id: "a", profiles: [a]))
        var loaded = legacyConfig(key: "sk-a", base: a.base_url, model: a.model)
        loaded.temperature = a.temperature
        loaded.max_tokens = a.max_tokens
        loaded.timeout_ms = a.timeout_ms
        loaded.streaming = a.streaming
        let service = LLMProfileTestService(fetchedConfig: loaded)
        let recorder = LLMRuntimeRecorder()
        let store = makeStore(service: service, context: ctx, recorder: recorder)
        store.ensureLoaded()
        await waitForLLMCondition { !store.isBusy && store.isLoaded }
        XCTAssertEqual(recorder.events, ["runtime:<nil>", "runtime:sk-a"])

        recorder.reset()
        var draft = store.config
        draft.api_key = "sk-new"
        store.config = draft
        service.recordPersistFailure("保存失败")
        store.save()
        await waitForLLMCondition { !store.isBusy && store.statusIsError }
        XCTAssertEqual(recorder.keys.last ?? nil, "sk-a")
        XCTAssertEqual(store.config.api_key, "sk-new")
    }
}

extension LLMProfileTestService {
    func recordPersistFailure(_ message: String?) {
        lock.lock()
        defer { lock.unlock() }
        _persistFailure = message
    }

    func clearPersistFailure() {
        lock.lock()
        defer { lock.unlock() }
        _persistFailure = nil
    }
}
