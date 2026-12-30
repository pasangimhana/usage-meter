import Foundation
import SQLite3

struct OpenCodeProvider: ProviderCollector {
    let id: ProviderID = .opencode

    private static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!
    private static let consoleURL = "https://opencode.ai/console"
    private static let busyTimeoutMs: Int32 = 100
    private static let requestTimeout: TimeInterval = 10

    private static let rollingMins = 300
    private static let weeklyMins = 10_080
    private static let monthlyMins = 43_200

    private struct GoCredential {
        let token: String
        let workspace: String?
        let source: String
    }

    func detectAccounts(config: Config) -> [(label: String?, source: String)] {
        let creds = candidateCredentials(config: config, now: Date())
        guard let first = creds.first else { return [] }
        return [(label: "OpenCode Go", source: first.source)]
    }

    func collect(config: Config, now: Date) -> [AccountSnapshot] {
        let credentials = candidateCredentials(config: config, now: now)
        guard !credentials.isEmpty else { return [] }

        let hasExplicitKey = config.opencodeApiKey
            .map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        var lastAuthError: String?
        var nonAuthError: String?
        var authRejected = false

        for credential in credentials {
            var headers: [String: String] = [
                "Accept": "application/json",
                "Authorization": "Bearer \(credential.token)",
            ]
            if let workspace = credential.workspace, !workspace.isEmpty {
                headers["x-opencode-org-id"] = workspace
            }

            guard let response = HTTP.send(
                url: Self.usageURL,
                method: "GET",
                headers: headers,
                timeout: Self.requestTimeout
            ) else {
                nonAuthError = "Unable to reach OpenCode usage endpoint."
                continue
            }

            if response.status == 401 || response.status == 403 {
                authRejected = true
                lastAuthError = "OpenCode credentials were rejected (HTTP \(response.status))."
                continue
            }

            guard (200..<300).contains(response.status) else {
                nonAuthError = "OpenCode usage returned HTTP \(response.status)."
                continue
            }

            guard let windows = parseUsageWindows(from: response.data, now: now), !windows.isEmpty else {
                return []
            }

            return [
                AccountSnapshot(
                    id: "opencode:go",
                    provider: .opencode,
                    label: "OpenCode Go",
                    plan: "Go",
                    source: credential.source,
                    windows: windows,
                    updatedAt: now
                )
            ]
        }

        if let error = nonAuthError {
            return [
                AccountSnapshot(
                    id: "opencode:go",
                    provider: .opencode,
                    label: "OpenCode Go",
                    source: credentials.first?.source ?? "OpenCode",
                    error: error,
                    updatedAt: now
                )
            ]
        }

        if authRejected && hasExplicitKey {
            return [
                AccountSnapshot(
                    id: "opencode:go",
                    provider: .opencode,
                    label: "OpenCode Go",
                    source: credentials.first?.source ?? "OpenCode",
                    error: lastAuthError ?? "OpenCode credentials were rejected.",
                    updatedAt: now
                )
            ]
        }
        return []
    }

    // MARK: - Credential Discovery

