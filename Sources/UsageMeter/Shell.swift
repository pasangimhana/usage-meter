import Darwin
import Foundation

struct ShellResult {
    let status: Int32
    let out: String
    let err: String
    let timedOut: Bool

    var ok: Bool { status == 0 && !timedOut }

    /// The most useful single line to show a person: stderr if there is any, otherwise stdout.
    var message: String {
        if timedOut { return "timed out" }
        let e = err.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = e.isEmpty ? out.trimmingCharacters(in: .whitespacesAndNewlines) : e
        return text.split(separator: "\n").last.map(String.init) ?? "exit \(status)"
    }
}

enum Shell {
    private static let maxOutputBytes = 512 * 1024

    static var searchDirs: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/.local/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.antigravity/bin",
            "\(home)/.bun/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
    }

    static func which(_ name: String, extraDirs: [String] = []) -> String? {
        let fm = FileManager.default
        if name.contains("/") {
            let expanded = expandTilde(name)
            return fm.isExecutableFile(atPath: expanded) ? expanded : nil
        }
        var seen = Set<String>()
        let envDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for dir in (extraDirs + searchDirs + envDirs) {
            let expanded = expandTilde(dir)
            guard !expanded.isEmpty, seen.insert(expanded).inserted else { continue }
            let candidate = URL(fileURLWithPath: expanded).appendingPathComponent(name).path
            if fm.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }

    /// Runs a program to completion. Both pipes drain concurrently so large output can't deadlock.
    /// Output is capped at 512 KB. Supports early termination via `stopWhen` and kills on timeout.
    @discardableResult
    static func run(
        _ executable: String,
        _ arguments: [String],
        env: [String: String]? = nil,
        cwd: String? = nil,
        timeout: TimeInterval = 25,
        stopWhen: ((String) -> Bool)? = nil
    ) -> ShellResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        if let env {
            process.environment = env
        } else {
            var inherited = ProcessInfo.processInfo.environment
            let existing = (inherited["PATH"] ?? "").split(separator: ":").map(String.init)
            var merged: [String] = []
            var seen = Set<String>()
            for dir in (searchDirs + existing) {
                guard !dir.isEmpty, seen.insert(dir).inserted else { continue }
                merged.append(dir)
            }
            inherited["PATH"] = merged.joined(separator: ":")
            process.environment = inherited
        }

        if let cwd {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exitSemaphore.signal() }

        do {
            try process.run()
        } catch {
            return ShellResult(
                status: -1,
                out: "",
                err: "\(executable): \(error.localizedDescription)",
                timedOut: false
            )
        }

        let lock = NSLock()
        var outData = Data()
        var errData = Data()
        var stoppedEarly = false

        let readGroup = DispatchGroup()
        let drain: (FileHandle, Bool) -> Void = { handle, isStdout in
            defer { readGroup.leave() }
            let fd = handle.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count <= 0 {
                    if count < 0 && errno == EINTR { continue }
                    break
                }
                var shouldStop = false
                var snapshot: String?
                lock.lock()
                if isStdout {
                    let remaining = max(0, maxOutputBytes - outData.count)
                    if remaining > 0 {
                        outData.append(contentsOf: buffer.prefix(min(count, remaining)))
                    }
                    if stopWhen != nil && !stoppedEarly {
                        snapshot = String(decoding: outData, as: UTF8.self)
                    }
                } else {
                    let remaining = max(0, maxOutputBytes - errData.count)
                    if remaining > 0 {
                        errData.append(contentsOf: buffer.prefix(min(count, remaining)))
                    }
                    if stopWhen != nil && !stoppedEarly {
                        snapshot = String(decoding: errData, as: UTF8.self)
                    }
                }
                lock.unlock()

                if let stopWhen, let text = snapshot, stopWhen(text) {
                    lock.lock()
                    if !stoppedEarly {
                        stoppedEarly = true
                        shouldStop = true
                    }
                    lock.unlock()
                }
                if shouldStop {
                    terminateProcess(process)
                }
            }
        }

        readGroup.enter()
        DispatchQueue.global(qos: .utility).async { drain(outPipe.fileHandleForReading, true) }
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async { drain(errPipe.fileHandleForReading, false) }

        var timedOut = false
        if exitSemaphore.wait(timeout: .now() + timeout) == .timedOut {
            lock.lock()
            let wasStopped = stoppedEarly
            lock.unlock()
            if !wasStopped { timedOut = true }
            terminateProcess(process)
            if exitSemaphore.wait(timeout: .now() + 1.0) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + 1.0)
            }
        }

        process.waitUntilExit()
        // Wait briefly for readers to hit EOF without hanging forever on inherited grandchild FDs.
        _ = readGroup.wait(timeout: .now() + 1.0)

        lock.lock()
        let finalOut = String(decoding: outData, as: UTF8.self)
        let finalErr = String(decoding: errData, as: UTF8.self)
        lock.unlock()

        return ShellResult(
            status: process.terminationStatus,
            out: finalOut,
            err: finalErr,
            timedOut: timedOut
        )
    }

    private static func terminateProcess(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
    }
}

