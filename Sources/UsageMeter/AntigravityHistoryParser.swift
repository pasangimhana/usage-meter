import Darwin
import Foundation
import SQLite3

struct AntigravityCandidate: Codable, Equatable {
    var timestampMs: Double
    var model: String
    var sessionId: String
    var inputTokens: Int64
    var cacheReadTokens: Int64
    var cacheWriteTokens: Int64
    var outputTokens: Int64
    var reasoningTokens: Int64
    var dedupeKey: String?
    var modelId: Int
    var modelQuality: Int
    var timestampQuality: Int
    var keys: [String]
}

struct AntigravityDBData: Codable, Equatable {
    var candidates: [AntigravityCandidate]
    /// Keyed by stringified modelId for Codable dictionary support; `nil` value means poisoned conflict.
    var models: [String: String?]
}

struct AntigravityDBResult {
    let path: String
    let fingerprint: String
    let data: AntigravityDBData?
    let failed: Bool
}

enum AntigravityHistoryParser {
    private static let busyTimeoutMs: Int32 = 100

    private static let jN: Set<Int> = [1]
    private static let mN: Set<Int> = [3, 4, 9, 17, 19, 21]
    private static let nN: Set<Int> = [1, 8, 9, 24, 28]
    private static let pN: Set<Int> = [1, 8, 12]
    private static let fN: Set<Int> = [1, 2, 3, 4, 5, 7, 9, 10, 11, 12]
    private static let iN: Set<Int> = [2]
    private static let lN: Set<Int> = [4]
    private static let rN: Set<Int> = [1, 2]
    private static let zN: Set<Int> = [2]

    private static let idToModel: [Int: String] = [
        246: "gemini-2.5-pro",
        312: "gemini-2.5-flash",
        313: "gemini-2.5-flash-thinking",
        329: "gemini-2.5-flash-thinking",
        330: "gemini-2.5-flash-lite",
        281: "claude-sonnet-4",
        282: "claude-sonnet-4",
        290: "claude-opus-4",
        291: "claude-opus-4",
        333: "claude-sonnet-4-5",
        334: "claude-sonnet-4-5",
        340: "claude-haiku-4-5",
        341: "claude-haiku-4-5",
        342: "gpt-oss-120b-medium",
        1026: "claude-opus-4-6",
        1035: "claude-sonnet-4-6",
        1016: "gemini-3.1-pro",
        1036: "gemini-3.1-pro",
        1037: "gemini-3.1-pro",
        1018: "gemini-3-flash-preview",
        1084: "gemini-3-flash-preview",
        1047: "gemini-3-flash-preview",
        1020: "gemini-3.5-flash-medium",
        1021: "gemini-3.1-flash-image",
        1050: "gemini-3.1-flash-lite",
        1071: "gemini-3.6-flash-high",
        1072: "gemini-3.6-flash-medium",
        1073: "gemini-3.6-flash-low",
        1132: "gemini-3.5-flash-high",
        1133: "gemini-3.5-flash-high",
        1187: "gemini-3.5-flash-extra-low",
        1196: "gemini-3.6-flash",
        1266: "gemini-3.6-flash",
        1298: "gemini-3.7-flash-high",
        1299: "gemini-3.7-flash-medium",
        1300: "gemini-3.7-flash-low",
        1301: "gemini-3.7-flash-tiered",
        1318: "gemini-3.8-flash-high",
        1319: "gemini-3.8-flash-medium",
        1320: "gemini-3.8-flash-low",
        1322: "gemini-3.8-flash-tiered",
        1402: "claude-opus-5-5",
        1417: "gemini-4-argon",
        1418: "gemini-4-argon",
        1419: "gemini-4-argon",
        1427: "gemini-4-carbon",
        1437: "gemini-4-carbon",
        1525: "gemini-4-hydrogen",
        1526: "gemini-4-hydrogen",
        1527: "gemini-4-hydrogen",
        1532: "gemini-4-neon",
        1533: "gemini-4-neon",
        1537: "gemini-pro-orchestrator-neon",
        1667: "gemini-pro-orchestrator",
        1669: "gemini-4-hydrogen-orchestrator",
        1681: "gemini-pro-orchestrator-argon",
    ]

