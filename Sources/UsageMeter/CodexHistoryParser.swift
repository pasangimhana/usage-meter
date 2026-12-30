import Foundation

struct CodexTokenUsage: Codable, Equatable {
    var inputTokens: Int64
    var cachedInputTokens: Int64
    var cacheWriteInputTokens: Int64
    var outputTokens: Int64
    var reasoningOutputTokens: Int64
    var totalTokens: Int64

    var isValid: Bool {
        inputTokens >= 0
            && cachedInputTokens >= 0
            && cacheWriteInputTokens >= 0
            && outputTokens >= 0
            && reasoningOutputTokens >= 0
            && totalTokens >= 0
            && (cachedInputTokens + cacheWriteInputTokens <= inputTokens)
            && (reasoningOutputTokens <= outputTokens)
            && (totalTokens >= inputTokens + outputTokens)
    }

    var signature: String {
        "\(inputTokens):\(cachedInputTokens):\(cacheWriteInputTokens):\(outputTokens):\(reasoningOutputTokens):\(totalTokens)"
    }

    static func parse(_ raw: Any?) -> CodexTokenUsage? {
        guard let dict = raw as? [String: Any],
              let input = nonNegExactInt(dict["input_tokens"]),
              let output = nonNegExactInt(dict["output_tokens"])
        else { return nil }

        let cached: Int64
        if dict["cached_input_tokens"] == nil {
            cached = 0
        } else if let v = nonNegExactInt(dict["cached_input_tokens"]) {
            cached = v
        } else {
            return nil
        }

        let cacheWrite: Int64
        if dict["cache_write_input_tokens"] == nil {
            cacheWrite = 0
        } else if let v = nonNegExactInt(dict["cache_write_input_tokens"]) {
            cacheWrite = v
        } else {
            return nil
        }

        let reasoning: Int64
        if dict["reasoning_output_tokens"] == nil {
            reasoning = 0
        } else if let v = nonNegExactInt(dict["reasoning_output_tokens"]) {
            reasoning = v
        } else {
            return nil
        }

        let total: Int64
        if dict["total_tokens"] == nil {
            total = input + output
        } else if let v = nonNegExactInt(dict["total_tokens"]) {
            total = v
        } else {
            return nil
        }

        let usage = CodexTokenUsage(
            inputTokens: input,
            cachedInputTokens: cached,
            cacheWriteInputTokens: cacheWrite,
            outputTokens: output,
            reasoningOutputTokens: reasoning,
            totalTokens: total
        )
        return usage.isValid ? usage : nil
    }

    static func add(_ base: CodexTokenUsage?, _ delta: CodexTokenUsage) -> CodexTokenUsage? {
        let u = CodexTokenUsage(
            inputTokens: (base?.inputTokens ?? 0) + delta.inputTokens,
            cachedInputTokens: (base?.cachedInputTokens ?? 0) + delta.cachedInputTokens,
            cacheWriteInputTokens: (base?.cacheWriteInputTokens ?? 0) + delta.cacheWriteInputTokens,
            outputTokens: (base?.outputTokens ?? 0) + delta.outputTokens,
            reasoningOutputTokens: (base?.reasoningOutputTokens ?? 0) + delta.reasoningOutputTokens,
            totalTokens: (base?.totalTokens ?? 0) + delta.totalTokens
        )
        return u.isValid ? u : nil
    }

    static func subtract(_ a: CodexTokenUsage, _ b: CodexTokenUsage) -> CodexTokenUsage? {
        let u = CodexTokenUsage(
            inputTokens: a.inputTokens - b.inputTokens,
            cachedInputTokens: a.cachedInputTokens - b.cachedInputTokens,
            cacheWriteInputTokens: a.cacheWriteInputTokens - b.cacheWriteInputTokens,
            outputTokens: a.outputTokens - b.outputTokens,
            reasoningOutputTokens: a.reasoningOutputTokens - b.reasoningOutputTokens,
            totalTokens: a.totalTokens - b.totalTokens
        )
        return u.isValid ? u : nil
    }

