import Darwin
import Foundation

// MARK: - Low-level line reading & cache helpers

enum HistoryPaths {
    static func dataDirectory() -> URL {
        if let override = ProcessInfo.processInfo.environment["USAGE_METER_USER_DATA"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(fileURLWithPath: expandTilde(override))
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Usage Meter")
    }

    static var cacheFileURL: URL {
        dataDirectory().appendingPathComponent("usage-history-cache-v1.json")
    }

    static var summaryCacheFileURL: URL {
        dataDirectory().appendingPathComponent("usage-summary-cache-v1.json")
    }

    static func zstdExecutable() -> String? {
        let fm = FileManager.default
        for candidate in ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"] {
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return Shell.which("zstd")
    }
}

struct TranscriptFileEntry {
    let path: String
    let size: Int64
    let mtimeSec: Int64
    let mtimeNsec: Int64
    let mtimeMs: Double
    let fileId: String
    let isZst: Bool
}

struct TranscriptPosition {
    var fileId: String
    var resumeOffset: Int64
    var guardLength: Int
    var guardHash: UInt32
    var codexState: CodexScanState?
}

struct TranscriptScanResult {
    var records: [HistoryRecord]
    var tailRecords: [HistoryRecord]
    var position: TranscriptPosition
    var resumed: Bool
}

enum TranscriptReader {
    static let chunkSize = 256 * 1024
    static let maxGuardBytes = 64
    private static let fnvOffset: UInt32 = 0x811c9dc5
    private static let fnvPrime: UInt32 = 16_777_619

    static func fnv1a(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        var hash = fnvOffset
        for b in bytes {
            hash ^= UInt32(b)
            hash = hash &* fnvPrime
        }
        return hash
    }

    static func fnv1a(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            fnv1a(raw.bindMemory(to: UInt8.self))
        }
    }

