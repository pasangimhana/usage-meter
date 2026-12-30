import Foundation

enum HistoryWindowRange: String, Codable, CaseIterable, Identifiable {
    case day24h = "24h"
    case days7 = "7d"
    case days30 = "30d"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .day24h: return "24h"
        case .days7: return "7 days"
        case .days30: return "30 days"
        }
    }

    var shortLabel: String {
        switch self {
        case .day24h: return "24h"
        case .days7: return "7d"
        case .days30: return "30d"
        }
    }

    var dayCount: Int {
        switch self {
        case .day24h: return 1
        case .days7: return 7
        case .days30: return 30
        }
    }

    static func parse(_ raw: String) -> HistoryWindowRange? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "24h", "1d": return .day24h
        case "7d", "7": return .days7
        case "30d", "30": return .days30
        default: return nil
        }
    }
}

enum HistorySpeed: String, Codable, Equatable {
    case standard
    case fast
    case ultrafast

    var code: Int {
        switch self {
        case .standard: return 0
        case .fast: return 1
        case .ultrafast: return 2
        }
    }

    static func from(code: Int) -> HistorySpeed {
        switch code {
        case 1: return .fast
        case 2: return .ultrafast
        default: return .standard
        }
    }
}

struct HistoryTotals: Codable, Equatable {
    var inputTokens: Int64 = 0
    var cacheReadTokens: Int64 = 0
    var cacheWriteTokens: Int64 = 0
    var outputTokens: Int64 = 0
    var reasoningTokens: Int64 = 0

    var totalTokens: Int64 {
        inputTokens + cacheReadTokens + cacheWriteTokens + outputTokens
    }

    mutating func add(_ other: HistoryTotals) {
        inputTokens += other.inputTokens
        cacheReadTokens += other.cacheReadTokens
        cacheWriteTokens += other.cacheWriteTokens
        outputTokens += other.outputTokens
        reasoningTokens += other.reasoningTokens
    }

    var isZero: Bool {
        inputTokens == 0 && cacheReadTokens == 0 && cacheWriteTokens == 0 && outputTokens == 0
    }
}

struct HistoryRecord: Equatable {
    var timestampMs: Double
    var provider: ProviderID
    var model: String
    var rateModel: String?
    var sessionId: String
    var inputTokens: Int64
    var cacheReadTokens: Int64
    var cacheWriteTokens: Int64
    var cacheWrite1hTokens: Int64
    var outputTokens: Int64
    var reasoningTokens: Int64
    var reportedCost: Double?
    var speed: HistorySpeed
    var modelCalls: Int
    var dedupeKey: String?

    init(
        timestampMs: Double,
        provider: ProviderID,
        model: String,
        rateModel: String? = nil,
        sessionId: String = "",
        inputTokens: Int64 = 0,
        cacheReadTokens: Int64 = 0,
        cacheWriteTokens: Int64 = 0,
        cacheWrite1hTokens: Int64 = 0,
        outputTokens: Int64 = 0,
        reasoningTokens: Int64 = 0,
        reportedCost: Double? = nil,
        speed: HistorySpeed = .standard,
        modelCalls: Int = 1,
        dedupeKey: String? = nil
    ) {
        self.timestampMs = timestampMs
        self.provider = provider
        self.model = model
        self.rateModel = rateModel
        self.sessionId = sessionId
        self.inputTokens = inputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.cacheWrite1hTokens = cacheWrite1hTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.reportedCost = reportedCost
        self.speed = speed
        self.modelCalls = max(1, modelCalls)
        self.dedupeKey = dedupeKey
    }

    var totals: HistoryTotals {
        HistoryTotals(
            inputTokens: inputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens,
            outputTokens: outputTokens,
            reasoningTokens: reasoningTokens
        )
    }

    var totalTokens: Int64 {
        inputTokens + cacheReadTokens + cacheWriteTokens + outputTokens
    }

    var promptTokens: Int64 {
        inputTokens + cacheReadTokens + cacheWriteTokens
    }
}

enum HistoryCostSource: String, Codable, Equatable {
    case modelPriced
    case providerReported
    case unpriced
}

