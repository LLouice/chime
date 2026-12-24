import AppKit
import Foundation
import XCTest
@testable import ChimeIME

private final class LLMTestEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [LLMStreamEvent] = []

    func append(_ event: LLMStreamEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var values: [LLMStreamEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private final class LLMTestService: @unchecked Sendable {
    private let lock = NSLock()
    private let fetchedConfig: LLMConfigDTO?
    private let fetchError: String?
    private var fetchFailuresRemaining: Int
    private let persistResponse: LLMFfiResponse
    private let testResponse: LLMFfiResponse
    private var _fetchCalls = 0
    private var _persistCalls = 0
    private var _testCalls = 0
    private var _lastSavedJSON: String?

    init(
        fetchedConfig: LLMConfigDTO? = nil,
        fetchError: String? = nil,
        fetchFailures: Int = 0,
        persistResponse: LLMFfiResponse = LLMFfiResponse(ok: true, text: "saved", error: nil),
        testResponse: LLMFfiResponse = LLMFfiResponse(ok: true, text: "好", error: nil)
    ) {
        self.fetchedConfig = fetchedConfig
        self.fetchError = fetchError
        self.fetchFailuresRemaining = fetchFailures
        self.persistResponse = persistResponse
        self.testResponse = testResponse
    }

    func fetch() -> (config: LLMConfigDTO?, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        _fetchCalls += 1
        if fetchFailuresRemaining > 0 {
            fetchFailuresRemaining -= 1
            return (nil, fetchError ?? "读取 AI 配置失败")
        }
        return (fetchedConfig, fetchedConfig == nil ? fetchError : nil)
    }

    func persist(_ json: String) -> LLMFfiResponse {
        lock.lock()
        defer { lock.unlock() }
        _persistCalls += 1
        _lastSavedJSON = json
        return persistResponse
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

    var lastSavedJSON: String? {
        lock.lock()
        defer { lock.unlock() }
        return _lastSavedJSON
    }
}

final class LLMStreamStateTests: XCTestCase {
    private func delta(
        _ text: String,
        id: UInt64 = 7,
        status: Int32 = LLMStreamEvent.statusOK
    ) -> LLMStreamEvent {
        LLMStreamEvent(
            requestID: id,
            kind: LLMStreamEvent.kindDelta,
            status: status,
            text: text
        )
    }

    private func final(
        _ text: String,
        id: UInt64 = 7,
        status: Int32 = LLMStreamEvent.statusOK
    ) -> LLMStreamEvent {
        LLMStreamEvent(
            requestID: id,
            kind: LLMStreamEvent.kindFinal,
            status: status,
            text: text
        )
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - Config / hotkey / validator / connection test pure logic

    func testActionHotkeyValuesAndValidation() {
        XCTAssertEqual(LLMActionHotkey.optionReturn.rawValue, "option_return")
        XCTAssertEqual(LLMActionHotkey.controlReturn.rawValue, "control_return")
        XCTAssertEqual(LLMActionHotkey.optionSpace.rawValue, "option_space")
        XCTAssertEqual(LLMActionHotkey.none.rawValue, "none")
        XCTAssertEqual(
            LLMActionHotkey.allCases.map(\.rawValue),
            ["option_return", "control_return", "option_space", "none"]
        )
        for hotkey in LLMActionHotkey.allCases {
            XCTAssertTrue(LLMActionHotkey.isValid(hotkey.rawValue))
            XCTAssertEqual(LLMActionHotkey(rawValue: hotkey.rawValue), hotkey)
            XCTAssertFalse(hotkey.displayName.isEmpty)
            XCTAssertEqual(hotkey.id, hotkey.rawValue)
        }
        XCTAssertEqual(LLMActionHotkey.optionReturn.displayName, "Option + Return")
        XCTAssertFalse(LLMActionHotkey.none.isEnabled)
        XCTAssertTrue(LLMActionHotkey.optionSpace.isEnabled)
        XCTAssertFalse(LLMActionHotkey.isValid("cmd_return"))
        XCTAssertFalse(LLMActionHotkey.isValid(""))
    }

    func testConfigValidatorRulesAndKeyRedaction() {
        let valid = LLMConfigDTO(
            enabled: true,
            base_url: "https://example.com/v1",
            api_key: "sk-secret-do-not-echo",
            model: "group/test",
            temperature: 0.3,
            max_tokens: 512,
            timeout_ms: 15_000,
            streaming: true,
            action_hotkey: "option_return",
            auto_pinyin: true,
            auto_pinyin_delay_ms: 300,
            auto_pinyin_min_chars: 6
        )
        XCTAssertNil(LLMConfigValidator.validationError(for: valid))

        var bad = valid
        bad.base_url = "ftp://example.com"
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))
        bad.base_url = "http://"
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))

        bad = valid
        bad.model = "   "
        XCTAssertEqual(LLMConfigValidator.validationError(for: bad), "模型 ID 不能为空")

        bad = valid
        bad.api_key = "  "
        XCTAssertEqual(LLMConfigValidator.validationError(for: bad), "API Key 不能为空")

        bad = valid
        bad.temperature = 2.5
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))
        bad.temperature = -0.1
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))
        bad.temperature = .nan
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))

        bad = valid
        bad.max_tokens = 0
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))

        bad = valid
        bad.timeout_ms = 0
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))

        bad = valid
        bad.action_hotkey = "cmd_space"
        XCTAssertEqual(LLMConfigValidator.validationError(for: bad), "动作快捷键无效")

        bad = valid
        bad.auto_pinyin_delay_ms = 99
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))
        bad.auto_pinyin_delay_ms = 100
        XCTAssertNil(LLMConfigValidator.validationError(for: bad))
        bad.auto_pinyin_delay_ms = 3000
        XCTAssertNil(LLMConfigValidator.validationError(for: bad))
        bad.auto_pinyin_delay_ms = 3001
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))

        bad = valid
        bad.auto_pinyin_min_chars = 1
        XCTAssertNotNil(LLMConfigValidator.validationError(for: bad))
        bad.auto_pinyin_min_chars = 2
        XCTAssertNil(LLMConfigValidator.validationError(for: bad))
        bad.auto_pinyin_min_chars = 20
        XCTAssertNil(LLMConfigValidator.validationError(for: bad))
        bad.auto_pinyin_min_chars = 21
        let message = LLMConfigValidator.validationError(for: bad)
        XCTAssertNotNil(message)
        XCTAssertFalse(message?.contains(valid.api_key) ?? false)
    }

    @MainActor
    func testConnectionTestOutcome() {
        let ok = LLMSettingsStore.connectionTestOutcome(
            response: LLMFfiResponse(ok: true, text: "好", error: nil),
            elapsedMs: 123
        )
        XCTAssertTrue(ok.ok)
        XCTAssertEqual(ok.message, "连接成功 · 123 ms")

        let failed = LLMSettingsStore.connectionTestOutcome(
            response: LLMFfiResponse(ok: false, text: "", error: "AI 尚未配置"),
            elapsedMs: 5
        )
        XCTAssertFalse(failed.ok)
        XCTAssertEqual(failed.message, "AI 尚未配置")

        let generic = LLMSettingsStore.connectionTestOutcome(
            response: LLMFfiResponse(ok: false, text: "", error: nil),
            elapsedMs: 5
        )
        XCTAssertFalse(generic.ok)
        XCTAssertEqual(generic.message, "连接失败")
    }

    @MainActor
    func testSettingsStoreInvalidSaveKeepsDraft() {
        let store = LLMSettingsStore.shared
        let original = store.config
        defer { store.config = original }

        var draft = LLMConfigDTO.default
        draft.enabled = true
        draft.api_key = "sk-draft-secret"
        draft.auto_pinyin_delay_ms = 50
        store.config = draft

        store.save()

        XCTAssertTrue(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "自动拼音延迟必须在 100 到 3000 ms 之间")
        XCTAssertEqual(store.config, draft)
        XCTAssertEqual(store.config.api_key, "sk-draft-secret")
    }

    @MainActor
    func testEnsureLoadedLoadsOnceWithoutRepeating() async {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let config = LLMConfigDTO.default
        let service = LLMTestService(fetchedConfig: config)
        let store = LLMSettingsStore(
            fetchConfig: { service.fetch() },
            persistConfig: { service.persist($0) },
            runConnectionTest: { service.test() },
            profilesFileURL: ctx.fileURL,
            keychain: ctx.keychain
        )
        XCTAssertFalse(store.isLoaded)
        store.ensureLoaded()
        await waitUntil { !store.isLoading && service.fetchCalls == 1 }
        XCTAssertTrue(store.isLoaded)
        XCTAssertFalse(store.isLoading)

        store.ensureLoaded()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(service.fetchCalls, 1)
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testEnsureLoadedRetriesAfterFailureThenCaches() async {
        var loaded = LLMConfigDTO.default
        loaded.action_hotkey = "option_space"
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMTestService(
            fetchedConfig: loaded,
            fetchError: "读取 AI 配置失败",
            fetchFailures: 1
        )
        let store = LLMSettingsStore(
            fetchConfig: { service.fetch() },
            persistConfig: { service.persist($0) },
            runConnectionTest: { service.test() },
            profilesFileURL: ctx.fileURL,
            keychain: ctx.keychain
        )

        store.ensureLoaded()
        await waitUntil { !store.isLoading && service.fetchCalls == 1 }
        XCTAssertFalse(store.isLoaded)
        XCTAssertTrue(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "读取 AI 配置失败")

        store.ensureLoaded()
        await waitUntil { !store.isLoading && service.fetchCalls == 2 }
        XCTAssertTrue(store.isLoaded)
        XCTAssertFalse(store.statusIsError)
        XCTAssertNil(store.statusMessage)
        XCTAssertEqual(store.config.action_hotkey, "option_space")

        store.ensureLoaded()
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(service.fetchCalls, 2)
    }

    @MainActor
    func testSaveAndTestSavesDraftThenTestsAndClearsOnEdit() async throws {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        var draft = LLMConfigDTO.default
        draft.enabled = true
        draft.api_key = "sk-test"
        draft.keychain_account = "test-profile-id"
        draft.action_hotkey = "option_space"
        draft.auto_pinyin_delay_ms = 450
        draft.auto_pinyin_min_chars = 8
        let service = LLMTestService(
            fetchedConfig: draft,
            testResponse: LLMFfiResponse(ok: true, text: "好", error: nil)
        )
        let store = LLMSettingsStore(
            fetchConfig: { service.fetch() },
            persistConfig: { service.persist($0) },
            runConnectionTest: { service.test() },
            profilesFileURL: ctx.fileURL,
            keychain: ctx.keychain
        )
        store.config = draft
        store.saveAndTest()
        await waitUntil {
            !store.isBusy && service.testCalls == 1
        }

        XCTAssertEqual(service.persistCalls, 1)
        XCTAssertEqual(service.fetchCalls, 1)
        XCTAssertEqual(service.testCalls, 1)
        XCTAssertTrue(store.isLoaded)
        XCTAssertFalse(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "AI 配置已保存")
        XCTAssertEqual(store.testSucceeded, true)
        let testMessage = try XCTUnwrap(store.testMessage)
        XCTAssertTrue(testMessage.hasPrefix("连接成功 · "))
        XCTAssertTrue(testMessage.hasSuffix(" ms"))

        let savedJSON = try XCTUnwrap(service.lastSavedJSON)
        let decoded = try JSONDecoder().decode(LLMConfigDTO.self, from: Data(savedJSON.utf8))
        var expectedSaved = draft
        expectedSaved.api_key = ""
        expectedSaved.keychain_account = store.activeProfileID
        XCTAssertEqual(decoded, expectedSaved)
        XCTAssertEqual(ctx.backend.value(for: store.activeProfileID), "sk-test")

        // Editing the draft clears any stale test result.
        var edited = store.config
        edited.temperature = 1.1
        store.config = edited
        XCTAssertNil(store.testMessage)
        XCTAssertNil(store.testSucceeded)

        // Save also clears any stale test result (validation failure path).
        store.config = draft
        store.testConnection()
        await waitUntil { !store.isTesting && service.testCalls == 2 }
        XCTAssertNotNil(store.testMessage)
        var invalid = draft
        invalid.auto_pinyin_min_chars = 1
        store.config = invalid
        store.testConnection()
        await waitUntil { !store.isTesting && service.testCalls == 3 }
        XCTAssertNotNil(store.testMessage)
        store.config = invalid
        store.save()
        XCTAssertTrue(store.statusIsError)
        XCTAssertNil(store.testMessage)
    }

    @MainActor
    func testSaveAndTestValidationFailureSkipsPersistAndTest() async {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMTestService(fetchedConfig: LLMConfigDTO.default)
        let store = LLMSettingsStore(
            fetchConfig: { service.fetch() },
            persistConfig: { service.persist($0) },
            runConnectionTest: { service.test() },
            profilesFileURL: ctx.fileURL,
            keychain: ctx.keychain
        )
        var draft = LLMConfigDTO.default
        draft.enabled = true
        draft.api_key = "sk-draft"
        draft.auto_pinyin_min_chars = 1
        store.config = draft

        store.saveAndTest()
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertTrue(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "自动拼音最少字符数必须在 2 到 20 之间")
        XCTAssertFalse(store.isSaving)
        XCTAssertFalse(store.isTesting)
        XCTAssertEqual(service.persistCalls, 0)
        XCTAssertEqual(service.testCalls, 0)
        XCTAssertEqual(store.config, draft)
        XCTAssertNil(store.testMessage)
    }

    @MainActor
    func testSaveAndTestSaveFailureSkipsTestAndKeepsDraft() async {
        let ctx = makeLLMTestProfilesContext()
        defer { ctx.cleanup() }
        let service = LLMTestService(
            fetchedConfig: LLMConfigDTO.default,
            persistResponse: LLMFfiResponse(ok: false, text: "", error: "AI 配置 JSON 格式错误")
        )
        let store = LLMSettingsStore(
            fetchConfig: { service.fetch() },
            persistConfig: { service.persist($0) },
            runConnectionTest: { service.test() },
            profilesFileURL: ctx.fileURL,
            keychain: ctx.keychain
        )
        var draft = LLMConfigDTO.default
        draft.enabled = true
        draft.api_key = "sk-draft"
        store.config = draft

        store.saveAndTest()
        await waitUntil {
            !store.isBusy && service.persistCalls == 1
        }

        XCTAssertTrue(store.statusIsError)
        XCTAssertEqual(store.statusMessage, "AI 配置 JSON 格式错误")
        XCTAssertEqual(service.persistCalls, 1)
        XCTAssertEqual(service.fetchCalls, 0)
        XCTAssertEqual(service.testCalls, 0)
        XCTAssertEqual(store.config, draft)
        XCTAssertNil(store.testMessage)
    }

    // MARK: - Streaming attempt state machine

    func testStreamAccumulatesDeltasAndFinalReplacesOnce() {
        var state = LLMRewriteAttemptState()
        let attempt = state.beginAttempt()
        XCTAssertTrue(state.register(requestID: 42, attempt: attempt))

        XCTAssertEqual(state.receive(delta("你", id: 42), attempt: attempt), .delta("你"))
        XCTAssertEqual(state.receive(delta("好", id: 42), attempt: attempt), .delta("你好"))
        XCTAssertEqual(state.accumulatedText, "你好")
        XCTAssertEqual(state.deltaCount, 2)
        XCTAssertFalse(state.isTerminal)

        XCTAssertEqual(
            state.receive(final("  你好世界  ", id: 42), attempt: attempt),
            .completed(text: "你好世界")
        )
        XCTAssertTrue(state.isTerminal)
        XCTAssertEqual(state.accumulatedText, "你好世界")
        XCTAssertEqual(state.deltaCount, 2)

        // Duplicate final and late delta must be ignored.
        XCTAssertNil(state.receive(final("另一个", id: 42), attempt: attempt))
        XCTAssertNil(state.receive(delta("!", id: 42), attempt: attempt))
        XCTAssertEqual(state.phase, .completed(text: "你好世界"))
        XCTAssertEqual(state.deltaCount, 2)
    }

    func testStreamIgnoresMismatchedRequestAndAdoptsEarlyEvent() {
        var state = LLMRewriteAttemptState()
        let attempt = state.beginAttempt()

        // A synchronous startup callback can arrive before the FFI returns its request id.
        XCTAssertEqual(state.receive(delta("A", id: 9), attempt: attempt), .delta("A"))
        XCTAssertEqual(state.requestID, 9)
        XCTAssertTrue(state.register(requestID: 9, attempt: attempt))
        XCTAssertFalse(state.register(requestID: 10, attempt: attempt))

        XCTAssertNil(state.receive(delta("B", id: 10), attempt: attempt))
        XCTAssertEqual(state.receive(delta("C", id: 9), attempt: attempt), .delta("AC"))
        XCTAssertEqual(state.deltaCount, 2)
    }

    func testStreamErrorCancelAndEmptyFinal() {
        var state = LLMRewriteAttemptState()
        var attempt = state.beginAttempt()
        XCTAssertEqual(
            state.receive(final(" 网络错误 ", id: 1, status: LLMStreamEvent.statusError), attempt: attempt),
            .failed(message: "网络错误")
        )
        XCTAssertTrue(state.isTerminal)
        XCTAssertEqual(state.phase, .failed(message: "网络错误"))
        XCTAssertNil(state.receive(delta("late", id: 1), attempt: attempt))

        attempt = state.beginAttempt()
        XCTAssertEqual(state.phase, .running)
        XCTAssertEqual(state.accumulatedText, "")
        XCTAssertEqual(state.deltaCount, 0)
        XCTAssertEqual(
            state.receive(final("", id: 2, status: LLMStreamEvent.statusCancelled), attempt: attempt),
            .cancelled
        )
        XCTAssertTrue(state.isTerminal)
        XCTAssertEqual(state.phase, .cancelled)
        XCTAssertNil(
            state.receive(final("duplicate", id: 2, status: LLMStreamEvent.statusError), attempt: attempt)
        )

        attempt = state.beginAttempt()
        XCTAssertEqual(
            state.receive(final("   ", id: 3), attempt: attempt),
            .failed(message: "AI 没有返回可用文本")
        )
        XCTAssertNil(state.receive(final("later", id: 3), attempt: attempt))
    }

    func testRetryIgnoresStaleAttemptEventsAndRequests() {
        var state = LLMRewriteAttemptState()
        let first = state.beginAttempt()
        XCTAssertTrue(state.register(requestID: 11, attempt: first))
        XCTAssertEqual(state.receive(delta("旧", id: 11), attempt: first), .delta("旧"))
        XCTAssertEqual(state.deltaCount, 1)

        let second = state.beginAttempt()
        XCTAssertEqual(second, 2)
        XCTAssertEqual(state.requestID, 0)
        XCTAssertEqual(state.accumulatedText, "")
        XCTAssertEqual(state.deltaCount, 0)
        XCTAssertFalse(state.isTerminal)
        XCTAssertFalse(state.register(requestID: 12, attempt: first))
        XCTAssertTrue(state.register(requestID: 12, attempt: second))

        // Late result from the superseded attempt/request is ignored even after retry.
        XCTAssertNil(state.receive(final("旧结果", id: 11), attempt: first))
        XCTAssertNil(state.receive(final("旧结果", id: 11), attempt: second))
        XCTAssertNil(state.receive(delta("旧delta", id: 11), attempt: second))

        XCTAssertEqual(state.receive(delta("新", id: 12), attempt: second), .delta("新"))
        XCTAssertEqual(state.deltaCount, 1)
        XCTAssertEqual(
            state.receive(final("新结果", id: 12), attempt: second),
            .completed(text: "新结果")
        )
    }

    func testNonStreamingFinishAndFailureRespectAttempt() {
        var state = LLMRewriteAttemptState()
        let first = state.beginAttempt()
        XCTAssertEqual(state.finish(text: "  结果 ", attempt: first), .completed(text: "结果"))
        XCTAssertNil(state.finish(text: "再次", attempt: first))
        XCTAssertNil(state.fail(message: "失败", attempt: first))
        XCTAssertNil(state.receive(final("流式", id: 1), attempt: first))

        let second = state.beginAttempt()
        XCTAssertNil(state.finish(text: "旧", attempt: first))
        XCTAssertEqual(state.fail(message: "出错", attempt: second), .failed(message: "出错"))
        XCTAssertTrue(state.isTerminal)
        XCTAssertNil(state.fail(message: "再次", attempt: second))
    }

    func testStreamCallbackContextDeliversFinalOnlyOnce() {
        let collector = LLMTestEventCollector()
        let context = LLMStreamCallbackContext { collector.append($0) }

        XCTAssertTrue(context.deliver(delta("你")))
        XCTAssertFalse(context.hasFinished)
        XCTAssertTrue(context.deliver(final("你好")))
        XCTAssertTrue(context.hasFinished)
        XCTAssertFalse(context.deliver(final("重复")))
        XCTAssertFalse(context.deliver(delta("迟到")))

        let events = collector.values
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.isDelta, true)
        XCTAssertEqual(events.last?.isFinal, true)
        XCTAssertEqual(events.last?.text, "你好")

        XCTAssertTrue(context.claimRelease())
        XCTAssertFalse(context.claimRelease())
    }

    func testStreamThrottleCoalescesLatestText() {
        let base: CFAbsoluteTime = 1_000
        var throttle = LLMStreamThrottle(minInterval: 0.05)

        XCTAssertEqual(throttle.recordDelta(accumulated: "A", at: base), "A")
        XCTAssertNil(throttle.recordDelta(accumulated: "AB", at: base + 0.01))
        XCTAssertNil(throttle.recordDelta(accumulated: "ABC", at: base + 0.03))
        XCTAssertEqual(throttle.pendingText, "ABC")
        XCTAssertEqual(throttle.remainingDelay(at: base + 0.03), 0.02, accuracy: 0.0001)
        XCTAssertNil(throttle.flushPending(at: base + 0.04))
        XCTAssertEqual(throttle.pendingText, "ABC")
        XCTAssertEqual(throttle.flushPending(at: base + 0.06), "ABC")
        XCTAssertNil(throttle.flushPending(at: base + 0.07))

        XCTAssertNil(throttle.recordDelta(accumulated: "ABCD", at: base + 0.08))
        XCTAssertEqual(throttle.flushPending(at: base + 0.12), "ABCD")
        XCTAssertNil(throttle.recordDelta(accumulated: "ABCDE", at: base + 0.13))
        XCTAssertEqual(throttle.flushPending(at: base + 0.18), "ABCDE")
        XCTAssertEqual(throttle.recordDelta(accumulated: "ABCDEF", at: base + 0.24), "ABCDEF")

        throttle.reset()
        XCTAssertNil(throttle.pendingText)
        XCTAssertNil(throttle.lastFlushAt)
    }

    // MARK: - Preview panel key mapping and state

    @MainActor
    func testRewritePreviewPanelKeyMapping() {
        // AI mode: only Esc, non-empty Enter, and follow-up-capable Tab are consumed.
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 53,
                chars: "\u{1b}",
                showsVoiceActions: false,
                hasResult: false,
                hasFollowUp: false
            ),
            .cancel
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 36,
                chars: "\r",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: false
            ),
            .acceptReplace
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 76,
                chars: "\r",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: false
            ),
            .acceptReplace
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 36,
                chars: "\r",
                showsVoiceActions: false,
                hasResult: false,
                hasFollowUp: false
            )
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 48,
                chars: "\t",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: false
            )
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 48,
                chars: "\t",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: true
            ),
            .followUpVoice
        )
        // AI mode letters pass through to the host (buttons are click-only).
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 15,
                chars: "r",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: true
            )
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 8,
                chars: "c",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: true
            )
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 0,
                chars: "R",
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: true
            )
        )

        // Command/Ctrl/Option chords always pass through (AI and voice modes).
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 36,
                chars: "\r",
                flags: [.command],
                showsVoiceActions: false,
                hasResult: true,
                hasFollowUp: true
            )
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 53,
                chars: "\u{1b}",
                flags: [.control],
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            )
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 8,
                chars: "c",
                flags: [.option],
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            )
        )

        // Voice mode preserves Enter/Tab/R/C semantics.
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 36,
                chars: "\r",
                showsVoiceActions: true,
                hasResult: false,
                hasFollowUp: true
            ),
            .acceptReplace
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 48,
                chars: "\t",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            ),
            .followUpVoice
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 48,
                chars: "\t",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: false
            )
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 15,
                chars: "r",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            ),
            .insertRawSpeech
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 0,
                chars: "R",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            ),
            .insertRawSpeech
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 8,
                chars: "c",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            ),
            .copy
        )
        XCTAssertEqual(
            RewritePreviewPanel.keyAction(
                keyCode: 0,
                chars: "C",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            ),
            .copy
        )
        XCTAssertNil(
            RewritePreviewPanel.keyAction(
                keyCode: 0,
                chars: "x",
                showsVoiceActions: true,
                hasResult: true,
                hasFollowUp: true
            )
        )
    }

    @MainActor
    func testPreviewPanelClearsPartialOnErrorAndPassesThroughKeys() {
        let panel = RewritePreviewPanel.shared
        var accepted: [String] = []
        var cancelled = 0
        panel.onAcceptReplace = { accepted.append($0) }
        panel.onCancel = { cancelled += 1 }
        panel.onCopy = nil
        panel.onRetry = nil
        panel.onFollowUpVoice = nil
        panel.onInsertRawSpeech = nil
        defer {
            panel.onAcceptReplace = nil
            panel.onCancel = nil
            panel.onCopy = nil
            panel.onRetry = nil
            panel.onFollowUpVoice = nil
            panel.onInsertRawSpeech = nil
            panel.dismiss()
        }

        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "AI 润色",
            statusText: "正在调用 AI 润色…",
            showsVoiceActions: false
        )
        panel.updateStreaming(
            text: "半截",
            tokensGenerated: 1,
            tokensPerSecond: 0,
            elapsedMs: 10
        )
        XCTAssertTrue(panel.handleKeyDown(keyCode: 36, chars: "\r"))
        XCTAssertEqual(accepted, ["半截"])

        panel.showError("网络错误", title: "AI 润色失败", elapsedMs: 50)
        XCTAssertTrue(panel.currentRewrittenText.isEmpty)
        // Error state has no valid result: Enter passes through instead of accepting hidden text.
        XCTAssertFalse(panel.handleKeyDown(keyCode: 36, chars: "\r"))
        XCTAssertEqual(accepted, ["半截"])
        // AI mode printable letters pass through.
        XCTAssertFalse(panel.handleKeyDown(keyCode: 8, chars: "c"))
        XCTAssertFalse(panel.handleKeyDown(keyCode: 15, chars: "r"))
        // Modifier chords pass through.
        XCTAssertFalse(panel.handleKeyDown(keyCode: 53, chars: "\u{1b}", flags: [.option]))
        XCTAssertEqual(cancelled, 0)
        // Esc is consumed.
        XCTAssertTrue(panel.handleKeyDown(keyCode: 53, chars: "\u{1b}"))
        XCTAssertEqual(cancelled, 1)
    }

    @MainActor
    func testPreviewPanelVoiceModeKeySemantics() {
        let panel = RewritePreviewPanel.shared
        var events: [String] = []
        panel.onAcceptReplace = { events.append("accept:\($0)") }
        panel.onCopy = { events.append("copy:\($0)") }
        panel.onCancel = { events.append("cancel") }
        panel.onRetry = { events.append("retry") }
        panel.onFollowUpVoice = { events.append("tab") }
        panel.onInsertRawSpeech = { events.append("raw") }
        defer {
            panel.onAcceptReplace = nil
            panel.onCopy = nil
            panel.onCancel = nil
            panel.onRetry = nil
            panel.onFollowUpVoice = nil
            panel.onInsertRawSpeech = nil
            panel.dismiss()
        }

        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "本地改写",
            statusText: "正在本地流式改写…",
            showsVoiceActions: true
        )
        panel.updateStreaming(text: "原始", tokensGenerated: 2, tokensPerSecond: 10)
        XCTAssertTrue(panel.handleKeyDown(keyCode: 48, chars: "\t"))
        XCTAssertTrue(panel.handleKeyDown(keyCode: 15, chars: "r"))
        XCTAssertTrue(panel.handleKeyDown(keyCode: 8, chars: "c"))
        XCTAssertTrue(panel.handleKeyDown(keyCode: 36, chars: "\r"))
        XCTAssertEqual(events, ["tab", "raw", "copy:原始", "accept:原始"])

        XCTAssertFalse(panel.handleKeyDown(keyCode: 8, chars: "c", flags: [.command]))
        panel.onFollowUpVoice = nil
        XCTAssertFalse(panel.handleKeyDown(keyCode: 48, chars: "\t"))
    }

    @MainActor
    func testDismissForPassthroughLeavesVoicePanelVisible() {
        let panel = RewritePreviewPanel.shared
        defer {
            panel.onFollowUpVoice = nil
            panel.onInsertRawSpeech = nil
            panel.onAcceptReplace = nil
            panel.onCopy = nil
            panel.onCancel = nil
            panel.dismiss()
        }
        panel.present(
            anchor: NSRect(x: 100, y: 100, width: 1, height: 18),
            instruction: "本地改写",
            statusText: "正在本地流式改写…",
            showsVoiceActions: true
        )
        XCTAssertTrue(panel.isVisible)
        LLMRewriteController.shared.dismissForPassthrough()
        XCTAssertTrue(panel.isVisible)
    }
}