    static func statFile(_ path: String) -> TranscriptFileEntry? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
        return TranscriptFileEntry(
            path: path,
            size: Int64(st.st_size),
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: Int64(st.st_mtimespec.tv_nsec),
            mtimeMs: mtimeMs,
            fileId: "\(st.st_dev):\(st.st_ino)",
            isZst: path.hasSuffix(".jsonl.zst")
        )
    }

    static func listFiles(in root: URL, sinceMs: Double, exactFileName: String? = nil) -> (files: [TranscriptFileEntry], failed: Int) {
        var found: [TranscriptFileEntry] = []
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

            for name in names {
                let full = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard stat(full, &st) == 0 else {
                    if errno != ENOENT { failed += 1 }
                    continue
                }
                let mode = st.st_mode & S_IFMT
                if mode == S_IFDIR {
                    walk(full)
                } else if mode == S_IFREG {
                    let match: Bool
                    if let exactFileName {
                        match = name == exactFileName
                    } else {
                        match = name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst")
                    }
                    guard match else { continue }
                    let mtimeMs = Double(st.st_mtimespec.tv_sec) * 1000.0 + Double(st.st_mtimespec.tv_nsec) / 1_000_000.0
                    guard mtimeMs >= sinceMs else { continue }
                    found.append(TranscriptFileEntry(
                        path: full,
                        size: Int64(st.st_size),
                        mtimeSec: Int64(st.st_mtimespec.tv_sec),
                        mtimeNsec: Int64(st.st_mtimespec.tv_nsec),
                        mtimeMs: mtimeMs,
                        fileId: "\(st.st_dev):\(st.st_ino)",
                        isZst: name.hasSuffix(".jsonl.zst")
                    ))
                }
            }
        }

        walk(root.path)
        found.sort { $0.path < $1.path }
        return (found, failed)
    }

    static func guardMatches(fd: Int32, position: TranscriptPosition) -> Bool {
        guard position.guardLength > 0,
              position.guardLength <= maxGuardBytes,
              position.resumeOffset >= Int64(position.guardLength)
        else { return false }

        var buf = [UInt8](repeating: 0, count: position.guardLength)
        let offset = off_t(position.resumeOffset - Int64(position.guardLength))
        let n = buf.withUnsafeMutableBytes { raw in
            pread(fd, raw.baseAddress, position.guardLength, offset)
        }
        guard n == position.guardLength else { return false }
        return buf.withUnsafeBufferPointer { fnv1a($0) } == position.guardHash
    }

    private static func matchesAnyMarker(ptr: UnsafeRawPointer, count: Int, markers: [[UInt8]]) -> Bool {
        guard count > 0 else { return false }
        for marker in markers {
            if marker.count > count { continue }
            let found = marker.withUnsafeBytes { mRaw in
                memmem(ptr, count, mRaw.baseAddress, marker.count) != nil
            }
            if found { return true }
        }
        return false
    }

    private static let claudeAssistantMarker: [UInt8] = Array("\"assistant\"".utf8)

    private static func matchesLineGate(ptr: UnsafeRawPointer, count: Int, provider: ProviderID, markers: [[UInt8]]) -> Bool {
        guard matchesAnyMarker(ptr: ptr, count: count, markers: markers) else { return false }
        if provider == .claude {
            return claudeAssistantMarker.withUnsafeBytes { mRaw in
                memmem(ptr, count, mRaw.baseAddress, claudeAssistantMarker.count) != nil
            }
        }
        return true
    }

    private static func trimmedLineData(ptr: UnsafePointer<UInt8>, length: Int) -> Data {
        var len = length
        if len > 0 && ptr[len - 1] == 0x0D { len -= 1 } // strip trailing \r
        return Data(bytes: ptr, count: len)
    }

    static func scan(
        entry: TranscriptFileEntry,
        provider: ProviderID,
        previous: TranscriptPosition?,
        zstdPath: String?
    ) -> TranscriptScanResult? {
        if entry.isZst {
            guard let zstdPath else { return nil }
            return scanZst(entry: entry, provider: provider, zstdPath: zstdPath)
        }
        return scanPlain(entry: entry, provider: provider, previous: previous)
    }

    private static func scanPlain(
        entry: TranscriptFileEntry,
        provider: ProviderID,
        previous: TranscriptPosition?
    ) -> TranscriptScanResult? {
        let fd = open(entry.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let fileId = "\(st.st_dev):\(st.st_ino)"
        let currentSize = Int64(st.st_size)

        var startOffset: Int64 = 0
        var resumed = false
        var codexState = CodexScanState()

        if let prev = previous,
           prev.fileId == fileId,
           prev.resumeOffset > 0,
           prev.resumeOffset <= currentSize,
           guardMatches(fd: fd, position: prev) {
            startOffset = prev.resumeOffset
            resumed = true
            if provider == .codex {
                if let saved = prev.codexState {
                    codexState = saved
                } else {
                    startOffset = 0
                    resumed = false
                }
            }
        }

        let markers = markers(for: provider)
        var records: [HistoryRecord] = []
        var carryover = Data()
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var readOffset = startOffset
        var consumedOffset = startOffset

        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress, chunkSize, off_t(readOffset))
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if bytesRead == 0 { break }

            autoreleasepool {
                chunk.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    var cursor = 0
                    while cursor < bytesRead {
                        let remaining = bytesRead - cursor
                        let ptr = base.advanced(by: cursor)
                        if let nl = memchr(ptr, 0x0A, remaining) {
                            let lineEndOffset = ptr.distance(to: nl.assumingMemoryBound(to: UInt8.self))
                            if carryover.isEmpty {
                                if lineEndOffset > 0 && matchesLineGate(ptr: ptr, count: lineEndOffset, provider: provider, markers: markers) {
                                    let data = trimmedLineData(ptr: ptr, length: lineEndOffset)
                                    parseLine(data, provider: provider, codexState: &codexState, into: &records)
                                }
                            } else {
                                carryover.append(ptr, count: lineEndOffset)
                                let hasMarker = carryover.withUnsafeBytes { raw in
                                    raw.baseAddress.map { matchesLineGate(ptr: $0, count: raw.count, provider: provider, markers: markers) } ?? false
                                } ?? false
                                if hasMarker {
                                    if carryover.last == 0x0D { carryover.removeLast() }
                                    parseLine(carryover, provider: provider, codexState: &codexState, into: &records)
                                }
                                carryover.removeAll(keepingCapacity: true)
                            }
                            cursor += lineEndOffset + 1
                            consumedOffset = readOffset + Int64(cursor)
                        } else {
                            carryover.append(ptr, count: remaining)
                            cursor = bytesRead
                        }
                    }
                }
            }

            readOffset += Int64(bytesRead)
        }

        // Parse any partial/unterminated last line into tailRecords WITHOUT advancing consumedOffset.
        var tailRecords: [HistoryRecord] = []
        if !carryover.isEmpty {
            let hasMarker = carryover.withUnsafeBytes { raw in
                raw.baseAddress.map { matchesLineGate(ptr: $0, count: raw.count, provider: provider, markers: markers) } ?? false
            } ?? false
            if hasMarker {
                var tailState = codexState
                if carryover.last == 0x0D { carryover.removeLast() }
                parseLine(carryover, provider: provider, codexState: &tailState, into: &tailRecords)
            }
        }

        // Compute FNV-1a guard over the last min(64, consumedOffset) bytes before consumedOffset.
        let guardLen = Int(min(Int64(maxGuardBytes), consumedOffset))
        var guardHash: UInt32 = 0
        if guardLen > 0 {
            var guardBuf = [UInt8](repeating: 0, count: guardLen)
            let got = guardBuf.withUnsafeMutableBytes { raw in
                pread(fd, raw.baseAddress, guardLen, off_t(consumedOffset - Int64(guardLen)))
            }
            if got == guardLen {
                guardHash = guardBuf.withUnsafeBufferPointer { fnv1a($0) }
            }
        }

        let pos = TranscriptPosition(
            fileId: fileId,
            resumeOffset: consumedOffset,
            guardLength: guardHash == 0 && guardLen == 0 ? 0 : guardLen,
            guardHash: guardHash,
            codexState: provider == .codex ? codexState : nil
        )
        return TranscriptScanResult(records: records, tailRecords: tailRecords, position: pos, resumed: resumed)
    }

    private static func scanZst(
        entry: TranscriptFileEntry,
        provider: ProviderID,
        zstdPath: String
    ) -> TranscriptScanResult? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: zstdPath)
        process.arguments = ["-dc", entry.path]
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let fd = outPipe.fileHandleForReading.fileDescriptor
        let markers = markers(for: provider)
        var codexState = CodexScanState()
        var records: [HistoryRecord] = []
        var carryover = Data()
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        var readFailed = false

        while true {
            let bytesRead = chunk.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress, chunkSize)
            }
            if bytesRead < 0 {
                if errno == EINTR { continue }
                readFailed = true
                break
            }
            if bytesRead == 0 { break }

            autoreleasepool {
                chunk.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    var cursor = 0
                    while cursor < bytesRead {
                        let remaining = bytesRead - cursor
                        let ptr = base.advanced(by: cursor)
                        if let nl = memchr(ptr, 0x0A, remaining) {
                            let lineEndOffset = ptr.distance(to: nl.assumingMemoryBound(to: UInt8.self))
                            if carryover.isEmpty {
                                if lineEndOffset > 0 && matchesLineGate(ptr: ptr, count: lineEndOffset, provider: provider, markers: markers) {
                                    let data = trimmedLineData(ptr: ptr, length: lineEndOffset)
                                    parseLine(data, provider: provider, codexState: &codexState, into: &records)
                                }
                            } else {
                                carryover.append(ptr, count: lineEndOffset)
                                let hasMarker = carryover.withUnsafeBytes { raw in
                                    raw.baseAddress.map { matchesLineGate(ptr: $0, count: raw.count, provider: provider, markers: markers) } ?? false
                                } ?? false
                                if hasMarker {
                                    if carryover.last == 0x0D { carryover.removeLast() }
                                    parseLine(carryover, provider: provider, codexState: &codexState, into: &records)
                                }
                                carryover.removeAll(keepingCapacity: true)
                            }
                            cursor += lineEndOffset + 1
                        } else {
                            carryover.append(ptr, count: remaining)
                            cursor = bytesRead
                        }
                    }
                }
            }
        }

        process.waitUntilExit()
        guard !readFailed && process.terminationStatus == 0 else { return nil }

        var tailRecords: [HistoryRecord] = []
        if !carryover.isEmpty {
            let hasMarker = carryover.withUnsafeBytes { raw in
                raw.baseAddress.map { matchesLineGate(ptr: $0, count: raw.count, provider: provider, markers: markers) } ?? false
            } ?? false
            if hasMarker {
                var tailState = codexState
                if carryover.last == 0x0D { carryover.removeLast() }
                parseLine(carryover, provider: provider, codexState: &tailState, into: &tailRecords)
            }
        }

        let pos = TranscriptPosition(
            fileId: entry.fileId,
            resumeOffset: 0,
            guardLength: 0,
            guardHash: 0,
            codexState: nil
        )
        return TranscriptScanResult(records: records, tailRecords: tailRecords, position: pos, resumed: false)
    }

    private static func markers(for provider: ProviderID) -> [[UInt8]] {
        switch provider {
        case .claude: return ClaudeHistoryParser.usageMarkers.map { Array($0.utf8) }
        case .codex: return CodexHistoryParser.usageMarkers.map { Array($0.utf8) }
        case .grok: return GrokHistoryParser.usageMarkers.map { Array($0.utf8) }
        default: return []
        }
    }

    private static func parseLine(
        _ data: Data,
        provider: ProviderID,
        codexState: inout CodexScanState,
        into out: inout [HistoryRecord]
    ) {
        switch provider {
        case .claude:
            out.append(contentsOf: ClaudeHistoryParser.parseLine(data))
        case .codex:
            out.append(contentsOf: CodexHistoryParser.parseLine(data, state: &codexState))
        case .grok:
            out.append(contentsOf: GrokHistoryParser.parseLine(data))
        default:
            break
        }
    }

    static func dedupeWithinFile(_ records: [HistoryRecord], provider: ProviderID) -> [HistoryRecord] {
        var result: [HistoryRecord] = []
        result.reserveCapacity(records.count)
        var indexByKey: [String: Int] = [:]

        for rec in records {
            if let key = rec.dedupeKey {
                if let existingIdx = indexByKey[key] {
                    result[existingIdx] = HistoryAggregator.merge(result[existingIdx], rec, grokMin: provider == .grok)
                    continue
                }
                indexByKey[key] = result.count
            }
            result.append(rec)
        }
        return result
    }
}