    private static func nonNegExactInt(_ value: Any?) -> Int64? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        guard d.isFinite, d >= 0, d.rounded(.towardZero) == d, d <= Double(Int64.max / 2) else { return nil }
        return Int64(d)
    }
}

struct CodexUnreportedRequest: Codable, Equatable {
    var timestampMs: Double
    var model: String
    var turnId: String
    var speed: HistorySpeed
    var sawThreadSettings: Bool
    var usage: CodexTokenUsage
}

struct CodexScanState: Codable, Equatable {
    var model: String = ""
    var speed: HistorySpeed = .standard
    var sessionId: String = ""
    var lastUsageSignature: String? = nil
    var lastCumulativeUsage: CodexTokenUsage? = nil
    var sequenceStartSignature: String? = nil
    var latestCumulativeAtMs: Double? = nil
    var unreportedRequests: [CodexUnreportedRequest]? = nil
    var requestLedgerActive: Bool = false
    var malformedRecords: Int = 0
    var malformedRecordTimestamps: [Double] = []
    var sawSessionMeta: Bool = false
    var modelProvider: String = ""
    var turnId: String = ""
    var sawThreadSettings: Bool = false
    var suppressingForkCopies: Bool = false
    var forkCopyAnchorMs: Double = 0
}

enum CodexHistoryParser {
    static let usageMarkers: [String] = [
        "\"token_count\"",
        "\"token_usage_record\"",
        "\"turn_context\"",
        "\"thread_settings_applied\"",
        "\"session_meta\"",
    ]

    static func directories(config: Config) -> [URL] {
        let fm = FileManager.default
        var roots: [URL] = []
        var seen = Set<String>()
        for homeDir in CodexProvider.discoveredHomeDirs(config: config) {
            let sessions = homeDir.appendingPathComponent("sessions")
            let resolved = sessions.resolvingSymlinksInPath().standardizedFileURL
            if seen.insert(resolved.path).inserted {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue {
                    roots.append(resolved)
                }
            }
        }
        return roots
    }

