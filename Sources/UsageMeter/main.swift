import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var store: Store!
    private var statusBar: StatusBarController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        store = Store()
        statusBar = StatusBarController(store: store)
        store.start()
        if CommandLine.arguments.contains("--open") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.statusBar.show() }
        }
    }

    /// Launching Usage Meter again (Spotlight, `open -a "Usage Meter"`, Raycast) opens the popover.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        statusBar.show()
        return false
    }
}

enum CLI {
    static let usage = """
    UsageMeter                                               run the menu bar app
    UsageMeter status [--json]                               print current usage limits for every enabled provider
    UsageMeter usage [--json]                                alias for `status`
    UsageMeter history [24h|7d|30d] [--json] [--as-of ISO]   print token usage and cost from local logs (default: 7d)
    UsageMeter providers                                     list all supported providers and detected local accounts
    UsageMeter preview <out.png> [--sample]                  render the popover offscreen (--sample uses fixture data)
    UsageMeter selftest                                      run built-in history parser, cache, and pricing checks
    """

    static func run(_ args: [String]) -> Int32 {
        switch args.first {
        case "status", "usage":
            let config = Config.load()
            let snap = Inventory().snapshot(config: config)
            if args.contains("--json") {
                return printJSON(snap)
            }
            print(renderStatus(snap, warnBelow: config.warnRemainingPercent))
            return 0
        case "history":
            return runHistory(Array(args.dropFirst()))
        case "providers":
            let config = Config.load()
            let detected = Inventory().detectedProviders(config: config)
            print(renderProviders(detected, config: config))
            return 0
        case "preview":
            guard args.count >= 2 else { print(usage); return 2 }
            let useSample = args.contains("--sample")
            return Preview.render(to: args[1], sample: useSample)
        case "selftest":
            return SelfTest.run()
        default:
            print(usage)
            return args.first == "help" || args.first == "--help" ? 0 : 2
        }
    }

