import Foundation

enum GrokHistoryParser {
    static let usageMarkers: [String] = ["\"turn_completed\""]
    static let fileName = "updates.jsonl"

    private struct GrokTotals {
        let inputTokens: Int64
        let outputTokens: Int64
        let cachedReadTokens: Int64
        let cacheCreationTokens: Int64
        let reasoningTokens: Int64
        let modelCalls: Int64
        let costUsdTicks: Double?

        var uncachedInput: Int64 { max(0, inputTokens - cachedReadTokens - cacheCreationTokens) }
        var totalTokens: Int64 { uncachedInput + cachedReadTokens + cacheCreationTokens + outputTokens }
        var clampedReasoning: Int64 { min(outputTokens, reasoningTokens) }
    }

    static func directories() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let envHome = ProcessInfo.processInfo.environment["GROK_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let grokHome: URL
        if let envHome, !envHome.isEmpty {
            grokHome = URL(fileURLWithPath: expandTilde(envHome))
        } else {
            grokHome = home.appendingPathComponent(".grok")
        }
        let sessions = grokHome.appendingPathComponent("sessions")
            .resolvingSymlinksInPath()
            .standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sessions.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }
        return [sessions]
    }

    static func parseLine(_ data: Data) -> [HistoryRecord] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return parseRecord(obj)
    }

    static func parseRecord(_ obj: [String: Any]) -> [HistoryRecord] {
        guard let params = obj["params"] as? [String: Any],
              let update = params["update"] as? [String: Any],
              (update["sessionUpdate"] as? String) == "turn_completed",
              let usage = update["usage"] as? [String: Any]
        else { return [] }

        let sessionId = (params["sessionId"] as? String) ?? ""
        let promptId = update["prompt_id"] as? String

        var timestampMs: Double?
        if let meta = params["_meta"] as? [String: Any],
           let agentTs = HistoryFormat.finiteNumber(meta["agentTimestampMs"]) {
            timestampMs = agentTs
        }
        if timestampMs == nil, let rawTs = HistoryFormat.finiteNumber(obj["timestamp"]) {
            timestampMs = rawTs > 1e12 ? rawTs : rawTs * 1000.0
        }
        guard let ts = timestampMs, let overall = readTotals(usage) else { return [] }

        var perModel: [(model: String, totals: GrokTotals)] = []
        if let modelUsage = usage["modelUsage"] as? [String: Any] {
            for (model, raw) in modelUsage where !model.isEmpty {
                if let t = readTotals(raw) {
                    perModel.append((model: model, totals: t))
                }
            }
        }

        if perModel.isEmpty {
            if overall.totalTokens == 0 { return [] }
            let dedupe = promptId.map { "\(sessionId):\($0):\(formatTsKey(ts)):grok" }
            return [HistoryRecord(
                timestampMs: ts,
                provider: .grok,
                model: "grok",
                sessionId: sessionId,
                inputTokens: overall.uncachedInput,
                cacheReadTokens: overall.cachedReadTokens,
                cacheWriteTokens: overall.cacheCreationTokens,
                cacheWrite1hTokens: 0,
                outputTokens: overall.outputTokens,
                reasoningTokens: overall.clampedReasoning,
                reportedCost: costTicksToUsd(overall.costUsdTicks),
                speed: .standard,
                modelCalls: max(1, Int(overall.modelCalls)),
                dedupeKey: dedupe
            )]
        }

        let overallCost = costTicksToUsd(overall.costUsdTicks)
        var knownCostSum = 0.0
        var unknownTokenSum: Int64 = 0
        for item in perModel {
            let tok = item.totals.totalTokens
            if tok == 0 { continue }
            if let ticks = item.totals.costUsdTicks {
                knownCostSum += costTicksToUsd(ticks) ?? 0
            } else {
                unknownTokenSum += tok
            }
        }
        let remainingCost = overallCost.map { max(0, $0 - knownCostSum) }

        var out: [HistoryRecord] = []
        for item in perModel {
            let tok = item.totals.totalTokens
            if tok == 0 { continue }
            var cost = costTicksToUsd(item.totals.costUsdTicks)
            if cost == nil, let remainingCost, unknownTokenSum > 0 {
                cost = remainingCost * (Double(tok) / Double(unknownTokenSum))
            }
            let calls: Int64
            if item.totals.modelCalls > 0 {
                calls = item.totals.modelCalls
            } else if perModel.count == 1 {
                calls = overall.modelCalls
            } else {
                calls = 1
            }
            let dedupe = promptId.map { "\(sessionId):\($0):\(formatTsKey(ts)):\(item.model)" }
            out.append(HistoryRecord(
                timestampMs: ts,
                provider: .grok,
                model: item.model,
                sessionId: sessionId,
                inputTokens: item.totals.uncachedInput,
                cacheReadTokens: item.totals.cachedReadTokens,
                cacheWriteTokens: item.totals.cacheCreationTokens,
                cacheWrite1hTokens: 0,
                outputTokens: item.totals.outputTokens,
                reasoningTokens: item.totals.clampedReasoning,
                reportedCost: cost,
                speed: .standard,
                modelCalls: max(1, Int(calls)),
                dedupeKey: dedupe
            ))
        }
        return out
    }

    private static func readTotals(_ raw: Any?) -> GrokTotals? {
        guard let d = raw as? [String: Any] else { return nil }
        return GrokTotals(
            inputTokens: HistoryFormat.nonNegInt(d["inputTokens"]),
            outputTokens: HistoryFormat.nonNegInt(d["outputTokens"]),
            cachedReadTokens: HistoryFormat.nonNegInt(d["cachedReadTokens"]),
            cacheCreationTokens: HistoryFormat.nonNegInt(d["cacheCreationTokens"]),
            reasoningTokens: HistoryFormat.nonNegInt(d["reasoningTokens"]),
            modelCalls: HistoryFormat.nonNegInt(d["modelCalls"]),
            costUsdTicks: HistoryFormat.finiteNumber(d["costUsdTicks"])
        )
    }

    private static func costTicksToUsd(_ ticks: Double?) -> Double? {
        guard let ticks, ticks.isFinite, ticks >= 0 else { return nil }
        return ticks / 1e10
    }

    private static func formatTsKey(_ ts: Double) -> String {
        if ts.rounded(.towardZero) == ts && abs(ts) < 1e15 {
            return String(Int64(ts))
        }
        return String(ts)
    }
}
