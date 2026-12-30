import Foundation

struct CursorProvider: ProviderCollector {
    let id: ProviderID = .cursor

    private static let defaultEndpoint = "https://api2.cursor.sh"
    private static let currentPeriodUsagePath = "/aiserver.v1.DashboardService/GetCurrentPeriodUsage"
    private static let planInfoPath = "/aiserver.v1.DashboardService/GetPlanInfo"
    private static let keychainService = "cursor-access-token"
    private static let keychainAccount = "cursor-user"

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        guard let source = tokenSource() else { return [] }
        return [(label: nil, source: source)]
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        guard let (token, source) = readAccessToken() else { return [] }

        let rawEndpoint = ProcessInfo.processInfo.environment["CURSOR_API_ENDPOINT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = ((rawEndpoint?.isEmpty == false ? rawEndpoint! : Self.defaultEndpoint))
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)

        guard let usageURL = URL(string: "\(endpoint)\(Self.currentPeriodUsagePath)"),
              let planURL = URL(string: "\(endpoint)\(Self.planInfoPath)") else {
            return []
        }

        let headers = [
            "Authorization": "Bearer \(token)",
            "Content-Type": "application/json",
        ]
        let body = Data("{}".utf8)

        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        var usageResponse: HTTPResponse?
        var planResponse: HTTPResponse?

        group.enter()
        queue.async {
            usageResponse = HTTP.send(url: usageURL, method: "POST", headers: headers, body: body, timeout: 10)
            group.leave()
        }

        group.enter()
        queue.async {
            planResponse = HTTP.send(url: planURL, method: "POST", headers: headers, body: body, timeout: 10)
            group.leave()
        }

        group.wait()

        let accountID = "cursor:default"

        guard let usageResponse else {
            return [
                AccountSnapshot(
                    id: accountID,
                    provider: .cursor,
                    source: source,
                    error: "Network error reaching api2.cursor.sh",
                    updatedAt: now
                ),
            ]
        }

        if usageResponse.status == 401 || usageResponse.status == 403 {
            return []
        }

        guard (200...299).contains(usageResponse.status) else {
            return [
                AccountSnapshot(
                    id: accountID,
                    provider: .cursor,
                    source: source,
                    error: "Cursor usage API returned HTTP \(usageResponse.status)",
                    updatedAt: now
                ),
            ]
        }

        guard let usageJSON = try? JSONSerialization.jsonObject(with: usageResponse.data) as? [String: Any] else {
            return []
        }

        var merged = false
        if let planResponse,
           (200...299).contains(planResponse.status),
           let planJSON = try? JSONSerialization.jsonObject(with: planResponse.data) as? [String: Any],
           (planJSON["isMerged"] as? Bool) == true {
            merged = true
        }

        let windows = mapWindows(usageJSON: usageJSON, merged: merged)
        guard !windows.isEmpty else { return [] }

        return [
            AccountSnapshot(
                id: accountID,
                provider: .cursor,
                source: source,
                windows: windows,
                updatedAt: now
            ),
        ]
    }

    // MARK: - Credentials

    private func authFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cursor")
            .appendingPathComponent("auth.json")
    }

    private func tokenSource() -> String? {
        if Keychain.exists(service: Self.keychainService, account: Self.keychainAccount) {
            return "Keychain \"\(Self.keychainService)\""
        }
        if FileManager.default.fileExists(atPath: authFileURL().path) {
            return "~/.cursor/auth.json"
        }
        return nil
    }

    private func readAccessToken() -> (String, String)? {
        if Keychain.exists(service: Self.keychainService, account: Self.keychainAccount),
           let raw = Keychain.read(service: Self.keychainService, account: Self.keychainAccount) {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                return (token, "Keychain \"\(Self.keychainService)\"")
            }
        }

        let fileURL = authFileURL()
        if let data = try? Data(contentsOf: fileURL),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = root["accessToken"] as? String {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                return (token, "~/.cursor/auth.json")
            }
        }

        return nil
    }

    // MARK: - Mapping

    private func mapWindows(usageJSON: [String: Any], merged: Bool) -> [UsageWindow] {
        let startMs = int64Number(usageJSON["billingCycleStart"])
        let endMs = int64Number(usageJSON["billingCycleEnd"])

        let durationMins: Int?
        if let startMs, let endMs, endMs > startMs {
            durationMins = Int(((endMs - startMs) / 60_000.0).rounded())
        } else {
            durationMins = nil
        }

        let resetsAt: Date?
        if let endMs, endMs > 0 {
            resetsAt = Date(timeIntervalSince1970: endMs / 1000.0)
        } else {
            resetsAt = nil
        }

        let planUsage = usageJSON["planUsage"] as? [String: Any] ?? [:]
        let autoPct = finiteNumber(planUsage["autoPercentUsed"]).map { clampPercent($0) }
        let apiPct = finiteNumber(planUsage["apiPercentUsed"]).map { clampPercent($0) }
        let totalPct = finiteNumber(planUsage["totalPercentUsed"]).map { clampPercent($0) }

        let split = !merged && (autoPct != nil || apiPct != nil)
        var windows: [UsageWindow] = []

        if split {
            let autoSpent = (autoPct ?? 0) >= 100
            let apiSpent = (apiPct ?? 0) >= 100
            let anySpent = autoSpent || apiSpent

            if let totalPct {
                windows.append(
                    UsageWindow(
                        id: "total",
                        label: "Total",
                        usedPercent: totalPct,
                        durationMins: durationMins,
                        resetsAt: resetsAt,
                        isRingEligible: !anySpent
                    )
                )
            }
            if let autoPct {
                windows.append(
                    UsageWindow(
                        id: "auto",
                        label: "Cursor models",
                        usedPercent: autoPct,
                        durationMins: durationMins,
                        resetsAt: resetsAt,
                        isRingEligible: anySpent ? autoSpent : (totalPct == nil)
                    )
                )
            }
            if let apiPct {
                windows.append(
                    UsageWindow(
                        id: "api",
                        label: "Other models",
                        usedPercent: apiPct,
                        durationMins: durationMins,
                        resetsAt: resetsAt,
                        isRingEligible: anySpent ? apiSpent : (totalPct == nil)
                    )
                )
            }
        } else if let totalPct {
            windows.append(
                UsageWindow(
                    id: "total",
                    label: "Total",
                    usedPercent: totalPct,
                    durationMins: durationMins,
                    resetsAt: resetsAt,
                    isRingEligible: true
                )
            )
        }

        return windows
    }

    private func finiteNumber(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private func int64Number(_ value: Any?) -> Double? {
        if let d = finiteNumber(value) { return d }
        if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
            return d
        }
        return nil
    }

    private func clampPercent(_ value: Double) -> Double {
        min(100, max(0, value))
    }
}