struct HistoryBucket: Codable, Equatable {
    var day: String
    var hourStart: String?
    var provider: String
    var model: String
    var input: Int64
    var cacheRead: Int64
    var cacheWrite: Int64
    var cacheWrite1h: Int64
    var output: Int64
    var reasoning: Int64
    var costUsd: Double
    var costSource: HistoryCostSource
    var records: Int
    var unpricedRecords: Int
    var unpricedTokens: Int64
    var sessions: Int

    var totalTokens: Int64 {
        input + cacheRead + cacheWrite + output
    }
}

struct HistoryModelSummary: Codable, Equatable, Identifiable {
    var model: String
    var totalTokens: Int64
    var inputTokens: Int64
    var cacheReadTokens: Int64
    var cacheWriteTokens: Int64
    var cacheWrite1hTokens: Int64
    var outputTokens: Int64
    var reasoningTokens: Int64
    var costUsd: Double
    var records: Int
    var unpricedRecords: Int
    var unpricedTokens: Int64

    var id: String { model }
    var isUnpriced: Bool { unpricedRecords == records && records > 0 }
}

struct HistoryProviderSummary: Codable, Equatable, Identifiable {
    var provider: String
    var displayName: String
    var totalTokens: Int64
    var costUsd: Double
    var records: Int
    var unpricedRecords: Int
    var unpricedTokens: Int64
    var models: [HistoryModelSummary]

    var id: String { provider }
    var isUnpriced: Bool { unpricedRecords == records && records > 0 }
}

struct HistoryTimelinePoint: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    var shortLabel: String
    var costUsd: Double
    var totalTokens: Int64
    var records: Int
    var unpricedRecords: Int
}

struct HistoryPricingInfo: Codable, Equatable {
    var status: String
    var knownModels: Int
    var fetchedAt: Date?
}

struct HistorySummary: Codable, Equatable {
    var range: HistoryWindowRange
    var generatedAt: Date
    var asOf: Date
    var timeZone: String
    var sinceDay: String
    var untilDay: String
    var sinceTime: Date?
    var untilTime: Date?
    var totalCostUsd: Double
    var totalTokens: Int64
    var totalRecords: Int
    var unpricedRecords: Int
    var unpricedTokens: Int64
    var unreadFiles: Int
    var filesRead: Int
    var filesTotal: Int
    var scanDurationMs: Int
    var pricing: HistoryPricingInfo
    var timeline: [HistoryTimelinePoint]
    var providers: [HistoryProviderSummary]
    var buckets: [HistoryBucket]

    var hasAnyPricedUsage: Bool {
        totalRecords > unpricedRecords || totalCostUsd > 0
    }

    var isEmpty: Bool {
        totalRecords == 0 && totalTokens == 0
    }

