import Foundation

struct GrokProvider: ProviderCollector {
    let id: ProviderID = .grok

    private static let rpcTimeout: TimeInterval = 12
    private static let weeklyDurationMins = 10_080

    private struct DiscoveredHome {
        let label: String?
        let home: URL
    }

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        guard grokExecutable() != nil else { return [] }
        return discoverHomes(config: config).map { entry in
            (label: entry.label, source: abbreviatedPath(entry.home.appendingPathComponent("auth.json").path))
        }
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        guard let executable = grokExecutable() else { return [] }
        let homes = discoverHomes(config: config)
        guard !homes.isEmpty else { return [] }

        var snapshots: [AccountSnapshot] = []
        for entry in homes {
            if let snapshot = fetchBilling(executable: executable, entry: entry, now: now) {
                snapshots.append(snapshot)
            }
        }
        return snapshots
    }

    // MARK: - Discovery

    private func grokExecutable() -> String? {
        OpenBotSupport.managedExecutable(provider: "grok") ?? Shell.which("grok")
    }

    private func discoverHomes(config: Config) -> [DiscoveredHome] {
        let fm = FileManager.default
        let userHome = fm.homeDirectoryForCurrentUser
        var homes: [DiscoveredHome] = []
        var seen = Set<String>()

        func appendHome(label: String?, home: URL) {
            let authPath = home.appendingPathComponent("auth.json").path
            guard fm.fileExists(atPath: authPath) else { return }
            let key = home.standardizedFileURL.path
            guard seen.insert(key).inserted else { return }
            homes.append(DiscoveredHome(label: label, home: home))
        }

        let envHome = ProcessInfo.processInfo.environment["GROK_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let envHome, !envHome.isEmpty {
            appendHome(label: nil, home: URL(fileURLWithPath: expandTilde(envHome)))
        } else {
            appendHome(label: nil, home: userHome.appendingPathComponent(".grok"))
        }

        if config.discoverExtraAccounts {
            for stored in OpenBotSupport.storedAccounts(for: "grok") {
                appendHome(label: stored.label ?? "OpenBot", home: stored.homeDir)
            }
        }

        return homes
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - ACP JSON-RPC Client

    private func fetchBilling(executable: String, entry: DiscoveredHome, now: Date) -> AccountSnapshot? {
        let source = abbreviatedPath(entry.home.appendingPathComponent("auth.json").path)
        let accountID = "grok:\(entry.home.standardizedFileURL.path)"
        let deadline = Date().addingTimeInterval(Self.rpcTimeout)

        guard let rpc = JSONRPCProcess(
            executable: executable,
            arguments: ["--no-auto-update", "--tools=", "--deny", "*", "--no-subagents", "--disable-web-search", "agent", "stdio"],
            env: [
                "GROK_HOME": entry.home.path,
                "GROK_OAUTH2_REFERRER": "openbot",
            ]
        ) else {
            return AccountSnapshot(
                id: accountID,
                provider: .grok,
                label: entry.label,
                source: source,
                error: "Could not start `grok` CLI",
                updatedAt: now
            )
        }
        defer { rpc.close() }

        guard rpc.send([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "protocolVersion": 1,
                "clientCapabilities": [String: Any](),
                "clientInfo": ["name": "usage-meter", "version": "0.1.0"],
            ],
        ]),
        let initResponse = rpc.waitForResponse(id: 1, deadline: deadline) else {
            return AccountSnapshot(
                id: accountID,
                provider: .grok,
                label: entry.label,
                source: source,
                error: "Grok ACP initialize timed out",
                updatedAt: now
            )
        }

        var nextID = 2
        if let initResult = initResponse["result"] as? [String: Any],
           let authMethods = initResult["authMethods"] as? [[String: Any]],
           authMethods.contains(where: { ($0["id"] as? String) == "cached_token" }) {
            let authID = nextID
            nextID += 1
            if rpc.send([
                "jsonrpc": "2.0",
                "id": authID,
                "method": "authenticate",
                "params": ["methodId": "cached_token"],
            ]) {
                _ = rpc.waitForResponse(id: authID, deadline: deadline)
            }
        }

        let infoID = nextID
        nextID += 1
        var email: String?
        if rpc.send([
            "jsonrpc": "2.0",
            "id": infoID,
            "method": "_x.ai/auth/info",
            "params": [String: Any](),
        ]),
        let infoResponse = rpc.waitForResponse(id: infoID, deadline: deadline) {
            if let result = infoResponse["result"] as? [String: Any] {
                if let teamName = (result["teamName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !teamName.isEmpty {
                    // Team-managed Grok accounts do not report personal billing quotas.
                    return nil
                }
                if let rawEmail = (result["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rawEmail.isEmpty, rawEmail.count <= 320 {
                    email = rawEmail
                }
            } else if let error = infoResponse["error"] as? [String: Any],
                      let code = (error["code"] as? NSNumber)?.intValue,
                      code != -32601 {
                let message = (error["message"] as? String) ?? "Grok auth info failed"
                return AccountSnapshot(
                    id: accountID,
                    provider: .grok,
                    label: entry.label,
                    source: source,
                    error: message,
                    updatedAt: now
                )
            }
        }

        let billingID = nextID
        guard rpc.send([
            "jsonrpc": "2.0",
            "id": billingID,
            "method": "_x.ai/billing",
            "params": [String: Any](),
        ]),
        let billingResponse = rpc.waitForResponse(id: billingID, deadline: deadline) else {
            return AccountSnapshot(
                id: accountID,
                provider: .grok,
                label: email ?? entry.label,
                source: source,
                error: "Grok billing request timed out",
                updatedAt: now
            )
        }

        if let error = billingResponse["error"] as? [String: Any],
           let message = error["message"] as? String {
            return AccountSnapshot(
                id: accountID,
                provider: .grok,
                label: email ?? entry.label,
                source: source,
                error: message,
                updatedAt: now
            )
        }

        guard let result = billingResponse["result"] as? [String: Any],
              let window = parseBillingWindow(result) else {
            return nil
        }

        return AccountSnapshot(
            id: accountID,
            provider: .grok,
            label: email ?? entry.label,
            source: source,
            windows: [window],
            updatedAt: now
        )
    }

    // MARK: - Billing Parsing

    private func parseBillingWindow(_ value: [String: Any]) -> UsageWindow? {
        guard let config = value["config"] as? [String: Any],
              let period = config["currentPeriod"] as? [String: Any],
              let usedPercent = creditUsagePercent(config) else {
            return nil
        }

        let startDate = Format.parseISO8601(period["start"] as? String)
        let endDate = Format.parseISO8601(period["end"] as? String)

        let rawDurationMins: Double?
        if let startDate, let endDate {
            rawDurationMins = endDate.timeIntervalSince(startDate) / 60.0
        } else {
            rawDurationMins = nil
        }

        let periodType = (period["type"] as? String) ?? (period["periodType"] as? String)
        let isWeekly: Bool
        if let periodType {
            isWeekly = periodType.lowercased().contains("weekly")
        } else if let rawDurationMins {
            isWeekly = abs(rawDurationMins - Double(Self.weeklyDurationMins)) <= Double(Self.weeklyDurationMins) * 0.05
        } else {
            isWeekly = false
        }

        let durationMins: Int? = rawDurationMins.map { Int($0.rounded()) } ?? (isWeekly ? Self.weeklyDurationMins : nil)
        let label: String
        if isWeekly {
            label = "Weekly"
        } else if let durationMins {
            label = Format.windowLabel(durationMins: durationMins)
        } else {
            label = "Billing period"
        }

        return UsageWindow(
            id: "billing",
            label: label,
            usedPercent: usedPercent,
            durationMins: durationMins,
            resetsAt: endDate,
            isRingEligible: true
        )
    }

    private func creditUsagePercent(_ config: [String: Any]) -> Double? {
        if let raw = config["creditUsagePercent"] {
            guard let pct = finiteNumber(raw) else { return nil }
            return clampPercent(pct)
        }

        let limitResult = centValue(config, key: "monthlyLimit")
        switch limitResult {
        case .absent:
            return 0
        case .invalid:
            return nil
        case .value(let limit):
            if limit == 0 { return 0 }
            if limit < 0 { return nil }
            switch centValue(config, key: "used") {
            case .invalid:
                return nil
            case .absent:
                return 0
            case .value(let used):
                return clampPercent((used / limit) * 100.0)
            }
        }
    }

    private enum CentResult {
        case absent
        case invalid
        case value(Double)
    }

    private func centValue(_ config: [String: Any], key: String) -> CentResult {
        guard let raw = config[key] else { return .absent }
        guard let cent = raw as? [String: Any] else { return .invalid }
        guard let valRaw = cent["val"] else { return .value(0) }
        guard let val = finiteNumber(valRaw) else { return .invalid }
        return .value(val)
    }

    private func finiteNumber(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private func clampPercent(_ value: Double) -> Double {
        min(100, max(0, value))
    }
}
