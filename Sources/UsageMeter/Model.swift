import Foundation

enum ProviderID: String, Codable, CaseIterable, Identifiable {
    case antigravity
    case opencode
    case claude
    case codex
    case cursor
    case kimi
    case grok

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .antigravity: return "Antigravity"
        case .opencode: return "OpenCode"
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .cursor: return "Cursor"
        case .kimi: return "Kimi"
        case .grok: return "Grok"
        }
    }

    var shortMark: String {
        switch self {
        case .antigravity: return "AG"
        case .opencode: return "OC"
        case .claude: return "CL"
        case .codex: return "CX"
        case .cursor: return "CU"
        case .kimi: return "KM"
        case .grok: return "GK"
        }
    }

    var order: Int {
        switch self {
        case .antigravity: return 0
        case .opencode: return 1
        case .claude: return 2
        case .codex: return 3
        case .cursor: return 4
        case .kimi: return 5
        case .grok: return 6
        }
    }
}

enum QuotaHealth: Int, Codable, Comparable {
    case off = 0
    case ok = 1
    case warn = 2
    case failing = 3

    static func < (lhs: QuotaHealth, rhs: QuotaHealth) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    static func forRemaining(_ remainingPercent: Double, warnBelow: Double = 25) -> QuotaHealth {
        if remainingPercent <= 0.5 { return .failing }
        if remainingPercent < warnBelow { return .warn }
        return .ok
    }
}

struct UsageWindow: Codable, Equatable, Identifiable {
    var id: String
    var label: String
    var groupName: String? = nil
    var usedPercent: Double
    var durationMins: Int? = nil
    var resetsAt: Date? = nil
    var isRingEligible: Bool = true

    var remainingPercent: Int {
        max(0, min(100, Int((100.0 - usedPercent).rounded())))
    }

    var exactRemainingPercent: Double {
        max(0.0, min(100.0, 100.0 - usedPercent))
    }

    func paceRemainingPercent(now: Date = Date()) -> Double? {
        guard let mins = durationMins, mins > 0, let resetsAt else { return nil }
        let leftMins = resetsAt.timeIntervalSince(now) / 60.0
        guard leftMins > 0, leftMins <= Double(mins) * 1.05 else { return nil }
        return min(100.0, (leftMins / Double(mins)) * 100.0)
    }

    func paceDeltaPercent(now: Date = Date()) -> Int? {
        guard let pace = paceRemainingPercent(now: now) else { return nil }
        return Int((exactRemainingPercent - pace).rounded())
    }

    /// OpenBot's bindingWindow: if both >= 100% used, pick the one that resets later; otherwise pick higher usedPercent.
    static func binding(_ a: UsageWindow, _ b: UsageWindow) -> UsageWindow {
        if a.usedPercent >= 100 && b.usedPercent >= 100 {
            let aReset = a.resetsAt?.timeIntervalSince1970 ?? .infinity
            let bReset = b.resetsAt?.timeIntervalSince1970 ?? .infinity
            return bReset >= aReset ? b : a
        }
        return b.usedPercent > a.usedPercent ? b : a
    }
}

struct AccountSnapshot: Codable, Equatable, Identifiable {
    var id: String
    var provider: ProviderID
    var label: String? = nil
    var plan: String? = nil
    var source: String
    var windows: [UsageWindow] = []
    var extraSummary: String? = nil
    var error: String? = nil
    var verifyAccount: Bool = false
    var updatedAt: Date = Date()

    var ringWindows: [UsageWindow] {
        let eligible = windows.filter(\.isRingEligible)
        let source = eligible.isEmpty ? windows : eligible
        // If grouped (e.g. Antigravity), summarize binding 5h and binding weekly across groups for the ring
        if windows.contains(where: { $0.groupName != nil }) {
            let fiveH = source.filter { ($0.durationMins ?? 0) <= 360 }
            let longer = source.filter { ($0.durationMins ?? 0) > 360 }
            var out: [UsageWindow] = []
            if let w = longer.reduce(nil, { acc, cur in acc.map { UsageWindow.binding($0, cur) } ?? cur }) { out.append(w) }
            if let s = fiveH.reduce(nil, { acc, cur in acc.map { UsageWindow.binding($0, cur) } ?? cur }) { out.append(s) }
            if !out.isEmpty { return out }
        }
        let sorted = source.sorted { ($0.durationMins ?? Int.max) > ($1.durationMins ?? Int.max) }
        return Array(sorted.prefix(2))
    }

    var bindingRemainingPercent: Int? {
        let rw = ringWindows
        let candidates = rw.isEmpty ? windows : rw
        return candidates.map(\.remainingPercent).min()
    }

