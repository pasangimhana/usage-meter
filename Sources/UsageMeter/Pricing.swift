import Foundation

struct TokenRates: Equatable {
    var inputCostPerToken: Double
    var outputCostPerToken: Double
    var cacheReadCostPerToken: Double
    var cacheCreationCostPerToken: Double
    var cacheCreation1hCostPerToken: Double
}

struct SpeedRates: Equatable {
    var base: TokenRates
    var fast: TokenRates?
    var ultrafast: TokenRates?

    func forSpeed(_ speed: HistorySpeed) -> TokenRates? {
        switch speed {
        case .standard: return base
        case .fast: return fast
        case .ultrafast: return ultrafast
        }
    }
}

struct ContextTierRate: Equatable {
    var thresholdTokens: Double
    var rate: SpeedRates
}

struct ModelRate: Equatable {
    var speedRates: SpeedRates
    var contextTiers: [ContextTierRate]
}

struct PriceResult: Equatable {
    var costUsd: Double
    var costSource: HistoryCostSource
}

final class RateTable {
    static let sourceURL = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    static let cacheTTLSeconds: TimeInterval = 24 * 60 * 60
    static let retryDelaySeconds: TimeInterval = 60

    private static let firstPartyPrefixes: Set<String> = [
        "anthropic", "deepseek", "gemini", "meta", "mistral", "openai", "xai"
    ]
    private static let nonPricedNames: Set<String> = [
        "<synthetic>", "synthetic", "opus", "sonnet", "haiku", "fable"
    ]
    private static let contextTierRegex = try! NSRegularExpression(
        pattern: "^input_cost_per_token_above_(\\d{1,7})k_tokens(?:_priority|_ultrafast)?$"
    )

    private var rates: [String: ModelRate]
    private let lookupLock = NSLock()
    private var lookupCache: [String: ModelRate?] = [:]

    private(set) var status: String
    private(set) var fetchedAtMs: Double?

    var count: Int { rates.count }

    init(rates: [String: ModelRate] = [:], status: String = "unavailable", fetchedAtMs: Double? = nil) {
        self.rates = rates
        self.status = status
        self.fetchedAtMs = fetchedAtMs
    }

    static func parse(document: [String: Any], status: String = "fresh", fetchedAtMs: Double? = nil) -> RateTable {
        var table: [String: ModelRate] = [:]
        table.reserveCapacity(document.count)

        for (rawKey, rawValue) in document {
            guard let entry = rawValue as? [String: Any],
                  let base = readTokenRates(entry, suffix: "", fallback: nil, defaultOutput: nil)
            else { continue }
            let key = normalizeRateKey(rawKey)
            guard !key.isEmpty else { continue }
            let speeds = readSpeedRates(entry, base: base, prefix: "")
            let tiers = readContextTiers(entry, base: base)
            table[key] = ModelRate(speedRates: speeds, contextTiers: tiers)
        }

        // Alias pass: match T3's parseRateTable exactly.
        var aliases: [String: (rate: ModelRate?, firstParty: Bool)] = [:]
        for (key, rate) in table {
            let slashIdx = key.firstIndex(of: "/")
            let alias: String
            if slashIdx == nil {
                alias = bedrockBaseModelName(key)
            } else {
                alias = bareModelName(key)
            }
            guard !alias.isEmpty, alias != key, table[alias] == nil else { continue }
            let firstParty: Bool
            if let slashIdx {
                let prefix = String(key[..<slashIdx])
                firstParty = firstPartyPrefixes.contains(prefix)
            } else {
                firstParty = false
            }
            if let existing = aliases[alias] {
                if firstParty && !existing.firstParty {
                    aliases[alias] = (rate, firstParty)
                } else if existing.rate != nil && firstParty == existing.firstParty {
                    aliases[alias] = (mergeAliasRate(existing.rate!, rate), firstParty)
                }
            } else {
                aliases[alias] = (rate, firstParty)
            }
        }
        for (alias, entry) in aliases {
            if let merged = entry.rate {
                table[alias] = merged
            }
        }

        return RateTable(rates: table, status: status, fetchedAtMs: fetchedAtMs)
    }

    static func parse(jsonData: Data, status: String = "fresh", fetchedAtMs: Double? = nil) -> RateTable? {
        guard let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let table = parse(document: obj, status: status, fetchedAtMs: fetchedAtMs)
        return table.count > 0 ? table : nil
    }

    static func loadOrFetch(cacheDir: URL, allowNetwork: Bool = true, now: Date = Date()) -> RateTable {
        let cacheURL = cacheDir.appendingPathComponent("model-rates.json")
        let metaURL = cacheDir.appendingPathComponent("model-rates.meta.json")
        let nowMs = now.timeIntervalSince1970 * 1000.0

        var cachedTable: RateTable?
        var cachedFetchedAtMs: Double?

        if let metaData = try? Data(contentsOf: metaURL),
           let meta = try? JSONSerialization.jsonObject(with: metaData) as? [String: Any],
           let ts = HistoryFormat.finiteNumber(meta["fetchedAtMs"]) {
            cachedFetchedAtMs = ts
        }

        if let rawData = try? Data(contentsOf: cacheURL) {
            if let wrapped = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] {
                if let ts = HistoryFormat.finiteNumber(wrapped["fetchedAtMs"]),
                   let doc = wrapped["document"] as? [String: Any] {
                    cachedFetchedAtMs = ts
                    let t = parse(document: doc, status: "cached", fetchedAtMs: ts)
                    if t.count > 0 { cachedTable = t }
                } else {
                    let t = parse(document: wrapped, status: "cached", fetchedAtMs: cachedFetchedAtMs)
                    if t.count > 0 { cachedTable = t }
                }
            }
        }