    private func dataDirectory() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let xdg = env["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            return URL(fileURLWithPath: expandTilde(xdg)).appendingPathComponent("opencode")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/opencode")
    }

    private func databasePath(dataDir: URL) -> String? {
        let env = ProcessInfo.processInfo.environment
        let dbFile = env["OPENCODE_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (dbFile?.isEmpty == false) ? dbFile! : "opencode.db"
        if target == ":memory:" { return nil }
        if target.hasPrefix("/") { return target }
        return dataDir.appendingPathComponent(target).path
    }

    private func candidateCredentials(config: Config, now: Date) -> [GoCredential] {
        var candidates: [GoCredential] = []
        let dataDir = dataDirectory()
        let nowMs = now.timeIntervalSince1970 * 1000.0

        // 1. Explicit config API key
        if let key = config.opencodeApiKey?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
            candidates.append(GoCredential(token: key, workspace: nil, source: "Config (opencodeApiKey)"))
        }

        // 2. opencode.db read-only credentials ("opencode" then "opencode-go")
        if let dbPath = databasePath(dataDir: dataDir),
           FileManager.default.fileExists(atPath: dbPath) {
            if let cred = readDatabaseCredential(path: dbPath, integration: "opencode", nowMs: nowMs) {
                candidates.append(cred)
            }
            if let cred = readDatabaseCredential(path: dbPath, integration: "opencode-go", nowMs: nowMs) {
                candidates.append(cred)
            }
        }

        // 3. Process environment OPENCODE_API_KEY
        if let envKey = ProcessInfo.processInfo.environment["OPENCODE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envKey.isEmpty {
            candidates.append(GoCredential(token: envKey, workspace: nil, source: "OPENCODE_API_KEY"))
        }

        // 4. auth.json ("opencode-go" then console-served "opencode")
        let authURL = dataDir.appendingPathComponent("auth.json")
        if let data = try? Data(contentsOf: authURL),
           let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            if let goEntry = root["opencode-go"] as? [String: Any],
               (goEntry["type"] as? String) == "api",
               let key = (goEntry["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !key.isEmpty {
                candidates.append(GoCredential(token: key, workspace: nil, source: "\(authURL.path) (opencode-go)"))
            }
            if let ocEntry = root["opencode"] as? [String: Any],
               (ocEntry["type"] as? String) == "api",
               let key = (ocEntry["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !key.isEmpty {
                let server = (ocEntry["metadata"] as? [String: Any])?["server"]
                if servedByOpenCodeConsole(server) {
                    candidates.append(GoCredential(token: key, workspace: nil, source: "\(authURL.path) (opencode)"))
                }
            }
        }

        // Deduplicate by token while preserving priority order.
        var seen = Set<String>()
        return candidates.filter { seen.insert($0.token).inserted }
    }

    private func readDatabaseCredential(path: String, integration: String, nowMs: Double) -> GoCredential? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, Self.busyTimeoutMs)

        let query = """
            SELECT value FROM credential
            WHERE integration_id = ? AND active IS NOT 0
            ORDER BY active DESC, time_created DESC, id DESC LIMIT 1
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            if let stmt { sqlite3_finalize(stmt) }
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, integration, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let rawPtr = sqlite3_column_text(stmt, 0)
        else { return nil }

        let rawJSON = String(cString: rawPtr)
        guard let data = rawJSON.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }

        let metadata = obj["metadata"] as? [String: Any]
        guard servedByOpenCodeConsole(metadata?["server"]) else { return nil }

        guard let type = obj["type"] as? String else { return nil }
        if type == "oauth" {
            guard let access = (obj["access"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !access.isEmpty,
                  let orgID = (metadata?["orgID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !orgID.isEmpty,
                  let expiresNum = numericValue(obj["expires"])
            else { return nil }

            let expiresMs = (expiresNum > 0 && expiresNum < 10_000_000_000) ? expiresNum * 1000.0 : expiresNum
            guard expiresNum == 0 || expiresMs > nowMs else { return nil }
            return GoCredential(token: access, workspace: orgID, source: "\(path) (Console OAuth)")
        } else if type == "key" {
            guard let key = (obj["key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !key.isEmpty
            else { return nil }
            return GoCredential(token: key, workspace: nil, source: "\(path) (\(integration))")
        }
        return nil
    }

    private func servedByOpenCodeConsole(_ server: Any?) -> Bool {
        guard let serverStr = server as? String else { return true }
        guard let components = URLComponents(string: serverStr),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased()
        else { return false }

        var origin = "\(scheme)://\(host)"
        if let port = components.port {
            let isDefault = (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
            if !isDefault { origin += ":\(port)" }
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        return "\(origin)\(path)" == Self.consoleURL
    }

    // MARK: - Response Parsing

    private func parseUsageWindows(from data: Data, now: Date) -> [UsageWindow]? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let usage = root["usage"] as? [String: Any]
        else { return nil }

        let rolling = parseWindow(
            usage["rolling"] as? [String: Any],
            id: "opencode-rolling",
            label: "5-hour",
            durationMins: Self.rollingMins,
            now: now
        )
        var weekly = parseWindow(
            usage["weekly"] as? [String: Any],
            id: "opencode-weekly",
            label: "Weekly",
            durationMins: Self.weeklyMins,
            now: now
        )
        var monthly = parseWindow(
            usage["monthly"] as? [String: Any],
            id: "opencode-monthly",
            label: "Monthly",
            durationMins: Self.monthlyMins,
            now: now
        )

        if rolling != nil, let w = weekly, let m = monthly {
            let binding = UsageWindow.binding(w, m)
            if binding.id == w.id {
                weekly?.isRingEligible = true
                monthly?.isRingEligible = false
            } else {
                weekly?.isRingEligible = false
                monthly?.isRingEligible = true
            }
        }

        var windows: [UsageWindow] = []
        if let r = rolling { windows.append(r) }
        if let w = weekly { windows.append(w) }
        if let m = monthly { windows.append(m) }
        return windows.isEmpty ? nil : windows
    }

    private func parseWindow(
        _ dict: [String: Any]?,
        id: String,
        label: String,
        durationMins: Int,
        now: Date
    ) -> UsageWindow? {
        guard let dict else { return nil }
        let rawPercent = numericValue(dict["percent"])
            ?? numericValue(dict["usagePercent"])
            ?? numericValue(dict["usedPercent"])
        guard let percent = rawPercent, percent.isFinite else { return nil }

        let usedPercent = max(0.0, min(100.0, percent))

        var resetsAt: Date?
        if let iso = (dict["resetsAt"] as? String)
            ?? (dict["resetAt"] as? String)
            ?? (dict["resets_at"] as? String) {
            resetsAt = Format.parseISO8601(iso)
        }
        if resetsAt == nil,
           let resetInSec = numericValue(dict["resetInSec"]) ?? numericValue(dict["resetsInSec"]),
           resetInSec > 0,
           resetInSec.isFinite {
            resetsAt = now.addingTimeInterval(resetInSec)
        }

        return UsageWindow(
            id: id,
            label: label,
            usedPercent: usedPercent,
            durationMins: durationMins,
            resetsAt: resetsAt,
            isRingEligible: true
        )
    }

    private func numericValue(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber {
            // Reject booleans encoded as NSNumber
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            return n.doubleValue
        }
        return nil
    }
}
