import Foundation

enum SelfTest {
    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            failures.append(message)
            FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
        }
    }

    private static func jsonData(_ obj: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: obj)
    }

    static func run() -> Int32 {
        failures = []
        testClaudeStreamingDuplicatesAndAdvisor()
        testCodexCumulativeForkAndDuplicates()
        testCodexTokenUsageRecordLedger()
        testGrokMinDedupe()
        testAppendResumeTruncatePartialLine()
        testWindowEdges24hAnd7d()
        testContextTierAndSpeedPricing()

        if failures.isEmpty {
            print("selftest: all checks passed")
            return 0
        }
        FileHandle.standardError.write(Data("selftest: \(failures.count) failure(s)\n".utf8))
        return 1
    }

    private static func testClaudeStreamingDuplicatesAndAdvisor() {
        let base: [String: Any] = [
            "type": "assistant",
            "timestamp": "2026-12-25T10:00:00.000Z",
            "sessionId": "s1",
            "requestId": "req_1",
            "message": [
                "id": "msg_1",
                "model": "claude-sonnet-4-6",
                "usage": [
                    "input_tokens": 100,
                    "cache_read_input_tokens": 500,
                    "cache_creation_input_tokens": 200,
                    "cache_creation": ["ephemeral_1h_input_tokens": 150],
                    "output_tokens": 10,
                    "iterations": [
                        [
                            "type": "advisor_message",
                            "model": "claude-opus-4-6",
                            "input_tokens": 50,
                            "cache_read_input_tokens": 0,
                            "cache_creation_input_tokens": 10,
                            "output_tokens": 25,
                        ]
                    ],
                ],
            ],
        ]
        var updated = base
        var msg = updated["message"] as! [String: Any]
        var usage = msg["usage"] as! [String: Any]
        usage["output_tokens"] = 80
        msg["usage"] = usage
        updated["message"] = msg

        let r1 = ClaudeHistoryParser.parseRecord(base)
        let r2 = ClaudeHistoryParser.parseRecord(updated)
        expect(r1.count == 2, "claude should emit primary + advisor record")
        expect(r1[0].cacheWrite1hTokens == 150, "claude should capture 1h cache write")
        expect(r1[0].dedupeKey == "msg_1:req_1", "claude dedupeKey mismatch")
        expect(r1[1].dedupeKey == "msg_1:req_1:advisor:0", "claude advisor dedupeKey mismatch")

        let deduped = TranscriptReader.dedupeWithinFile(r1 + r2, provider: .claude)
        expect(deduped.count == 2, "claude streaming duplicates should merge to 2 records, got \(deduped.count)")
        expect(deduped[0].outputTokens == 80, "claude merge should take max outputTokens (80), got \(deduped[0].outputTokens)")
        expect(deduped[0].cacheWrite1hTokens == 150, "claude merge should preserve 1h cache write")
    }

    private static func testCodexCumulativeForkAndDuplicates() {
        var state = CodexScanState()
        let meta: [String: Any] = [
            "type": "session_meta",
            "timestamp": "2026-12-25T10:00:00.000Z",
            "payload": ["id": "sess-1", "model_provider": "openai"],
        ]
        _ = CodexHistoryParser.parseRecord(meta, state: &state)
        _ = CodexHistoryParser.parseRecord([
            "type": "turn_context",
            "timestamp": "2026-12-25T10:00:01.000Z",
            "payload": ["model": "gpt-5.3-codex", "turn_id": "t1"],
        ], state: &state)

        let tc1: [String: Any] = [
            "type": "event_msg",
            "timestamp": "2026-12-25T10:00:02.000Z",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 100, "cached_input_tokens": 20, "output_tokens": 30, "reasoning_output_tokens": 10, "total_tokens": 130],
                    "total_token_usage": ["input_tokens": 100, "cached_input_tokens": 20, "output_tokens": 30, "reasoning_output_tokens": 10, "total_tokens": 130],
                ],
            ],
        ]
        let out1 = CodexHistoryParser.parseRecord(tc1, state: &state)
        expect(out1.count == 1, "codex first token_count should emit 1 record")
        expect(out1[0].inputTokens == 80, "codex uncached input should subtract cached (80), got \(out1[0].inputTokens)")
        // Duplicate of tc1 should be ignored.
        let dup1 = CodexHistoryParser.parseRecord(tc1, state: &state)
        expect(dup1.isEmpty, "codex duplicate cumulative token_count should emit 0")

        // Cumulative delta matches.
        let tc2: [String: Any] = [
            "type": "event_msg",
            "timestamp": "2026-12-25T10:00:05.000Z",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 50, "cached_input_tokens": 10, "output_tokens": 20, "total_tokens": 70],
                    "total_token_usage": ["input_tokens": 150, "cached_input_tokens": 30, "output_tokens": 50, "reasoning_output_tokens": 10, "total_tokens": 200],
                ],
            ],
        ]
        let out2 = CodexHistoryParser.parseRecord(tc2, state: &state)
        expect(out2.count == 1 && out2[0].inputTokens == 40, "codex second cumulative delta should emit 1 record with 40 uncached")

        // Fork suppression: events within 1s of forked session_meta are suppressed.
        var forkState = CodexScanState()
        _ = CodexHistoryParser.parseRecord([
            "type": "session_meta",
            "timestamp": "2026-12-25T10:00:00.000Z",
            "payload": ["id": "fork-1", "forked_from_id": "sess-1"],
        ], state: &forkState)
        _ = CodexHistoryParser.parseRecord([
            "type": "turn_context",
            "timestamp": "2026-12-25T10:00:00.100Z",
            "payload": ["model": "gpt-5.3-codex", "turn_id": "t1"],
        ], state: &forkState)
        let forkCopy = CodexHistoryParser.parseRecord([
            "type": "event_msg",
            "timestamp": "2026-12-25T10:00:00.500Z",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 100, "output_tokens": 10, "total_tokens": 110],
                    "total_token_usage": ["input_tokens": 100, "output_tokens": 10, "total_tokens": 110],
                ],
            ],
        ], state: &forkState)
        expect(forkCopy.isEmpty, "codex fork copy within 1s must be suppressed")

        let afterFork = CodexHistoryParser.parseRecord([
            "type": "event_msg",
            "timestamp": "2026-12-25T10:00:03.000Z",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 40, "output_tokens": 5, "total_tokens": 45],
                    "total_token_usage": ["input_tokens": 140, "output_tokens": 15, "total_tokens": 155],
                ],
            ],
        ], state: &forkState)
        expect(afterFork.count == 1, "codex post-fork record after >1s should emit")

        // Cross-file shared session dedupe.
        let asOf = Format.parseISO8601("2026-12-25T12:00:00Z")!
        let window = HistoryWindowSpec.build(range: .days7, asOf: asOf, timeZone: TimeZone(identifier: "UTC")!)
        let sharedRec = HistoryRecord(
            timestampMs: Format.parseISO8601("2026-12-25T10:00:00Z")!.timeIntervalSince1970 * 1000,
            provider: .codex,
            model: "gpt-5.3-codex",
            sessionId: "shared-s",
            inputTokens: 100,
            outputTokens: 20
        )
        let summary = HistoryAggregator.aggregate(
            fileBatches: [
                (.codex, [sharedRec, sharedRec]),
                (.codex, [sharedRec]),
            ],
            window: window,
            rates: RateTable(),
            clampToAsOf: true,
            unreadFiles: 0,
            filesRead: 2,
            filesTotal: 2,
            scanDurationMs: 0
        )
        expect(summary.totalRecords == 2, "codex shared session should keep 2 occurrences (max per file), got \(summary.totalRecords)")
    }

    private static func testCodexTokenUsageRecordLedger() {
        var state = CodexScanState()
        _ = CodexHistoryParser.parseRecord([
            "type": "session_meta",
            "timestamp": "2026-12-25T10:00:00.000Z",
            "payload": ["id": "ledger-1", "model_provider": "openai"],
        ], state: &state)
        _ = CodexHistoryParser.parseRecord([
            "type": "turn_context",
            "timestamp": "2026-12-25T10:00:01.000Z",
            "payload": ["model": "gpt-5.3-codex", "turn_id": "t1"],
        ], state: &state)
        let ledgerOut = CodexHistoryParser.parseRecord([
            "type": "token_usage_record",
            "timestamp": "2026-12-25T10:00:02.000Z",
            "payload": [
                "response_id": "resp_1",
                "usage": ["input_tokens": 120, "cached_input_tokens": 20, "output_tokens": 30, "total_tokens": 150],
            ],
        ], state: &state)
        expect(ledgerOut.count == 1, "codex token_usage_record with response_id should emit")
        expect(ledgerOut[0].dedupeKey == "[\"codex\",\"ledger-1\",\"resp_1\"]", "codex ledger dedupeKey mismatch: \(ledgerOut[0].dedupeKey ?? "nil")")

        // Subsequent token_count while ledger active is suppressed.
        let suppressed = CodexHistoryParser.parseRecord([
            "type": "event_msg",
            "timestamp": "2026-12-25T10:00:03.000Z",
            "payload": [
                "type": "token_count",
                "info": [
                    "last_token_usage": ["input_tokens": 120, "cached_input_tokens": 20, "output_tokens": 30, "total_tokens": 150],
                    "total_token_usage": ["input_tokens": 120, "cached_input_tokens": 20, "output_tokens": 30, "total_tokens": 150],
                ],
            ],
        ], state: &state)
        expect(suppressed.isEmpty, "codex token_count while ledger active should be suppressed")
    }

    private static func testGrokMinDedupe() {
        let a = HistoryRecord(timestampMs: 1000, provider: .grok, model: "grok-3", sessionId: "g1", inputTokens: 100, outputTokens: 50, reportedCost: 0.5, modelCalls: 3, dedupeKey: "k1")
        let b = HistoryRecord(timestampMs: 2000, provider: .grok, model: "grok-3", sessionId: "g1", inputTokens: 80, outputTokens: 40, reportedCost: 0.3, modelCalls: 2, dedupeKey: "k1")
        let merged = HistoryAggregator.merge(a, b, grokMin: true)
        expect(merged.timestampMs == 1000, "grok merge should keep first timestamp")
        expect(merged.inputTokens == 80 && merged.outputTokens == 40, "grok merge should take min tokens")
        expect(merged.reportedCost == 0.3, "grok merge should take min cost")
        expect(merged.modelCalls == 2, "grok merge should take min modelCalls")
    }

    private static func testAppendResumeTruncatePartialLine() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("um-selftest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fileURL = tmp.appendingPathComponent("session.jsonl")
        let line1 = "{\"type\":\"assistant\",\"timestamp\":\"2026-12-25T10:00:00Z\",\"requestId\":\"r1\",\"sessionId\":\"s\",\"message\":{\"id\":\"m1\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":10,\"output_tokens\":20}}}\n"
        let line2 = "{\"type\":\"assistant\",\"timestamp\":\"2026-12-25T10:01:00Z\",\"requestId\":\"r2\",\"sessionId\":\"s\",\"message\":{\"id\":\"m2\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":30,\"output_tokens\":40}}}\n"
        let partial = "{\"type\":\"assistant\",\"timestamp\":\"2026-12-25T10:02:00Z\",\"requestId\":\"r3\",\"sessionId\":\"s\",\"message\":{\"id\":\"m3\",\"model\":\"claude-sonnet-4-6\",\"usage\":{\"input_tokens\":50"

        try! (line1 + partial).write(to: fileURL, atomically: true, encoding: .utf8)
        guard let e1 = TranscriptReader.statFile(fileURL.path),
              let scan1 = TranscriptReader.scan(entry: e1, provider: .claude, previous: nil, zstdPath: nil)
        else {
            expect(false, "first scan failed")
            return
        }
        expect(scan1.records.count == 1, "first scan should consume only line1")
        expect(scan1.position.resumeOffset == Int64(line1.utf8.count), "partial last line must not advance resumeOffset")

        // Append rest of line2 cleanly in-place (preserving inode).
        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data((line1 + line2).utf8))
            try handle.close()
        } catch {
            expect(false, "failed to write appended file: \(error)")
            return
        }
        guard let e2 = TranscriptReader.statFile(fileURL.path),
              let scan2 = TranscriptReader.scan(entry: e2, provider: .claude, previous: scan1.position, zstdPath: nil)
        else {
            expect(false, "resume scan failed")
            return
        }
        expect(scan2.resumed, "append after line1 should resume from offset")
        expect(scan2.records.count == 1 && scan2.records[0].inputTokens == 30, "resume scan should read line2")

        // Full scan must match combined append-resume totals.
        let full = TranscriptReader.scan(entry: e2, provider: .claude, previous: nil, zstdPath: nil)!
        let combined = scan1.records + scan2.records
        expect(combined.map(\.totalTokens).reduce(0, +) == full.records.map(\.totalTokens).reduce(0, +),
               "append-resume total must match full scan total")

        // Truncated/rewritten file must invalidate guard / size and trigger full rescan.
        try! line2.write(to: fileURL, atomically: true, encoding: .utf8)
        guard let e3 = TranscriptReader.statFile(fileURL.path),
              let scan3 = TranscriptReader.scan(entry: e3, provider: .claude, previous: scan2.position, zstdPath: nil)
        else {
            expect(false, "truncated rescan failed")
            return
        }
        expect(!scan3.resumed, "truncated file must NOT resume")
        expect(scan3.records.count == 1 && scan3.records[0].inputTokens == 30, "truncated file should rescan line2")
    }

    private static func testWindowEdges24hAnd7d() {
        for sample in ["2026-12-25T14:39:25.125Z", "2026-12-25T14:39:25Z", "2026-12-25T20:09:25+05:30", "2026-12-18T18:30:00.000Z"] {
            let fast = HistoryFormat.parseISO8601Ms(sample)
            let ref = Format.parseISO8601(sample).map { $0.timeIntervalSince1970 * 1000.0 }
            expect(fast != nil && ref != nil && abs(fast! - ref!) < 1.0,
                   "ISO8601 fast parser mismatch for \(sample): \(String(describing: fast)) vs \(String(describing: ref))")
        }
        let tz = TimeZone(identifier: "Asia/Colombo")! // UTC+05:30
        let asOf = Format.parseISO8601("2026-12-25T14:00:00Z")!
        let w24 = HistoryWindowSpec.build(range: .day24h, asOf: asOf, timeZone: tz)
        let w7 = HistoryWindowSpec.build(range: .days7, asOf: asOf, timeZone: tz)

        let justInside24 = HistoryRecord(timestampMs: (asOf.timeIntervalSince1970 - 86399) * 1000, provider: .claude, model: "m", inputTokens: 10)
        let justOutside24 = HistoryRecord(timestampMs: (asOf.timeIntervalSince1970 - 86401) * 1000, provider: .claude, model: "m", inputTokens: 10)
        let afterAsOf = HistoryRecord(timestampMs: (asOf.timeIntervalSince1970 + 1) * 1000, provider: .claude, model: "m", inputTokens: 10)

        let s24 = HistoryAggregator.aggregate(
            fileBatches: [(.claude, [justInside24, justOutside24, afterAsOf])],
            window: w24,
            rates: RateTable(),
            clampToAsOf: true,
            unreadFiles: 0,
            filesRead: 1,
            filesTotal: 1,
            scanDurationMs: 0
        )
        expect(s24.totalRecords == 1, "24h window should include only record inside rolling 24h, got \(s24.totalRecords)")
        expect(s24.timeline.count == 24, "24h timeline should have 24 buckets")

        expect(w7.sinceDay == "2026-12-19" && w7.untilDay == "2026-12-25",
               "7d window keys mismatch: \(w7.sinceDay)..\(w7.untilDay)")
        let s7 = HistoryAggregator.aggregate(
            fileBatches: [(.claude, [
                HistoryRecord(timestampMs: Format.parseISO8601("2026-12-18T18:29:59Z")!.timeIntervalSince1970 * 1000, provider: .claude, model: "m", inputTokens: 5), // Dec 18 23:59:59 +05:30 -> out
                HistoryRecord(timestampMs: Format.parseISO8601("2026-12-18T18:30:00Z")!.timeIntervalSince1970 * 1000, provider: .claude, model: "m", inputTokens: 5), // Dec 19 00:00:00 +05:30 -> in
                afterAsOf, // clamped out
            ])],
            window: w7,
            rates: RateTable(),
            clampToAsOf: true,
            unreadFiles: 0,
            filesRead: 1,
            filesTotal: 1,
            scanDurationMs: 0
        )
        expect(s7.totalRecords == 1, "7d window edge mismatch for Asia/Colombo, got \(s7.totalRecords)")
        expect(s7.timeline.count == 7, "7d timeline should have 7 buckets")
    }

    private static func testContextTierAndSpeedPricing() {
        let doc: [String: Any] = [
            "anthropic/test-model": [
                "input_cost_per_token": 1e-6,
                "output_cost_per_token": 5e-6,
                "cache_read_input_token_cost": 1e-7,
                "cache_creation_input_token_cost": 1.25e-6,
                "cache_creation_input_token_cost_above_1hr": 2e-6,
                "input_cost_per_token_above_200k_tokens": 2e-6,
                "output_cost_per_token_above_200k_tokens": 10e-6,
                "input_cost_per_token_priority": 2e-6,
                "output_cost_per_token_priority": 10e-6,
            ],
            "anthropic/unknown-free": [
                "input_cost_per_token": 0.0,
                "output_cost_per_token": 0.0,
            ],
        ]
        let table = RateTable.parse(document: doc)
        expect(table.lookup("test-model") != nil, "first-party bare alias should resolve")

        // Below 200k tier
        let baseRec = HistoryRecord(timestampMs: 0, provider: .claude, model: "test-model", inputTokens: 100_000, cacheWriteTokens: 100, cacheWrite1hTokens: 40, outputTokens: 1_000)
        let basePrice = table.price(baseRec)
        let baseIn: Double = 100_000.0 * 1e-6
        let baseWrite5m: Double = 60.0 * 1.25e-6
        let baseWrite1h: Double = 40.0 * 2e-6
        let baseOut: Double = 1_000.0 * 5e-6
        let expectedBase: Double = baseIn + baseWrite5m + baseWrite1h + baseOut
        expect(abs(basePrice.costUsd - expectedBase) < 1e-9, "base + 1h cache write price mismatch: \(basePrice.costUsd) vs \(expectedBase)")

        // Above 200k tier
        let tierRec = HistoryRecord(timestampMs: 0, provider: .claude, model: "test-model", inputTokens: 250_000, outputTokens: 1_000)
        let tierPrice = table.price(tierRec)
        let expectedTier = 250_000 * 2e-6 + 1_000 * 10e-6
        expect(abs(tierPrice.costUsd - expectedTier) < 1e-9, "above 200k context tier price mismatch: \(tierPrice.costUsd) vs \(expectedTier)")

        // Fast/priority speed
        let fastRec = HistoryRecord(timestampMs: 0, provider: .claude, model: "test-model", inputTokens: 10_000, outputTokens: 1_000, speed: .fast)
        let fastPrice = table.price(fastRec)
        let expectedFast = 10_000 * 2e-6 + 1_000 * 10e-6
        expect(abs(fastPrice.costUsd - expectedFast) < 1e-9, "fast speed price mismatch: \(fastPrice.costUsd) vs \(expectedFast)")

        // Reported cost wins
        let reportedRec = HistoryRecord(timestampMs: 0, provider: .claude, model: "test-model", inputTokens: 10_000, outputTokens: 1_000, reportedCost: 9.99)
        let reportedPrice = table.price(reportedRec)
        expect(reportedPrice.costUsd == 9.99 && reportedPrice.costSource == .providerReported, "reported cost must win")

        // Unpriced model
        let unpricedRec = HistoryRecord(timestampMs: 0, provider: .claude, model: "nonexistent-model-xyz", inputTokens: 10_000)
        let unpricedPrice = table.price(unpricedRec)
        expect(unpricedPrice.costUsd == 0 && unpricedPrice.costSource == .unpriced, "unknown model must be unpriced with 0 cost")
    }
}
