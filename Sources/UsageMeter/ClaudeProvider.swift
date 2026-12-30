import CryptoKit
import Foundation

struct ClaudeProvider: ProviderCollector {
    let id: ProviderID = .claude

    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let betaHeader = "oauth-2025-04-20"
    private static let keychainService = "Claude Code-credentials"
    private static let userAgent = "claude-code/2.1.0"
    private static let sessionDurationMins = 300
    private static let weeklyDurationMins = 10_080
    private static let cliTimeout: TimeInterval = 12
    private static let cacheTTL: TimeInterval = 60

    private struct CachedSnapshot {
        let snapshot: AccountSnapshot
        let cachedAt: Date
    }

    private static let cacheLock = NSLock()
    private static var cliCache: [String: CachedSnapshot] = [:]

    private struct Profile {
        let label: String?
        let dir: URL
        let isDefault: Bool
    }

    private struct OAuthCredentials {
        let accessToken: String
        let expiresAtMs: Double?
        let subscriptionType: String?
        let rateLimitTier: String?

        func isExpired(at now: Date) -> Bool {
            guard let expiresAtMs, expiresAtMs > 0 else { return false }
            return (expiresAtMs / 1000.0) <= now.timeIntervalSince1970
        }
    }

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        var results: [(label: String?, source: String)] = []
        for profile in discoverProfiles(config: config) {
            if let source = credentialSource(for: profile) {
                results.append((label: profile.label, source: source))
            }
        }
        return results
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        let profiles = discoverProfiles(config: config)
        var rawSnapshots: [AccountSnapshot] = []

        if let claudeBinary = claudeExecutable() {
            for profile in profiles {
                guard let source = credentialSource(for: profile) else { continue }
                let cacheKey = profile.dir.standardizedFileURL.path
                if let cached = cachedSnapshot(for: cacheKey, now: now) {
                    rawSnapshots.append(cached)
                    continue
                }
                if let snapshot = fetchViaCLI(executable: claudeBinary, profile: profile, source: source, now: now) {
                    if !snapshot.windows.isEmpty && snapshot.error == nil {
                        storeCachedSnapshot(snapshot, for: cacheKey, at: now)
                    }
                    rawSnapshots.append(snapshot)
                }
            }
        } else {
            var seenTokens = Set<String>()
            for profile in profiles {
                guard let source = credentialSource(for: profile) else { continue }
                let accountID = "claude:\(profile.dir.standardizedFileURL.path)"

                switch loadCredentials(for: profile, now: now) {
                case .missing:
                    continue
                case .expired:
                    rawSnapshots.append(
                        AccountSnapshot(
                            id: accountID,
                            provider: .claude,
                            label: profile.label,
                            source: source,
                            error: "Claude token expired. Open Claude Code once to refresh it",
                            updatedAt: now
                        )
                    )
                case .valid(let creds):
                    guard seenTokens.insert(creds.accessToken).inserted else { continue }
                    rawSnapshots.append(
                        fetchViaHTTP(accountID: accountID, profile: profile, source: source, creds: creds, now: now)
                    )
                }
            }
        }