    func health(warnBelow: Double = 25) -> QuotaHealth {
        if verifyAccount { return .warn }
        if error != nil && windows.isEmpty { return .failing }
        let candidates = ringWindows.isEmpty ? windows : ringWindows
        guard let minRem = candidates.map(\.exactRemainingPercent).min() else { return .off }
        return QuotaHealth.forRemaining(minRem, warnBelow: warnBelow)
    }
}

struct ProviderSectionSnapshot: Codable, Equatable, Identifiable {
    var provider: ProviderID
    var accounts: [AccountSnapshot]

    var id: String { provider.rawValue }

    var primaryAccount: AccountSnapshot? {
        accounts.min { ($0.bindingRemainingPercent ?? 101) < ($1.bindingRemainingPercent ?? 101) } ?? accounts.first
    }

    var bindingRemainingPercent: Int? {
        accounts.compactMap(\.bindingRemainingPercent).min()
    }

    func health(warnBelow: Double = 25) -> QuotaHealth {
        accounts.map { $0.health(warnBelow: warnBelow) }.max() ?? .off
    }
}

struct UsageSnapshot: Codable, Equatable {
    var sections: [ProviderSectionSnapshot] = []
    var generatedAt: Date = Date()

    var allAccounts: [AccountSnapshot] { sections.flatMap(\.accounts) }
    var lowestRemainingPercent: Int? { sections.compactMap(\.bindingRemainingPercent).min() }

    func worstHealth(warnBelow: Double = 25) -> QuotaHealth {
        sections.map { $0.health(warnBelow: warnBelow) }.max() ?? .off
    }

    func issues(warnBelow: Double = 25) -> [AccountSnapshot] {
        allAccounts.filter { $0.health(warnBelow: warnBelow) >= .warn }
    }

    static func sample(now: Date = Date()) -> UsageSnapshot {
        let h: (Double) -> Date = { now.addingTimeInterval($0 * 3600) }
        let d: (Double) -> Date = { now.addingTimeInterval($0 * 86400) }

        let antigravity = ProviderSectionSnapshot(
            provider: .antigravity,
            accounts: [
                AccountSnapshot(
                    id: "sample:antigravity:main",
                    provider: .antigravity,
                    label: "personal@example.com",
                    plan: "Google AI Pro",
                    source: "~/.gemini/antigravity-acp",
                    windows: [
                        UsageWindow(
                            id: "ag-gemini-5h",
                            label: "5-hour",
                            groupName: "Gemini Models",
                            usedPercent: 12,
                            durationMins: 300,
                            resetsAt: h(3.5)
                        ),
                        UsageWindow(
                            id: "ag-gemini-weekly",
                            label: "Weekly",
                            groupName: "Gemini Models",
                            usedPercent: 26,
                            durationMins: 10080,
                            resetsAt: d(4.2)
                        ),
                        UsageWindow(
                            id: "ag-3p-5h",
                            label: "5-hour",
                            groupName: "Claude and GPT models",
                            usedPercent: 0,
                            durationMins: 300,
                            resetsAt: nil
                        ),
                        UsageWindow(
                            id: "ag-3p-weekly",
                            label: "Weekly",
                            groupName: "Claude and GPT models",
                            usedPercent: 8,
                            durationMins: 10080,
                            resetsAt: d(5.6)
                        ),
                    ],
                    updatedAt: now
                )
            ]
        )

        let opencode = ProviderSectionSnapshot(
            provider: .opencode,
            accounts: [
                AccountSnapshot(
                    id: "sample:opencode:main",
                    provider: .opencode,
                    label: "OpenCode Go",
                    plan: "Go",
                    source: "~/.local/share/opencode/opencode.db",
                    windows: [
                        UsageWindow(
                            id: "oc-rolling",
                            label: "Session",
                            usedPercent: 18,
                            durationMins: 300,
                            resetsAt: h(2.7),
                            isRingEligible: true
                        ),
                        UsageWindow(
                            id: "oc-weekly",
                            label: "Weekly",
                            usedPercent: 36,
                            durationMins: 10080,
                            resetsAt: d(3.8),
                            isRingEligible: true
                        ),
                        UsageWindow(
                            id: "oc-monthly",
                            label: "Monthly",
                            usedPercent: 29,
                            durationMins: 43200,
                            resetsAt: d(19.0),
                            isRingEligible: false
                        ),
                    ],
                    updatedAt: now
                )
            ]
        )

        let claude = ProviderSectionSnapshot(
            provider: .claude,
            accounts: [
                AccountSnapshot(
                    id: "sample:claude:personal",
                    provider: .claude,
                    label: "Personal",
                    plan: "Pro",
                    source: "~/.claude",
                    windows: [
                        UsageWindow(
                            id: "cl-p-5h",
                            label: "5-hour",
                            usedPercent: 32,
                            durationMins: 300,
                            resetsAt: h(1.9)
                        ),
                        UsageWindow(
                            id: "cl-p-weekly",
                            label: "Weekly",
                            usedPercent: 48,
                            durationMins: 10080,
                            resetsAt: d(2.5)
                        ),
                    ],
                    updatedAt: now
                ),
                AccountSnapshot(
                    id: "sample:claude:work",
                    provider: .claude,
                    label: "Work",
                    plan: "Max 20x",
                    source: "~/.claude-work",
                    windows: [
                        UsageWindow(
                            id: "cl-w-5h",
                            label: "5-hour",
                            usedPercent: 14,
                            durationMins: 300,
                            resetsAt: h(4.1)
                        ),
                        UsageWindow(
                            id: "cl-w-weekly",
                            label: "Weekly",
                            usedPercent: 22,
                            durationMins: 10080,
                            resetsAt: d(4.9)
                        ),
                    ],
                    updatedAt: now
                ),
            ]
        )

        let codex = ProviderSectionSnapshot(
            provider: .codex,
            accounts: [
                AccountSnapshot(
                    id: "sample:codex:main",
                    provider: .codex,
                    label: "Codex",
                    plan: "Pro",
                    source: "~/.codex/auth.json",
                    windows: [
                        UsageWindow(
                            id: "cx-session",
                            label: "Session",
                            usedPercent: 9,
                            durationMins: 300,
                            resetsAt: h(4.4)
                        ),
                        UsageWindow(
                            id: "cx-weekly",
                            label: "Weekly",
                            usedPercent: 42,
                            durationMins: 10080,
                            resetsAt: d(3.2)
                        ),
                    ],
                    updatedAt: now
                )
            ]
        )

        let cursor = ProviderSectionSnapshot(
            provider: .cursor,
            accounts: [
                AccountSnapshot(
                    id: "sample:cursor:main",
                    provider: .cursor,
                    label: "Cursor",
                    plan: "Pro",
                    source: "Cursor Keychain",
                    windows: [
                        UsageWindow(
                            id: "cu-total",
                            label: "Total",
                            usedPercent: 32,
                            durationMins: 43200,
                            resetsAt: d(14.5),
                            isRingEligible: true
                        ),
                        UsageWindow(
                            id: "cu-cursor",
                            label: "Cursor models",
                            usedPercent: 21,
                            durationMins: 43200,
                            resetsAt: d(14.5),
                            isRingEligible: false
                        ),
                        UsageWindow(
                            id: "cu-other",
                            label: "Other models",
                            usedPercent: 55,
                            durationMins: 43200,
                            resetsAt: d(14.5),
                            isRingEligible: true
                        ),
                    ],
                    updatedAt: now
                )
            ]
        )

        return UsageSnapshot(
            sections: [antigravity, opencode, claude, codex, cursor],
            generatedAt: now
        )
    }
}

