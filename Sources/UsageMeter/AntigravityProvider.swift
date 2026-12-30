import CryptoKit
import Foundation

struct AntigravityProvider: ProviderCollector {
    let id: ProviderID = .antigravity

    private static let fiveHourMins = 300
    private static let weeklyMins = 10_080
    private static let keptReadingSeconds: TimeInterval = 60
    private static let usageTimeoutSeconds: TimeInterval = 25
    private static let untouchedResetToleranceSeconds: TimeInterval = 60
    private static let earliestValidReset = Date(timeIntervalSince1970: 946_684_800) // 2000-01-01T00:00:00Z

    private static let cliStateFolder = "antigravity-cli"
    private static let legacyTokenFile = "acp_token.json"
    private static let standardTokenFile = "antigravity-oauth-token"
    private static let unifiedTokenFile = "antigravity-oauth-token-unified"
    private static let unifiedSessionFile = "antigravity-oauth-token-unified-session"

    private static let droppedEnvPrefixes = [
        "AGY_", "ANTIGRAVITY_", "GEMINI_", "GOOGLE_", "GCLOUD_", "CLOUDSDK_", "SSH_",
    ]
    private static let droppedEnvNames: Set<String> = [
        "BROWSER", "ELECTRON_RUN_AS_NODE", "WSL_DISTRO_NAME", "USERPROFILE",
        "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME", "XDG_STATE_HOME",
    ]
    private static let signInPrompts = ["Authentication required", "Please sign in"]
    private static let verificationPhrases = ["Eligibility check failed", "Verify your account"]

    private static let cacheLock = NSLock()
    private static var readingCache: [String: CachedReading] = [:]
    private static var executablesThatPrompt: Set<String> = []

    private struct CachedReading {
        let at: Date
        let windows: [UsageWindow]
        let resolvedEmail: String?
    }

    private struct Candidate {
        let appDataDir: URL
        let tokenFile: URL
        let unified: Bool
        let isLegacySynthesized: Bool
        let label: String?
        let email: String?
        let refreshToken: String?
        let mtime: Date
        let inode: UInt64
    }

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        discoverCandidates(config: config).map { candidate in
            let displayLabel = candidate.label ?? candidate.email
            return (label: displayLabel, source: candidate.appDataDir.path)
        }
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        let candidates = discoverCandidates(config: config)
        guard !candidates.isEmpty else { return [] }

        guard let executable = resolveExecutable(config: config) else {
            return []
        }

        if Self.isPromptingExecutable(executable) { return [] }

        guard let version = readVersion(executable: executable),
              compareVersions(version, [1, 5, 16]) >= 0
        else {
            return []
        }

        let hasUsageCommand = compareVersions(version, [1, 5, 22]) >= 0

        let snapshots = candidates.map { candidate in
            collectCandidate(
                candidate,
                executable: executable,
                hasUsageCommand: hasUsageCommand,
                now: now
            )
        }

