import Darwin
import Foundation
import SQLite3

struct OpenCodeDBResult {
    let path: String
    let fingerprint: String
    let records: [HistoryRecord]
    let failed: Bool
}

enum OpenCodeHistoryParser {
    private static let busyTimeoutMs: Int32 = 100
    private static let dbNameRegex = try! NSRegularExpression(pattern: "^opencode(?:-[a-zA-Z0-9_-]+)?\\.db$")
    private static let providerRatePrefix: [String: String] = ["opencode-go": "opencode_go"]
    private static let freeProviders: Set<String> = ["opencode", "opencode-go"]

    private struct ForkInfo {
        let parent: String
        let lastCopiedSeq: Int64
        let created: Double
    }

    static func dataDirectories() -> [URL] {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser
        let base: URL
        if let xdg = env["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !xdg.isEmpty,
           xdg.hasPrefix("/") {
            base = URL(fileURLWithPath: xdg).appendingPathComponent("opencode")
        } else {
            base = home.appendingPathComponent(".local/share/opencode")
        }
        return [base.resolvingSymlinksInPath().standardizedFileURL]
    }

    static func databaseFiles(in dir: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var matched: [String] = []
        for name in entries {
            let range = NSRange(name.startIndex..<name.endIndex, in: name)
            guard dbNameRegex.firstMatch(in: name, range: range) != nil else { continue }
            let path = dir.appendingPathComponent(name).path
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            matched.append(name)
        }
        matched.sort { a, b in
            if a == "opencode.db" && b != "opencode.db" { return true }
            if b == "opencode.db" && a != "opencode.db" { return false }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
        return matched.map { dir.appendingPathComponent($0) }
    }

    static func fingerprint(for dbPath: String) -> String {
        func stamp(_ path: String) -> (identity: String, sizeMtime: String) {
            var st = stat()
            guard stat(path, &st) == 0 else { return ("none", "none") }
            let id = "\(st.st_dev):\(st.st_ino):\(st.st_birthtimespec.tv_sec):\(st.st_birthtimespec.tv_nsec)"
            let sm = "\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
            return (id, sm)
        }
        let main = stamp(dbPath)
        let wal = stamp(dbPath + "-wal")
        return "\(main.identity)/\(main.sizeMtime)/\(wal.sizeMtime)"
    }

    static func readDatabase(path: String, sinceMs: Double) -> OpenCodeDBResult {
        let fp = fingerprint(for: path)
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return OpenCodeDBResult(path: path, fingerprint: fp, records: [], failed: true)
        }
        defer { sqlite3_close(db) }

        sqlite3_busy_timeout(db, busyTimeoutMs)
        _ = sqlite3_exec(db, "BEGIN", nil, nil, nil)
        defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        let tables = tableNames(db: db)
        if !tables.contains("message") && !tables.contains("session_message") {
            return OpenCodeDBResult(path: path, fingerprint: fp, records: [], failed: true)
        }

        // Load fork boundaries for session_message dedupe when present.
        var forks: [String: ForkInfo] = [:]
        if tables.contains("session_v2") && tables.contains("session_message") {
            let smCols = columns(of: "session_message", db: db)
            let s2Cols = columns(of: "session_v2", db: db)
            if smCols.contains("seq") && s2Cols.contains("fork_boundary") {
                forks = loadForkBoundaries(db: db)
            }
        }

        func originalKey(sessionId: String, seq: Int64, timestampMs: Double) -> String {
            var visited = Set<String>()
            var current = sessionId
            while let info = forks[current],
                  seq <= info.lastCopiedSeq,
                  timestampMs < info.created,
                  !visited.contains(current) {
                visited.insert(current)
                current = info.parent
            }
            return "\(current):\(seq)"
        }

        var records: [HistoryRecord] = []
        var seenForkOriginals = Set<String>()
        var seenDedupeKeys = Set<String>()
        var hadError = false

        for table in ["message", "session_message"] where tables.contains(table) {
            let cols = columns(of: table, db: db)
            let hasCreated = cols.contains("time_created")
            let hasSeq = (table == "session_message") && !forks.isEmpty && cols.contains("seq")
            let createdExpr = hasCreated ? "time_created" : "NULL"
            let seqExpr = hasSeq ? "seq" : "NULL"

            var whereClauses: [String] = []
            if table == "session_message" {
                whereClauses.append("type IN ('assistant', 'compaction')")
            }
            if hasCreated {
                whereClauses.append("time_created >= ?")
            }
            whereClauses.append("""
                CASE WHEN typeof(data) = 'text' AND json_valid(data)
                  THEN json_type(data, '$.role') IS NULL OR data ->> '$.role' = 'assistant' END
                """)

            let sql = """
                SELECT rowid AS row_id, id, session_id, \(createdExpr) AS created, \(seqExpr) AS seq, json_object(
                  'tokens', data -> '$.tokens', 'cost', data -> '$.cost',
                  'model', data -> '$.model', 'modelID', data -> '$.modelID',
                  'providerID', data -> '$.providerID',
                  'time', data -> '$.time', 'id', data -> '$.id', 'sessionID', data -> '$.sessionID'
                ) AS data
                FROM \(table)
                WHERE \(whereClauses.joined(separator: " AND "))
                ORDER BY rowid
                """

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                hadError = true
                continue
            }
            defer { sqlite3_finalize(stmt) }

            if hasCreated {
                sqlite3_bind_double(stmt, 1, sinceMs)
            }

            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                if rc != SQLITE_ROW {
                    hadError = true
                    break
                }

                autoreleasepool {
                    let rowId = columnText(stmt, 1)
                    let rowSessionId = columnText(stmt, 2)
                    let rowCreated: Double? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 3)
                    let rowSeq: Int64? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 4)
                    guard let jsonText = columnTextOpt(stmt, 5),
                          let data = jsonText.data(using: .utf8),
                          let rec = parseMessageJSON(data, id: rowId, sessionId: rowSessionId, timestampMs: rowCreated)
                    else { return }

                    if let seq = rowSeq {
                        let key = originalKey(sessionId: rec.sessionId, seq: seq, timestampMs: rec.timestampMs)
                        if !seenForkOriginals.insert(key).inserted { return }
                    }
                    guard rec.timestampMs >= sinceMs else { return }
                    if let dk = rec.dedupeKey, !seenDedupeKeys.insert(dk).inserted { return }
                    records.append(rec)
                }
            }
        }

        return OpenCodeDBResult(path: path, fingerprint: fp, records: records, failed: hadError)
    }

    static func parseMessageJSON(_ data: Data, id: String = "", sessionId: String = "", timestampMs: Double? = nil) -> HistoryRecord? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let role = root["role"], !(role is NSNull), (role as? String) != "assistant" {
            return nil
        }

        let tokens = (root["tokens"] as? [String: Any]) ?? [:]
        let cache = (tokens["cache"] as? [String: Any]) ?? [:]
        let modelObj = (root["model"] as? [String: Any]) ?? [:]

        let modelId = nonEmpty(modelObj["id"] as? String)
            ?? nonEmpty(modelObj["modelID"] as? String)
            ?? nonEmpty(root["modelID"] as? String)
            ?? ""
        let providerId = nonEmpty(modelObj["providerID"] as? String)
            ?? nonEmpty(root["providerID"] as? String)
            ?? ""

        let timeObj = root["time"] as? [String: Any]
        let created = HistoryFormat.finiteNumber(timeObj?["created"]) ?? timestampMs
        guard !modelId.isEmpty, let ts = created, ts.isFinite else { return nil }

        let reasoning = HistoryFormat.nonNegInt(tokens["reasoning"])
        let input = HistoryFormat.nonNegInt(tokens["input"])
        let cacheRead = HistoryFormat.nonNegInt(cache["read"])
        let cacheWrite = HistoryFormat.nonNegInt(cache["write"])
        let output = HistoryFormat.nonNegInt(tokens["output"]) + reasoning

        if input + cacheRead + cacheWrite + output == 0 {
            return nil
        }

        let resolvedId = nonEmpty(id) ?? nonEmpty(root["id"] as? String) ?? ""
        let resolvedSession = nonEmpty(sessionId) ?? nonEmpty(root["sessionID"] as? String) ?? ""

        let ratePrefix = providerRatePrefix[providerId]
        let rateModel: String? = (ratePrefix != nil && !modelId.contains("/")) ? "\(ratePrefix!)/\(modelId)" : nil

        let isFree = freeProviders.contains(providerId) && modelId.hasSuffix("-free")
        let reportedCost: Double?
        if let c = HistoryFormat.finiteNumber(root["cost"]), (c > 0 || (isFree && c == 0)) {
            reportedCost = c
        } else {
            reportedCost = nil
        }

        return HistoryRecord(
            timestampMs: ts,
            provider: .opencode,
            model: modelId,
            rateModel: rateModel,
            sessionId: resolvedSession,
            inputTokens: input,
            cacheReadTokens: cacheRead,
            cacheWriteTokens: cacheWrite,
            cacheWrite1hTokens: 0,
            outputTokens: output,
            reasoningTokens: reasoning,
            reportedCost: reportedCost,
            speed: .standard,
            dedupeKey: resolvedId.isEmpty ? nil : "opencode:\(resolvedId)"
        )
    }

    private static func tableNames(db: OpaquePointer) -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table'", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnTextOpt(stmt, 0) { out.insert(name) }
        }
        return out
    }

    private static func columns(of table: String, db: OpaquePointer) -> Set<String> {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnTextOpt(stmt, 1) { out.insert(name) }
        }
        return out
    }

    private static func loadForkBoundaries(db: OpaquePointer) -> [String: ForkInfo] {
        let sql = """
            SELECT fork.id, fork.fork_session_id AS parent, fork.time_created AS created,
              (SELECT MAX(copied.seq) FROM session_message AS copied
               WHERE copied.session_id = fork.fork_session_id
                 AND CASE json_extract(fork.fork_boundary, '$.type')
                   WHEN 'through' THEN copied.seq <= boundary.seq
                   WHEN 'before' THEN copied.seq < boundary.seq
                 END) AS last_copied_seq
            FROM session_v2 AS fork
            JOIN session_message AS boundary
              ON boundary.session_id = fork.fork_session_id
             AND boundary.id = json_extract(fork.fork_boundary, '$.messageID')
            WHERE fork.fork_session_id IS NOT NULL AND json_valid(fork.fork_boundary)
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return [:]
        }
        defer { sqlite3_finalize(stmt) }
        var out: [String: ForkInfo] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard sqlite3_column_type(stmt, 3) != SQLITE_NULL,
                  sqlite3_column_type(stmt, 2) != SQLITE_NULL
            else { continue }
            let id = columnText(stmt, 0)
            let parent = columnText(stmt, 1)
            let created = sqlite3_column_double(stmt, 2)
            let lastSeq = sqlite3_column_int64(stmt, 3)
            if !id.isEmpty {
                out[id] = ForkInfo(parent: parent, lastCopiedSeq: lastSeq, created: created)
            }
        }
        return out
    }

    private static func columnTextOpt(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, idx)
        else { return nil }
        return String(cString: ptr)
    }

    private static func columnText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        columnTextOpt(stmt, idx) ?? ""
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }
}