protocol ProviderCollector {
    var id: ProviderID { get }
    func detectAccounts(config: Config) -> [(label: String?, source: String)]
    func collect(config: Config, now: Date) -> [AccountSnapshot]
}

enum Format {
    private static let lock = NSLock()

    private static let resetAtFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d, h:mm a"
        return f
    }()

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandardFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// OpenBot's formatUsageResetIn: remaining <= 0 -> nil; ceil to minutes; d h / h m / m.
    static func resetIn(until date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let remaining = date.timeIntervalSince(now)
        guard remaining > 0 else { return nil }
        let totalMinutes = Int(ceil(remaining / 60.0))
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    static func resetAt(_ date: Date?) -> String? {
        guard let date else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return resetAtFormatter.string(from: date)
    }

    /// OpenBot's planLimitWindowKind.
    static func windowLabel(durationMins: Int?) -> String {
        guard let mins = durationMins, mins > 0 else { return "Limit" }
        func within5Percent(_ value: Int, _ target: Int) -> Bool {
            abs(Double(value - target)) <= Double(target) * 0.05
        }
        if within5Percent(mins, 10080) { return "Weekly" }
        if within5Percent(mins, 43200) || within5Percent(mins, 40320) { return "Monthly" }
        if within5Percent(mins, 1440) { return "Daily" }
        if within5Percent(mins, 300) { return "5-hour" }
        if mins >= 60 && mins % 60 == 0 { return "\(mins / 60)-hour" }
        return "\(mins) min"
    }

    static func relativeAge(since date: Date, now: Date = Date()) -> String {
        let elapsed = Int(now.timeIntervalSince(date))
        if elapsed < 45 { return "just now" }
        let minutes = elapsed / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        return "\(days)d ago"
    }

    static func parseISO8601(_ string: String?) -> Date? {
        guard let raw = string?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        if let date = isoFractionalFormatter.date(from: raw) { return date }
        return isoStandardFormatter.date(from: raw)
    }
}