        // Deduplicate snapshots whose resolved label is the same email address, keeping the first.
        var seenEmails = Set<String>()
        return snapshots.filter { snapshot in
            guard let label = snapshot.label?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  label.contains("@")
            else { return true }
            return seenEmails.insert(label).inserted
        }
    }

    // MARK: - Executable & Version

    private func resolveExecutable(config: Config) -> String? {
        let fm = FileManager.default
        if let custom = config.antigravityCli?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            let expanded = expandTilde(custom)
            if fm.isExecutableFile(atPath: expanded) { return expanded }
        }
        if let managed = OpenBotSupport.managedExecutable(provider: "antigravity", binaryName: "antigravity") {
            return managed
        }
        return Shell.which("agy") ?? Shell.which("antigravity")
    }

    private func readVersion(executable: String) -> [Int]? {
        let result = Shell.run(executable, ["--version"], timeout: 8)
        let text = result.out.isEmpty ? result.err : result.out
        guard let regex = try? NSRegularExpression(pattern: #"^\s*(\d+)\.(\d+)\.(\d+)"#, options: [.anchorsMatchLines])
        else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let r1 = Range(match.range(at: 1), in: text),
              let r2 = Range(match.range(at: 2), in: text),
              let r3 = Range(match.range(at: 3), in: text),
              let major = Int(text[r1]),
              let minor = Int(text[r2]),
              let patch = Int(text[r3])
        else { return nil }
        return [major, minor, patch]
    }

    private func compareVersions(_ a: [Int], _ b: [Int]) -> Int {
        for i in 0..<max(a.count, b.count) {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av < bv ? -1 : 1 }
        }
        return 0
    }

    // MARK: - Discovery & Deduplication

    private func discoverCandidates(config: Config) -> [Candidate] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser

        var dirs: [(url: URL, label: String?)] = [
            (home.appendingPathComponent(".gemini/antigravity-acp"), nil),
            (home.appendingPathComponent(".gemini/antigravity-cli"), nil),
        ]

        if config.discoverExtraAccounts {
            for account in OpenBotSupport.storedAccounts(for: "antigravity") {
                dirs.append((account.homeDir.appendingPathComponent("antigravity-acp"), account.label))
                dirs.append((account.homeDir.appendingPathComponent(".gemini/antigravity-acp"), account.label))
            }

            let t3Root = home.appendingPathComponent(".t3/userdata/providers/antigravity")
            if let children = try? fm.contentsOfDirectory(
                at: t3Root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for child in children {
                    guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    dirs.append((child.appendingPathComponent("antigravity-acp"), nil))
                }
            }
        }

        var seenPaths = Set<String>()
        var found: [Candidate] = []
        for entry in dirs {
            let standardized = entry.url.standardizedFileURL
            guard seenPaths.insert(standardized.path).inserted else { continue }
            if let candidate = inspectAppDataDir(standardized, label: entry.label) {
                found.append(candidate)
            }
        }

        // Deduplicate by lowercase email or refresh_token, keeping the newest mtime.
        var deduped: [Candidate] = []
        for candidate in found {
            let normEmail = candidate.email?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let hasEmail = normEmail.map { !$0.isEmpty } ?? false
            let hasRefresh = candidate.refreshToken.map { !$0.isEmpty } ?? false

            if let idx = deduped.firstIndex(where: { existing in
                let existingEmail = existing.email?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if hasEmail, let existingEmail, !existingEmail.isEmpty, existingEmail == normEmail {
                    return true
                }
                if hasRefresh, let existingRefresh = existing.refreshToken, !existingRefresh.isEmpty,
                   existingRefresh == candidate.refreshToken {
                    return true
                }
                return false
            }) {
                if candidate.mtime > deduped[idx].mtime {
                    let preservedLabel = candidate.label ?? deduped[idx].label
                    deduped[idx] = Candidate(
                        appDataDir: candidate.appDataDir,
                        tokenFile: candidate.tokenFile,
                        unified: candidate.unified,
                        isLegacySynthesized: candidate.isLegacySynthesized,
                        label: preservedLabel,
                        email: candidate.email ?? deduped[idx].email,
                        refreshToken: candidate.refreshToken ?? deduped[idx].refreshToken,
                        mtime: candidate.mtime,
                        inode: candidate.inode
                    )
                } else if deduped[idx].label == nil && candidate.label != nil {
                    let existing = deduped[idx]
                    deduped[idx] = Candidate(
                        appDataDir: existing.appDataDir,
                        tokenFile: existing.tokenFile,
                        unified: existing.unified,
                        isLegacySynthesized: existing.isLegacySynthesized,
                        label: candidate.label,
                        email: existing.email,
                        refreshToken: existing.refreshToken,
                        mtime: existing.mtime,
                        inode: existing.inode
                    )
                }
            } else {
                deduped.append(candidate)
            }
        }
        return deduped
    }

    private func inspectAppDataDir(_ dir: URL, label: String?) -> Candidate? {
        let fm = FileManager.default
        let unifiedSession = dir.appendingPathComponent(Self.unifiedSessionFile)
        let unifiedToken = dir.appendingPathComponent(Self.unifiedTokenFile)
        let standardToken = dir.appendingPathComponent(Self.standardTokenFile)
        let legacyToken = dir.appendingPathComponent(Self.legacyTokenFile)

        let tokenURL: URL
        let unified: Bool
        let isLegacy: Bool

        if isRegularFile(unifiedSession), isRegularFile(unifiedToken) {
            tokenURL = unifiedToken
            unified = true
            isLegacy = false
        } else if isRegularFile(standardToken) {
            tokenURL = standardToken
            unified = false
            isLegacy = false
        } else if isRegularFile(legacyToken), legacyAuthAllowed(in: dir) {
            tokenURL = legacyToken
            unified = false
            isLegacy = true
        } else {
            return nil
        }

        guard let attrs = try? fm.attributesOfItem(atPath: tokenURL.path) else { return nil }
        let mtime = (attrs[.modificationDate] as? Date) ?? .distantPast
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0

        let data = try? Data(contentsOf: tokenURL)
        var email: String?
        var refreshToken: String?

        if let data, let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if isLegacy {
                let raw = (obj["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let raw, !raw.isEmpty else { return nil }
                refreshToken = raw
            } else {
                let rawEmail = (obj["id_token_email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                email = (rawEmail?.isEmpty == false) ? rawEmail : nil
                if let tokenObj = obj["token"] as? [String: Any] {
                    let rawRefresh = (tokenObj["refresh_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    refreshToken = (rawRefresh?.isEmpty == false) ? rawRefresh : nil
                }
            }
        } else if isLegacy {
            return nil
        }

        return Candidate(
            appDataDir: dir,
            tokenFile: tokenURL,
            unified: unified,
            isLegacySynthesized: isLegacy,
            label: label,
            email: email,
            refreshToken: refreshToken,
            mtime: mtime,
            inode: inode
        )
    }

    private func isRegularFile(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    private func legacyAuthAllowed(in appDataDir: URL) -> Bool {
        let settingsURL = appDataDir.appendingPathComponent("settings.json")
        guard let data = try? Data(contentsOf: settingsURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let auth = obj["auth"] as? [String: Any],
              let type = auth["type"] as? String
        else { return true }
        return type == "oauth-personal"
    }

    // MARK: - Isolated Execution

    private func collectCandidate(
        _ candidate: Candidate,
        executable: String,
        hasUsageCommand: Bool,
        now: Date
    ) -> AccountSnapshot {
        let initialLabel = candidate.label ?? candidate.email
        let initialID = stableAccountID(email: candidate.email, fallbackPath: candidate.appDataDir.path)
        let source = candidate.appDataDir.path
        let mtimeMs = Int64((candidate.mtime.timeIntervalSince1970 * 1000.0).rounded())
        let cacheKey = "\(candidate.tokenFile.path):\(candidate.inode):\(mtimeMs)"

        if let cached = Self.cachedReading(for: cacheKey, now: now) {
            let effectiveEmail = candidate.email ?? cached.resolvedEmail
            let displayLabel = candidate.label ?? effectiveEmail
            let accountID = stableAccountID(email: effectiveEmail, fallbackPath: candidate.appDataDir.path)
            return AccountSnapshot(
                id: accountID,
                provider: .antigravity,
                label: displayLabel,
                source: source,
                windows: cached.windows,
                updatedAt: now
            )
        }

        let fm = FileManager.default
        let tempDir = URL(fileURLWithPath: "/tmp").appendingPathComponent("usagemeter-agy-\(UUID().uuidString)")
        let cliStateDir = tempDir.appendingPathComponent(".gemini/\(Self.cliStateFolder)")

        defer {
            try? fm.removeItem(at: tempDir)
        }

        do {
            try fm.createDirectory(
                at: cliStateDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if candidate.isLegacySynthesized {
                guard let refresh = candidate.refreshToken, !refresh.isEmpty else {
                    return AccountSnapshot(
                        id: initialID,
                        provider: .antigravity,
                        label: initialLabel,
                        source: source,
                        error: "Missing refresh token in acp_token.json.",
                        updatedAt: now
                    )
                }
                let payload: [String: Any] = [
                    "token": [
                        "access_token": "",
                        "token_type": "Bearer",
                        "refresh_token": refresh,
                        "expiry": "2000-01-01T00:00:00Z",
                    ],
                    "auth_method": "consumer",
                    "id_token_email": "",
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [])
                let target = cliStateDir.appendingPathComponent(Self.standardTokenFile)
                try data.write(to: target, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            } else {
                let linkTarget = cliStateDir.appendingPathComponent(candidate.tokenFile.lastPathComponent)
                try fm.createSymbolicLink(atPath: linkTarget.path, withDestinationPath: candidate.tokenFile.path)
            }
            if candidate.unified {
                let marker = cliStateDir.appendingPathComponent(Self.unifiedSessionFile)
                try Data().write(to: marker, options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
            }
        } catch {
            return AccountSnapshot(
                id: initialID,
                provider: .antigravity,
                label: initialLabel,
                source: source,
                error: "Failed to prepare isolated environment.",
                updatedAt: now
            )
        }

        let tempTokenURL = cliStateDir.appendingPathComponent(
            candidate.isLegacySynthesized ? Self.standardTokenFile : candidate.tokenFile.lastPathComponent
        )

        let args: [String] = hasUsageCommand
            ? ["usage", "--json"]
            : ["-p", "/usage", "--output-format", "json", "--print-timeout", "20s",
               "--log-file", tempDir.appendingPathComponent("agy-usage.log").path]

        let env = scrubbedEnvironment(home: tempDir.path)
        let requestedAt = Date()
        let result = Shell.run(
            executable,
            args,
            env: env,
            cwd: tempDir.path,
            timeout: Self.usageTimeoutSeconds,
            stopWhen: { Self.shouldStopEarly($0) }
        )

        // Read back id_token_email populated by the CLI before tempDir is deleted.
        let resolvedEmail: String? = candidate.email ?? readEmail(from: tempTokenURL)
        let effectiveEmail = candidate.email ?? resolvedEmail
        let displayLabel = candidate.label ?? effectiveEmail
        let accountID = stableAccountID(email: effectiveEmail, fallbackPath: candidate.appDataDir.path)

        if let windows = parseUsageWindows(from: result.out, requestedAt: requestedAt) {
            Self.storeCachedReading(windows: windows, resolvedEmail: resolvedEmail, for: cacheKey, at: requestedAt)
            return AccountSnapshot(
                id: accountID,
                provider: .antigravity,
                label: displayLabel,
                source: source,
                windows: windows,
                updatedAt: now
            )
        }

        if answerRanPrompt(result.out) {
            Self.markPromptingExecutable(executable)
            return AccountSnapshot(
                id: accountID,
                provider: .antigravity,
                label: displayLabel,
                source: source,
                error: "Antigravity CLI ran /usage as a prompt; skipped.",
                updatedAt: now
            )
        }

        let combined = "\(result.err)\n\(result.out)"
        if Self.containsVerificationPrompt(combined) {
            return AccountSnapshot(
                id: accountID,
                provider: .antigravity,
                label: displayLabel,
                source: source,
                error: "Google must verify this account in a browser.",
                verifyAccount: true,
                updatedAt: now
            )
        }
        if Self.containsSignInPrompt(combined) {
            return AccountSnapshot(
                id: accountID,
                provider: .antigravity,
                label: displayLabel,
                source: source,
                error: "Not signed in to Antigravity.",
                updatedAt: now
            )
        }
        if result.timedOut {
            return AccountSnapshot(
                id: accountID,
                provider: .antigravity,
                label: displayLabel,
                source: source,
                error: "Antigravity usage command timed out.",
                updatedAt: now
            )
        }
        return AccountSnapshot(
            id: accountID,
            provider: .antigravity,
            label: displayLabel,
            source: source,
            error: "Antigravity CLI gave no usage answer.",
            updatedAt: now
        )
    }

    private func scrubbedEnvironment(home: String) -> [String: String] {
        var env: [String: String] = [:]
        for (key, value) in ProcessInfo.processInfo.environment {
            let upper = key.uppercased()
            if Self.droppedEnvNames.contains(upper) { continue }
            if Self.droppedEnvPrefixes.contains(where: { upper.hasPrefix($0) }) { continue }
            env[key] = value
        }
        env["HOME"] = home
        env["AGY_CLI_FORCE_FILE_TOKEN_STORAGE"] = "1"
        env["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        env["SSH_CONNECTION"] = "127.0.0.1 0 127.0.0.1 0"
        return env
    }

    private func readEmail(from tokenURL: URL) -> String? {
        guard let data = try? Data(contentsOf: tokenURL),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let raw = (obj["id_token_email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else { return nil }
        return raw
    }

    private func stableAccountID(email: String?, fallbackPath: String) -> String {
        let key: String
        if let email = email?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            key = email
        } else {
            key = fallbackPath
        }
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "antigravity:\(hex)"
    }

    // MARK: - Output Parsing

    private struct UsageEnvelope: Decodable {
        struct Command: Decodable {
            struct Payload: Decodable {
                let groups: [Group]
            }
            let name: String
            let data: Payload
        }
        let status: String
        let command: Command
    }

    private struct Group: Decodable {
        let name: String?
        let buckets: [Bucket]?
    }

    private struct Bucket: Decodable {
        let id: String?
        let description: String?
        let window: String?
        let remaining_fraction: Double?
        let reset_time: String?
        let disabled: Bool?
    }

    private struct PromptEnvelope: Decodable {
        let num_turns: Int?
        let conversation_id: String?
    }

    private struct FamilySpec {
        let key: String
        let fallbackName: String
    }

    private func jsonCandidates(from output: String) -> [String] {
        var list: [String] = []
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { list.append(trimmed) }
        for line in output.split(whereSeparator: \.isNewline) {
            let l = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if l.hasPrefix("{") { list.append(l) }
        }
        return list
    }

    private func answerRanPrompt(_ output: String) -> Bool {
        let decoder = JSONDecoder()
        for text in jsonCandidates(from: output) {
            guard let data = text.data(using: .utf8),
                  let env = try? decoder.decode(PromptEnvelope.self, from: data)
            else { continue }
            if (env.num_turns ?? 0) > 0 { return true }
            if let cid = env.conversation_id?.trimmingCharacters(in: .whitespacesAndNewlines), !cid.isEmpty {
                return true
            }
        }
        return false
    }

    private func parseUsageWindows(from output: String, requestedAt: Date) -> [UsageWindow]? {
        let decoder = JSONDecoder()
        for text in jsonCandidates(from: output) {
            guard let data = text.data(using: .utf8),
                  let env = try? decoder.decode(UsageEnvelope.self, from: data),
                  env.status == "SUCCESS",
                  env.command.name == "usage"
            else { continue }
            return buildWindows(from: env.command.data.groups, requestedAt: requestedAt)
        }
        return nil
    }

    private func bucketFamily(id: String, entryName: String?) -> FamilySpec {
        if id.hasPrefix("gemini-argon-") { return FamilySpec(key: "gemini-argon", fallbackName: "Gemini Argon") }
        if id.hasPrefix("gemini-carbon-") { return FamilySpec(key: "gemini-carbon", fallbackName: "Gemini Carbon") }
        if id.hasPrefix("gemini-neon-") { return FamilySpec(key: "gemini-neon", fallbackName: "Gemini Neon") }
        if id.hasPrefix("gemini-helium-") { return FamilySpec(key: "gemini-helium", fallbackName: "Gemini Helium") }
        if id.hasPrefix("gemini-hydrogen-") { return FamilySpec(key: "gemini-hydrogen", fallbackName: "Gemini Hydrogen") }
        if id.hasPrefix("gemini-") {
            let trimmed = entryName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return FamilySpec(key: "gemini", fallbackName: (trimmed?.isEmpty == false) ? trimmed! : "Gemini")
        }
        if id.hasPrefix("3p-") {
            let trimmed = entryName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return FamilySpec(key: "3p", fallbackName: (trimmed?.isEmpty == false) ? trimmed! : "Claude & GPT")
        }
        let trimmed = entryName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (trimmed?.isEmpty == false) ? trimmed! : id
        return FamilySpec(key: "other:\(name)", fallbackName: name)
    }

    private func buildWindows(from entries: [Group], requestedAt: Date) -> [UsageWindow] {
        struct AccGroup {
            let key: String
            let name: String
            var fiveHour: UsageWindow?
            var weekly: UsageWindow?
        }

        var order: [String] = []
        var grouped: [String: AccGroup] = [:]

        for entry in entries {
            let entryName = entry.name?.trimmingCharacters(in: .whitespacesAndNewlines)
            for bucket in entry.buckets ?? [] {
                guard let id = bucket.id?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty,
                      bucket.disabled != true,
                      let remaining = bucket.remaining_fraction,
                      remaining.isFinite
                else { continue }

                let durationMins: Int
                let label: String
                switch bucket.window {
                case "5h":
                    durationMins = Self.fiveHourMins
                    label = "5-hour"
                case "weekly":
                    durationMins = Self.weeklyMins
                    label = "Weekly"
                default:
                    continue
                }

                let family = bucketFamily(id: id, entryName: entryName)
                let resolvedGroupName = (entryName?.isEmpty == false) ? entryName! : family.fallbackName

                let usedPercent = max(0.0, min(100.0, 100.0 - remaining * 100.0))
                var resetsAt: Date?
                if let parsed = Format.parseISO8601(bucket.reset_time), parsed >= Self.earliestValidReset {
                    let expectedUntouched = requestedAt.addingTimeInterval(Double(durationMins) * 60.0)
                    let isUntouched = remaining == 1.0
                        && bucket.description == nil
                        && abs(parsed.timeIntervalSince(expectedUntouched)) <= Self.untouchedResetToleranceSeconds
                    resetsAt = isUntouched ? nil : parsed
                }

                let win = UsageWindow(
                    id: "\(family.key)-\(durationMins == Self.fiveHourMins ? "5h" : "weekly")",
                    label: label,
                    groupName: resolvedGroupName,
                    usedPercent: usedPercent,
                    durationMins: durationMins,
                    resetsAt: resetsAt,
                    isRingEligible: true
                )

                var group = grouped[family.key] ?? {
                    order.append(family.key)
                    return AccGroup(key: family.key, name: resolvedGroupName, fiveHour: nil, weekly: nil)
                }()

                if durationMins == Self.fiveHourMins {
                    group.fiveHour = group.fiveHour.map { UsageWindow.binding($0, win) } ?? win
                } else {
                    group.weekly = group.weekly.map { UsageWindow.binding($0, win) } ?? win
                }
                grouped[family.key] = group
            }
        }

        var output: [UsageWindow] = []
        for key in order {
            guard let group = grouped[key] else { continue }
            if let five = group.fiveHour { output.append(five) }
            if let weekly = group.weekly { output.append(weekly) }
        }
        return output
    }

    // MARK: - Stop Predicates & Cache

    private static func containsSignInPrompt(_ text: String) -> Bool {
        signInPrompts.contains { text.contains($0) }
    }

    private static func containsVerificationPrompt(_ text: String) -> Bool {
        verificationPhrases.contains { text.contains($0) }
    }

    private static func shouldStopEarly(_ text: String) -> Bool {
        containsSignInPrompt(text) || containsVerificationPrompt(text)
    }

    private static func cachedReading(for key: String, now: Date) -> CachedReading? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = readingCache[key] else { return nil }
        guard now.timeIntervalSince(entry.at) < keptReadingSeconds else { return nil }
        let resetOccurred = entry.windows.contains { win in
            guard let resetsAt = win.resetsAt else { return false }
            return resetsAt <= now
        }
        return resetOccurred ? nil : entry
    }

    private static func storeCachedReading(
        windows: [UsageWindow],
        resolvedEmail: String?,
        for key: String,
        at date: Date
    ) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        readingCache[key] = CachedReading(at: date, windows: windows, resolvedEmail: resolvedEmail)
    }

    private static func isPromptingExecutable(_ path: String) -> Bool {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return executablesThatPrompt.contains(path)
    }

    private static func markPromptingExecutable(_ path: String) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        executablesThatPrompt.insert(path)
    }
}