// MARK: - Persistent Cache

struct CachedTranscriptFile {
    var provider: ProviderID
    var size: Int64
    var mtimeSec: Int64
    var mtimeNsec: Int64
    var fileId: String
    var resumeOffset: Int64
    var guardLength: Int
    var guardHash: UInt32
    var codexState: CodexScanState?
    var records: [HistoryRecord]
    var tailRecords: [HistoryRecord]

    var position: TranscriptPosition {
        TranscriptPosition(
            fileId: fileId,
            resumeOffset: resumeOffset,
            guardLength: guardLength,
            guardHash: guardHash,
            codexState: codexState
        )
    }

    func matches(_ entry: TranscriptFileEntry) -> Bool {
        size == entry.size && mtimeSec == entry.mtimeSec && mtimeNsec == entry.mtimeNsec && fileId == entry.fileId
    }

    var allRecords: [HistoryRecord] {
        tailRecords.isEmpty ? records : (records + tailRecords)
    }
}

struct CachedOpenCodeDB {
    var fingerprint: String
    var coveredSinceMs: Double
    var records: [HistoryRecord]
}

struct CachedAntigravityDB {
    var fingerprint: String
    var mtimeMs: Double
    var data: AntigravityDBData?
}

final class HistoryDiskCache {
    static let version = 1

    var transcripts: [String: CachedTranscriptFile] = [:]
    var opencodeDBs: [String: CachedOpenCodeDB] = [:]
    var antigravityDBs: [String: CachedAntigravityDB] = [:]

    static func load(from url: URL) -> HistoryDiskCache {
        let cache = HistoryDiskCache()
        guard let raw = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              (root["version"] as? Int) == version,
              let models = root["models"] as? [String],
              let sessions = root["sessions"] as? [String]
        else { return cache }

        func decodeRecords(_ rawArr: Any?, provider: ProviderID) -> [HistoryRecord]? {
            guard let arr = rawArr as? [[Any]] else { return nil }
            var out: [HistoryRecord] = []
            out.reserveCapacity(arr.count)
            for row in arr {
                guard row.count >= 12,
                      let ts = HistoryFormat.finiteNumber(row[0]),
                      let modelIdx = row[1] as? Int, modelIdx >= 0, modelIdx < models.count,
                      let sessionIdx = row[2] as? Int, sessionIdx >= 0, sessionIdx < sessions.count,
                      let speedCode = row[10] as? Int
                else { return nil }
                let input = HistoryFormat.nonNegInt(row[3])
                let cacheRead = HistoryFormat.nonNegInt(row[4])
                let cacheWrite = HistoryFormat.nonNegInt(row[5])
                let output = HistoryFormat.nonNegInt(row[6])
                let reasoning = HistoryFormat.nonNegInt(row[7])
                let dedupeKey = row[8] as? String
                let reportedCost = HistoryFormat.finiteNumber(row[9])
                var rateModel: String? = nil
                if let rmIdx = row[11] as? Int, rmIdx >= 0, rmIdx < models.count {
                    rateModel = models[rmIdx]
                }
                let cacheWrite1h = row.count > 12 ? HistoryFormat.nonNegInt(row[12]) : 0
                let modelCalls = row.count > 13 ? max(1, Int(HistoryFormat.nonNegInt(row[13]))) : 1

                out.append(HistoryRecord(
                    timestampMs: ts,
                    provider: provider,
                    model: models[modelIdx],
                    rateModel: rateModel,
                    sessionId: sessions[sessionIdx],
                    inputTokens: input,
                    cacheReadTokens: cacheRead,
                    cacheWriteTokens: cacheWrite,
                    cacheWrite1hTokens: cacheWrite1h,
                    outputTokens: output,
                    reasoningTokens: reasoning,
                    reportedCost: reportedCost,
                    speed: HistorySpeed.from(code: speedCode),
                    modelCalls: modelCalls,
                    dedupeKey: dedupeKey
                ))
            }
            return out
        }

        let decoder = JSONDecoder()

        if let files = root["transcripts"] as? [String: [String: Any]] {
            for (path, obj) in files {
                guard let provRaw = obj["p"] as? String,
                      let prov = ProviderID(rawValue: provRaw),
                      let size = obj["s"] as? NSNumber,
                      let ms = obj["ms"] as? NSNumber,
                      let mn = obj["mn"] as? NSNumber,
                      let fid = obj["fi"] as? String,
                      let ro = obj["o"] as? NSNumber,
                      let gl = obj["gl"] as? Int,
                      let gh = obj["gh"] as? NSNumber,
                      let recs = decodeRecords(obj["r"], provider: prov),
                      let tail = decodeRecords(obj["t"], provider: prov)
                else { continue }

                var codexState: CodexScanState? = nil
                if prov == .codex, let stateObj = obj["cs"], !(stateObj is NSNull),
                   let stateData = try? JSONSerialization.data(withJSONObject: stateObj) {
                    codexState = try? decoder.decode(CodexScanState.self, from: stateData)
                }

                cache.transcripts[path] = CachedTranscriptFile(
                    provider: prov,
                    size: size.int64Value,
                    mtimeSec: ms.int64Value,
                    mtimeNsec: mn.int64Value,
                    fileId: fid,
                    resumeOffset: ro.int64Value,
                    guardLength: gl,
                    guardHash: gh.uint32Value,
                    codexState: codexState,
                    records: recs,
                    tailRecords: tail
                )
            }
        }

        if let ocMap = root["opencode"] as? [String: [String: Any]] {
            for (path, obj) in ocMap {
                guard let fp = obj["f"] as? String,
                      let covered = HistoryFormat.finiteNumber(obj["c"]),
                      let recs = decodeRecords(obj["r"], provider: .opencode)
                else { continue }
                cache.opencodeDBs[path] = CachedOpenCodeDB(fingerprint: fp, coveredSinceMs: covered, records: recs)
            }
        }

        if let agMap = root["antigravity"] as? [String: [String: Any]] {
            for (path, obj) in agMap {
                guard let fp = obj["f"] as? String,
                      let mtimeMs = HistoryFormat.finiteNumber(obj["m"])
                else { continue }
                var dbData: AntigravityDBData? = nil
                if let rawData = obj["d"], !(rawData is NSNull),
                   let dataBytes = try? JSONSerialization.data(withJSONObject: rawData) {
                    dbData = try? decoder.decode(AntigravityDBData.self, from: dataBytes)
                }
                cache.antigravityDBs[path] = CachedAntigravityDB(fingerprint: fp, mtimeMs: mtimeMs, data: dbData)
            }
        }

        return cache
    }

