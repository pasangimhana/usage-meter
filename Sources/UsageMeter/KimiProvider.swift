import Foundation

struct KimiProvider: ProviderCollector {
    let id: ProviderID = .kimi

    private static let defaultBaseURL = "https://api.kimi.com/coding/v1"
    private static let rollingWindowMins = 300
    private static let weeklyWindowMins = 10_080
    private static let monthlyWindowMins = 43_200

    private static let timeUnitMinutes: [String: Double] = [
        "TIME_UNIT_MINUTE": 1,
        "TIME_UNIT_HOUR": 60,
        "TIME_UNIT_DAY": 1_440,
    ]

    private struct SavedSignIn {
        let label: String?
        let credPath: String
        let apiURL: String
        let accessToken: String
        let expiresAt: Double?
    }

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        discoverSignIns().map { (label: $0.label, source: abbreviatedPath($0.credPath)) }
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        var snapshots: [AccountSnapshot] = []
        for signIn in discoverSignIns() {
            let source = abbreviatedPath(signIn.credPath)
            let accountID = "kimi:\(signIn.credPath)"

            if let expiresAt = signIn.expiresAt, expiresAt <= now.timeIntervalSince1970 {
                snapshots.append(
                    AccountSnapshot(
                        id: accountID,
                        provider: .kimi,
                        label: signIn.label,
                        source: source,
                        error: "Kimi token expired. Re-authenticate in Kimi",
                        updatedAt: now
                    )
                )
                continue
            }

            guard let url = URL(string: "\(signIn.apiURL)/usages") else { continue }
            let headers = [
                "Authorization": "Bearer \(signIn.accessToken)",
                "Accept": "application/json",
            ]

            guard let response = HTTP.send(url: url, headers: headers, timeout: 10) else {
                snapshots.append(
                    AccountSnapshot(
                        id: accountID,
                        provider: .kimi,
                        label: signIn.label,
                        source: source,
                        error: "Network error reaching Kimi usage API",
                        updatedAt: now
                    )
                )
                continue
            }

            if response.status == 401 || response.status == 403 || response.status == 404 {
                continue
            }

            guard (200...299).contains(response.status) else {
                snapshots.append(
                    AccountSnapshot(
                        id: accountID,
                        provider: .kimi,
                        label: signIn.label,
                        source: source,
                        error: "Kimi usage API returned HTTP \(response.status)",
                        updatedAt: now
                    )
                )
                continue
            }

            guard let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any] else {
                continue
            }

            let windows = mapWindows(json)
            guard !windows.isEmpty else { continue }

