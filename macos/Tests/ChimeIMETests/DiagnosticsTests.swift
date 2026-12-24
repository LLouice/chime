import XCTest

@testable import ChimeIME

/// Regression coverage for the privacy-safe AI diagnostics ring: events keep only ASCII
/// counts/enums/timings, reject any value containing text/CJK, cap at 30, and surface in the
/// copyable support summary.
final class DiagnosticsTests: XCTestCase {
    override func setUp() {
        super.setUp()
        ChimeDiagnostics.shared.resetAIEventsForTesting()
    }

    func testAIEventSanitizationDropsMixedTextAndCapsRing() {
        ChimeDiagnostics.shared.recordAIEvent(
            kind: "auto_test",
            fields: [
                "status": "ok",
                "elapsed_ms": "12",
                "hint": "TypoCorrected",
                "raw": "秘密 text",
                "spaced": "a b",
                "long": String(repeating: "x", count: 80),
            ]
        )

        let lines = ChimeDiagnostics.shared.recentAIEventLines()
        XCTAssertEqual(lines.count, 1)
        let line = lines[0]
        XCTAssertTrue(line.contains("status=ok"))
        XCTAssertTrue(line.contains("hint=TypoCorrected"))
        XCTAssertTrue(line.contains("raw=-"), "mixed text must fall back instead of leaking ASCII")
        XCTAssertTrue(line.contains("spaced=-"))
        XCTAssertFalse(line.contains("秘密"))
        XCTAssertFalse(line.contains("raw=text"))
        XCTAssertTrue(line.contains("long=" + String(repeating: "x", count: 48)))
        XCTAssertFalse(line.contains(String(repeating: "x", count: 49)))

        for index in 0..<35 {
            ChimeDiagnostics.shared.recordAIEvent(kind: "ring", fields: ["n": "\(index)"])
        }
        let capped = ChimeDiagnostics.shared.recentAIEventLines()
        XCTAssertEqual(capped.count, 30)
        XCTAssertTrue(capped.first?.contains("n=5") == true)
        XCTAssertTrue(capped.last?.contains("n=34") == true)
    }

    func testAIEventSummaryIncludesRecentWindowAndFailureReasonClassification() async {
        for index in 0..<10 {
            ChimeDiagnostics.shared.recordAIEvent(
                kind: "action",
                fields: ["status": "ok", "n": "\(index)"]
            )
        }
        let summary = await ChimeDiagnostics.shared.buildDiagnosticSummary()
        XCTAssertTrue(summary.contains("AI Events: 10"))
        XCTAssertTrue(summary.contains("n=9"))
        XCTAssertTrue(summary.contains("n=2"))
        XCTAssertFalse(summary.contains("n=0"))

        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("request timeout"), "timeout")
        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("invalid api_key"), "config")
        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("HTTP 401"), "api")
        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("JSON parse failed"), "parse")
        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("empty content"), "empty")
        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("network unreachable"), "network")
        XCTAssertEqual(ChimeDiagnostics.classifyFailureReason("something odd"), "error")
    }
}