    static func sample(range: HistoryWindowRange = .days7, now: Date = Date()) -> HistorySummary {
        let cal = Calendar.current
        let dayFmt = DateFormatter()
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.timeZone = .current
        dayFmt.dateFormat = "yyyy-MM-dd"

        let shortFmt = DateFormatter()
        shortFmt.locale = Locale(identifier: "en_US_POSIX")
        shortFmt.timeZone = .current
        shortFmt.dateFormat = range == .day24h ? "HH:mm" : "MMM d"

        let count = range == .day24h ? 24 : range.dayCount
        let weights: [Double] = [0.42, 0.78, 0.65, 1.15, 0.92, 0.54, 1.0, 0.88, 0.35, 0.61, 1.24, 0.73]
        var timeline: [HistoryTimelinePoint] = []
        var totalCost = 0.0
        var totalTokens: Int64 = 0

        for idx in 0..<count {
            let offset = count - 1 - idx
            let pointDate: Date
            if range == .day24h {
                pointDate = now.addingTimeInterval(-Double(offset) * 3600)
            } else {
                let start = cal.startOfDay(for: now)
                pointDate = cal.date(byAdding: .day, value: -offset, to: start) ?? now
            }
            let w = weights[idx % weights.count]
            let scale = range == .day24h ? 18.0 : (range == .days30 ? 310.0 : 410.0)
            let cost = (w * scale * 100).rounded() / 100
            let tokens = Int64(w * (range == .day24h ? 22_000_000.0 : 620_000_000.0))
            totalCost += cost
            totalTokens += tokens
            let id = range == .day24h ? "\(idx)" : dayFmt.string(from: pointDate)
            let label = range == .day24h ? shortFmt.string(from: pointDate) : shortFmt.string(from: pointDate)
            timeline.append(HistoryTimelinePoint(
                id: id,
                label: label,
                shortLabel: label,
                costUsd: cost,
                totalTokens: tokens,
                records: Int(w * 280),
                unpricedRecords: idx == count - 2 ? 12 : 0
            ))
        }

        let providers: [HistoryProviderSummary] = [
            HistoryProviderSummary(
                provider: "claude",
                displayName: "Claude",
                totalTokens: Int64(Double(totalTokens) * 0.68),
                costUsd: totalCost * 0.84,
                records: 14200,
                unpricedRecords: 0,
                unpricedTokens: 0,
                models: [
                    HistoryModelSummary(model: "claude-opus-4-6", totalTokens: Int64(Double(totalTokens) * 0.45), inputTokens: 45_000, cacheReadTokens: 1_900_000_000, cacheWriteTokens: 120_000_000, cacheWrite1hTokens: 20_000_000, outputTokens: 14_000_000, reasoningTokens: 0, costUsd: totalCost * 0.62, records: 9800, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "claude-sonnet-4-6", totalTokens: Int64(Double(totalTokens) * 0.16), inputTokens: 28_000, cacheReadTokens: 640_000_000, cacheWriteTokens: 32_000_000, cacheWrite1hTokens: 0, outputTokens: 4_100_000, reasoningTokens: 0, costUsd: totalCost * 0.14, records: 3100, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "claude-haiku-4-5", totalTokens: Int64(Double(totalTokens) * 0.03), inputTokens: 8_000, cacheReadTokens: 98_000_000, cacheWriteTokens: 4_000_000, cacheWrite1hTokens: 0, outputTokens: 920_000, reasoningTokens: 0, costUsd: totalCost * 0.03, records: 640, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "claude-opus-4-5", totalTokens: Int64(Double(totalTokens) * 0.02), inputTokens: 2_000, cacheReadTokens: 70_000_000, cacheWriteTokens: 1_500_000, cacheWrite1hTokens: 0, outputTokens: 400_000, reasoningTokens: 0, costUsd: totalCost * 0.025, records: 320, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "claude-sonnet-4-5", totalTokens: Int64(Double(totalTokens) * 0.01), inputTokens: 1_000, cacheReadTokens: 35_000_000, cacheWriteTokens: 900_000, cacheWrite1hTokens: 0, outputTokens: 180_000, reasoningTokens: 0, costUsd: totalCost * 0.015, records: 180, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "claude-opus-4", totalTokens: Int64(Double(totalTokens) * 0.006), inputTokens: 500, cacheReadTokens: 18_000_000, cacheWriteTokens: 350_000, cacheWrite1hTokens: 0, outputTokens: 90_000, reasoningTokens: 0, costUsd: totalCost * 0.007, records: 100, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "claude-sonnet-4", totalTokens: Int64(Double(totalTokens) * 0.004), inputTokens: 400, cacheReadTokens: 12_000_000, cacheWriteTokens: 200_000, cacheWrite1hTokens: 0, outputTokens: 40_000, reasoningTokens: 0, costUsd: totalCost * 0.003, records: 60, unpricedRecords: 0, unpricedTokens: 0),
                ]
            ),
            HistoryProviderSummary(
                provider: "antigravity",
                displayName: "Antigravity",
                totalTokens: Int64(Double(totalTokens) * 0.14),
                costUsd: totalCost * 0.11,
                records: 1120,
                unpricedRecords: 12,
                unpricedTokens: 185_000,
                models: [
                    HistoryModelSummary(model: "gemini-3.1-pro", totalTokens: Int64(Double(totalTokens) * 0.09), inputTokens: 12_000_000, cacheReadTokens: 340_000_000, cacheWriteTokens: 0, cacheWrite1hTokens: 0, outputTokens: 2_800_000, reasoningTokens: 0, costUsd: totalCost * 0.08, records: 780, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "gemini-3-flash-preview", totalTokens: Int64(Double(totalTokens) * 0.05), inputTokens: 5_000_000, cacheReadTokens: 180_000_000, cacheWriteTokens: 0, cacheWrite1hTokens: 0, outputTokens: 1_100_000, reasoningTokens: 0, costUsd: totalCost * 0.03, records: 328, unpricedRecords: 0, unpricedTokens: 0),
                    HistoryModelSummary(model: "gemini-4-preview", totalTokens: 185_000, inputTokens: 35_000, cacheReadTokens: 140_000, cacheWriteTokens: 0, cacheWrite1hTokens: 0, outputTokens: 10_000, reasoningTokens: 0, costUsd: 0, records: 12, unpricedRecords: 12, unpricedTokens: 185_000),
                ]
            ),
            HistoryProviderSummary(
                provider: "opencode",
                displayName: "OpenCode",
                totalTokens: Int64(Double(totalTokens) * 0.13),
                costUsd: totalCost * 0.035,
                records: 2800,
                unpricedRecords: 0,
                unpricedTokens: 0,
                models: [
                    HistoryModelSummary(model: "deepseek-v3.2", totalTokens: Int64(Double(totalTokens) * 0.13), inputTokens: 19_000_000, cacheReadTokens: 480_000_000, cacheWriteTokens: 0, cacheWrite1hTokens: 0, outputTokens: 4_800_000, reasoningTokens: 0, costUsd: totalCost * 0.035, records: 2800, unpricedRecords: 0, unpricedTokens: 0),
                ]
            ),
            HistoryProviderSummary(
                provider: "codex",
                displayName: "Codex",
                totalTokens: Int64(Double(totalTokens) * 0.05),
                costUsd: totalCost * 0.015,
                records: 620,
                unpricedRecords: 0,
                unpricedTokens: 0,
                models: [
                    HistoryModelSummary(model: "gpt-5.3-codex", totalTokens: Int64(Double(totalTokens) * 0.05), inputTokens: 3_100_000, cacheReadTokens: 12_000_000, cacheWriteTokens: 0, cacheWrite1hTokens: 0, outputTokens: 92_000, reasoningTokens: 12_000, costUsd: totalCost * 0.015, records: 620, unpricedRecords: 0, unpricedTokens: 0),
                ]
            ),
        ]

        let sinceDay = timeline.first?.id ?? dayFmt.string(from: now)
        let untilDay = timeline.last?.id ?? dayFmt.string(from: now)

        return HistorySummary(
            range: range,
            generatedAt: now,
            asOf: now,
            timeZone: TimeZone.current.identifier,
            sinceDay: range == .day24h ? dayFmt.string(from: now.addingTimeInterval(-86_400)) : sinceDay,
            untilDay: range == .day24h ? dayFmt.string(from: now) : untilDay,
            sinceTime: range == .day24h ? now.addingTimeInterval(-86_400) : nil,
            untilTime: range == .day24h ? now : nil,
            totalCostUsd: totalCost,
            totalTokens: totalTokens,
            totalRecords: 18740,
            unpricedRecords: 12,
            unpricedTokens: 185_000,
            unreadFiles: 0,
            filesRead: 42,
            filesTotal: 42,
            scanDurationMs: 180,
            pricing: HistoryPricingInfo(status: "cached", knownModels: 2400, fetchedAt: now),
            timeline: timeline,
            providers: providers,
            buckets: []
        )
    }
}

