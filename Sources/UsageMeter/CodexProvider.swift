import Darwin
import Foundation

struct CodexProvider: ProviderCollector {
    let id: ProviderID = .codex

    private static let defaultBaseURL = "https://chatgpt.com/backend-api"
    private static let rpcTimeout: TimeInterval = 12

    private struct DiscoveredHome {
        let label: String?
        let home: URL
        let isDefault: Bool
        let mtime: Date
        let accessToken: String?
        let accountId: String?
        let email: String?
    }

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        discoverHomes(config: config).map { entry in
            let displayLabel = entry.email ?? entry.label
            return (label: displayLabel, source: abbreviatedPath(entry.home.appendingPathComponent("auth.json").path))
        }
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        var snapshots: [AccountSnapshot] = []
        for entry in discoverHomes(config: config) {
            let source = abbreviatedPath(entry.home.appendingPathComponent("auth.json").path)
            let label = entry.email ?? entry.label
            let accountID = "codex:\(entry.email?.lowercased() ?? entry.accountId ?? entry.home.standardizedFileURL.path)"

            var needsAppServer = false
            if let token = entry.accessToken, !token.isEmpty {
                if let exp = jwtExpiry(token), exp <= now {
                    needsAppServer = true
                } else {
                    switch fetchViaHTTP(accountID: accountID, label: label, source: source, token: token, accountHeader: entry.accountId, now: now) {
                    case .success(let snapshot):
                        snapshots.append(snapshot)
                        continue
                    case .unauthorized:
                        needsAppServer = true
                    case .failure(let error):
                        snapshots.append(
                            AccountSnapshot(
                                id: accountID,
                                provider: .codex,
                                label: label,
                                source: source,
                                error: error,
                                updatedAt: now
                            )
                        )
                        continue
                    }
                }
            } else {
                needsAppServer = true
            }

            if needsAppServer {
                snapshots.append(fetchViaAppServer(accountID: accountID, entry: entry, label: label, source: source, now: now))
            }
        }
        return snapshots
    }

    // MARK: - Discovery & Deduplication

    static func discoveredHomeDirs(config: Config) -> [URL] {
        let fm = FileManager.default
        let userHome = fm.homeDirectoryForCurrentUser
        var dirs: [URL] = []
        var seenDirs = Set<String>()

        func appendDir(_ dir: URL) {
            let standardized = dir.standardizedFileURL.path
            guard seenDirs.insert(standardized).inserted else { return }
            dirs.append(dir)
        }

        let envHome = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let envHome, !envHome.isEmpty {
            appendDir(URL(fileURLWithPath: expandTilde(envHome)))
        } else {
            appendDir(userHome.appendingPathComponent(".codex"))
        }

        if config.discoverExtraAccounts {
            if let entries = try? fm.contentsOfDirectory(
                at: userHome,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsSubdirectoryDescendants]
            ) {
                let extra = entries.compactMap { url -> (String, URL)? in
                    let name = url.lastPathComponent
                    guard name.hasPrefix(".codex-"),
                          !name.lowercased().hasPrefix(".codexbar"),
                          name.count > ".codex-".count else {
                        return nil
                    }
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
                    let suffix = String(name.dropFirst(".codex-".count))
                    return (suffix, url)
                }
                .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }

                for (_, url) in extra {
                    appendDir(url)
                }
            }

            for stored in OpenBotSupport.storedAccounts(for: "codex") {
                appendDir(stored.homeDir)
            }
        }

        for raw in config.codexHomes {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            appendDir(URL(fileURLWithPath: expandTilde(trimmed)))
        }

        return dirs
    }

    private func discoverHomes(config: Config) -> [DiscoveredHome] {
        let fm = FileManager.default
        let userHome = fm.homeDirectoryForCurrentUser
        var candidates: [(label: String?, dir: URL, isDefault: Bool)] = []
        var seenDirs = Set<String>()

        func appendCandidate(label: String?, dir: URL, isDefault: Bool) {
            let standardized = dir.standardizedFileURL.path
            guard seenDirs.insert(standardized).inserted else { return }
            candidates.append((label, dir, isDefault))
        }

        let envHome = ProcessInfo.processInfo.environment["CODEX_HOME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let envHome, !envHome.isEmpty {
            let url = URL(fileURLWithPath: expandTilde(envHome))
            let isDefault = url.standardizedFileURL.path == userHome.appendingPathComponent(".codex").standardizedFileURL.path
            appendCandidate(label: nil, dir: url, isDefault: isDefault)
        } else {
            appendCandidate(label: nil, dir: userHome.appendingPathComponent(".codex"), isDefault: true)
        }

        if config.discoverExtraAccounts {
            if let entries = try? fm.contentsOfDirectory(
                at: userHome,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsSubdirectoryDescendants]
            ) {
                let extra = entries.compactMap { url -> (String, URL)? in
                    let name = url.lastPathComponent
                    guard name.hasPrefix(".codex-"),
                          !name.lowercased().hasPrefix(".codexbar"),
                          name.count > ".codex-".count else {
                        return nil
                    }
                    guard isDirectory(url) else { return nil }
                    let suffix = String(name.dropFirst(".codex-".count))
                    return (formatLabel(suffix), url)
                }
                .sorted { $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }

                for (label, url) in extra {
                    appendCandidate(label: label, dir: url, isDefault: false)
                }
            }

            for stored in OpenBotSupport.storedAccounts(for: "codex") {
                appendCandidate(label: stored.label ?? "OpenBot", dir: stored.homeDir, isDefault: false)
            }
        }

        for raw in config.codexHomes {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let url = URL(fileURLWithPath: expandTilde(trimmed))
            let base = url.lastPathComponent
            let label: String
            if base.hasPrefix(".codex-"), base.count > ".codex-".count {
                label = formatLabel(String(base.dropFirst(".codex-".count)))
            } else {
                label = base
            }
            appendCandidate(label: label, dir: url, isDefault: false)
        }

        var parsed: [DiscoveredHome] = []
        for candidate in candidates {
            let authURL = candidate.dir.appendingPathComponent("auth.json")
            guard fm.fileExists(atPath: authURL.path) else { continue }
            let attrs = try? fm.attributesOfItem(atPath: authURL.path)
            let mtime = (attrs?[.modificationDate] as? Date) ?? .distantPast

            var accessToken: String?
            var accountId: String?
            var email: String?

            if let data = try? Data(contentsOf: authURL),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let tokens = root["tokens"] as? [String: Any] {
                if let rawAccess = tokens["access_token"] as? String {
                    let trimmed = rawAccess.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { accessToken = trimmed }
                }
                if let rawAccount = tokens["account_id"] as? String {
                    let trimmed = rawAccount.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { accountId = trimmed }
                }
                if let rawID = tokens["id_token"] as? String,
                   let claims = jwtClaims(rawID),
                   let rawEmail = claims["email"] as? String {
                    let trimmed = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { email = trimmed }
                }
            }

            parsed.append(
                DiscoveredHome(
                    label: candidate.label,
                    home: candidate.dir,
                    isDefault: candidate.isDefault,
                    mtime: mtime,
                    accessToken: accessToken,
                    accountId: accountId,
                    email: email
                )
            )
        }

        // Deduplicate homes sharing the same (email ?? account_id ?? access_token),
        // keeping the one with the newest auth.json mtime (or default ~/.codex on tie).
        var deduped: [String: DiscoveredHome] = [:]
        var keyOrder: [String] = []

        for entry in parsed {
            let key = entry.email?.lowercased()
                ?? entry.accountId
                ?? entry.accessToken
                ?? entry.home.standardizedFileURL.path
            if let existing = deduped[key] {
                let delta = entry.mtime.timeIntervalSince(existing.mtime)
                let replace = delta > 0.001 || (abs(delta) <= 0.001 && entry.isDefault && !existing.isDefault)
                if replace {
                    deduped[key] = entry
                }
            } else {
                deduped[key] = entry
                keyOrder.append(key)
            }
        }

        return keyOrder.compactMap { deduped[$0] }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private func formatLabel(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        if raw.count <= 2 {
            return raw
        }
        if raw == raw.lowercased() {
            return String(first).uppercased() + raw.dropFirst()
        }
        return raw
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - JWT Helpers

    private func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 {
            payload.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private func jwtExpiry(_ token: String) -> Date? {
        guard let claims = jwtClaims(token),
              let exp = numberValue(claims["exp"]) else {
            return nil
        }
        return Date(timeIntervalSince1970: exp)
    }

    // MARK: - HTTP Fetch

    private enum HTTPFetchOutcome {
        case success(AccountSnapshot)
        case unauthorized
        case failure(String)
    }

    private func fetchViaHTTP(
        accountID: String,
        label: String?,
        source: String,
        token: String,
        accountHeader: String?,
        now: Date
    ) -> HTTPFetchOutcome {
        let rawBase = ProcessInfo.processInfo.environment["CODEX_CHATGPT_BASE_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = ((rawBase?.isEmpty == false ? rawBase! : Self.defaultBaseURL))
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let urlString = base.contains("/backend-api") ? "\(base)/wham/usage" : "\(base)/api/codex/usage"
        guard let url = URL(string: urlString) else {
            return .failure("Invalid Codex usage URL")
        }

        var headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "User-Agent": "codex-cli",
        ]
        if let accountHeader, !accountHeader.isEmpty {
            headers["ChatGPT-Account-Id"] = accountHeader
        }

        guard let response = HTTP.send(url: url, headers: headers, timeout: 10) else {
            return .failure("Network error reaching chatgpt.com")
        }

        if response.status == 401 {
            return .unauthorized
        }
        guard (200...299).contains(response.status) else {
            return .failure("Codex usage API returned HTTP \(response.status)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: response.data) as? [String: Any] else {
            return .failure("Unexpected Codex usage response")
        }

        let plan = (json["plan_type"] as? String).map { planName($0) }
        var windows: [UsageWindow] = []

        if let rl = json["rate_limit"] as? [String: Any] {
            let specs: [(key: String, fallback: String)] = [
                ("primary_window", "5-hour"),
                ("secondary_window", "Weekly"),
            ]
            for spec in specs {
                if let w = rl[spec.key] as? [String: Any],
                   let used = numberValue(w["used_percent"]) {
                    let secs = numberValue(w["limit_window_seconds"])
                    let durationMins = secs.map { Int(($0 / 60.0).rounded()) }
                    let resetsAt = numberValue(w["reset_at"]).map { Date(timeIntervalSince1970: $0) }
                    let windowLabel = durationMins.map { Format.windowLabel(durationMins: $0) } ?? spec.fallback
                    windows.append(
                        UsageWindow(
                            id: spec.key,
                            label: windowLabel,
                            usedPercent: clampPercent(used),
                            durationMins: durationMins,
                            resetsAt: resetsAt,
                            isRingEligible: true
                        )
                    )
                }
            }
        }

        var extraSummary: String?
        if let credits = json["credits"] as? [String: Any] {
            if (credits["unlimited"] as? Bool) == true {
                extraSummary = "Credits: Unlimited"
            } else if (credits["has_credits"] as? Bool) == true,
                      let balance = numericOrString(credits["balance"]) {
                extraSummary = String(format: "Credits: $%.2f", balance)
            }
        }

        return .success(
            AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                plan: plan,
                source: source,
                windows: windows,
                extraSummary: extraSummary,
                updatedAt: now
            )
        )
    }

    // MARK: - app-server Fallback

    private func fetchViaAppServer(
        accountID: String,
        entry: DiscoveredHome,
        label: String?,
        source: String,
        now: Date
    ) -> AccountSnapshot {
        guard let codexExecutable = OpenBotSupport.managedExecutable(provider: "codex") ?? Shell.which("codex") else {
            return AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                source: source,
                error: "Codex token expired. Run `codex` once to refresh it",
                updatedAt: now
            )
        }

        let deadline = Date().addingTimeInterval(Self.rpcTimeout)
        guard let rpc = JSONRPCProcess(
            executable: codexExecutable,
            arguments: ["app-server"],
            env: ["CODEX_HOME": entry.home.path]
        ) else {
            return AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                source: source,
                error: "Could not start `codex app-server`",
                updatedAt: now
            )
        }
        defer { rpc.close() }

        guard rpc.send([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["clientInfo": ["name": "usage-meter", "version": "0.1.0"]],
        ]),
        rpc.waitForResponse(id: 1, deadline: deadline) != nil else {
            return AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                source: source,
                error: "Codex token expired (app-server did not initialize)",
                updatedAt: now
            )
        }

        _ = rpc.send([
            "jsonrpc": "2.0",
            "method": "initialized",
            "params": [String: Any](),
        ])

        guard rpc.send([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "account/rateLimits/read",
            "params": [String: Any](),
        ]),
        let response = rpc.waitForResponse(id: 2, deadline: deadline) else {
            return AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                source: source,
                error: "Timed out reading Codex rate limits",
                updatedAt: now
            )
        }

        if let errObj = response["error"] as? [String: Any],
           let message = errObj["message"] as? String {
            return AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                source: source,
                error: message,
                updatedAt: now
            )
        }

        guard let result = response["result"] as? [String: Any],
              let rateLimits = result["rateLimits"] as? [String: Any] else {
            return AccountSnapshot(
                id: accountID,
                provider: .codex,
                label: label,
                source: source,
                error: "Codex app-server returned no rate limits",
                updatedAt: now
            )
        }

        var windows: [UsageWindow] = []
        let specs: [(key: String, fallback: String)] = [
            ("primary", "5-hour"),
            ("secondary", "Weekly"),
        ]
        for spec in specs {
            if let w = rateLimits[spec.key] as? [String: Any],
               let used = numberValue(w["usedPercent"]) {
                let durationMins = numberValue(w["windowDurationMins"]).map { Int($0.rounded()) }
                let resetsAt = numberValue(w["resetsAt"]).map { Date(timeIntervalSince1970: $0) }
                let windowLabel = durationMins.map { Format.windowLabel(durationMins: $0) } ?? spec.fallback
                windows.append(
                    UsageWindow(
                        id: spec.key,
                        label: windowLabel,
                        usedPercent: clampPercent(used),
                        durationMins: durationMins,
                        resetsAt: resetsAt,
                        isRingEligible: true
                    )
                )
            }
        }

        let plan = (rateLimits["planType"] as? String).map { planName($0) }
        var extraSummary: String?
        if let credits = rateLimits["credits"] as? [String: Any] {
            if (credits["unlimited"] as? Bool) == true {
                extraSummary = "Credits: Unlimited"
            } else if (credits["hasCredits"] as? Bool) == true,
                      let balance = numericOrString(credits["balance"]) {
                extraSummary = String(format: "Credits: $%.2f", balance)
            }
        }

        return AccountSnapshot(
            id: accountID,
            provider: .codex,
            label: label,
            plan: plan,
            source: source,
            windows: windows,
            extraSummary: extraSummary,
            updatedAt: now
        )
    }

    // MARK: - Formatting Helpers

    private func planName(_ raw: String) -> String {
        var normalized = raw.lowercased()
        if normalized.hasPrefix("self_serve_") {
            normalized = String(normalized.dropFirst("self_serve_".count))
        }
        switch normalized {
        case "pro": return "Pro"
        case "plus": return "Plus"
        case "team": return "Team"
        case "prolite": return "Pro Lite"
        case "business_pro": return "Business Pro"
        case "business_prolite": return "Business Pro Lite"
        case "free_workspace": return "Free Workspace"
        default:
            return normalized
                .split(separator: "_")
                .map { word in
                    if word == "prolite" { return "Pro Lite" }
                    guard let first = word.first else { return "" }
                    return String(first).uppercased() + word.dropFirst()
                }
                .joined(separator: " ")
        }
    }

    private func numberValue(_ value: Any?) -> Double? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else { return nil }
        let d = num.doubleValue
        return d.isFinite ? d : nil
    }

    private func numericOrString(_ value: Any?) -> Double? {
        if let d = numberValue(value) { return d }
        if let s = value as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)), d.isFinite {
            return d
        }
        return nil
    }

    private func clampPercent(_ value: Double) -> Double {
        min(100, max(0, value))
    }
}

