import XCTest
@testable import Quota

final class AdditionalProviderTests: XCTestCase {
    func testGoMissingVersusZero() throws {
        let result = try T3LimitReader.goLimits(["usage": ["weekly": ["percent": 0.0], "monthly": [:]]])
        XCTAssertEqual(result.windows.map(\.usedPercent), [0])
        XCTAssertNil(result.windows.first?.resetsAt)
        XCTAssertThrowsError(try T3LimitReader.goLimits(["usage": [:]]))
    }
    func testClaudeUnavailableSubscriptionReportsSpecificMessage() throws {
        let data = try JSONSerialization.data(withJSONObject: ["rate_limits_available": false, "rate_limits": NSNull(), "subscription_type": NSNull()])
        XCTAssertThrowsError(try T3LimitReader.claude(data)) { error in
            XCTAssertEqual((error as? UsageFailure)?.message, "No active Claude subscription limits.")
        }
    }
    func testAntigravityQuota() throws {
        func field(_ tag: [UInt8], _ value: Data) -> Data {
            Data(tag + [UInt8(value.count)]) + value
        }
        let quota = Data([13, 0, 0, 0, 63, 18, 2, 8, 90])
        let model = field([10], Data("Gemini".utf8)) + field([122], quota)
        let status = field([138, 2], field([10], model))
        let record = field([10], field([18], field([10], status.base64EncodedData())))
        let windows = try Antigravity.parse(record, now: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(windows.first?.usedPercent, 50)
        XCTAssertTrue(try Antigravity.parse(record, now: Date(timeIntervalSince1970: 91)).isEmpty)
        XCTAssertThrowsError(try Antigravity.parse(record.dropLast(), now: Date()))
    }
    func testOpenCodeHistory() throws {
        let engine = try T3Engine()
        let rows: [[Any]] = [[1000,"a","test",100,50,5,20,4,175,0.25],[2000,"a","test",100,50,5,20,4,179,0.5]]
        _ = try engine.call("loadOpenCodeJSON", json: JSONSerialization.data(withJSONObject: rows))
        let summary = try summarize(engine)
        XCTAssertEqual(summary.totalTokens, 354)
        XCTAssertEqual(summary.costUsd, 0.75)
        XCTAssertEqual(summary.sessions, 1)
    }
    func testInstalledOpenCodeHistory() throws {
        guard ProcessInfo.processInfo.environment["ALLOT_LIVE_PROVIDER_TESTS"] == "1" else { throw XCTSkip() }
        let db = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/opencode/opencode.db")
        guard FileManager.default.fileExists(atPath: db.path) else { throw XCTSkip() }
        let engine = try T3Engine()
        _ = try engine.call("loadOpenCodeJSON", json: OpenCodeHistory.rows(db))
        let summary = try summarize(engine)
        XCTAssertGreaterThan(summary.totalTokens, 0)
        print("Local OpenCode tokens:", summary.totalTokens)
    }
    func testAntigravityTranscriptHistoryPricingDedupeAndPrivacy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let convoA = root.appendingPathComponent(".gemini/antigravity/brain/convo-a/.system_generated/logs")
        let convoB = root.appendingPathComponent(".gemini/antigravity/brain/convo-b/.system_generated/logs")
        try FileManager.default.createDirectory(at: convoA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: convoB, withIntermediateDirectories: true)

        let recentDate = Date().addingTimeInterval(-3600)
        let oldDate = Date().addingTimeInterval(-45 * 86400)
        func jsonLine(_ object: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        }

        // Conversation A: priced carbon model + CHECKPOINT inheriting model + duplicate step + malformed line + unpriced neon model.
        let step1 = try jsonLine([
            "step_index": 1, "type": "PLANNER_RESPONSE", "model": "gemini-4-carbon-medium",
            "created_at": T3Date.iso(recentDate), "input_tokens": 1000, "cache_read_tokens": 4000, "output_tokens": 500,
            "content": "private prompt must never enter engine", "thinking": "private reasoning"
        ])
        let checkpoint = try jsonLine([
            "step_index": 2, "type": "CHECKPOINT",
            "created_at": T3Date.iso(recentDate.addingTimeInterval(10)), "input_tokens": 200, "cache_read_tokens": 300, "output_tokens": 100
        ])
        let neon = try jsonLine([
            "step_index": 3, "type": "PLANNER_RESPONSE", "model": "gemini-4-neon-high",
            "created_at": T3Date.iso(recentDate.addingTimeInterval(20)), "input_tokens": 100, "cache_read_tokens": 900, "output_tokens": 50
        ])
        let transcriptA = convoA.appendingPathComponent("transcript.jsonl")
        try ([step1, step1, "not-valid-json", checkpoint, neon].joined(separator: "\n") + "\n").write(to: transcriptA, atomically: true, encoding: .utf8)
        // transcript_full.jsonl must be ignored so tokens are never double-counted.
        try (step1 + "\n").write(to: convoA.appendingPathComponent("transcript_full.jsonl"), atomically: true, encoding: .utf8)

        // Conversation B: older legacy transcript with no model field (45 days ago -> excluded from 30d, included in 90d/All).
        let legacyStep = try jsonLine([
            "step_index": 1, "type": "PLANNER_RESPONSE",
            "created_at": T3Date.iso(oldDate), "input_tokens": 500, "cache_read_tokens": 1500, "output_tokens": 250
        ])
        let transcriptB = convoB.appendingPathComponent("transcript.jsonl")
        try (legacyStep + "\n").write(to: transcriptB, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: transcriptB.path)

        // Verify privacy projection strips message content and thinking.
        let projected = try T3History.projectedLines(path: transcriptA.path, provider: "antigravity")
        XCTAssertEqual(projected.count, 4)
        for line in projected {
            XCTAssertFalse(line.contains("private prompt"))
            XCTAssertFalse(line.contains("private reasoning"))
        }

        let source = T3Source(directory: root.appendingPathComponent("no-t3"),
                              localAccounts: LocalAccounts(directory: root.appendingPathComponent("accounts")),
                              cursorDatabase: root.appendingPathComponent("no-cursor"),
                              homeDirectory: root)
        let history = T3History(source: source)

        // 30d window: convoA only -> step1 (5500) + checkpoint (600) + neon (1050) = 7150 tokens, 1 session.
        let (recent, _, _) = try await history.summary(days: 30, provider: "antigravity", scan: true)
        XCTAssertEqual(recent.totalTokens, 7150)
        XCTAssertEqual(recent.records, 3)
        XCTAssertEqual(recent.sessions, 1)
        XCTAssertEqual(recent.providers.first?.provider, "antigravity")
        let carbon = try XCTUnwrap(recent.models.first { $0.model == "gemini-4-carbon-medium" })
        XCTAssertEqual(carbon.totalTokens, 6100)
        XCTAssertGreaterThan(carbon.costUsd, 0)
        let neonModel = try XCTUnwrap(recent.models.first { $0.model == "gemini-4-neon-high" })
        XCTAssertEqual(neonModel.totalTokens, 1050)
        XCTAssertEqual(neonModel.unpricedRecords, 1)

        // 90d window widens and picks up legacy convoB (+2250 tokens = 9400 total, 2 sessions).
        let (wider, _, _) = try await history.summary(days: 90, provider: "antigravity")
        XCTAssertEqual(wider.totalTokens, 9400)
        XCTAssertEqual(wider.sessions, 2)
        XCTAssertTrue(wider.models.contains { $0.model == "antigravity" && $0.totalTokens == 2250 })

        // Appending a new turn to convoA updates live on scan.
        let step4 = try jsonLine([
            "step_index": 4, "type": "PLANNER_RESPONSE", "model": "gemini-4-hydrogen-tiered-high",
            "created_at": T3Date.iso(Date()), "input_tokens": 300, "cache_read_tokens": 700, "output_tokens": 100
        ])
        let handle = try FileHandle(forWritingTo: transcriptA)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((step4 + "\n").utf8))
        try handle.close()