struct HistoryProgress: Equatable {
    var filesProcessed: Int
    var filesTotal: Int
    var phase: String
}

struct HistoryWindowSpec {
    let range: HistoryWindowRange
    let timeZone: TimeZone
    let asOfMs: Double
    let sinceDay: String
    let untilDay: String
    let sinceTimeMs: Double?
    let untilTimeMs: Double?
    let scanSinceMs: Double
    let retentionCutoffMs: Double

    static let slackMs: Double = 1_296_000_000 // 36 hours (matches T3 dJ = 1296e5)
    static let dayMs: Double = 86_400_000
    static let hourMs: Double = 3_600_000
    static let retentionDays: Double = 31

    static func build(
        range: HistoryWindowRange,
        asOf: Date = Date(),
        timeZone: TimeZone = .current
    ) -> HistoryWindowSpec {
        let asOfMs = asOf.timeIntervalSince1970 * 1000.0
        let dayFormatter = HistoryDayFormatter(timeZone: timeZone)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        let retentionCutoffMs = max(0, asOfMs - retentionDays * dayMs - slackMs)

        if range == .day24h {
            let untilTimeMs = asOfMs
            let sinceTimeMs = asOfMs - dayMs
            let sinceDay = dayFormatter.day(forMs: sinceTimeMs) ?? dayFormatter.day(forMs: asOfMs) ?? ""
            let untilDay = dayFormatter.day(forMs: untilTimeMs) ?? sinceDay
            let scanSinceMs = sinceTimeMs - slackMs
            return HistoryWindowSpec(
                range: range,
                timeZone: timeZone,
                asOfMs: asOfMs,
                sinceDay: sinceDay,
                untilDay: untilDay,
                sinceTimeMs: sinceTimeMs,
                untilTimeMs: untilTimeMs,
                scanSinceMs: scanSinceMs,
                retentionCutoffMs: min(retentionCutoffMs, scanSinceMs)
            )
        } else {
            let todayStart = calendar.startOfDay(for: asOf)
            let startDate = calendar.date(byAdding: .day, value: -(range.dayCount - 1), to: todayStart) ?? todayStart
            let sinceDay = dayFormatter.day(forMs: startDate.timeIntervalSince1970 * 1000.0) ?? ""
            let untilDay = dayFormatter.day(forMs: todayStart.timeIntervalSince1970 * 1000.0) ?? ""
            let scanSinceMs = startDate.timeIntervalSince1970 * 1000.0 - slackMs
            return HistoryWindowSpec(
                range: range,
                timeZone: timeZone,
                asOfMs: asOfMs,
                sinceDay: sinceDay,
                untilDay: untilDay,
                sinceTimeMs: nil,
                untilTimeMs: nil,
                scanSinceMs: scanSinceMs,
                retentionCutoffMs: min(retentionCutoffMs, scanSinceMs)
            )
        }
    }