// MARK: - Shared Stdio JSON-RPC Child Process Helper

final class JSONRPCProcess {
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let condition = NSCondition()
    private var lines: [String] = []
    private var eof = false
    private var buffer = Data()
    private var closed = false

    init?(executable: String, arguments: [String], env: [String: String], removeEnv: [String] = []) {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        for key in removeEnv {
            environment.removeValue(forKey: key)
        }
        for (k, v) in env {
            environment[k] = v
        }
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        // Prevent SIGPIPE from killing the host app if the child exits early.
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            _ = handle.availableData
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            self.condition.lock()
            if chunk.isEmpty {
                self.eof = true
                handle.readabilityHandler = nil
            } else {
                self.buffer.append(chunk)
                while let newlineRange = self.buffer.firstRange(of: Data([0x0A])) {
                    let lineData = self.buffer.subdata(in: 0..<newlineRange.lowerBound)
                    self.buffer.removeSubrange(0..<newlineRange.upperBound)
                    if let line = String(data: lineData, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       !line.isEmpty {
                        self.lines.append(line)
                    }
                }
            }
            self.condition.broadcast()
            self.condition.unlock()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
            return nil
        }
    }

    deinit {
        close()
    }

    func send(_ object: [String: Any]) -> Bool {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return false }
        data.append(0x0A)
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: data)
            return true
        } catch {
            return false
        }
    }

    func nextLine(deadline: Date) -> String? {
        condition.lock()
        while lines.isEmpty && !eof {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                condition.unlock()
                return nil
            }
            _ = condition.wait(until: deadline)
        }
        if lines.isEmpty {
            condition.unlock()
            return nil
        }
        let line = lines.removeFirst()
        condition.unlock()
        return line
    }

    func waitForResponse(id: Int, deadline: Date) -> [String: Any]? {
        while let line = nextLine(deadline: deadline) {
            guard let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let num = json["id"] as? NSNumber,
                  CFGetTypeID(num) != CFBooleanGetTypeID(),
                  num.intValue == id else {
                continue
            }
            return json
        }
        return nil
    }

    func close() {
        condition.lock()
        if closed {
            condition.unlock()
            return
        }
        closed = true
        condition.unlock()

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? stdinPipe.fileHandleForWriting.close()

        if process.isRunning {
            let pid = process.processIdentifier
            process.terminate()
            let waitEnd = Date().addingTimeInterval(0.4)
            while process.isRunning && Date() < waitEnd {
                usleep(20_000)
            }
            if process.isRunning {
                kill(pid, SIGKILL)
                let killEnd = Date().addingTimeInterval(0.3)
                while process.isRunning && Date() < killEnd {
                    usleep(20_000)
                }
            }
        }

        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
    }
}