        if let cachedTable, let ts = cachedFetchedAtMs, (nowMs - ts) < cacheTTLSeconds * 1000.0 {
            return cachedTable
        }

        guard allowNetwork else {
            return cachedTable ?? RateTable()
        }

        // Plain GET with no identifying headers (as required by spec).
        if let response = HTTP.send(url: sourceURL, method: "GET", headers: [:], timeout: 15),
           (200..<300).contains(response.status),
           let fresh = parse(jsonData: response.data, status: "fresh", fetchedAtMs: nowMs) {
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try? response.data.write(to: cacheURL, options: .atomic)
            if let metaData = try? JSONSerialization.data(withJSONObject: ["fetchedAtMs": nowMs]) {
                try? metaData.write(to: metaURL, options: .atomic)
            }
            return fresh
        }

        // Stale copy when offline or fetch failed.
        if let cachedTable {
            return cachedTable
        }
        return RateTable()
    }

    func lookup(_ model: String) -> ModelRate? {
        lookupLock.lock()
        if let cached = lookupCache[model] {
            lookupLock.unlock()
            return cached
        }
        lookupLock.unlock()

        let resolved = resolveRate(model)
        lookupLock.lock()
        lookupCache[model] = resolved
        lookupLock.unlock()
        return resolved
    }

    private func resolveRate(_ model: String) -> ModelRate? {
        let normalized = Self.stripVariantSuffix(Self.normalizeRateKey(model))
        let bare = Self.bareModelName(normalized)
        guard !bare.isEmpty, !Self.nonPricedNames.contains(bare) else { return nil }
        return rates[normalized]
    }

    func price(_ record: HistoryRecord) -> PriceResult {
        let reported: Double?
        if let c = record.reportedCost, c.isFinite {
            reported = c
        } else {
            reported = nil
        }

        let rate = (record.rateModel.flatMap { lookup($0) }) ?? lookup(record.model)
        guard let rate else {
            if let reported {
                return PriceResult(costUsd: reported, costSource: .providerReported)
            }
            return PriceResult(costUsd: 0, costSource: .unpriced)
        }

        let tokenRates = Self.ratesAt(rate, speed: record.speed, promptTokens: record.promptTokens, modelCalls: record.modelCalls)
        let computed = Self.cost(for: record, rates: tokenRates)
        if let reported {
            return PriceResult(costUsd: reported, costSource: .providerReported)
        }
        return PriceResult(costUsd: computed, costSource: .modelPriced)
    }

    static func ratesAt(_ rate: ModelRate, speed: HistorySpeed, promptTokens: Int64, modelCalls: Int) -> TokenRates {
        let avgPrompt = Double(promptTokens) / Double(max(1, modelCalls))
        let tier = rate.contextTiers.first { avgPrompt > $0.thresholdTokens }?.rate
        switch speed {
        case .standard:
            return tier?.base ?? rate.speedRates.base
        case .fast:
            return tier?.fast ?? rate.speedRates.fast ?? tier?.base ?? rate.speedRates.base
        case .ultrafast:
            return tier?.ultrafast ?? rate.speedRates.ultrafast ?? tier?.base ?? rate.speedRates.base
        }
    }

    static func cost(for record: HistoryRecord, rates: TokenRates) -> Double {
        let write1h = min(record.cacheWrite1hTokens, record.cacheWriteTokens)
        let write5m = record.cacheWriteTokens - write1h
        return Double(record.inputTokens) * rates.inputCostPerToken
            + Double(record.cacheReadTokens) * rates.cacheReadCostPerToken
            + Double(write5m) * rates.cacheCreationCostPerToken
            + Double(write1h) * rates.cacheCreation1hCostPerToken
            + Double(record.outputTokens) * rates.outputCostPerToken
    }

    // MARK: - Parsing helpers

    private static func readTokenRates(
        _ entry: [String: Any],
        suffix: String,
        fallback: TokenRates?,
        defaultOutput: Double?
    ) -> TokenRates? {
        guard let input = HistoryFormat.finiteNumber(entry["input_cost_per_token\(suffix)"]),
              let output = HistoryFormat.finiteNumber(entry["output_cost_per_token\(suffix)"]) ?? defaultOutput
        else { return nil }

        func cacheRate(_ field: String, _ keyPath: KeyPath<TokenRates, Double>, fallbackDefault: Double = input) -> Double {
            if let explicit = HistoryFormat.finiteNumber(entry["\(field)\(suffix)"]) {
                return explicit
            }
            if let fallback, fallback.inputCostPerToken > 0 {
                return (fallback[keyPath: keyPath] / fallback.inputCostPerToken) * input
            }
            return fallbackDefault
        }

        let cacheWrite = cacheRate("cache_creation_input_token_cost", \.cacheCreationCostPerToken)
        let cacheRead = cacheRate("cache_read_input_token_cost", \.cacheReadCostPerToken)
        let cacheWrite1h = cacheRate("cache_creation_input_token_cost_above_1hr", \.cacheCreation1hCostPerToken, fallbackDefault: cacheWrite)

        return TokenRates(
            inputCostPerToken: input,
            outputCostPerToken: output,
            cacheReadCostPerToken: cacheRead,
            cacheCreationCostPerToken: cacheWrite,
            cacheCreation1hCostPerToken: cacheWrite1h
        )
    }

    private static func scaleTokenRates(_ r: TokenRates, by factor: Double) -> TokenRates {
        TokenRates(
            inputCostPerToken: r.inputCostPerToken * factor,
            outputCostPerToken: r.outputCostPerToken * factor,
            cacheReadCostPerToken: r.cacheReadCostPerToken * factor,
            cacheCreationCostPerToken: r.cacheCreationCostPerToken * factor,
            cacheCreation1hCostPerToken: r.cacheCreation1hCostPerToken * factor
        )
    }

    private static func fastMultiplier(_ entry: [String: Any]) -> Double? {
        guard let pse = entry["provider_specific_entry"] as? [String: Any],
              let fast = HistoryFormat.finiteNumber(pse["fast"]),
              fast > 0
        else { return nil }
        return fast
    }

    private static func readSpeedRates(_ entry: [String: Any], base: TokenRates, prefix: String) -> SpeedRates {
        let fast: TokenRates?
        if let mult = fastMultiplier(entry) {
            fast = scaleTokenRates(base, by: mult)
        } else {
            fast = readTokenRates(entry, suffix: "\(prefix)_priority", fallback: base, defaultOutput: nil)
        }
        let ultrafast = readTokenRates(entry, suffix: "\(prefix)_ultrafast", fallback: base, defaultOutput: nil)
        return SpeedRates(base: base, fast: fast, ultrafast: ultrafast)
    }

    private static func readContextTiers(_ entry: [String: Any], base: TokenRates) -> [ContextTierRate] {
        var thresholds = Set<Int>()
        for key in entry.keys {
            let range = NSRange(key.startIndex..<key.endIndex, in: key)
            if let match = contextTierRegex.firstMatch(in: key, range: range),
               let capRange = Range(match.range(at: 1), in: key),
               let k = Int(key[capRange]) {
                thresholds.insert(k)
            }
        }
        return thresholds.map { k in
            let prefix = "_above_\(k)k_tokens"
            let tierBase = readTokenRates(entry, suffix: prefix, fallback: base, defaultOutput: base.outputCostPerToken) ?? base
            return ContextTierRate(
                thresholdTokens: Double(k) * 1000.0,
                rate: readSpeedRates(entry, base: tierBase, prefix: prefix)
            )
        }.sorted { $0.thresholdTokens > $1.thresholdTokens }
    }

    private static func mergeSpeedRates(_ a: SpeedRates, _ b: SpeedRates) -> SpeedRates? {
        let fast = a.fast ?? b.fast
        let ultrafast = a.ultrafast ?? b.ultrafast
        guard a.base == b.base, fast == (b.fast ?? fast), ultrafast == (b.ultrafast ?? ultrafast) else {
            return nil
        }
        return SpeedRates(base: a.base, fast: fast, ultrafast: ultrafast)
    }

    private static func mergeContextTiers(_ a: [ContextTierRate], _ b: [ContextTierRate]) -> [ContextTierRate]? {
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        if a.count != b.count { return nil }
        var out: [ContextTierRate] = []
        out.reserveCapacity(a.count)
        for i in 0..<a.count {
            guard a[i].thresholdTokens == b[i].thresholdTokens,
                  let merged = mergeSpeedRates(a[i].rate, b[i].rate)
            else { return nil }
            out.append(ContextTierRate(thresholdTokens: a[i].thresholdTokens, rate: merged))
        }
        return out
    }

    private static func mergeAliasRate(_ a: ModelRate, _ b: ModelRate) -> ModelRate? {
        guard let speeds = mergeSpeedRates(a.speedRates, b.speedRates),
              let tiers = mergeContextTiers(a.contextTiers, b.contextTiers)
        else { return nil }
        return ModelRate(speedRates: speeds, contextTiers: tiers)
    }

    static func normalizeRateKey(_ key: String) -> String {
        key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func bareModelName(_ key: String) -> String {
        if let idx = key.lastIndex(of: "/") {
            return String(key[key.index(after: idx)...])
        }
        return key
    }

    private static func bedrockBaseModelName(_ key: String) -> String {
        key.hasPrefix("anthropic.") ? String(key.dropFirst(10)) : key
    }

    private static func stripVariantSuffix(_ key: String) -> String {
        if let idx = key.firstIndex(of: "[") {
            return String(key[..<idx])
        }
        return key
    }
}