    func dayKeys() -> [String] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let dayFmt = HistoryDayFormatter(timeZone: timeZone)
        let asOfDate = Date(timeIntervalSince1970: asOfMs / 1000.0)
        let todayStart = calendar.startOfDay(for: asOfDate)
        var out: [String] = []
        for offset in stride(from: range.dayCount - 1, through: 0, by: -1) {
            if let d = calendar.date(byAdding: .day, value: -offset, to: todayStart),
               let key = dayFmt.day(forMs: d.timeIntervalSince1970 * 1000.0) {
                out.append(key)
            }
        }
        return out
    }
}

final class HistoryDayFormatter {
    private let timeZone: TimeZone
    private let formatter: DateFormatter
    private var quarterCache: [Int64: String?] = [:]
    private static let maxAbsMs: Double = 8.64e15
    private static let quarterHourMs: Double = 900_000

    init(timeZone: TimeZone) {
        self.timeZone = timeZone
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd"
        self.formatter = f
    }

    func day(forMs ms: Double) -> String? {
        guard ms.isFinite, abs(ms) <= Self.maxAbsMs else { return nil }
        let bucket = Int64(floor(ms / Self.quarterHourMs))
        if let cached = quarterCache[bucket] {
            if let str = cached { return str }
            return formatter.string(from: Date(timeIntervalSince1970: ms / 1000.0))
        }
        let startMs = max(-Self.maxAbsMs, Double(bucket) * Self.quarterHourMs)
        let endMs = min(Self.maxAbsMs, Double(bucket + 1) * Self.quarterHourMs - 1.0)
        let s1 = formatter.string(from: Date(timeIntervalSince1970: startMs / 1000.0))
        let s2 = formatter.string(from: Date(timeIntervalSince1970: endMs / 1000.0))
        if s1 == s2 {
            quarterCache[bucket] = s1
            return s1
        }
        quarterCache[bucket] = nil as String?
        return formatter.string(from: Date(timeIntervalSince1970: ms / 1000.0))
    }
}

enum HistoryFormat {
    private static let lock = NSLock()