        let (updated, _, _) = try await history.summary(days: 30, provider: "antigravity", scan: true)
        XCTAssertEqual(updated.totalTokens, 8250)
        let hydrogen = try XCTUnwrap(updated.models.first { $0.model == "gemini-4-hydrogen-tiered-high" })
        XCTAssertGreaterThan(hydrogen.costUsd, 0)
    }
    func testInstalledAntigravityHistory() async throws {
        guard ProcessInfo.processInfo.environment["ALLOT_LIVE_PROVIDER_TESTS"] == "1" else { throw XCTSkip() }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let transcripts = Antigravity.transcripts(in: home)
        guard !transcripts.isEmpty else { throw XCTSkip() }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = T3Source(directory: missing,
                              localAccounts: LocalAccounts(directory: missing.appendingPathComponent("accounts")),
                              cursorDatabase: missing.appendingPathComponent("no-cursor"),
                              homeDirectory: home)
        let (summary, _, _) = try await T3History(source: source).summary(days: 0, provider: "antigravity", scan: true)
        XCTAssertGreaterThan(summary.totalTokens, 0)
        XCTAssertGreaterThan(summary.sessions, 0)
        print("Local Antigravity all-time tokens:", summary.totalTokens, "sessions:", summary.sessions, "models:", summary.models.count)
    }
    private func summarize(_ engine: T3Engine) throws -> T3Summary {
        let data = try engine.call("summaryJSON", object: ["rates": [:], "timeZone": "UTC", "sinceDay": "1970-01-01", "untilDay": "2030-01-01", "now": Date().timeIntervalSince1970 * 1000])
        return try JSONDecoder().decode(T3Summary.self, from: data)
    }
}
