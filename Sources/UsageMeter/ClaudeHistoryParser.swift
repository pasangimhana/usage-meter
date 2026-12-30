import Foundation

enum ClaudeHistoryParser {
    static let usageMarkers: [String] = ["\"usage\""]

    static func directories(config: Config) -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        var seen = Set<String>()
        for configDir in ClaudeProvider.discoveredConfigDirs(config: config) {
            let projects = configDir.appendingPathComponent("projects")
            let resolved = projects.resolvingSymlinksInPath().standardizedFileURL
            if seen.insert(resolved.path).inserted {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                    roots.append(resolved)
                }
            }
        }
        return roots
    }

    static func parseLine(_ data: Data) -> [HistoryRecord] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return parseRecord(obj)
    }

    static func parseRecord(_ obj: [String: Any]) -> [HistoryRecord] {
        guard (obj["type"] as? String) == "assistant",
              let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let timestampMs = HistoryFormat.parseTimestampMs(obj["timestamp"]),
              let model = message["model"] as? String,
              !model.isEmpty,
              model != "<synthetic>"
        else { return [] }

        let messageId = message["id"] as? String
        let requestId = obj["requestId"] as? String
        let dedupeKey: String? = (messageId == nil && requestId == nil)
            ? nil
            : "\(messageId ?? ""):\(requestId ?? "")"

        let sessionId = (obj["sessionId"] as? String) ?? ""
        let reportedCost = HistoryFormat.finiteNumber(obj["costUSD"])
        let speed: HistorySpeed = ((usage["speed"] as? String) == "fast") ? .fast : .standard

        let primary = HistoryRecord(
            timestampMs: timestampMs,
            provider: .claude,
            model: model,
            sessionId: sessionId,
            inputTokens: HistoryFormat.nonNegInt(usage["input_tokens"]),
            cacheReadTokens: HistoryFormat.nonNegInt(usage["cache_read_input_tokens"]),
            cacheWriteTokens: HistoryFormat.nonNegInt(usage["cache_creation_input_tokens"]),
            cacheWrite1hTokens: cacheCreation1h(usage),
            outputTokens: HistoryFormat.nonNegInt(usage["output_tokens"]),
            reasoningTokens: 0,
            reportedCost: reportedCost,
            speed: speed,
            dedupeKey: dedupeKey
        )

        var records: [HistoryRecord] = [primary]

        if let iterations = usage["iterations"] as? [Any] {
            for (idx, raw) in iterations.enumerated() {
                guard let iter = raw as? [String: Any],
                      (iter["type"] as? String) == "advisor_message",
                      let iterModel = iter["model"] as? String,
                      !iterModel.isEmpty,
                      iterModel != "<synthetic>"
                else { continue }

                records.append(HistoryRecord(
                    timestampMs: timestampMs,
                    provider: .claude,
                    model: iterModel,
                    sessionId: sessionId,
                    inputTokens: HistoryFormat.nonNegInt(iter["input_tokens"]),
                    cacheReadTokens: HistoryFormat.nonNegInt(iter["cache_read_input_tokens"]),
                    cacheWriteTokens: HistoryFormat.nonNegInt(iter["cache_creation_input_tokens"]),
                    cacheWrite1hTokens: cacheCreation1h(iter),
                    outputTokens: HistoryFormat.nonNegInt(iter["output_tokens"]),
                    reasoningTokens: 0,
                    reportedCost: nil,
                    speed: speed,
                    dedupeKey: dedupeKey.map { "\($0):advisor:\(idx)" }
                ))
            }
        }

        return records
    }

    private static func cacheCreation1h(_ dict: [String: Any]) -> Int64 {
        guard let cc = dict["cache_creation"] as? [String: Any] else { return 0 }
        return HistoryFormat.nonNegInt(cc["ephemeral_1h_input_tokens"])
    }
}