    private static let usdFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US")
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.currencySymbol = "$"
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f
    }()

    static func cost(_ usd: Double, unpriced: Bool = false) -> String {
        if unpriced { return "—" }
        if !usd.isFinite || usd <= 0 { return "$0.00" }
        if usd < 0.01 { return "<$0.01" }
        lock.lock()
        defer { lock.unlock() }
        return usdFormatter.string(from: NSNumber(value: usd)) ?? String(format: "$%.2f", usd)
    }

    static func tokens(_ count: Int64) -> String {
        let absCount = abs(Double(count))
        if absCount >= 1_000_000_000 {
            return String(format: "%.2fB", absCount / 1_000_000_000.0)
        } else if absCount >= 1_000_000 {
            return String(format: "%.1fM", absCount / 1_000_000.0)
        } else if absCount >= 1_000 {
            return String(format: "%.1fK", absCount / 1_000.0)
        }
        return "\(count)"
    }

    /// Parses an ISO8601 timestamp string or finite epoch ms number into epoch ms.
    static func parseTimestampMs(_ value: Any?) -> Double? {
        if let str = value as? String {
            return parseISO8601Ms(str)
        }
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    static func parseISO8601Ms(_ raw: String) -> Double? {
        if let fast = parseISO8601FastMs(raw) {
            return fast
        }
        guard let date = Format.parseISO8601(raw) else { return nil }
        return date.timeIntervalSince1970 * 1000.0
    }

    /// Lock-free, zero-allocation ASCII parser for standard RFC3339 / ISO8601 timestamps
    /// like `2026-12-25T14:39:25.125Z` or `2026-12-25T20:09:25+05:30`.
    private static func parseISO8601FastMs(_ raw: String) -> Double? {
        let bytes = Array(raw.utf8)
        let n = bytes.count
        guard n >= 20 else { return nil }

        func digit(_ idx: Int) -> Int? {
            guard idx < n else { return nil }
            let b = bytes[idx]
            guard b >= 48 && b <= 57 else { return nil }
            return Int(b - 48)
        }
        func num2(_ idx: Int) -> Int? {
            guard let a = digit(idx), let b = digit(idx + 1) else { return nil }
            return a * 10 + b
        }
        func num4(_ idx: Int) -> Int? {
            guard let a = num2(idx), let b = num2(idx + 2) else { return nil }
            return a * 100 + b
        }

        // YYYY-MM-DDTHH:MM:SS
        guard bytes[4] == 45, bytes[7] == 45,
              (bytes[10] == 84 || bytes[10] == 116 || bytes[10] == 32),
              bytes[13] == 58, bytes[16] == 58,
              let year = num4(0), let month = num2(5), let day = num2(8),
              let hour = num2(11), let minute = num2(14), let second = num2(17),
              month >= 1, month <= 12, day >= 1, day <= 31,
              hour >= 0, hour <= 23, minute >= 0, minute <= 59, second >= 0, second <= 60
        else { return nil }

        var idx = 19
        var fracMs = 0.0
        if idx < n && (bytes[idx] == 46 || bytes[idx] == 44) {
            idx += 1
            var scale = 100.0
            var anyDigit = false
            while idx < n, let d = digit(idx) {
                anyDigit = true
                if scale >= 0.0001 {
                    fracMs += Double(d) * scale
                    scale *= 0.1
                }
                idx += 1
            }
            if !anyDigit { return nil }
        }

        let offsetSec: Int
        guard idx < n else { return nil }
        let tz = bytes[idx]
        if tz == 90 || tz == 122 { // Z / z
            guard idx + 1 == n else { return nil }
            offsetSec = 0
        } else if tz == 43 || tz == 45 { // + / -
            let sign = tz == 43 ? 1 : -1
            guard let oh = num2(idx + 1) else { return nil }
            var om = 0
            if idx + 3 == n {
                om = 0
            } else if idx + 6 == n && bytes[idx + 3] == 58 {
                guard let m = num2(idx + 4) else { return nil }
                om = m
            } else if idx + 5 == n {
                guard let m = num2(idx + 3) else { return nil }
                om = m
            } else {
                return nil
            }
            guard oh <= 23, om <= 59 else { return nil }
            offsetSec = sign * (oh * 3600 + om * 60)
        } else {
            return nil
        }

        // Howard Hinnant's civil-to-days algorithm (exact Gregorian days since 1970-01-01).
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = month + (month > 2 ? -3 : 9)
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = Int64(era * 146097 + doe - 719468)
        let totalSec = days * 86_400 + Int64(hour * 3600 + minute * 60 + second - offsetSec)
        return Double(totalSec) * 1000.0 + fracMs
    }

    static func nonNegInt(_ value: Any?) -> Int64 {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return 0 }
        let d = num.doubleValue
        guard d.isFinite, d > 0 else { return 0 }
        return Int64(d.rounded(.towardZero))
    }

    static func finiteNumber(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }
}
