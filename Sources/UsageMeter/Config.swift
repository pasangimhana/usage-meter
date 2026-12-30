import Foundation

/// `~/.config/usage-meter/config.json`. Every field is optional; missing fields use the defaults below.
struct Config: Codable {
    var enabledProviders: [String]
    var pollSeconds: Double
    var pollSecondsWhenOpen: Double
    var warnRemainingPercent: Double
    var showMenuBarPercent: Bool
    var discoverExtraAccounts: Bool
    var antigravityCli: String?
    var opencodeApiKey: String?
    var codexHomes: [String]
    var claudeConfigDirs: [String]

    static let defaults = Config(
        enabledProviders: ProviderID.allCases.map(\.rawValue),
        pollSeconds: 180,
        pollSecondsWhenOpen: 45,
        warnRemainingPercent: 25,
        showMenuBarPercent: false,
        discoverExtraAccounts: true,
        antigravityCli: nil,
        opencodeApiKey: nil,
        codexHomes: [],
        claudeConfigDirs: []
    )

    static let url = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/usage-meter/config.json")

    static func load() -> Config {
        guard let data = try? Data(contentsOf: url) else { return .defaults }
        do {
            return try JSONDecoder().decode(Partial.self, from: data).merged()
        } catch {
            FileHandle.standardError.write(Data("usage-meter: ignoring invalid \(url.path): \(error)\n".utf8))
            return .defaults
        }
    }

    /// Writes the defaults out if there's no config yet, so "Edit Config" always opens something.
    static func ensureFile() throws -> URL {
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(Config.defaults).write(to: url)
        }
        return url
    }

    func isEnabled(_ provider: ProviderID) -> Bool {
        enabledProviders.contains { $0.lowercased() == provider.rawValue }
    }

    private struct Partial: Codable {
        var enabledProviders: [String]?
        var pollSeconds: Double?
        var pollSecondsWhenOpen: Double?
        var warnRemainingPercent: Double?
        var showMenuBarPercent: Bool?
        var discoverExtraAccounts: Bool?
        var antigravityCli: String?
        var opencodeApiKey: String?
        var codexHomes: [String]?
        var claudeConfigDirs: [String]?

        func merged() -> Config {
            let d = Config.defaults
            let clampedWarn = min(95, max(1, warnRemainingPercent ?? d.warnRemainingPercent))
            return Config(
                enabledProviders: enabledProviders ?? d.enabledProviders,
                pollSeconds: max(15, pollSeconds ?? d.pollSeconds),
                pollSecondsWhenOpen: max(10, pollSecondsWhenOpen ?? d.pollSecondsWhenOpen),
                warnRemainingPercent: clampedWarn,
                showMenuBarPercent: showMenuBarPercent ?? d.showMenuBarPercent,
                discoverExtraAccounts: discoverExtraAccounts ?? d.discoverExtraAccounts,
                antigravityCli: antigravityCli ?? d.antigravityCli,
                opencodeApiKey: opencodeApiKey ?? d.opencodeApiKey,
                codexHomes: codexHomes ?? d.codexHomes,
                claudeConfigDirs: claudeConfigDirs ?? d.claudeConfigDirs
            )
        }
    }
}

func expandTilde(_ path: String) -> String { (path as NSString).expandingTildeInPath }