enum Keychain {
    /// Checks existence WITHOUT `-w` so macOS never triggers an interactive password dialog if absent.
    static func exists(service: String, account: String? = nil) -> Bool {
        var args = ["find-generic-password", "-s", service]
        if let account, !account.isEmpty {
            args.append(contentsOf: ["-a", account])
        }
        let result = Shell.run("/usr/bin/security", args, timeout: 4)
        return result.ok
    }

    static func read(service: String, account: String? = nil) -> String? {
        guard exists(service: service, account: account) else { return nil }
        var args = ["find-generic-password", "-s", service]
        if let account, !account.isEmpty {
            args.append(contentsOf: ["-a", account])
        }
        args.append("-w")
        let result = Shell.run("/usr/bin/security", args, timeout: 4)
        guard result.ok else { return nil }
        let trimmed = result.out.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct HTTPResponse {
    let status: Int
    let data: Data
}

enum HTTP {
    static func send(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 10
    ) -> HTTPResponse? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let semaphore = DispatchSemaphore(value: 0)
        var captured: HTTPResponse?

        let task = session.dataTask(with: request) { data, response, error in
            defer { semaphore.signal() }
            guard error == nil, let http = response as? HTTPURLResponse else { return }
            captured = HTTPResponse(status: http.statusCode, data: data ?? Data())
        }
        task.resume()

        if semaphore.wait(timeout: .now() + timeout + 1.0) == .timedOut {
            task.cancel()
            return nil
        }
        return captured
    }
}

enum OpenBotSupport {
    static var appSupportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OpenBot")
    }

    /// Scans `~/Library/Application Support/OpenBot/provider-runtimes/<provider>/darwin-{arm64,x64}/<version>/bin/<binaryName ?? provider>`,
    /// returning the executable from the highest semver folder.
    static func managedExecutable(provider: String, binaryName: String? = nil) -> String? {
        let fm = FileManager.default
        let exeName = binaryName ?? provider
        let runtimeBase = appSupportDir.appendingPathComponent("provider-runtimes/\(provider)")
        #if arch(arm64)
        let archDirs = ["darwin-arm64", "darwin-x64"]
        #else
        let archDirs = ["darwin-x64", "darwin-arm64"]
        #endif

        for arch in archDirs {
            let archURL = runtimeBase.appendingPathComponent(arch)
            guard let versions = try? fm.contentsOfDirectory(
                at: archURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            let candidates: [(version: [Int], path: String)] = versions.compactMap { dir in
                guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
                let exePath = dir.appendingPathComponent("bin/\(exeName)").path
                guard fm.isExecutableFile(atPath: exePath) else { return nil }
                let parts = parseSemver(dir.lastPathComponent)
                return (parts, exePath)
            }

            if let best = candidates.max(by: { compareSemver($0.version, $1.version) < 0 }) {
                return best.path
            }
        }
        return nil
    }

    /// Reads `~/Library/Application Support/OpenBot/openbot-provider-accounts-v1.json` and returns matching entries
    /// whose `provider-accounts/<id>` directory exists.
    static func storedAccounts(for provider: String) -> [(id: String, label: String?, homeDir: URL)] {
        let fm = FileManager.default
        let indexURL = appSupportDir.appendingPathComponent("openbot-provider-accounts-v1.json")
        guard let data = try? Data(contentsOf: indexURL),
              let parsed = try? JSONDecoder().decode(StoredAccountsFile.self, from: data)
        else { return [] }

        let accountsRoot = appSupportDir.appendingPathComponent("provider-accounts")
        var result: [(id: String, label: String?, homeDir: URL)] = []
        for entry in parsed.accounts where entry.provider == provider {
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let homeDir = accountsRoot.appendingPathComponent(id)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: homeDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let trimmedLabel = entry.label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (trimmedLabel?.isEmpty == false) ? trimmedLabel : nil
            result.append((id: id, label: label, homeDir: homeDir))
        }
        return result
    }

    private struct StoredAccountsFile: Decodable {
        struct Entry: Decodable {
            let id: String
            let provider: String
            let label: String?
        }
        let accounts: [Entry]
    }

    private static func parseSemver(_ text: String) -> [Int] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "v" || $0 == "V" })
        let core = cleaned.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: true).first ?? Substring()
        let nums = core.split(separator: ".").compactMap { Int($0) }
        return nums.isEmpty ? [0] : nums
    }

    private static func compareSemver(_ a: [Int], _ b: [Int]) -> Int {
        let count = max(a.count, b.count)
        for i in 0..<count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv { return av < bv ? -1 : 1 }
        }
        return 0
    }
}