    private static let rateSuffixRegex = try! NSRegularExpression(
        pattern: "-(?:extra-low|low|medium|high|tiered|control|thinking|agent|orchestrator|trial|n|r)$"
    )
    private static let flashAgentRegex = try! NSRegularExpression(
        pattern: "^gemini-3-flash-(?:agent(?:-[ab])?|[ab])$"
    )
    private static let concreteModelRegex = try! NSRegularExpression(
        pattern: "^(?:gemini-\\d|claude-(?:sonnet|opus|haiku)-\\d|gpt-)"
    )
    private static let parenVariantRegex = try! NSRegularExpression(
        pattern: "\\s*\\(([^)]*)\\)\\s*$"
    )
    private static let claudeOrderRegex = try! NSRegularExpression(
        pattern: "^claude-(\\d+(?:\\.\\d+)?)-(sonnet|opus|haiku)"
    )
    private static let genericModelPrefixRegex = try! NSRegularExpression(
        pattern: "^model[_-]"
    )

    static func directories() -> [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates: [URL] = [
            home.appendingPathComponent(".gemini/antigravity"),
            home.appendingPathComponent(".gemini/antigravity-cli"),
            home.appendingPathComponent(".gemini/antigravity-ide"),
            home.appendingPathComponent(".gemini/antigravity-backup"),
            home.appendingPathComponent(".config/antigravity"),
            // OpenBot's own profile. T3 doesn't read it, but it is real usage on this Mac.
            home.appendingPathComponent(".gemini/antigravity-acp"),
        ]

        let t3Root = home.appendingPathComponent(".t3/userdata/providers/antigravity")
        if let entries = try? fm.contentsOfDirectory(atPath: t3Root.path) {
            for name in entries {
                candidates.append(t3Root.appendingPathComponent(name).appendingPathComponent("antigravity-acp"))
            }
        }

        var roots: [URL] = []
        var seen = Set<String>()
        for raw in candidates {
            let resolvedBase = raw.resolvingSymlinksInPath().standardizedFileURL
            let conv = resolvedBase.appendingPathComponent("conversations")
            let target = fm.fileExists(atPath: conv.path) ? conv : resolvedBase
            let resolvedTarget = target.resolvingSymlinksInPath().standardizedFileURL
            if seen.insert(resolvedTarget.path).inserted {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: resolvedTarget.path, isDirectory: &isDir), isDir.boolValue {
                    roots.append(resolvedTarget)
                }
            }
        }
        return roots
    }

    static func listDatabases(in roots: [URL]) -> (paths: [String], failed: Int) {
        var found: [String] = []
        var seen = Set<String>()
        var failed = 0

        func walk(_ dir: String) {
            guard let dirPtr = opendir(dir) else {
                if errno != ENOENT { failed += 1 }
                return
            }
            defer { closedir(dirPtr) }

            var names: [String] = []
            while let entry = readdir(dirPtr) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN)) {
                        String(cString: $0)
                    }
                }
                if name == "." || name == ".." { continue }
                names.append(name)
            }
            names.sort()

            for name in names {
                let full = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(full, &st) == 0 else { continue }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFLNK { continue }
                if mode == S_IFDIR {
                    walk(full)
                } else if mode == S_IFREG && name.hasSuffix(".db") {
                    if seen.insert(full).inserted {
                        found.append(full)
                    }
                }
            }
        }

        for root in roots {
            walk(root.path)
        }
        return (found, failed)
    }

    static func fingerprint(for dbPath: String) -> (fingerprint: String, mtimeMs: Double)? {
        var st = stat()
        guard stat(dbPath, &st) == 0 else { return nil }
        let main = "\(st.st_size):\(st.st_mtimespec.tv_sec):\(st.st_mtimespec.tv_nsec):\(st.st_ctimespec.tv_sec):\(st.st_ctimespec.tv_nsec)"
        var mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0

        var wst = stat()
        let wal: String
        if stat(dbPath + "-wal", &wst) == 0 {
            wal = "\(wst.st_size):\(wst.st_mtimespec.tv_sec):\(wst.st_mtimespec.tv_nsec):\(wst.st_ctimespec.tv_sec):\(wst.st_ctimespec.tv_nsec)"
            let walMtimeMs = Double(wst.st_mtimespec.tv_sec) * 1000.0 + Double(wst.st_mtimespec.tv_nsec) / 1_000_000.0
            if walMtimeMs > mtimeMs { mtimeMs = walMtimeMs }
        } else {
            wal = "-"
        }
        return ("\(main)/\(wal)", mtimeMs)
    }

    static func readDatabase(path: String, mtimeMs: Double) -> AntigravityDBResult {
        guard let fpInfo = fingerprint(for: path) else {
            return AntigravityDBResult(path: path, fingerprint: "", data: nil, failed: true)
        }
        let sessionId = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent

        var db = openReadOnly(path: path, immutable: false)
        var tables = db.flatMap { tableNames(db: $0) }

        // Checkpoint-closed WAL DBs without a -wal/-shm file fail SQLITE_OPEN_READONLY with SQLITE_CANTOPEN (14)
        // because SQLite refuses to create a -shm file. Fall back to immutable=1 strictly when no non-empty -wal exists.
        if tables == nil && !hasNonEmptyWAL(dbPath: path) {
            if let old = db { sqlite3_close(old) }
            db = openReadOnly(path: path, immutable: true)
            tables = db.flatMap { tableNames(db: $0) }
        }

        guard let db, let tables else {
            if let db { sqlite3_close(db) }
            return AntigravityDBResult(path: path, fingerprint: fpInfo.fingerprint, data: nil, failed: true)
        }
        defer { sqlite3_close(db) }
        defer { _ = sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        if !tables.contains("gen_metadata") && !tables.contains("steps") {
            return AntigravityDBResult(path: path, fingerprint: fpInfo.fingerprint, data: nil, failed: false)
        }

        do {
            let genEntries = tables.contains("gen_metadata")
                ? try readEntries(db: db, sql: "SELECT rowid AS row_id, idx, data FROM gen_metadata WHERE rowid > ? ORDER BY rowid LIMIT ?", batchSize: 16, isStep: false)
                : []
            var fallbackTs: Double? = nil
            if tables.contains("trajectory_metadata_blob") {
                fallbackTs = try readTrajectoryTimestamp(db: db)
            }
            let stepEntries = tables.contains("steps")
                ? try readEntries(db: db, sql: "SELECT rowid AS row_id, idx, metadata AS data FROM steps WHERE rowid > ? ORDER BY rowid LIMIT ?", batchSize: 256, isStep: true)
                : []

            var models: [Int: String?] = [:]
            for item in genEntries + stepEntries {
                let entry = item.entry
                if entry.modelId > 0 && isConcreteModel(entry.model) {
                    rememberModel(&models, id: entry.modelId, name: entry.model)
                }
            }

            let candidates = buildCandidates(sessionId: sessionId, generations: genEntries, steps: stepEntries, fallbackTs: fallbackTs, mtimeMs: mtimeMs)
            var encodedModels: [String: String?] = [:]
            for (k, v) in models {
                encodedModels[String(k)] = v
            }
            return AntigravityDBResult(
                path: path,
                fingerprint: fpInfo.fingerprint,
                data: AntigravityDBData(candidates: candidates, models: encodedModels),
                failed: false
            )
        } catch {
            return AntigravityDBResult(path: path, fingerprint: fpInfo.fingerprint, data: nil, failed: true)
        }
    }

    static func resolveCandidates(_ datasets: [AntigravityDBData]) -> [HistoryRecord] {
        var globalModels: [Int: String?] = [:]
        for data in datasets {
            for (key, value) in data.models {
                if let id = Int(key) {
                    rememberModel(&globalModels, id: id, name: value)
                }
            }
        }

        struct Node {
            var candidate: AntigravityCandidate
            var parent: Int
            var size: Int
            var owner: Int
        }

        var nodes: [Node] = []
        var keyToNode: [String: Int] = [:]

        func find(_ x: Int) -> Int {
            var root = x
            while nodes[root].parent != root {
                root = nodes[root].parent
            }
            var cur = x
            while cur != root {
                let next = nodes[cur].parent
                nodes[cur].parent = root
                cur = next
            }
            return root
        }

        func merge(_ aIdx: Int, _ bIdx: Int) {
            var ra = find(aIdx)
            var rb = find(bIdx)
            if ra == rb { return }
            if nodes[ra].size < nodes[rb].size { swap(&ra, &rb) }

            let a = nodes[ra]
            let b = nodes[rb]
            let ownerNode = a.owner < b.owner ? a : b
            let modelNode: Node
            if b.candidate.modelQuality == a.candidate.modelQuality {
                modelNode = ownerNode
            } else {
                modelNode = b.candidate.modelQuality > a.candidate.modelQuality ? b : a
            }
            let tsNode: Node
            if b.candidate.timestampQuality > a.candidate.timestampQuality
                || (b.candidate.timestampQuality == a.candidate.timestampQuality && b.candidate.timestampMs < a.candidate.timestampMs) {
                tsNode = b
            } else {
                tsNode = a
            }

            var merged = ownerNode.candidate
            merged.model = modelNode.candidate.model
            merged.modelQuality = modelNode.candidate.modelQuality
            merged.timestampMs = tsNode.candidate.timestampMs
            merged.timestampQuality = tsNode.candidate.timestampQuality
            merged.inputTokens = max(a.candidate.inputTokens, b.candidate.inputTokens)
            merged.cacheReadTokens = max(a.candidate.cacheReadTokens, b.candidate.cacheReadTokens)
            merged.cacheWriteTokens = max(a.candidate.cacheWriteTokens, b.candidate.cacheWriteTokens)
            merged.outputTokens = max(a.candidate.outputTokens, b.candidate.outputTokens)
            merged.reasoningTokens = max(a.candidate.reasoningTokens, b.candidate.reasoningTokens)

            nodes[ra].candidate = merged
            nodes[ra].owner = ownerNode.owner
            nodes[ra].size += b.size
            nodes[rb].parent = ra
        }

        for data in datasets {
            for rawCandidate in data.candidates {
                var c = rawCandidate
                let modelEntry = globalModels[c.modelId]
                let resolvedFromModels: String? = (modelEntry ?? nil)
                let isPoisoned: Bool
                if case .some(nil) = modelEntry {
                    isPoisoned = true
                } else {
                    isPoisoned = false
                }
                let tableModel = isPoisoned ? nil : idToModel[c.modelId]

                let chosen: String
                if c.modelQuality == 4 && !c.model.isEmpty {
                    chosen = c.model
                } else if let r = resolvedFromModels, !r.isEmpty {
                    chosen = r
                } else if let t = tableModel, !t.isEmpty {
                    chosen = t
                } else if !c.model.isEmpty {
                    chosen = c.model
                } else if c.modelId > 0 {
                    chosen = "antigravity-model-\(c.modelId)"
                } else {
                    chosen = "antigravity-unknown"
                }

                c.model = chosen
                if c.modelQuality != 4 {
                    if resolvedFromModels != nil {
                        c.modelQuality = 3
                    } else if tableModel != nil {
                        c.modelQuality = 2
                    }
                }

                let idx = nodes.count
                nodes.append(Node(candidate: c, parent: idx, size: 1, owner: idx))
                for key in c.keys {
                    if let existing = keyToNode[key] {
                        merge(idx, existing)
                    }
                    keyToNode[key] = idx
                }
            }
        }

        var records: [HistoryRecord] = []
        records.reserveCapacity(nodes.count)
        for i in nodes.indices where nodes[i].parent == i {
            let c = nodes[i].candidate
            let mapped = antigravityRateModel(c.model)
            records.append(HistoryRecord(
                timestampMs: c.timestampMs,
                provider: .antigravity,
                model: c.model,
                rateModel: mapped == c.model ? nil : mapped,
                sessionId: c.sessionId,
                inputTokens: c.inputTokens,
                cacheReadTokens: c.cacheReadTokens,
                cacheWriteTokens: c.cacheWriteTokens,
                cacheWrite1hTokens: 0,
                outputTokens: c.outputTokens,
                reasoningTokens: c.reasoningTokens,
                reportedCost: nil,
                speed: .standard,
                dedupeKey: c.dedupeKey
            ))
        }
        return records
    }

    static func antigravityRateModel(_ model: String) -> String {
        let stripped = replaceRegex(rateSuffixRegex, in: model, with: "")
        if matchesRegex(flashAgentRegex, model) { return "gemini-3.5-flash" }
        if model == "gemini-3.7-flash-safety-le" { return "gemini-3.7-flash" }
        if model == "gemini-pro-orchestrator-neon" { return "gemini-4-neon" }
        if model == "gemini-pro-orchestrator-argon" || model == "gemini-pro-orchestrator-g1-pro" { return "gemini-4-argon" }
        if model == "gemini-pro-orchestrator" { return "gemini-4-carbon" }
        if stripped == "gemini-3-flash" { return "gemini-3-flash-preview" }
        return stripped
    }

    // MARK: - Protobuf parsing

    private struct ProtoDecodeError: Error {}

    private enum ProtoFieldValue {
        case varint(UInt64)
        case bytes(Data)
    }

    private struct ParsedEntry {
        let model: String
        let modelId: Int
        let timestampMs: Double?
        let usages: [[Int: [ProtoFieldValue]]]
    }

    private static func parseFields(_ data: Data, allowed: Set<Int>? = nil) throws -> [Int: [ProtoFieldValue]] {
        var result: [Int: [ProtoFieldValue]] = [:]
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let count = raw.count
            var offset = 0

            func readVarint() throws -> UInt64 {
                guard offset < count else { throw ProtoDecodeError() }
                let first = base[offset]
                offset += 1
                if first < 128 { return UInt64(first) }
                var val = UInt64(first & 127)
                var shift: UInt64 = 7
                while shift < 70 {
                    guard offset < count else { throw ProtoDecodeError() }
                    let b = base[offset]
                    offset += 1
                    if shift == 63 && b > 1 { throw ProtoDecodeError() }
                    val |= UInt64(b & 127) << shift
                    if b < 128 { return val }
                    shift += 7
                }
                throw ProtoDecodeError()
            }

            while offset < count {
                let tag = try readVarint()
                let fieldNum = Int(tag >> 3)
                let wireType = Int(tag & 7)
                guard fieldNum > 0 else { throw ProtoDecodeError() }

                let value: ProtoFieldValue
                switch wireType {
                case 0:
                    let v = try readVarint()
                    value = .varint(v)
                case 1:
                    guard count - offset >= 8 else { throw ProtoDecodeError() }
                    offset += 8
                    continue
                case 5:
                    guard count - offset >= 4 else { throw ProtoDecodeError() }
                    offset += 4
                    continue
                case 2:
                    let len64 = try readVarint()
                    guard len64 <= UInt64(count - offset) else { throw ProtoDecodeError() }
                    let len = Int(len64)
                    if let allowed, !allowed.contains(fieldNum) {
                        offset += len
                        continue
                    }
                    let slice = Data(bytes: base.advanced(by: offset), count: len)
                    offset += len
                    value = .bytes(slice)
                default:
                    throw ProtoDecodeError()
                }

                if let allowed, !allowed.contains(fieldNum) { continue }
                result[fieldNum, default: []].append(value)
            }
        }
        return result
    }

    private static func numberAt(_ fields: [Int: [ProtoFieldValue]], _ tag: Int) -> Int64 {
        guard case .varint(let v)? = fields[tag]?.first, v <= UInt64(Int64.max) else { return 0 }
        return Int64(v)
    }

    private static func bytesAt(_ fields: [Int: [ProtoFieldValue]], _ tag: Int) -> Data? {
        guard case .bytes(let d)? = fields[tag]?.first else { return nil }
        return d
    }

    private static func nested(_ fields: [Int: [ProtoFieldValue]], _ tag: Int, allowed: Set<Int>) throws -> [Int: [ProtoFieldValue]] {
        guard let d = bytesAt(fields, tag) else { return [:] }
        return try parseFields(d, allowed: allowed)
    }

    private static func textAt(_ fields: [Int: [ProtoFieldValue]], _ tag: Int) -> String {
        guard let d = bytesAt(fields, tag), let s = String(data: d, encoding: .utf8) else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func timestampMs(_ fields: [Int: [ProtoFieldValue]]) -> Double? {
        let secs = numberAt(fields, 1)
        guard secs > 0 else { return nil }
        let nanos = numberAt(fields, 2)
        return Double(secs) * 1000.0 + Double(nanos / 1_000_000)
    }

    private static func parseMetadata(_ blob: Data, isStep: Bool) throws -> ParsedEntry {
        let top = try parseFields(blob, allowed: isStep ? nN : jN)
        if !isStep && bytesAt(top, 1) == nil {
            throw ProtoDecodeError()
        }
        let body = isStep ? top : try nested(top, 1, allowed: mN)
        let modelContainer = isStep ? try nested(body, 24, allowed: pN) : body

        let primaryUsage: [Int: [ProtoFieldValue]]?
        if let uBytes = bytesAt(body, isStep ? 9 : 4) {
            primaryUsage = try parseFields(uBytes, allowed: fN)
        } else {
            primaryUsage = nil
        }

        var usages: [[Int: [ProtoFieldValue]]] = []
        if let primaryUsage { usages.append(primaryUsage) }

        if let retries = body[isStep ? 28 : 17] {
            for item in retries {
                if case .bytes(let rBytes) = item {
                    let rf = try parseFields(rBytes, allowed: iN)
                    if let uBytes = bytesAt(rf, 2) {
                        usages.append(try parseFields(uBytes, allowed: fN))
                    }
                }
            }
        }

        let candidates = [
            normalizeModelName(textAt(modelContainer, isStep ? 12 : 19)),
            normalizeModelName(textAt(modelContainer, isStep ? 8 : 21)),
        ]
        let model = candidates.first(where: isConcreteModel)
            ?? candidates.first(where: { !$0.isEmpty && !matchesRegex(genericModelPrefixRegex, $0) })
            ?? ""

        let rawModelId = Int(numberAt(modelContainer, isStep ? 1 : 3))
        let modelId = rawModelId != 0 ? rawModelId : Int(primaryUsage.map { numberAt($0, 1) } ?? 0)

        let ts: Double?
        if isStep {
            let t8 = try nested(body, 8, allowed: rN)
            let t1 = try nested(body, 1, allowed: rN)
            ts = timestampMs(t8) ?? timestampMs(t1)
        } else {
            let t9 = try nested(body, 9, allowed: lN)
            ts = timestampMs(try nested(t9, 4, allowed: rN))
        }

        return ParsedEntry(model: model, modelId: modelId, timestampMs: ts, usages: usages)
    }

    private static func buildCandidates(
        sessionId: String,
        generations: [(idx: Int, entry: ParsedEntry)],
        steps: [(idx: Int, entry: ParsedEntry)],
        fallbackTs: Double?,
        mtimeMs: Double
    ) -> [AntigravityCandidate] {
        var out: [AntigravityCandidate] = []
        let genByIdx = Dictionary(generations.map { ($0.idx, $0.entry) }, uniquingKeysWith: { first, _ in first })

        for (source, list) in [("step", steps), ("generation", generations)] {
            for (entryOffset, item) in list.enumerated() {
                let idx = item.idx
                let entry = item.entry
                for (usageOffset, usage) in entry.usages.enumerated() {
                    let usageModelId = Int(numberAt(usage, 1))
                    let modelId = usageModelId != 0 ? usageModelId : entry.modelId
                    let genFallback = source == "step" ? genByIdx[idx] : nil
                    let matchesEntry = modelId == 0 || entry.modelId == modelId
                    let matchesGen = modelId == 0 || (genFallback?.modelId ?? -1) == modelId

                    let model: String
                    if matchesEntry && !entry.model.isEmpty {
                        model = entry.model
                    } else if let g = genFallback, matchesGen && !g.model.isEmpty {
                        model = g.model
                    } else {
                        model = ""
                    }

                    let input = numberAt(usage, 2)
                    let cacheRead = numberAt(usage, 5)
                    let cacheWrite = numberAt(usage, 4)
                    let f3 = numberAt(usage, 3)
                    let f9 = numberAt(usage, 9)
                    let f10 = numberAt(usage, 10)
                    let output = max(f3, f9 + f10)
                    let reasoning = min(output, f9)

                    if input + cacheRead + cacheWrite + output == 0 { continue }

                    var keys: [String] = []
                    for tag in [11, 12, 7] {
                        let t = textAt(usage, tag)
                        if !t.isEmpty { keys.append("antigravity:\(tag):\(t)") }
                    }

                    let ts = entry.timestampMs ?? fallbackTs ?? mtimeMs
                    let tsQuality = entry.timestampMs == nil ? (fallbackTs == nil ? 0 : 1) : 2
                    let modelQuality = isConcreteModel(model) ? 4 : (model.isEmpty ? 0 : 1)
                    let dedupeKey = keys.first ?? "antigravity:\(sessionId):\(source):\(entryOffset):\(usageOffset)"

                    out.append(AntigravityCandidate(
                        timestampMs: ts,
                        model: model,
                        sessionId: sessionId,
                        inputTokens: input,
                        cacheReadTokens: cacheRead,
                        cacheWriteTokens: cacheWrite,
                        outputTokens: output,
                        reasoningTokens: reasoning,
                        dedupeKey: dedupeKey,
                        modelId: modelId,
                        modelQuality: modelQuality,
                        timestampQuality: tsQuality,
                        keys: keys
                    ))
                }
            }
        }
        return out
    }

    private static func normalizeModelName(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw.lowercased()
        s = replaceRegex(parenVariantRegex, in: s, with: "-$1")
        s = s.replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
        if s.hasPrefix("claude-") {
            s = replaceRegex(claudeOrderRegex, in: s, with: "claude-$2-$1")
            s = s.replacingOccurrences(of: ".", with: "-")
        }
        return s
    }

    private static func isConcreteModel(_ model: String) -> Bool {
        matchesRegex(concreteModelRegex, model) && !matchesRegex(flashAgentRegex, model)
    }

    private static func rememberModel(_ map: inout [Int: String?], id: Int, name: String?) {
        guard let existing = map[id] else {
            map[id] = name
            return
        }
        if existing != name {
            if let existing, let name, antigravityRateModel(existing) == antigravityRateModel(name) {
                return
            }
            map[id] = nil as String?
        }
    }

    // MARK: - SQLite helpers

    private static func hasNonEmptyWAL(dbPath: String) -> Bool {
        var st = stat()
        guard stat(dbPath + "-wal", &st) == 0 else { return false }
        return st.st_size > 0
    }

    private static func openReadOnly(path: String, immutable: Bool) -> OpaquePointer? {
        var db: OpaquePointer?
        let rc: Int32
        if immutable {
            var allowed = CharacterSet.urlPathAllowed
            allowed.remove(charactersIn: "?#")
            let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
            let uri = "file://\(encoded)?mode=ro&immutable=1"
            rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        } else {
            rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        }
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, busyTimeoutMs)
        if !immutable {
            _ = sqlite3_exec(db, "BEGIN", nil, nil, nil)
        }
        return db
    }

    private static func tableNames(db: OpaquePointer) -> Set<String>? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type = 'table'", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        var out = Set<String>()
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return out }
            guard rc == SQLITE_ROW else { return nil }
            if let ptr = sqlite3_column_text(stmt, 0) {
                out.insert(String(cString: ptr))
            }
        }
    }

    private static func readEntries(
        db: OpaquePointer,
        sql: String,
        batchSize: Int,
        isStep: Bool
    ) throws -> [(idx: Int, entry: ParsedEntry)] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ProtoDecodeError()
        }
        defer { sqlite3_finalize(stmt) }

        var results: [(idx: Int, entry: ParsedEntry)] = []
        var lastRowId: Int64 = Int64.min

        while true {
            sqlite3_reset(stmt)
            sqlite3_bind_int64(stmt, 1, lastRowId)
            sqlite3_bind_int(stmt, 2, Int32(batchSize))

            var count = 0
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw ProtoDecodeError() }
                count += 1
                lastRowId = sqlite3_column_int64(stmt, 0)
                if isStep && sqlite3_column_type(stmt, 2) == SQLITE_NULL { continue }
                let idx = Int(sqlite3_column_int64(stmt, 1))
                let byteCount = Int(sqlite3_column_bytes(stmt, 2))
                let blob: Data
                if byteCount > 0, let ptr = sqlite3_column_blob(stmt, 2) {
                    blob = Data(bytes: ptr, count: byteCount)
                } else {
                    blob = Data()
                }
                let entry = try parseMetadata(blob, isStep: isStep)
                results.append((idx: idx, entry: entry))
            }
            if count < batchSize { break }
        }

        results.sort { $0.idx < $1.idx }
        return results
    }

    private static func readTrajectoryTimestamp(db: OpaquePointer) throws -> Double? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT data FROM trajectory_metadata_blob", -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            let byteCount = Int(sqlite3_column_bytes(stmt, 0))
            guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, 0) else { continue }
            let data = Data(bytes: ptr, count: byteCount)
            if let top = try? parseFields(data, allowed: zN),
               let sub = try? nested(top, 2, allowed: rN),
               let ts = timestampMs(sub) {
                return ts
            }
        }
        return nil
    }

    private static func matchesRegex(_ regex: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func replaceRegex(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}
