import Foundation
import XCTest
@testable import ChimeIME

final class LLMTaskModelTests: XCTestCase {
    func testTaskMappingAndMenuTitles() {
        XCTAssertEqual(LLMTask.polish.rawValue, "polish")
        XCTAssertEqual(LLMTask.rewrite.rawValue, "rewrite")
        XCTAssertEqual(LLMTask.translate.rawValue, "translate")
        XCTAssertEqual(LLMTask.summarize.rawValue, "summarize")
        XCTAssertEqual(LLMTask.convertPinyin.rawValue, "convert-pinyin")

        XCTAssertEqual(LLMTask.polish.ffiTask, "polish")
        XCTAssertEqual(LLMTask.rewrite.ffiTask, "rewrite")
        XCTAssertEqual(LLMTask.translate.ffiTask, "translate")
        XCTAssertEqual(LLMTask.summarize.ffiTask, "summarize")
        XCTAssertNil(LLMTask.convertPinyin.ffiTask)

        XCTAssertTrue(LLMTask.convertPinyin.usesConvertPinyinFFI)
        XCTAssertFalse(LLMTask.polish.usesConvertPinyinFFI)

        XCTAssertEqual(LLMTask.polish.menuTitle, "AI 润色选中文本")
        XCTAssertEqual(LLMTask.translate.menuTitle, "AI 翻译选中文本")
        XCTAssertEqual(LLMTask.summarize.menuTitle, "AI 摘要选中文本")
        XCTAssertEqual(LLMTask.convertPinyin.menuTitle, "AI 整句拼音转换")

        for task in LLMTask.allCases {
            XCTAssertFalse(task.panelTitle.isEmpty)
            XCTAssertFalse(task.statusText.isEmpty)
            XCTAssertFalse(task.failureTitle.isEmpty)
            XCTAssertFalse(task.emptySelectionBadge.isEmpty)
            XCTAssertFalse(task.appliedBadge.isEmpty)
            XCTAssertFalse(task.copiedBadge.isEmpty)
            XCTAssertFalse(task.selectionChangedBadge.isEmpty)
        }
    }

    func testConvertPinyinSelectionValidation() {
        XCTAssertNil(LLMTask.convertPinyin.validationError(for: "ni hao"))
        XCTAssertNil(LLMTask.convertPinyin.validationError(for: "wo yong python xie daima"))
        XCTAssertNil(LLMTask.convertPinyin.validationError(for: "ni3 hao3"))
        XCTAssertNil(LLMTask.convertPinyin.validationError(for: "xi'an"))
        XCTAssertNil(LLMTask.convertPinyin.validationError(for: "  ni-hao  "))

        XCTAssertEqual(
            LLMTask.convertPinyin.validationError(for: "   "),
            LLMTask.convertPinyin.emptySelectionBadge
        )
        XCTAssertNotNil(LLMTask.convertPinyin.validationError(for: "你好"))
        XCTAssertNotNil(LLMTask.convertPinyin.validationError(for: "ni hao!"))
        XCTAssertNotNil(LLMTask.convertPinyin.validationError(for: "12345"))

        for task in [LLMTask.polish, .rewrite, .translate, .summarize] {
            XCTAssertNil(task.validationError(for: "这个方案还可以"))
            XCTAssertNil(task.validationError(for: "hello world"))
        }
    }