        return deduplicateByEmail(rawSnapshots)
    }

    // MARK: - Cache & Deduplication

    private func cachedSnapshot(for key: String, now: Date) -> AccountSnapshot? {
        Self.cacheLock.lock()
        defer { Self.cacheLock.unlock() }
        guard let entry = Self.cliCache[key] else { return nil }
        let age = now.timeIntervalSince(entry.cachedAt)
        guard age >= 0, age < Self.cacheTTL else {
            Self.cliCache.removeValue(forKey: key)
            return nil
        }
        if entry.snapshot.windows.contains(where: { ($0.resetsAt ?? .distantFuture) <= now }) {
            Self.cliCache.removeValue(forKey: key)
            return nil
        }
        return entry.snapshot
    }

    private func storeCachedSnapshot(_ snapshot: AccountSnapshot, for key: String, at now: Date) {
        Self.cacheLock.lock()
        Self.cliCache[key] = CachedSnapshot(snapshot: snapshot, cachedAt: now)
        Self.cacheLock.unlock()
    }

    private func deduplicateByEmail(_ snapshots: [AccountSnapshot]) -> [AccountSnapshot] {
        var result: [AccountSnapshot] = []
        var emailIndex: [String: Int] = [:]

        for snapshot in snapshots {
            if let email = snapshot.label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               email.contains("@") {
                if let existingIdx = emailIndex[email] {
                    if result[existingIdx].windows.isEmpty && !snapshot.windows.isEmpty {
                        result[existingIdx] = snapshot
                    }
                    continue
                }
                emailIndex[email] = result.count
            }
            result.append(snapshot)
        }
        return result
    }

    // MARK: - CLI Stream-JSON Collection

    private func claudeExecutable() -> String? {
        OpenBotSupport.managedExecutable(provider: "claude") ?? Shell.which("claude")
    }

    private func fetchViaCLI(executable: String, profile: Profile, source: String, now: Date) -> AccountSnapshot? {
        let accountID = "claude:\(profile.dir.standardizedFileURL.path)"
        var env: [String: String] = ["DISABLE_AUTOUPDATER": "1"]
        if !profile.isDefault {
            env["CLAUDE_CONFIG_DIR"] = profile.dir.path
        }

        guard let rpc = JSONRPCProcess(
            executable: executable,
            arguments: ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"],
            env: env,
            removeEnv: ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        ) else {
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                source: source,
                error: "Could not start `claude` CLI",
                updatedAt: now
            )
        }
        defer { rpc.close() }

        guard rpc.send([
            "type": "control_request",
            "request_id": "init_1",
            "request": ["subtype": "initialize"],
        ]),
        rpc.send([
            "type": "control_request",
            "request_id": "usage_1",
            "request": ["subtype": "get_usage", "skip_behaviors": true],
        ]) else {
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                source: source,
                error: "Could not send usage request to `claude` CLI",
                updatedAt: now
            )
        }

        let deadline = Date().addingTimeInterval(Self.cliTimeout)
        var email: String?
        var subscriptionType: String?
        var gotInit = false
        var usageResp: [String: Any]?
        var usageError: String?

        while let line = rpc.nextLine(deadline: deadline) {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (json["type"] as? String) == "control_response",
                  let response = json["response"] as? [String: Any],
                  let requestID = response["request_id"] as? String else {
                continue
            }

            if requestID == "init_1" {
                gotInit = true
                if let inner = response["response"] as? [String: Any],
                   let account = inner["account"] as? [String: Any] {
                    if (account["tokenSource"] as? String) == "none" {
                        return nil
                    }
                    if let rawEmail = (account["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawEmail.isEmpty {
                        email = rawEmail
                    }
                    if let rawSub = (account["subscriptionType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawSub.isEmpty {
                        subscriptionType = rawSub
                    }
                }
            } else if requestID == "usage_1" {
                if (response["subtype"] as? String) == "error" {
                    usageError = (response["error"] as? String) ?? "Claude usage request failed"
                    break
                }
                usageResp = response["response"] as? [String: Any]
            }

            if gotInit && usageResp != nil {
                break
            }
        }

        let label = email ?? profile.label

        if let usageError {
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: label,
                plan: planName(raw: subscriptionType),
                source: source,
                error: usageError,
                updatedAt: now
            )
        }

        guard let usageResp else {
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: label,
                plan: planName(raw: subscriptionType),
                source: source,
                error: "Timed out reading Claude usage",
                updatedAt: now
            )
        }

        guard (usageResp["rate_limits_available"] as? Bool) == true,
              let rateLimits = usageResp["rate_limits"] as? [String: Any] else {
            return nil
        }

        let mapped = mapRateLimits(rateLimits, outerResponse: usageResp)
        guard !mapped.windows.isEmpty || mapped.extraSummary != nil else {
            return nil
        }

        let plan = planName(raw: subscriptionType ?? (usageResp["subscription_type"] as? String))
        return AccountSnapshot(
            id: accountID,
            provider: .claude,
            label: label,
            plan: plan,
            source: source,
            windows: mapped.windows,
            extraSummary: mapped.extraSummary,
            updatedAt: now
        )
    }

    // MARK: - Profile Discovery

    static func discoveredConfigDirs(config: Config) -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var dirs: [URL] = []
        var seenPaths = Set<String>()

        func appendDir(_ dir: URL) {
            let standardized = dir.standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { return }
            dirs.append(dir)
        }

        let envDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let envDir, !envDir.isEmpty {
            appendDir(URL(fileURLWithPath: expandTilde(envDir)))
        } else {
            appendDir(home.appendingPathComponent(".claude"))
        }

        if config.discoverExtraAccounts {
            if let entries = try? fm.contentsOfDirectory(
                at: home,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsSubdirectoryDescendants]
            ) {
                let extra = entries.compactMap { url -> (String, URL)? in
                    let name = url.lastPathComponent
                    guard name.hasPrefix(".claude-"), name.count > ".claude-".count else { return nil }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
                    let suffix = String(name.dropFirst(".claude-".count))
                    return (formatDirLabel(suffix), url)
                }
                .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }

                for (_, url) in extra {
                    appendDir(url)
                }
            }

            for stored in OpenBotSupport.storedAccounts(for: "claude") {
                appendDir(stored.homeDir)
            }
        }

        for raw in config.claudeConfigDirs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            appendDir(URL(fileURLWithPath: expandTilde(trimmed)))
        }

        return dirs
    }

    private static func formatDirLabel(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        if raw == raw.lowercased() {
            return String(first).uppercased() + raw.dropFirst()
        }
        return raw
    }

    private func discoverProfiles(config: Config) -> [Profile] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var profiles: [Profile] = []
        var seenPaths = Set<String>()

        func appendProfile(label: String?, dir: URL, isDefault: Bool) {
            let standardized = dir.standardizedFileURL.path
            guard seenPaths.insert(standardized).inserted else { return }
            profiles.append(Profile(label: label, dir: dir, isDefault: isDefault))
        }

        let envDir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let envDir, !envDir.isEmpty {
            let url = URL(fileURLWithPath: expandTilde(envDir))
            let isDefaultPath = url.standardizedFileURL.path == home.appendingPathComponent(".claude").standardizedFileURL.path
            appendProfile(label: nil, dir: url, isDefault: isDefaultPath)
        } else {
            appendProfile(label: nil, dir: home.appendingPathComponent(".claude"), isDefault: true)
        }

        if config.discoverExtraAccounts {
            if let entries = try? fm.contentsOfDirectory(
                at: home,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsSubdirectoryDescendants]
            ) {
                let extra = entries.compactMap { url -> (String, URL)? in
                    let name = url.lastPathComponent
                    guard name.hasPrefix(".claude-"), name.count > ".claude-".count else { return nil }
                    guard isDirectory(url) else { return nil }
                    let suffix = String(name.dropFirst(".claude-".count))
                    return (formatLabel(suffix), url)
                }
                .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }

                for (label, url) in extra {
                    appendProfile(label: label, dir: url, isDefault: false)
                }
            }

            for stored in OpenBotSupport.storedAccounts(for: "claude") {
                appendProfile(label: stored.label ?? "OpenBot", dir: stored.homeDir, isDefault: false)
            }
        }

        for raw in config.claudeConfigDirs {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let url = URL(fileURLWithPath: expandTilde(trimmed))
            let base = url.lastPathComponent
            let label: String
            if base.hasPrefix(".claude-"), base.count > ".claude-".count {
                label = formatLabel(String(base.dropFirst(".claude-".count)))
            } else {
                label = base
            }
            appendProfile(label: label, dir: url, isDefault: false)
        }

        return profiles
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func formatLabel(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        if raw == raw.lowercased() {
            return String(first).uppercased() + raw.dropFirst()
        }
        return raw
    }

    // MARK: - Credentials & Keychain

    private enum LoadResult {
        case missing
        case expired
        case valid(OAuthCredentials)
    }

    private func credentialsFileURL(for profile: Profile) -> URL {
        profile.dir.appendingPathComponent(".credentials.json")
    }

    private func scopedServiceName(for dirPath: String) -> String {
        let digest = SHA256.hash(data: Data(dirPath.utf8))
        let hex = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(Self.keychainService)-\(hex)"
    }

    private func keychainCandidates(for profile: Profile) -> [String] {
        var out: [String] = []
        if profile.isDefault {
            out.append(Self.keychainService)
            return out
        }

        let raw = profile.dir.path
        var spellings: [String] = [raw]
        let trimmed = raw.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        if !trimmed.isEmpty {
            spellings.append(trimmed)
        }
        let resolved = profile.dir.resolvingSymlinksInPath().path
        if !resolved.isEmpty {
            spellings.append(resolved)
        }

        for path in spellings {
            let service = scopedServiceName(for: path)
            if !out.contains(service) {
                out.append(service)
            }
        }
        return out
    }

    private func credentialSource(for profile: Profile) -> String? {
        var parts: [String] = []
        let fileURL = credentialsFileURL(for: profile)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            parts.append(abbreviatedPath(fileURL.path))
        }
        if let service = keychainCandidates(for: profile).first(where: { Keychain.exists(service: $0) }) {
            parts.append("Keychain \"\(service)\"")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " + ")
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func parseCredentials(_ data: Data) -> OAuthCredentials? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let rawToken = oauth["accessToken"] as? String else {
            return nil
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        let expiresAtMs = numberValue(oauth["expiresAt"])
        return OAuthCredentials(
            accessToken: token,
            expiresAtMs: expiresAtMs,
            subscriptionType: oauth["subscriptionType"] as? String,
            rateLimitTier: oauth["rateLimitTier"] as? String
        )
    }

    private func loadCredentials(for profile: Profile, now: Date) -> LoadResult {
        let fileURL = credentialsFileURL(for: profile)
        let fileCreds: OAuthCredentials? = (try? Data(contentsOf: fileURL)).flatMap { parseCredentials($0) }

        if let fileCreds, !fileCreds.isExpired(at: now) {
            return .valid(fileCreds)
        }

        var keychainCreds: OAuthCredentials?
        for service in keychainCandidates(for: profile) where Keychain.exists(service: service) {
            if let raw = Keychain.read(service: service),
               let parsed = parseCredentials(Data(raw.utf8)) {
                keychainCreds = parsed
                if !parsed.isExpired(at: now) {
                    return .valid(parsed)
                }
            }
        }

        if keychainCreds != nil || fileCreds != nil {
            return .expired
        }
        return .missing
    }

    // MARK: - HTTP Fallback (only when no `claude` CLI is installed)

    private func fetchViaHTTP(
        accountID: String,
        profile: Profile,
        source: String,
        creds: OAuthCredentials,
        now: Date
    ) -> AccountSnapshot {
        let plan = planName(raw: creds.subscriptionType ?? creds.rateLimitTier)
        let headers = [
            "Authorization": "Bearer \(creds.accessToken)",
            "Accept": "application/json",
            "anthropic-beta": Self.betaHeader,
            "User-Agent": Self.userAgent,
        ]

        guard let response = HTTP.send(url: Self.usageURL, headers: headers, timeout: 10) else {
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                plan: plan,
                source: source,
                error: "Network error reaching api.anthropic.com",
                updatedAt: now
            )
        }

        switch response.status {
        case 200...299:
            break
        case 401:
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                plan: plan,
                source: source,
                error: "Claude token rejected. Open Claude Code to re-authenticate",
                updatedAt: now
            )
        case 403:
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                plan: plan,
                source: source,
                error: "Claude token lacks usage scope (user:profile). Sign in via `claude`",
                updatedAt: now
            )
        case 429:
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                plan: plan,
                source: source,
                error: "Claude usage API rate-limited; will retry next refresh",
                updatedAt: now
            )
        default:
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                plan: plan,
                source: source,
                error: "Claude usage API returned HTTP \(response.status)",
                updatedAt: now
            )
        }

        guard let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any] else {
            return AccountSnapshot(
                id: accountID,
                provider: .claude,
                label: profile.label,
                plan: plan,
                source: source,
                error: "Unexpected Claude usage response",
                updatedAt: now
            )
        }

        let mapped = mapRateLimits(json, outerResponse: json)
        return AccountSnapshot(
            id: accountID,
            provider: .claude,
            label: profile.label,
            plan: plan,
            source: source,
            windows: mapped.windows,
            extraSummary: mapped.extraSummary,
            updatedAt: now
        )
    }

    // MARK: - Window & Plan Mapping

    private func mapRateLimits(_ rateLimits: [String: Any], outerResponse: [String: Any]) -> (windows: [UsageWindow], extraSummary: String?) {
        var windows: [UsageWindow] = []
        let session = mapWindow(rateLimits["five_hour"], id: "five_hour", label: "5-hour", durationMins: Self.sessionDurationMins, isRingEligible: true)
        let weekly = mapWindow(rateLimits["seven_day"], id: "seven_day", label: "Weekly", durationMins: Self.weeklyDurationMins, isRingEligible: true)

        if let session { windows.append(session) }
        if let weekly { windows.append(weekly) }

        let hasPrimaryOrWeekly = session != nil || weekly != nil
        var scoped: [UsageWindow] = []
        if let sonnet = mapWindow(rateLimits["seven_day_sonnet"], id: "seven_day_sonnet", label: "Sonnet", durationMins: Self.weeklyDurationMins, isRingEligible: false) {
            scoped.append(sonnet)
        }
        if let opus = mapWindow(rateLimits["seven_day_opus"], id: "seven_day_opus", label: "Opus", durationMins: Self.weeklyDurationMins, isRingEligible: false) {
            scoped.append(opus)
        }

        if !hasPrimaryOrWeekly {
            for i in scoped.indices {
                scoped[i].isRingEligible = i < 2
            }
        }
        windows.append(contentsOf: scoped)

        var extraSummary: String?
        let extraObj = (rateLimits["extra_usage"] as? [String: Any]) ?? (outerResponse["extra_usage"] as? [String: Any])
        if let extra = extraObj, (extra["is_enabled"] as? Bool) == true {
            let usedCents = numberValue(extra["used_credits"]) ?? 0
            if let limitCents = numberValue(extra["monthly_limit"]) {
                extraSummary = String(format: "Extra: $%.2f / $%.2f", usedCents / 100.0, limitCents / 100.0)
            } else {
                extraSummary = String(format: "Extra: $%.2f", usedCents / 100.0)
            }
        }

        return (windows, extraSummary)
    }

    private func mapWindow(
        _ raw: Any?,
        id: String,
        label: String,
        durationMins: Int,
        isRingEligible: Bool
    ) -> UsageWindow? {
        guard let dict = raw as? [String: Any],
              let utilization = numberValue(dict["utilization"]) else {
            return nil
        }
        let resetsAt: Date?
        if let str = dict["resets_at"] as? String {
            resetsAt = Format.parseISO8601(str)
        } else if let ts = numberValue(dict["resets_at"]) {
            resetsAt = Date(timeIntervalSince1970: ts)
        } else {
            resetsAt = nil
        }
        return UsageWindow(
            id: id,
            label: label,
            usedPercent: clampPercent(utilization),
            durationMins: durationMins,
            resetsAt: resetsAt,
            isRingEligible: isRingEligible
        )
    }

    private func planName(raw original: String?) -> String? {
        guard let original else { return nil }
        let raw = original.lowercased()
        if raw.contains("max") {
            if raw.contains("20x") { return "Max 20x" }
            if raw.contains("5x") { return "Max 5x" }
            return "Max"
        } else if raw.contains("pro") {
            return "Pro"
        } else if raw.contains("team") {
            return "Team"
        } else if raw.contains("enterprise") {
            return "Enterprise"
        }
        return original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : original
    }

    private func numberValue(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private func clampPercent(_ value: Double) -> Double {
        min(100, max(0, value))
    }
}