    private static func runHistory(_ args: [String]) -> Int32 {
        var range: HistoryWindowRange = .days7
        var asOf = Date()
        var clampToAsOf = false
        var asJSON = false

        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--json" {
                asJSON = true
            } else if arg == "--as-of" {
                guard i + 1 < args.count, let parsed = Format.parseISO8601(args[i + 1]) else {
                    FileHandle.standardError.write(Data("usage-meter: invalid --as-of timestamp\n".utf8))
                    return 2
                }
                asOf = parsed
                clampToAsOf = true
                i += 1
            } else if let parsedRange = HistoryWindowRange.parse(arg) {
                range = parsedRange
            } else {
                FileHandle.standardError.write(Data("usage-meter: unknown history argument '\(arg)'\n".utf8))
                return 2
            }
            i += 1
        }

        let config = Config.load()
        let scanner = HistoryScanner()
        let summary = scanner.scan(
            config: config,
            range: range,
            asOf: asOf,
            clampToAsOf: clampToAsOf,
            allowNetwork: true,
            persistCache: true
        )

        let secs = Double(summary.scanDurationMs) / 1000.0
        FileHandle.standardError.write(
            Data(String(format: "history: scanned %d/%d files in %.2fs (unread: %d, pricing: %@, models: %d)\n",
                        summary.filesRead, summary.filesTotal, secs, summary.unreadFiles,
                        summary.pricing.status, summary.pricing.knownModels).utf8)
        )

        if asJSON {
            return printJSONValue(summary)
        }
        print(renderHistory(summary))
        return 0
    }

    private static func renderHistory(_ summary: HistorySummary) -> String {
        let header = summary.range == .day24h
            ? "Usage (last 24h, at API prices)"
            : "Usage (\(summary.sinceDay) .. \(summary.untilDay), at API prices)"
        var lines: [String] = [
            header,
            "Total: \(HistoryFormat.cost(summary.totalCostUsd, unpriced: !summary.hasAnyPricedUsage && summary.totalTokens > 0)) · \(HistoryFormat.tokens(summary.totalTokens)) (\(summary.totalRecords) records)",
        ]
        if summary.providers.isEmpty {
            lines.append("No usage in this window.")
            return lines.joined(separator: "\n")
        }
        for p in summary.providers {
            lines.append("")
            lines.append("\(p.displayName.padding(toLength: 14, withPad: " ", startingAt: 0)) \(HistoryFormat.tokens(p.totalTokens).padding(toLength: 9, withPad: " ", startingAt: 0)) \(HistoryFormat.cost(p.costUsd, unpriced: p.isUnpriced))")
            for m in p.models {
                lines.append("  \(m.model.padding(toLength: 36, withPad: " ", startingAt: 0)) \(HistoryFormat.tokens(m.totalTokens).padding(toLength: 9, withPad: " ", startingAt: 0)) \(HistoryFormat.cost(m.costUsd, unpriced: m.isUnpriced))")
            }
        }
        var notes: [String] = []
        if summary.unpricedTokens > 0 {
            notes.append("\(HistoryFormat.tokens(summary.unpricedTokens)) unpriced")
        }
        if summary.unreadFiles > 0 {
            notes.append("\(summary.unreadFiles) unread file(s)")
        }
        if !notes.isEmpty {
            lines.append("")
            lines.append(notes.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }

    private static func printJSONValue<T: Encodable>(_ value: T) -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
    }

    private static func printJSON(_ snap: UsageSnapshot) -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(snap)
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
    }

    private static func renderStatus(_ snap: UsageSnapshot, warnBelow: Double) -> String {
        guard !snap.sections.isEmpty else {
            return "No signed-in providers detected."
        }
        var lines: [String] = []
        for section in snap.sections {
            let sectionMark = glyph(for: section.health(warnBelow: warnBelow))
            if lines.count > 0 { lines.append("") }
            lines.append("\(sectionMark) \(section.provider.displayName)")
            for account in section.accounts {
                let mark = glyph(for: account.health(warnBelow: warnBelow))
                let meta = [account.label, account.plan].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
                let header = meta.isEmpty ? "  \(mark) default" : "  \(mark) \(meta)"
                lines.append(header)
                if account.windows.isEmpty {
                    let message = account.verifyAccount ? "verify account to view usage" : (account.error ?? "no usage reported")
                    lines.append("      \(message)")
                } else {
                    for w in account.windows {
                        let name = w.groupName.map { "\($0) / \(w.label)" } ?? w.label
                        let reset = Format.resetIn(until: w.resetsAt, now: snap.generatedAt).map { "  resets in \($0)" } ?? ""
                        lines.append("      \(name.padding(toLength: 32, withPad: " ", startingAt: 0)) \(String(format: "%3d", w.remainingPercent))% left\(reset)")
                    }
                    if let error = account.error, !error.isEmpty {
                        lines.append("      error: \(error)")
                    }
                }
                if let extra = account.extraSummary, !extra.isEmpty {
                    lines.append("      \(extra)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func renderProviders(
        _ detected: [(provider: ProviderID, accounts: [(label: String?, source: String)])],
        config: Config
    ) -> String {
        var lines: [String] = []
        for entry in detected {
            let enabled = config.isEnabled(entry.provider) ? "enabled" : "disabled"
            lines.append("\(entry.provider.displayName)  (\(enabled))")
            if entry.accounts.isEmpty {
                lines.append("  ○ none detected")
            } else {
                for acct in entry.accounts {
                    let label = acct.label ?? "default"
                    lines.append("  ● \(label)  [\(acct.source)]")
                }
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func glyph(for health: QuotaHealth) -> String {
        switch health {
        case .ok: return "●"
        case .warn: return "▲"
        case .failing: return "✖"
        case .off: return "○"
        }
    }
}

/// Offscreen render of the popover, for checking layout without clicking the menu bar.
enum Preview {
    static func render(to path: String, sample: Bool = false) -> Int32 {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = NSAppearance(named: .darkAqua)

        let store = Store()
        let snap = sample ? UsageSnapshot.sample() : Inventory().snapshot(config: .load())
        let history: HistorySummary?
        if sample {
            history = HistorySummary.sample(range: store.historyRange, now: snap.generatedAt)
        } else {
            history = HistoryScanner().scan(config: .load(), range: store.historyRange, allowNetwork: true, persistCache: true)
        }
        store.show(snap, history: history)
        let root = RootView(store: store, maxHeight: 2000)
        let host = NSHostingView(rootView: root)
        let window = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 388, height: 800),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = app.appearance
        window.contentView = host
        // Let SwiftUI measure, publish the content height, and lay out again.
        for _ in 0..<4 {
            host.layoutSubtreeIfNeeded()
            window.setContentSize(host.fittingSize)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        }
        let bounds = host.bounds
        guard let rep = host.bitmapImageRepForCachingDisplay(in: bounds) else { return 1 }
        host.cacheDisplay(in: bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do {
            try png.write(to: URL(fileURLWithPath: path))
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            return 1
        }
        print("Wrote \(path) (\(Int(bounds.width))x\(Int(bounds.height)))")
        return 0
    }
}

Theme.registerFonts()

let arguments = Array(CommandLine.arguments.dropFirst()).filter { !$0.hasPrefix("-psn_") && $0 != "--open" }
if let first = arguments.first, !first.hasPrefix("-") {
    exit(CLI.run(arguments))
}

// One instance only. `open -a "Usage Meter"` reaches the running copy via applicationShouldHandleReopen;
// a second copy started straight from the binary just exits.
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