    func testUnifiedFfiResponseDecoding() throws {
        let success = try XCTUnwrap(
            LLMConfigCodec.decodeResponse(#"{"ok":true,"text":"  润色结果  ","error":null}"#)
        )
        XCTAssertTrue(success.ok)
        XCTAssertEqual(success.text, "  润色结果  ")
        XCTAssertNil(success.error)
        XCTAssertNil(success.errorMessage)

        let failure = try XCTUnwrap(
            LLMConfigCodec.decodeResponse(#"{"ok":false,"text":"","error":"AI 服务返回错误"}"#)
        )
        XCTAssertFalse(failure.ok)
        XCTAssertEqual(failure.text, "")
        XCTAssertEqual(failure.errorMessage, "AI 服务返回错误")

        let missingText = try XCTUnwrap(
            LLMConfigCodec.decodeResponse(#"{"ok":true,"error":null}"#)
        )
        XCTAssertEqual(missingText.text, "")

        XCTAssertNil(LLMConfigCodec.decodeResponse("not json"))
    }

    func testConfigResponseDecoding() throws {
        let json = """
        {
          "ok": true,
          "text": "",
          "error": null,
          "config": {
            "enabled": true,
            "base_url": "http://127.0.0.1:8117/v1",
            "api_key": "sk-unit-test",
            "model": "group/deepseek-flash-a100",
            "temperature": 0.3,
            "max_tokens": 512,
            "timeout_ms": 15000,
            "streaming": false,
            "action_hotkey": "option_space",
            "auto_pinyin": false,
            "auto_pinyin_delay_ms": 450,
            "auto_pinyin_min_chars": 8,
            "keychain_account": "profile-abc"
          }
        }
        """
        let response = try XCTUnwrap(LLMConfigCodec.decodeConfigResponse(json))
        XCTAssertTrue(response.ok)
        XCTAssertNil(response.errorMessage)
        let config = try XCTUnwrap(response.config)
        XCTAssertTrue(config.enabled)
        XCTAssertEqual(config.base_url, "http://127.0.0.1:8117/v1")
        XCTAssertEqual(config.api_key, "sk-unit-test")
        XCTAssertEqual(config.model, "group/deepseek-flash-a100")
        XCTAssertEqual(config.temperature, 0.3, accuracy: 0.0001)
        XCTAssertEqual(config.max_tokens, 512)
        XCTAssertEqual(config.timeout_ms, 15_000)
        XCTAssertFalse(config.streaming)
        XCTAssertEqual(config.action_hotkey, "option_space")
        XCTAssertFalse(config.auto_pinyin)
        XCTAssertEqual(config.auto_pinyin_delay_ms, 450)
        XCTAssertEqual(config.auto_pinyin_min_chars, 8)
        XCTAssertEqual(config.keychain_account, "profile-abc")

        let failed = try XCTUnwrap(
            LLMConfigCodec.decodeConfigResponse(
                #"{"ok":false,"text":"","error":"AI 配置格式错误：bad","config":null}"#
            )
        )
        XCTAssertFalse(failed.ok)
        XCTAssertNil(failed.config)
        XCTAssertEqual(failed.errorMessage, "AI 配置格式错误：bad")

        XCTAssertNil(LLMConfigCodec.decodeConfigResponse("[]"))
    }

    func testConfigDecodingFallsBackToDefaultsForMissingFields() throws {
        let json = #"{"ok":true,"text":"","error":null,"config":{"enabled":true,"api_key":"sk-x"}}"#
        let response = try XCTUnwrap(LLMConfigCodec.decodeConfigResponse(json))
        let config = try XCTUnwrap(response.config)
        XCTAssertTrue(config.enabled)
        XCTAssertEqual(config.api_key, "sk-x")
        XCTAssertEqual(config.base_url, LLMConfigDTO.default.base_url)
        XCTAssertEqual(config.model, LLMConfigDTO.default.model)
        XCTAssertEqual(config.temperature, LLMConfigDTO.default.temperature, accuracy: 0.0001)
        XCTAssertEqual(config.max_tokens, LLMConfigDTO.default.max_tokens)
        XCTAssertEqual(config.timeout_ms, LLMConfigDTO.default.timeout_ms)
        XCTAssertTrue(config.streaming)
        XCTAssertEqual(config.action_hotkey, "option_return")
        XCTAssertTrue(config.auto_pinyin)
        XCTAssertEqual(config.auto_pinyin_delay_ms, 300)
        XCTAssertEqual(config.auto_pinyin_min_chars, 6)
        XCTAssertEqual(config.keychain_account, "")
    }

    func testConfigEncodingRoundTripPreservesAllFields() throws {
        let config = LLMConfigDTO(
            enabled: true,
            base_url: "https://example.com/v1",
            api_key: "sk-test-secret",
            model: "group/test-model",
            temperature: 0.7,
            max_tokens: 1024,
            timeout_ms: 20_000,
            streaming: false,
            action_hotkey: "control_return",
            auto_pinyin: false,
            auto_pinyin_delay_ms: 600,
            auto_pinyin_min_chars: 12,
            keychain_account: "profile-account-123"
        )
        let json = try XCTUnwrap(LLMConfigCodec.encodeConfig(config))
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            Set([
                "enabled", "base_url", "api_key", "model", "temperature", "max_tokens",
                "timeout_ms", "streaming", "action_hotkey", "auto_pinyin",
                "auto_pinyin_delay_ms", "auto_pinyin_min_chars", "keychain_account"
            ])
        )

        let decoded = try JSONDecoder().decode(LLMConfigDTO.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, config)

        // The save payload is exactly the unified config JSON shape accepted by the FFI.
        let response = try XCTUnwrap(
            LLMConfigCodec.decodeConfigResponse(
                #"{"ok":true,"text":"","error":null,"config":\#(json)}"#
            )
        )
        XCTAssertEqual(response.config, config)
    }
}