    func save(to url: URL) {
        var models: [String] = []
        var modelIdx: [String: Int] = [:]
        var sessions: [String] = []
        var sessionIdx: [String: Int] = [:]

        func internModel(_ s: String) -> Int {
            if let i = modelIdx[s] { return i }
            let i = models.count
            models.append(s)
            modelIdx[s] = i
            return i
        }
        func internSession(_ s: String) -> Int {
            if let i = sessionIdx[s] { return i }
            let i = sessions.count
            sessions.append(s)
            sessionIdx[s] = i
            return i
        }
        func encodeRecords(_ records: [HistoryRecord]) -> [[Any]] {
            records.map { r in
                var arr: [Any] = [
                    r.timestampMs,
                    internModel(r.model),
                    internSession(r.sessionId),
                    r.inputTokens,
                    r.cacheReadTokens,
                    r.cacheWriteTokens,
                    r.outputTokens,
                    r.reasoningTokens,
                    r.dedupeKey ?? NSNull(),
                    r.reportedCost ?? NSNull(),
                    r.speed.code,
                    r.rateModel.map { internModel($0) } ?? NSNull(),
                ]
                if r.cacheWrite1hTokens > 0 || r.modelCalls > 1 {
                    arr.append(r.cacheWrite1hTokens)
                    if r.modelCalls > 1 { arr.append(r.modelCalls) }
                }
                return arr
            }
        }

        let encoder = JSONEncoder()
        var encodedTranscripts: [String: [String: Any]] = [:]
        encodedTranscripts.reserveCapacity(transcripts.count)
        for (path, entry) in transcripts {
            var obj: [String: Any] = [
                "p": entry.provider.rawValue,
                "s": entry.size,
                "ms": entry.mtimeSec,
                "mn": entry.mtimeNsec,
                "fi": entry.fileId,
                "o": entry.resumeOffset,
                "gl": entry.guardLength,
                "gh": entry.guardHash,
                "r": encodeRecords(entry.records),
                "t": encodeRecords(entry.tailRecords),
            ]
            if let cs = entry.codexState,
               let data = try? encoder.encode(cs),
               let csObj = try? JSONSerialization.jsonObject(with: data) {
                obj["cs"] = csObj
            }
            encodedTranscripts[path] = obj
        }

        var encodedOC: [String: [String: Any]] = [:]
        for (path, db) in opencodeDBs {
            encodedOC[path] = [
                "f": db.fingerprint,
                "c": db.coveredSinceMs,
                "r": encodeRecords(db.records),
            ]
        }

        var encodedAG: [String: [String: Any]] = [:]
        for (path, db) in antigravityDBs {
            var obj: [String: Any] = [
                "f": db.fingerprint,
                "m": db.mtimeMs,
            ]
            if let d = db.data,
               let data = try? encoder.encode(d),
               let dObj = try? JSONSerialization.jsonObject(with: data) {
                obj["d"] = dObj
            } else {
                obj["d"] = NSNull()
            }
            encodedAG[path] = obj
        }

        let root: [String: Any] = [
            "version": Self.version,
            "models": models,
            "sessions": sessions,
            "transcripts": encodedTranscripts,
            "opencode": encodedOC,
            "antigravity": encodedAG,
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: root) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

struct SummaryDiskCache: Codable {
    var version: Int = 1
    var summaries: [String: HistorySummary] = [:]

    static func load(from url: URL) -> SummaryDiskCache {
        guard let data = try? Data(contentsOf: url) else { return SummaryDiskCache() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(SummaryDiskCache.self, from: data), decoded.version == 1 else {
            return SummaryDiskCache()
        }
        return decoded
    }

    func save(to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

// MARK: - Aggregation & Deduplication

enum HistoryAggregator {
    static func merge(_ a: HistoryRecord, _ b: HistoryRecord, grokMin: Bool) -> HistoryRecord {
        if grokMin {
            let cost: Double?
            if let ca = a.reportedCost, let cb = b.reportedCost {
                cost = min(ca, cb)
            } else {
                cost = a.reportedCost ?? b.reportedCost
            }
            var out = a
            out.inputTokens = min(a.inputTokens, b.inputTokens)
            out.cacheReadTokens = min(a.cacheReadTokens, b.cacheReadTokens)
            out.cacheWriteTokens = min(a.cacheWriteTokens, b.cacheWriteTokens)
            out.cacheWrite1hTokens = min(a.cacheWrite1hTokens, b.cacheWrite1hTokens)
            out.outputTokens = min(a.outputTokens, b.outputTokens)
            out.reasoningTokens = min(a.reasoningTokens, b.reasoningTokens)
            out.reportedCost = cost
            out.modelCalls = min(a.modelCalls, b.modelCalls)
            return out
        } else {
            let cost: Double?
            if let ca = a.reportedCost, let cb = b.reportedCost {
                cost = max(ca, cb)
            } else {
                cost = a.reportedCost ?? b.reportedCost
            }
            var out = a
            out.inputTokens = max(a.inputTokens, b.inputTokens)
            out.cacheReadTokens = max(a.cacheReadTokens, b.cacheReadTokens)
            out.cacheWriteTokens = max(a.cacheWriteTokens, b.cacheWriteTokens)
            out.cacheWrite1hTokens = max(a.cacheWrite1hTokens, b.cacheWrite1hTokens)
            out.outputTokens = max(a.outputTokens, b.outputTokens)
            out.reasoningTokens = max(a.reasoningTokens, b.reasoningTokens)
            out.reportedCost = cost
            out.modelCalls = max(a.modelCalls, b.modelCalls)
            return out
        }
    }

    static func aggregate(
        fileBatches: [(provider: ProviderID, records: [HistoryRecord])],
        window: HistoryWindowSpec,
        rates: RateTable,
        clampToAsOf: Bool,
        unreadFiles: Int,
        filesRead: Int,
        filesTotal: Int,
        scanDurationMs: Int
    ) -> HistorySummary {
        let dayFmt = HistoryDayFormatter(timeZone: window.timeZone)

        // Identify Codex sessions shared across multiple files (matches T3 sharedSessions).
        var sessionFirstFile: [String: Int] = [:]
        var sharedCodexSessions = Set<String>()
        for (fileIdx, batch) in fileBatches.enumerated() where batch.provider == .codex {
            var lastSession = ""
            for rec in batch.records {
                let sid = rec.sessionId
                if sid.isEmpty || sid == lastSession { continue }
                lastSession = sid
                if let first = sessionFirstFile[sid] {
                    if first != fileIdx { sharedCodexSessions.insert(sid) }
                } else {
                    sessionFirstFile[sid] = fileIdx
                }
            }
        }

        // Dedupe across all files by dedupeKey, keeping first record's timestamp.
        struct DedupeEntry {
            var record: HistoryRecord
            var inWindow: Bool
        }
        var deduped: [String: DedupeEntry] = [:]
        var dedupeOrder: [String] = []
        var nonDeduped: [HistoryRecord] = []

        func isInWindow(_ ts: Double) -> Bool {
            if clampToAsOf && ts > window.asOfMs { return false }
            if let since = window.sinceTimeMs, let until = window.untilTimeMs {
                return ts >= since && ts < until
            }
            guard let day = dayFmt.day(forMs: ts) else { return false }
            return day >= window.sinceDay && day <= window.untilDay
        }

        for batch in fileBatches {
            var occurrences: [String: Int] = [:]
            for raw in batch.records {
                var rec = raw
                if rec.provider == .codex && sharedCodexSessions.contains(rec.sessionId) {
                    let base = "codex|\(rec.sessionId)|\(rec.timestampMs)|\(rec.model)|\(rec.inputTokens)|\(rec.cacheReadTokens)|\(rec.cacheWriteTokens)|\(rec.outputTokens)|\(rec.reasoningTokens)"
                    let occ = (occurrences[base] ?? 0) + 1
                    occurrences[base] = occ
                    rec.dedupeKey = "\(base):\(occ)"
                }

                if let dk = rec.dedupeKey {
                    if var existing = deduped[dk] {
                        if existing.inWindow {
                            existing.record = merge(existing.record, rec, grokMin: rec.provider == .grok)
                            deduped[dk] = existing
                        }
                    } else {
                        deduped[dk] = DedupeEntry(record: rec, inWindow: isInWindow(rec.timestampMs))
                        dedupeOrder.append(dk)
                    }
                } else if isInWindow(rec.timestampMs) {
                    nonDeduped.append(rec)
                }
            }
        }

        struct BucketAcc {
            var day: String
            var hourIndex: Int
            var hourStart: String?
            var provider: String
            var model: String
            var input: Int64 = 0
            var cacheRead: Int64 = 0
            var cacheWrite: Int64 = 0
            var cacheWrite1h: Int64 = 0
            var output: Int64 = 0
            var reasoning: Int64 = 0
            var costUsd: Double = 0
            var records: Int = 0
            var unpricedRecords: Int = 0
            var unpricedTokens: Int64 = 0
            var providerReportedRecords: Int = 0
            var sessions = Set<String>()
        }

        var bucketMap: [String: BucketAcc] = [:]
        let isoFmt = ISO8601DateFormatter()
        isoFmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        func addToBucket(_ rec: HistoryRecord) {
            guard let day = dayFmt.day(forMs: rec.timestampMs) else { return }
            let hourIdx: Int
            let hourStart: String?
            if let since = window.sinceTimeMs {
                let idx = max(0, min(23, Int(floor((rec.timestampMs - since) / HistoryWindowSpec.hourMs))))
                hourIdx = idx
                hourStart = isoFmt.string(from: Date(timeIntervalSince1970: (since + Double(idx) * HistoryWindowSpec.hourMs) / 1000.0))
            } else {
                hourIdx = -1
                hourStart = nil
            }

            let key = "\(day)\0\(hourIdx)\0\(rec.provider.rawValue)\0\(rec.model)"
            let price = rates.price(rec)

            var acc = bucketMap[key] ?? BucketAcc(
                day: day,
                hourIndex: hourIdx,
                hourStart: hourStart,
                provider: rec.provider.rawValue,
                model: rec.model
            )
            acc.input += rec.inputTokens
            acc.cacheRead += rec.cacheReadTokens
            acc.cacheWrite += rec.cacheWriteTokens
            acc.cacheWrite1h += rec.cacheWrite1hTokens
            acc.output += rec.outputTokens
            acc.reasoning += rec.reasoningTokens
            acc.costUsd += price.costUsd
            acc.records += 1
            if price.costSource == .unpriced {
                acc.unpricedRecords += 1
                acc.unpricedTokens += rec.totalTokens
            } else if price.costSource == .providerReported {
                acc.providerReportedRecords += 1
            }
            if !rec.sessionId.isEmpty {
                acc.sessions.insert(rec.sessionId)
            }
            bucketMap[key] = acc
        }

        for rec in nonDeduped {
            addToBucket(rec)
        }
        for dk in dedupeOrder {
            if let entry = deduped[dk], entry.inWindow {
                addToBucket(entry.record)
            }
        }

        let buckets: [HistoryBucket] = bucketMap.values.map { acc in
            let source: HistoryCostSource
            if acc.unpricedRecords == acc.records {
                source = .unpriced
            } else if acc.providerReportedRecords == acc.records {
                source = .providerReported
            } else {
                source = .modelPriced
            }
            return HistoryBucket(
                day: acc.day,
                hourStart: acc.hourStart,
                provider: acc.provider,
                model: acc.model,
                input: acc.input,
                cacheRead: acc.cacheRead,
                cacheWrite: acc.cacheWrite,
                cacheWrite1h: acc.cacheWrite1h,
                output: acc.output,
                reasoning: acc.reasoning,
                costUsd: acc.costUsd,
                costSource: source,
                records: acc.records,
                unpricedRecords: acc.unpricedRecords,
                unpricedTokens: acc.unpricedTokens,
                sessions: acc.sessions.count
            )
        }.sorted { a, b in
            if a.day != b.day { return a.day < b.day }
            let ah = a.hourStart ?? ""
            let bh = b.hourStart ?? ""
            if ah != bh { return ah < bh }
            if a.provider != b.provider { return a.provider < b.provider }
            return a.model < b.model
        }

        // Build provider & model summaries.
        var byProviderModel: [String: [String: HistoryModelSummary]] = [:]
        var totalCost = 0.0
        var totalTokens: Int64 = 0
        var totalRecords = 0
        var unpricedRecords = 0
        var unpricedTokens: Int64 = 0

        for b in buckets {
            totalCost += b.costUsd
            totalTokens += b.totalTokens
            totalRecords += b.records
            unpricedRecords += b.unpricedRecords
            unpricedTokens += b.unpricedTokens

            var models = byProviderModel[b.provider] ?? [:]
            var m = models[b.model] ?? HistoryModelSummary(
                model: b.model,
                totalTokens: 0,
                inputTokens: 0,
                cacheReadTokens: 0,
                cacheWriteTokens: 0,
                cacheWrite1hTokens: 0,
                outputTokens: 0,
                reasoningTokens: 0,
                costUsd: 0,
                records: 0,
                unpricedRecords: 0,
                unpricedTokens: 0
            )
            m.totalTokens += b.totalTokens
            m.inputTokens += b.input
            m.cacheReadTokens += b.cacheRead
            m.cacheWriteTokens += b.cacheWrite
            m.cacheWrite1hTokens += b.cacheWrite1h
            m.outputTokens += b.output
            m.reasoningTokens += b.reasoning
            m.costUsd += b.costUsd
            m.records += b.records
            m.unpricedRecords += b.unpricedRecords
            m.unpricedTokens += b.unpricedTokens
            models[b.model] = m
            byProviderModel[b.provider] = models
        }

        let providers: [HistoryProviderSummary] = byProviderModel.map { provKey, modelMap in
            let sortedModels = modelMap.values.sorted { a, b in
                if a.costUsd != b.costUsd { return a.costUsd > b.costUsd }
                if a.totalTokens != b.totalTokens { return a.totalTokens > b.totalTokens }
                return a.model < b.model
            }
            let pName = ProviderID(rawValue: provKey)?.displayName ?? provKey.capitalized
            return HistoryProviderSummary(
                provider: provKey,
                displayName: pName,
                totalTokens: sortedModels.reduce(0) { $0 + $1.totalTokens },
                costUsd: sortedModels.reduce(0) { $0 + $1.costUsd },
                records: sortedModels.reduce(0) { $0 + $1.records },
                unpricedRecords: sortedModels.reduce(0) { $0 + $1.unpricedRecords },
                unpricedTokens: sortedModels.reduce(0) { $0 + $1.unpricedTokens },
                models: sortedModels
            )
        }.sorted { a, b in
            if a.costUsd != b.costUsd { return a.costUsd > b.costUsd }
            if a.totalTokens != b.totalTokens { return a.totalTokens > b.totalTokens }
            return a.provider < b.provider
        }

        // Build timeline points (24 hourly or 7/30 daily).
        let timeline = buildTimeline(buckets: buckets, window: window)
        let pricingInfo = HistoryPricingInfo(
            status: rates.status,
            knownModels: rates.count,
            fetchedAt: rates.fetchedAtMs.map { Date(timeIntervalSince1970: $0 / 1000.0) }
        )

        return HistorySummary(
            range: window.range,
            generatedAt: Date(),
            asOf: Date(timeIntervalSince1970: window.asOfMs / 1000.0),
            timeZone: window.timeZone.identifier,
            sinceDay: window.sinceDay,
            untilDay: window.untilDay,
            sinceTime: window.sinceTimeMs.map { Date(timeIntervalSince1970: $0 / 1000.0) },
            untilTime: window.untilTimeMs.map { Date(timeIntervalSince1970: $0 / 1000.0) },
            totalCostUsd: totalCost,
            totalTokens: totalTokens,
            totalRecords: totalRecords,
            unpricedRecords: unpricedRecords,
            unpricedTokens: unpricedTokens,
            unreadFiles: unreadFiles,
            filesRead: filesRead,
            filesTotal: filesTotal,
            scanDurationMs: scanDurationMs,
            pricing: pricingInfo,
            timeline: timeline,
            providers: providers,
            buckets: buckets
        )
    }

    private static func buildTimeline(buckets: [HistoryBucket], window: HistoryWindowSpec) -> [HistoryTimelinePoint] {
        let shortDayFmt = DateFormatter()
        shortDayFmt.locale = Locale(identifier: "en_US_POSIX")
        shortDayFmt.calendar = Calendar(identifier: .gregorian)
        shortDayFmt.timeZone = window.timeZone
        shortDayFmt.dateFormat = "MMM d"

        let parseDayFmt = DateFormatter()
        parseDayFmt.locale = Locale(identifier: "en_US_POSIX")
        parseDayFmt.calendar = Calendar(identifier: .gregorian)
        parseDayFmt.timeZone = window.timeZone
        parseDayFmt.dateFormat = "yyyy-MM-dd"

        if let since = window.sinceTimeMs {
            let hourFmt = DateFormatter()
            hourFmt.locale = Locale(identifier: "en_US_POSIX")
            hourFmt.calendar = Calendar(identifier: .gregorian)
            hourFmt.timeZone = window.timeZone
            hourFmt.dateFormat = "HH:mm"

            let fullHourFmt = DateFormatter()
            fullHourFmt.locale = Locale(identifier: "en_US_POSIX")
            fullHourFmt.calendar = Calendar(identifier: .gregorian)
            fullHourFmt.timeZone = window.timeZone
            fullHourFmt.dateFormat = "MMM d, HH:mm"

            var costs = [Double](repeating: 0, count: 24)
            var tokens = [Int64](repeating: 0, count: 24)
            var recs = [Int](repeating: 0, count: 24)
            var unpriced = [Int](repeating: 0, count: 24)

            for b in buckets {
                guard let hs = b.hourStart, let ms = HistoryFormat.parseISO8601Ms(hs) else { continue }
                let idx = max(0, min(23, Int(floor((ms - since) / HistoryWindowSpec.hourMs))))
                costs[idx] += b.costUsd
                tokens[idx] += b.totalTokens
                recs[idx] += b.records
                unpriced[idx] += b.unpricedRecords
            }

            return (0..<24).map { idx in
                let d = Date(timeIntervalSince1970: (since + Double(idx) * HistoryWindowSpec.hourMs) / 1000.0)
                return HistoryTimelinePoint(
                    id: "\(idx)",
                    label: fullHourFmt.string(from: d),
                    shortLabel: hourFmt.string(from: d),
                    costUsd: costs[idx],
                    totalTokens: tokens[idx],
                    records: recs[idx],
                    unpricedRecords: unpriced[idx]
                )
            }
        } else {
            let dayKeys = window.dayKeys()
            var byDay: [String: (cost: Double, tokens: Int64, recs: Int, unpriced: Int)] = [:]
            for b in buckets {
                var cur = byDay[b.day] ?? (0, 0, 0, 0)
                cur.cost += b.costUsd
                cur.tokens += b.totalTokens
                cur.recs += b.records
                cur.unpriced += b.unpricedRecords
                byDay[b.day] = cur
            }
            return dayKeys.map { dayKey in
                let cur = byDay[dayKey] ?? (0, 0, 0, 0)
                let label: String
                if let d = parseDayFmt.date(from: dayKey) {
                    label = shortDayFmt.string(from: d)
                } else {
                    label = dayKey
                }
                return HistoryTimelinePoint(
                    id: dayKey,
                    label: label,
                    shortLabel: label,
                    costUsd: cur.cost,
                    totalTokens: cur.tokens,
                    records: cur.recs,
                    unpricedRecords: cur.unpriced
                )
            }
        }
    }
}

// MARK: - Scanner Coordinator

final class HistoryScanner {
    private static let saveInterval: CFTimeInterval = 120
    private let lock = NSLock()
    private var cache: HistoryDiskCache?
    private var rates: RateTable?
    private var lastBatches: [(provider: ProviderID, records: [HistoryRecord])] = []
    private var lastSavedAt = CFAbsoluteTimeGetCurrent()
    private var unsavedChanges = false
    private var lastUnreadFiles = 0
    private var lastFilesRead = 0
    private var lastFilesTotal = 0

    func cachedSummary(for range: HistoryWindowRange) -> HistorySummary? {
        let disk = SummaryDiskCache.load(from: HistoryPaths.summaryCacheFileURL)
        return disk.summaries[range.rawValue]
    }

    /// Re-aggregates from in-memory scan results when the user toggles 24h / 7d / 30d.
    func reaggregateIfAvailable(range: HistoryWindowRange, asOf: Date = Date()) -> HistorySummary? {
        lock.lock()
        let batches = lastBatches
        let table = rates
        let unread = lastUnreadFiles
        let read = lastFilesRead
        let total = lastFilesTotal
        lock.unlock()
        guard !batches.isEmpty, let table else { return nil }
        let window = HistoryWindowSpec.build(range: range, asOf: asOf)
        return HistoryAggregator.aggregate(
            fileBatches: batches,
            window: window,
            rates: table,
            clampToAsOf: false,
            unreadFiles: unread,
            filesRead: read,
            filesTotal: total,
            scanDurationMs: 0
        )
    }

    func scan(
        config: Config,
        range: HistoryWindowRange,
        asOf: Date = Date(),
        timeZone: TimeZone = .current,
        clampToAsOf: Bool = false,
        allowNetwork: Bool = true,
        persistCache: Bool = true,
        onProgress: ((HistoryProgress) -> Void)? = nil
    ) -> HistorySummary {
        let startedAt = CFAbsoluteTimeGetCurrent()
        let dataDir = HistoryPaths.dataDirectory()
        let window = HistoryWindowSpec.build(range: range, asOf: asOf, timeZone: timeZone)
        let retentionCutoffMs = window.retentionCutoffMs

        // Load disk cache once per scanner instance.
        let diskCache: HistoryDiskCache
        lock.lock()
        let firstScan = cache == nil
        if let existing = cache {
            diskCache = existing
        } else {
            let loaded = HistoryDiskCache.load(from: HistoryPaths.cacheFileURL)
            cache = loaded
            diskCache = loaded
        }
        lock.unlock()

        // Fetch pricing table concurrently with local file scanning.
        let ratesGroup = DispatchGroup()
        var loadedRates = RateTable()
        ratesGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            loadedRates = RateTable.loadOrFetch(cacheDir: dataDir, allowNetwork: allowNetwork, now: asOf)
            ratesGroup.leave()
        }

        // 1. Discover transcript files across enabled providers.
        var transcriptWork: [(provider: ProviderID, entry: TranscriptFileEntry)] = []
        var unreadFiles = 0
        let zstdPath = HistoryPaths.zstdExecutable()

        if config.isEnabled(.claude) {
            for dir in ClaudeHistoryParser.directories(config: config) {
                let res = TranscriptReader.listFiles(in: dir, sinceMs: retentionCutoffMs)
                unreadFiles += res.failed
                for f in res.files where !f.isZst {
                    transcriptWork.append((.claude, f))
                }
            }
        }

        if config.isEnabled(.codex) {
            for dir in CodexHistoryParser.directories(config: config) {
                let res = TranscriptReader.listFiles(in: dir, sinceMs: retentionCutoffMs)
                unreadFiles += res.failed
                for f in res.files {
                    transcriptWork.append((.codex, f))
                }
            }
        }

        if config.isEnabled(.grok) {
            for dir in GrokHistoryParser.directories() {
                let res = TranscriptReader.listFiles(in: dir, sinceMs: retentionCutoffMs, exactFileName: GrokHistoryParser.fileName)
                unreadFiles += res.failed
                for f in res.files {
                    transcriptWork.append((.grok, f))
                }
            }
        }

        // Discover DB sources.
        var opencodeDBPaths: [String] = []
        if config.isEnabled(.opencode) {
            for dir in OpenCodeHistoryParser.dataDirectories() {
                for dbURL in OpenCodeHistoryParser.databaseFiles(in: dir) {
                    opencodeDBPaths.append(dbURL.path)
                }
            }
        }

        var antigravityDBPaths: [String] = []
        if config.isEnabled(.antigravity) {
            let roots = AntigravityHistoryParser.directories()
            let res = AntigravityHistoryParser.listDatabases(in: roots)
            unreadFiles += res.failed
            antigravityDBPaths = res.paths
        }

        let totalWorkCount = transcriptWork.count + opencodeDBPaths.count + antigravityDBPaths.count
        var processedCount = 0
        var filesRead = 0
        let progressLock = NSLock()

        func reportProgress(_ phase: String, didRead: Bool = false) {
            progressLock.lock()
            processedCount += 1
            if didRead { filesRead += 1 }
            let p = processedCount
            progressLock.unlock()
            onProgress?(HistoryProgress(filesProcessed: p, filesTotal: totalWorkCount, phase: phase))
        }

        // 2. Scan transcript files concurrently (max 4 at once, utility QoS).
        let stateLock = NSLock()
        var cacheDirty = false
        var transcriptBatches: [(provider: ProviderID, records: [HistoryRecord])] = []
        var activeTranscriptPaths = Set<String>()
        for item in transcriptWork { activeTranscriptPaths.insert(item.entry.path) }

        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 4
        opQueue.qualityOfService = .utility

        var scannedResults: [(provider: ProviderID, path: String, records: [HistoryRecord])] = []
        scannedResults.reserveCapacity(transcriptWork.count)

        for item in transcriptWork {
            opQueue.addOperation {
                autoreleasepool {
                    let provider = item.provider
                    let entry = item.entry

                    stateLock.lock()
                    let prev = diskCache.transcripts[entry.path]
                    stateLock.unlock()

                    if let prev, prev.provider == provider, prev.matches(entry) {
                        stateLock.lock()
                        scannedResults.append((provider, entry.path, prev.allRecords))
                        stateLock.unlock()
                        reportProgress("transcripts", didRead: false)
                        return
                    }

                    let prevPos: TranscriptPosition?
                    if let prev, prev.provider == provider, !entry.isZst, entry.size > prev.size {
                        prevPos = prev.position
                    } else {
                        prevPos = nil
                    }

                    guard let res = TranscriptReader.scan(entry: entry, provider: provider, previous: prevPos, zstdPath: zstdPath) else {
                        progressLock.lock()
                        unreadFiles += 1
                        progressLock.unlock()
                        if let prev, prev.provider == provider {
                            stateLock.lock()
                            scannedResults.append((provider, entry.path, prev.allRecords))
                            stateLock.unlock()
                        }
                        reportProgress("transcripts", didRead: false)
                        return
                    }

                    var combined: [HistoryRecord]
                    if res.resumed, let prev {
                        combined = prev.records + res.records
                    } else {
                        combined = res.records
                    }
                    let deduped = TranscriptReader.dedupeWithinFile(combined, provider: provider)
                    let retained = deduped.filter { $0.timestampMs >= retentionCutoffMs || $0.dedupeKey != nil }
                    let retainedTail = res.tailRecords.filter { $0.timestampMs >= retentionCutoffMs || $0.dedupeKey != nil }

                    let cachedEntry = CachedTranscriptFile(
                        provider: provider,
                        size: entry.size,
                        mtimeSec: entry.mtimeSec,
                        mtimeNsec: entry.mtimeNsec,
                        fileId: res.position.fileId,
                        resumeOffset: res.position.resumeOffset,
                        guardLength: res.position.guardLength,
                        guardHash: res.position.guardHash,
                        codexState: res.position.codexState,
                        records: retained,
                        tailRecords: retainedTail
                    )

                    stateLock.lock()
                    diskCache.transcripts[entry.path] = cachedEntry
                    cacheDirty = true
                    scannedResults.append((provider, entry.path, cachedEntry.allRecords))
                    // The first scan can take many minutes; checkpoint it so quitting doesn't start over.
                    if persistCache, CFAbsoluteTimeGetCurrent() - self.lastSavedAt > Self.saveInterval {
                        diskCache.save(to: HistoryPaths.cacheFileURL)
                        self.lastSavedAt = CFAbsoluteTimeGetCurrent()
                    }
                    stateLock.unlock()
                    reportProgress("transcripts", didRead: true)
                }
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()

        // Sort deterministically by path so Codex sharedSessions & dedupe ordering are stable.
        scannedResults.sort { $0.path < $1.path }
        for r in scannedResults {
            transcriptBatches.append((r.provider, r.records))
        }

        // Prune deleted / expired transcript entries from cache.
        for path in Array(diskCache.transcripts.keys) {
            if !activeTranscriptPaths.contains(path) {
                diskCache.transcripts.removeValue(forKey: path)
                cacheDirty = true
            }
        }

        // 3. Scan OpenCode SQLite DBs.
        var opencodeRecords: [HistoryRecord] = []
        let activeOCPaths = Set<String>(opencodeDBPaths)
        for path in opencodeDBPaths {
            let fp = OpenCodeHistoryParser.fingerprint(for: path)
            if let cached = diskCache.opencodeDBs[path],
               cached.fingerprint == fp,
               cached.coveredSinceMs <= retentionCutoffMs + 1000 {
                opencodeRecords.append(contentsOf: cached.records)
                reportProgress("opencode", didRead: false)
                continue
            }
            let res = OpenCodeHistoryParser.readDatabase(path: path, sinceMs: retentionCutoffMs)
            if res.failed {
                unreadFiles += 1
                if let cached = diskCache.opencodeDBs[path] {
                    opencodeRecords.append(contentsOf: cached.records)
                }
                reportProgress("opencode", didRead: false)
            } else {
                diskCache.opencodeDBs[path] = CachedOpenCodeDB(
                    fingerprint: res.fingerprint,
                    coveredSinceMs: retentionCutoffMs,
                    records: res.records
                )
                cacheDirty = true
                opencodeRecords.append(contentsOf: res.records)
                reportProgress("opencode", didRead: true)
            }
        }
        for path in Array(diskCache.opencodeDBs.keys) where !activeOCPaths.contains(path) {
            diskCache.opencodeDBs.removeValue(forKey: path)
            cacheDirty = true
        }
        if !opencodeRecords.isEmpty {
            transcriptBatches.append((.opencode, opencodeRecords))
        }

        // 4. Scan Antigravity SQLite DBs and resolve candidates across all DBs.
        var agDatasets: [AntigravityDBData] = []
        let activeAGPaths = Set<String>(antigravityDBPaths)
        for path in antigravityDBPaths {
            guard let fpInfo = AntigravityHistoryParser.fingerprint(for: path) else {
                unreadFiles += 1
                reportProgress("antigravity", didRead: false)
                continue
            }
            if let cached = diskCache.antigravityDBs[path], cached.fingerprint == fpInfo.fingerprint {
                if let d = cached.data { agDatasets.append(d) }
                reportProgress("antigravity", didRead: false)
                continue
            }
            // Skip reading untouched DBs older than the retention window.
            if fpInfo.mtimeMs < retentionCutoffMs {
                diskCache.antigravityDBs[path] = CachedAntigravityDB(fingerprint: fpInfo.fingerprint, mtimeMs: fpInfo.mtimeMs, data: nil)
                reportProgress("antigravity", didRead: false)
                continue
            }
            let res = AntigravityHistoryParser.readDatabase(path: path, mtimeMs: fpInfo.mtimeMs)
            if res.failed {
                unreadFiles += 1
                if let cached = diskCache.antigravityDBs[path], let d = cached.data {
                    agDatasets.append(d)
                }
                reportProgress("antigravity", didRead: false)
            } else {
                diskCache.antigravityDBs[path] = CachedAntigravityDB(
                    fingerprint: res.fingerprint,
                    mtimeMs: fpInfo.mtimeMs,
                    data: res.data
                )
                cacheDirty = true
                if let d = res.data { agDatasets.append(d) }
                reportProgress("antigravity", didRead: true)
            }
        }
        for path in Array(diskCache.antigravityDBs.keys) where !activeAGPaths.contains(path) {
            diskCache.antigravityDBs.removeValue(forKey: path)
            cacheDirty = true
        }
        if !agDatasets.isEmpty {
            let agRecords = AntigravityHistoryParser.resolveCandidates(agDatasets)
            transcriptBatches.append((.antigravity, agRecords))
        }

        // Wait for pricing table before aggregating.
        ratesGroup.wait()

        let durationMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000.0).rounded())
        let summary = HistoryAggregator.aggregate(
            fileBatches: transcriptBatches,
            window: window,
            rates: loadedRates,
            clampToAsOf: clampToAsOf,
            unreadFiles: unreadFiles,
            filesRead: filesRead,
            filesTotal: totalWorkCount,
            scanDurationMs: durationMs
        )

        lock.lock()
        self.rates = loadedRates
        self.lastBatches = transcriptBatches
        self.lastUnreadFiles = unreadFiles
        self.lastFilesRead = filesRead
        self.lastFilesTotal = totalWorkCount
        lock.unlock()

        if persistCache {
            // While the popover is open this runs every two minutes, and live logs always change a
            // little. Rewriting the whole cache each time isn't worth it: appended bytes are cheap to
            // read again, so small changes wait for the next interval.
            unsavedChanges = unsavedChanges || cacheDirty
            if unsavedChanges, firstScan || CFAbsoluteTimeGetCurrent() - lastSavedAt > Self.saveInterval {
                diskCache.save(to: HistoryPaths.cacheFileURL)
                lastSavedAt = CFAbsoluteTimeGetCurrent()
                unsavedChanges = false
            }
            // A summary anchored in the past (--as-of) must not become the app's launch view.
            if !clampToAsOf {
                var summaryCache = SummaryDiskCache.load(from: HistoryPaths.summaryCacheFileURL)
                summaryCache.summaries[range.rawValue] = summary
                summaryCache.save(to: HistoryPaths.summaryCacheFileURL)
            }
        }

        return summary
    }
}