    static func parseLine(_ data: Data, state: inout CodexScanState) -> [HistoryRecord] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return parseRecord(obj, state: &state)
    }

    static func parseRecord(_ obj: [String: Any], state: inout CodexScanState) -> [HistoryRecord] {
        guard let payload = obj["payload"] as? [String: Any] else { return [] }
        let topType = obj["type"] as? String
        let payloadType = payload["type"] as? String

        if topType == "session_meta" {
            if state.sawSessionMeta { return [] }
            state.sawSessionMeta = true
            if let sid = (payload["id"] ?? payload["session_id"]) as? String {
                state.sessionId = sid
            }
            if let mp = payload["model_provider"] as? String {
                state.modelProvider = mp
            }
            if let ts = HistoryFormat.parseTimestampMs(obj["timestamp"]), isForkedSessionMeta(payload) {
                state.suppressingForkCopies = true
                state.forkCopyAnchorMs = ts
            }
            return []
        }

        if topType == "turn_context" {
            state.requestLedgerActive = false
            let m = payload["model"] as? String
            if let m { state.model = m }
            if let turnId = payload["turn_id"] as? String, let m, !m.isEmpty {
                state.turnId = turnId
            } else {
                state.turnId = ""
            }
            return []
        }

        if topType == "token_usage_record" {
            guard let ts = HistoryFormat.parseTimestampMs(obj["timestamp"]),
                  let usage = CodexTokenUsage.parse(payload["usage"]),
                  !state.model.isEmpty,
                  !isForkCopy(&state, timestampMs: ts)
            else { return [] }

            if let responseId = payload["response_id"] as? String, !responseId.isEmpty {
                let pending = state.unreportedRequests ?? []
                state.requestLedgerActive = true
                for req in pending {
                    state.lastCumulativeUsage = CodexTokenUsage.add(state.lastCumulativeUsage, req.usage)
                }
                state.lastCumulativeUsage = CodexTokenUsage.add(state.lastCumulativeUsage, usage)
                dateBaseline(&state, ts)
                state.unreportedRequests = nil

                var out = pending.map { req in
                    makeRecord(state: state, usage: req.usage, timestampMs: req.timestampMs, model: req.model, speed: req.speed, dedupeKey: nil)
                }
                let dedupeKey = jsonKey(["codex", state.sessionId, responseId])
                out.append(makeRecord(state: state, usage: usage, timestampMs: ts, model: state.model, speed: state.speed, dedupeKey: dedupeKey))
                return out
            } else {
                state.requestLedgerActive = false
                var pending = state.unreportedRequests ?? []
                pending.append(CodexUnreportedRequest(
                    timestampMs: ts,
                    model: state.model,
                    turnId: state.turnId,
                    speed: state.speed,
                    sawThreadSettings: state.sawThreadSettings,
                    usage: usage
                ))
                state.unreportedRequests = pending
                return []
            }
        }

        if payloadType == "thread_settings_applied" {
            state.sawThreadSettings = true
            if let settings = payload["thread_settings"] as? [String: Any] {
                state.speed = codexSpeed(settings["service_tier"] as? String)
            }
            return []
        }

        guard payloadType == "token_count",
              let info = payload["info"] as? [String: Any],
              let ts = HistoryFormat.parseTimestampMs(obj["timestamp"]),
              !state.model.isEmpty
        else { return [] }

        let lastUsage = CodexTokenUsage.parse(info["last_token_usage"])
        let rawTotal = info["total_token_usage"]
        let hasTotal = rawTotal != nil && !(rawTotal is NSNull)
        let totalUsage = hasTotal ? CodexTokenUsage.parse(rawTotal) : nil

        if isForkCopy(&state, timestampMs: ts) {
            let sig = lastUsage?.signature
            if let totalUsage {
                rebase(&state, total: totalUsage, ts: ts)
            } else if !hasTotal, let lastUsage, sig != state.lastUsageSignature {
                state.lastCumulativeUsage = CodexTokenUsage.add(state.lastCumulativeUsage, lastUsage)
                dateBaseline(&state, ts)
            }
            state.lastUsageSignature = sig
            return []
        }

        if state.requestLedgerActive {
            if let totalUsage {
                rebase(&state, total: totalUsage, ts: ts)
            }
            return []
        }

        let prevCum = state.lastCumulativeUsage
        let prevLatestAt = state.latestCumulativeAtMs
        let prevPending = state.unreportedRequests

        if let totalUsage {
            rebase(&state, total: totalUsage, ts: ts)
        }

        guard let lastUsage, (!hasTotal || totalUsage != nil) else {
            noteMalformed(&state, ts: ts)
            return []
        }

        if lastUsage.inputTokens + lastUsage.outputTokens == 0 {
            state.lastUsageSignature = nil
            return []
        }

        if let totalUsage, let prevCum, totalUsage == prevCum {
            return []
        }

        if lastUsage.totalTokens != lastUsage.inputTokens + lastUsage.outputTokens {
            noteMalformed(&state, ts: ts)
            return []
        }

        let lastSig = lastUsage.signature
        var flushed: [CodexUnreportedRequest] = []

        if let totalUsage {
            let sameAsLast = (totalUsage == lastUsage)
            let seqSig = "\(ts)|\(lastSig)"
            if sameAsLast && seqSig == state.sequenceStartSignature {
                state.lastCumulativeUsage = prevCum
                if prevLatestAt == nil { state.latestCumulativeAtMs = nil }
                return []
            }

            let decreased: Bool
            if let prevCum {
                decreased = totalUsage.inputTokens < prevCum.inputTokens
                    || totalUsage.cachedInputTokens < prevCum.cachedInputTokens
                    || totalUsage.cacheWriteInputTokens < prevCum.cacheWriteInputTokens
                    || totalUsage.outputTokens < prevCum.outputTokens
                    || totalUsage.reasoningOutputTokens < prevCum.reasoningOutputTokens
                    || totalUsage.totalTokens < prevCum.totalTokens
            } else {
                decreased = false
            }

            let restarted = decreased && prevLatestAt != nil && ts > prevLatestAt!
            let matchesDelta: Bool
            if prevCum == nil || restarted {
                matchesDelta = CodexTokenUsage.subtract(totalUsage, lastUsage) != nil
            } else if let prevCum {
                matchesDelta = (totalUsage.inputTokens - prevCum.inputTokens == lastUsage.inputTokens)
                    && (totalUsage.cachedInputTokens - prevCum.cachedInputTokens == lastUsage.cachedInputTokens)
                    && (totalUsage.cacheWriteInputTokens - prevCum.cacheWriteInputTokens == lastUsage.cacheWriteInputTokens)
                    && (totalUsage.outputTokens - prevCum.outputTokens == lastUsage.outputTokens)
                    && (totalUsage.reasoningOutputTokens - prevCum.reasoningOutputTokens == lastUsage.reasoningOutputTokens)
                    && (totalUsage.totalTokens - prevCum.totalTokens == lastUsage.totalTokens)
            } else {
                matchesDelta = false
            }

            if !sameAsLast && !matchesDelta {
                if let recovered = reconcileUnreported(prevCum: prevCum, total: totalUsage, last: lastUsage, pending: prevPending) {
                    flushed = recovered
                } else {
                    if let prevLatestAt,
                       ts < prevLatestAt || (ts == prevLatestAt && decreased && totalUsage.inputTokens + totalUsage.outputTokens > 0) {
                        state.lastCumulativeUsage = prevCum
                        if prevPending != nil { state.unreportedRequests = prevPending }
                    }
                    noteMalformed(&state, ts: ts)
                    return []
                }
            } else if !sameAsLast && restarted {
                noteMalformed(&state, ts: ts, count: discardedRequests(prevPending, last: lastUsage))
            }

            if sameAsLast {
                state.sequenceStartSignature = seqSig
            }
        } else {
            if lastSig == state.lastUsageSignature {
                return []
            }
            guard let advanced = CodexTokenUsage.add(prevCum, lastUsage) else {
                noteMalformed(&state, ts: ts)
                return []
            }
            state.lastCumulativeUsage = advanced
            dateBaseline(&state, ts)
        }

        state.lastUsageSignature = lastSig
        var out = flushed.map { req in
            makeRecord(state: state, usage: req.usage, timestampMs: req.timestampMs, model: req.model, speed: req.speed, dedupeKey: nil)
        }
        out.append(makeRecord(state: state, usage: lastUsage, timestampMs: ts, model: state.model, speed: state.speed, dedupeKey: nil))
        return out
    }

    private static func isForkedSessionMeta(_ payload: [String: Any]) -> Bool {
        if payload["forked_from_id"] is String { return true }
        if let source = payload["source"] as? [String: Any],
           let subagent = source["subagent"] as? [String: Any],
           let spawn = subagent["thread_spawn"] as? [String: Any],
           spawn["parent_thread_id"] is String {
            return true
        }
        return false
    }

    private static func isForkCopy(_ state: inout CodexScanState, timestampMs: Double) -> Bool {
        guard state.suppressingForkCopies else { return false }
        if timestampMs - state.forkCopyAnchorMs < 1000.0 {
            state.forkCopyAnchorMs = timestampMs
            return true
        }
        state.suppressingForkCopies = false
        state.lastUsageSignature = nil
        return false
    }

    private static func dateBaseline(_ state: inout CodexScanState, _ ts: Double) {
        state.latestCumulativeAtMs = max(state.latestCumulativeAtMs ?? ts, ts)
    }

    private static func rebase(_ state: inout CodexScanState, total: CodexTokenUsage, ts: Double) {
        state.lastCumulativeUsage = total
        dateBaseline(&state, ts)
        state.unreportedRequests = nil
        if total.inputTokens + total.outputTokens == 0 {
            state.sequenceStartSignature = nil
        }
    }

    private static func reconcileUnreported(
        prevCum: CodexTokenUsage?,
        total: CodexTokenUsage,
        last: CodexTokenUsage,
        pending: [CodexUnreportedRequest]?
    ) -> [CodexUnreportedRequest]? {
        guard let prevCum, let pending, !pending.isEmpty else { return nil }
        let sumInput = pending.reduce(Int64(0)) { $0 + $1.usage.inputTokens }
        let sumCached = pending.reduce(Int64(0)) { $0 + $1.usage.cachedInputTokens }
        let sumWrite = pending.reduce(Int64(0)) { $0 + $1.usage.cacheWriteInputTokens }
        let sumOutput = pending.reduce(Int64(0)) { $0 + $1.usage.outputTokens }
        let sumReasoning = pending.reduce(Int64(0)) { $0 + $1.usage.reasoningOutputTokens }
        let sumTotal = pending.reduce(Int64(0)) { $0 + $1.usage.totalTokens }

        guard total.inputTokens - prevCum.inputTokens == sumInput,
              total.cachedInputTokens - prevCum.cachedInputTokens == sumCached,
              total.cacheWriteInputTokens - prevCum.cacheWriteInputTokens == sumWrite,
              total.outputTokens - prevCum.outputTokens == sumOutput,
              total.reasoningOutputTokens - prevCum.reasoningOutputTokens == sumReasoning,
              total.totalTokens - prevCum.totalTokens == sumTotal
        else { return nil }

        guard var lastReq = pending.last,
              let adjusted = CodexTokenUsage.subtract(lastReq.usage, last)
        else { return nil }

        lastReq.usage = adjusted
        var result = Array(pending.dropLast())
        result.append(lastReq)
        return result.filter { $0.usage.inputTokens + $0.usage.outputTokens > 0 }
    }

    private static func discardedRequests(_ pending: [CodexUnreportedRequest]?, last: CodexTokenUsage) -> Int {
        guard let pending, let tail = pending.last else { return 0 }
        let matches = (tail.usage == last)
        return pending.count - (matches ? 1 : 0)
    }

    private static func noteMalformed(_ state: inout CodexScanState, ts: Double, count: Int = 1) {
        guard count > 0 else { return }
        state.malformedRecords += count
        for _ in 0..<count {
            state.malformedRecordTimestamps.append(ts)
        }
    }

    private static func codexSpeed(_ tier: String?) -> HistorySpeed {
        switch tier {
        case "priority", "fast": return .fast
        case "ultrafast": return .ultrafast
        default: return .standard
        }
    }

    private static func makeRecord(
        state: CodexScanState,
        usage: CodexTokenUsage,
        timestampMs: Double,
        model: String,
        speed: HistorySpeed,
        dedupeKey: String?
    ) -> HistoryRecord {
        HistoryRecord(
            timestampMs: timestampMs,
            provider: .codex,
            model: model,
            sessionId: state.sessionId,
            inputTokens: usage.inputTokens - usage.cachedInputTokens - usage.cacheWriteInputTokens,
            cacheReadTokens: usage.cachedInputTokens,
            cacheWriteTokens: usage.cacheWriteInputTokens,
            cacheWrite1hTokens: 0,
            outputTokens: usage.outputTokens,
            reasoningTokens: usage.reasoningOutputTokens,
            reportedCost: nil,
            speed: speed,
            dedupeKey: dedupeKey
        )
    }

    static func jsonKey(_ parts: [String]) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: parts),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return parts.joined(separator: "\0")
    }
}