            snapshots.append(
                AccountSnapshot(
                    id: accountID,
                    provider: .kimi,
                    label: signIn.label,
                    source: source,
                    windows: windows,
                    updatedAt: now
                )
            )
        }
        return snapshots
    }

    // MARK: - Discovery & Config Parsing

    private func discoverSignIns() -> [SavedSignIn] {
        let env = ProcessInfo.processInfo.environment
        let userHome = FileManager.default.homeDirectoryForCurrentUser

        let codeHome: URL = {
            if let raw = env["KIMI_CODE_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return URL(fileURLWithPath: expandTilde(raw))
            }
            return userHome.appendingPathComponent(".kimi-code")
        }()

        let shareHome: URL = {
            if let raw = env["KIMI_SHARE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return URL(fileURLWithPath: expandTilde(raw))
            }
            return userHome.appendingPathComponent(".kimi")
        }()

        let candidates: [(label: String?, home: URL)] = [
            (nil, codeHome),
            (nil, shareHome),
        ]

        var seenTokens = Set<String>()
        var results: [SavedSignIn] = []

        for candidate in candidates {
            let configURL = candidate.home.appendingPathComponent("config.toml")
            guard let configText = try? String(contentsOf: configURL, encoding: .utf8) else { continue }
            let provider = parseManagedProvider(configText)

            guard let name = credentialName(provider.key ?? "oauth/kimi-code") else { continue }
            let envBase = env["KIMI_CODE_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawBase = (envBase?.isEmpty == false ? envBase! : (provider.baseURL ?? Self.defaultBaseURL))
            guard let apiURL = validatedAPIURL(rawBase) else { continue }

            let credURL = candidate.home
                .appendingPathComponent("credentials")
                .appendingPathComponent("\(name).json")
            guard let data = try? Data(contentsOf: credURL),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawToken = root["access_token"] as? String else {
                continue
            }
            let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, seenTokens.insert(token).inserted else { continue }

            let expiresAt = numericValue(root["expires_at"])
            results.append(
                SavedSignIn(
                    label: candidate.label,
                    credPath: credURL.path,
                    apiURL: apiURL,
                    accessToken: token,
                    expiresAt: expiresAt
                )
            )
        }

        return results
    }

    private func parseManagedProvider(_ config: String) -> (baseURL: String?, key: String?) {
        enum Section { case provider, oauth }
        var section: Section?
        var baseURL: String?
        var key: String?

        let providerHeader = #"^\[\s*providers\.(?:"managed:kimi-code"|'managed:kimi-code')\s*\]\s*(?:#.*)?$"#
        let oauthHeader = #"^\[\s*providers\.(?:"managed:kimi-code"|'managed:kimi-code')\.oauth\s*\]\s*(?:#.*)?$"#
        let baseURLPattern = #"^base_url\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        let keyPattern = #"^key\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        let inlineOAuthPattern = #"^oauth\s*=\s*\{.*\bkey\s*=\s*(?:"([^"]*)"|'([^']*)')"#

        for rawLine in config.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                if matches(line, pattern: providerHeader) {
                    section = .provider
                } else if matches(line, pattern: oauthHeader) {
                    section = .oauth
                } else {
                    section = nil
                }
                continue
            }
            switch section {
            case .provider:
                if baseURL == nil { baseURL = firstCapturedGroup(in: line, pattern: baseURLPattern) }
                if key == nil { key = firstCapturedGroup(in: line, pattern: inlineOAuthPattern) }
            case .oauth:
                if key == nil { key = firstCapturedGroup(in: line, pattern: keyPattern) }
            case nil:
                break
            }
        }

        return (baseURL, key)
    }

    private func matches(_ text: String, pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    private func firstCapturedGroup(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        for idx in 1..<match.numberOfRanges {
            let range = match.range(at: idx)
            if range.location != NSNotFound, let swiftRange = Range(range, in: text) {
                return String(text[swiftRange])
            }
        }
        return nil
    }

    private func credentialName(_ key: String) -> String? {
        let name = key.hasPrefix("oauth/") ? String(key.dropFirst("oauth/".count)) : key
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.hasPrefix(".") else {
            return nil
        }
        return name
    }

    private func validatedAPIURL(_ baseURL: String) -> String? {
        guard var components = URLComponents(string: baseURL),
              components.scheme?.lowercased() == "https",
              components.host?.isEmpty == false,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            return nil
        }
        components.path = components.path.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        return components.string
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - Window Mapping

    private func mapWindows(_ json: [String: Any]) -> [UsageWindow] {
        let usages = json["usages"] as? [String: Any]

        let primary = rollingWindow(from: json["limits"] as? [[String: Any]] ?? [])
            ?? ratioWindow(from: usages?["limit_5h"] as? [String: Any], id: "limit_5h", label: "5-hour", durationMins: Self.rollingWindowMins)

        let weekly = detailWindow(from: json["usage"] as? [String: Any], id: "usage", label: "Weekly", durationMins: Self.weeklyWindowMins)
            ?? ratioWindow(from: usages?["limit_7d"] as? [String: Any], id: "limit_7d", label: "Weekly", durationMins: Self.weeklyWindowMins)

        let monthly = ratioWindow(from: usages?["limit_month_total"] as? [String: Any], id: "limit_month_total", label: "Monthly", durationMins: Self.monthlyWindowMins)

        var windows: [UsageWindow] = []
        if let primary {
            windows.append(primary)
        }

        if var w = weekly, var m = monthly {
            let binding = UsageWindow.binding(w, m)
            w.isRingEligible = (binding.id == w.id)
            m.isRingEligible = (binding.id == m.id)
            windows.append(w)
            windows.append(m)
        } else if let w = weekly {
            windows.append(w)
        } else if let m = monthly {
            windows.append(m)
        }

        return windows
    }

    private func rollingWindow(from items: [[String: Any]]) -> UsageWindow? {
        var shortest: UsageWindow?
        for item in items {
            var mins: Int?
            if let window = item["window"] as? [String: Any],
               let duration = numericValue(window["duration"]),
               let unitName = window["timeUnit"] as? String,
               let unitMins = Self.timeUnitMinutes[unitName] {
                mins = Int((duration * unitMins).rounded())
            }
            let detail = (item["detail"] as? [String: Any]) ?? item
            let label: String
            if let mins {
                label = mins == Self.rollingWindowMins ? "5-hour" : Format.windowLabel(durationMins: mins)
            } else {
                label = "5-hour"
            }
            guard let reading = detailWindow(from: detail, id: "limits:\(mins ?? Self.rollingWindowMins)", label: label, durationMins: mins) else {
                continue
            }
            if let current = shortest {
                let candidateMins = reading.durationMins ?? Int.max
                let currentMins = current.durationMins ?? Int.max
                if candidateMins < currentMins {
                    shortest = reading
                }
            } else {
                shortest = reading
            }
        }
        return shortest
    }

    private func detailWindow(from dict: [String: Any]?, id: String, label: String, durationMins: Int?) -> UsageWindow? {
        guard let dict else { return nil }
        guard let limit = numericValue(dict["limit"]), limit > 0 else { return nil }
        let used = numericValue(dict["used"])
        let remaining = numericValue(dict["remaining"])
        guard let spent = used ?? remaining.map({ limit - $0 }) else { return nil }
        let resetsAt = Format.parseISO8601(dict["resetTime"] as? String)
        return UsageWindow(
            id: id,
            label: label,
            usedPercent: clampPercent((spent / limit) * 100.0),
            durationMins: durationMins,
            resetsAt: resetsAt,
            isRingEligible: true
        )
    }

    private func ratioWindow(from dict: [String: Any]?, id: String, label: String, durationMins: Int) -> UsageWindow? {
        guard let dict, let ratio = numericValue(dict["used_ratio"]) else { return nil }
        let resetsAt = Format.parseISO8601(dict["reset_time"] as? String)
        return UsageWindow(
            id: id,
            label: label,
            usedPercent: clampPercent(ratio * 100.0),
            durationMins: durationMins,
            resetsAt: resetsAt,
            isRingEligible: true
        )
    }

    private func numericValue(_ value: Any?) -> Double? {
        if let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
            return d
        }
        return nil
    }

    private func clampPercent(_ value: Double) -> Double {
        min(100, max(0, value))
    }
}
