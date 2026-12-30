import AppKit
import Foundation
import ServiceManagement

final class Store: ObservableObject {
    private static let showPaceKey = "usageMeter.showPaceLines"
    private static let showMenuBarPercentKey = "usageMeter.showMenuBarPercent"
    private static let historyRangeKey = "usageMeter.historyRange"

    @Published private(set) var snapshot = UsageSnapshot(sections: [], generatedAt: Date())
    @Published private(set) var refreshing = false
    @Published private(set) var hasLoadedOnce = false
    @Published private(set) var historySummary: HistorySummary?
    @Published private(set) var historyScanning = false
    @Published private(set) var historyProgress: HistoryProgress?
    @Published var historyRange: HistoryWindowRange {
        didSet {
            UserDefaults.standard.set(historyRange.rawValue, forKey: Self.historyRangeKey)
        }
    }
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    @Published private(set) var now = Date()
    @Published private(set) var config: Config
    @Published var showPaceLines: Bool {
        didSet { UserDefaults.standard.set(showPaceLines, forKey: Self.showPaceKey) }
    }
    @Published var showMenuBarPercent: Bool {
        didSet { UserDefaults.standard.set(showMenuBarPercent, forKey: Self.showMenuBarPercentKey) }
    }
    @Published var isOpen = false {
        didSet {
            guard isOpen != oldValue else { return }
            schedulePolling()
            scheduleClock()
            scheduleHistoryPolling()
            if isOpen, !previewMode {
                if Date().timeIntervalSince(lastRefreshAt ?? .distantPast) > 15 {
                    refresh()
                }
                if Date().timeIntervalSince(lastHistoryScanAt ?? .distantPast) > 60 {
                    refreshHistory()
                }
            }
        }
    }

    var warnThreshold: Double { config.warnRemainingPercent }

    private let inventory = Inventory()
    private let historyScanner = HistoryScanner()
    private let queue = DispatchQueue(label: "usagemeter.refresh")
    private let historyQueue = DispatchQueue(label: "usagemeter.history", qos: .utility)
    private var pollTimer: Timer?
    private var historyTimer: Timer?
    private var clockTimer: Timer?
    private var lastRefreshAt: Date?
    private var lastHistoryScanAt: Date?
    private var previewMode = false
    private var pendingRefresh = false
    private var pendingHistoryRefresh = false

    init() {
        let loaded = Config.load()
        self.config = loaded

        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.showPaceKey) != nil {
            self.showPaceLines = defaults.bool(forKey: Self.showPaceKey)
        } else {
            self.showPaceLines = true
        }
        if defaults.object(forKey: Self.showMenuBarPercentKey) != nil {
            self.showMenuBarPercent = defaults.bool(forKey: Self.showMenuBarPercentKey)
        } else {
            self.showMenuBarPercent = loaded.showMenuBarPercent
        }
        if let rawRange = defaults.string(forKey: Self.historyRangeKey),
           let savedRange = HistoryWindowRange.parse(rawRange) {
            self.historyRange = savedRange
        } else {
            self.historyRange = .days7
        }
    }

    func start() {
        guard !previewMode else { return }
        schedulePolling()
        scheduleClock()
        scheduleHistoryPolling()
        refresh()

        let initialRange = historyRange
        historyQueue.async { [weak self] in
            guard let self else { return }
            if let cached = self.historyScanner.cachedSummary(for: initialRange) {
                DispatchQueue.main.async {
                    if self.historySummary == nil {
                        self.historySummary = cached
                    }
                }
            }
            DispatchQueue.main.async {
                self.refreshHistory()
            }
        }
    }

    /// Populate static data for offscreen previews without starting live polling.
    func show(_ snap: UsageSnapshot, history: HistorySummary? = nil) {
        previewMode = true
        pollTimer?.invalidate()
        pollTimer = nil
        historyTimer?.invalidate()
        historyTimer = nil
        clockTimer?.invalidate()
        clockTimer = nil
        snapshot = snap
        historySummary = history
        historyScanning = false
        historyProgress = nil
        hasLoadedOnce = true
        refreshing = false
        now = snap.generatedAt
    }

    func selectHistoryRange(_ range: HistoryWindowRange) {
        guard range != historyRange else { return }
        historyRange = range
        if previewMode {
            historySummary = HistorySummary.sample(range: range, now: now)
            return
        }
        historyQueue.async { [weak self] in
            guard let self else { return }
            if let quick = self.historyScanner.reaggregateIfAvailable(range: range) {
                DispatchQueue.main.async {
                    if self.historyRange == range {
                        self.historySummary = quick
                    }
                }
            } else if let cached = self.historyScanner.cachedSummary(for: range) {
                DispatchQueue.main.async {
                    if self.historyRange == range {
                        self.historySummary = cached
                    }
                }
                DispatchQueue.main.async {
                    self.refreshHistory()
                }
            } else {
                DispatchQueue.main.async {
                    self.refreshHistory()
                }
            }
        }
    }

    func refreshHistory(force: Bool = false) {
        guard !previewMode else { return }
        if historyScanning {
            if force { pendingHistoryRefresh = true }
            return
        }
        historyScanning = true
        let nextConfig = Config.load()
        let range = historyRange
        historyQueue.async { [weak self] in
            guard let self else { return }
            let scannedAt = Date()
            let summary = self.historyScanner.scan(
                config: nextConfig,
                range: range,
                asOf: scannedAt,
                allowNetwork: true,
                persistCache: true
            ) { progress in
                DispatchQueue.main.async {
                    self.historyProgress = progress
                }
            }
            DispatchQueue.main.async {
                self.historyScanning = false
                self.historyProgress = nil
                self.lastHistoryScanAt = scannedAt
                if self.historyRange == range {
                    self.historySummary = summary
                }
                if self.pendingHistoryRefresh {
                    self.pendingHistoryRefresh = false
                    self.refreshHistory()
                }
            }
        }
    }

    func refresh(force: Bool = false) {
        guard !previewMode else { return }
        if force {
            refreshHistory(force: true)
        }
        if refreshing {
            if force { pendingRefresh = true }
            return
        }
        refreshing = true
        let nextConfig = Config.load()
        config = nextConfig
        queue.async { [weak self] in
            guard let self else { return }
            let fetchedAt = Date()
            let snap = self.inventory.snapshot(config: nextConfig, now: fetchedAt)
            DispatchQueue.main.async {
                self.snapshot = snap
                self.hasLoadedOnce = true
                self.refreshing = false
                self.lastRefreshAt = fetchedAt
                self.now = fetchedAt
                self.launchAtLogin = SMAppService.mainApp.status == .enabled
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.refresh()
                }
            }
        }
    }

    func editConfig() {
        do {
            let url = try Config.ensureFile()
            NSWorkspace.shared.open(url)
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn't open config file"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    private func schedulePolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        guard !previewMode else { return }
        let interval = max(10, isOpen ? config.pollSecondsWhenOpen : config.pollSeconds)
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    private func scheduleHistoryPolling() {
        historyTimer?.invalidate()
        historyTimer = nil
        guard !previewMode, isOpen else { return }
        historyTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            self?.refreshHistory()
        }
    }

    private func scheduleClock() {
        clockTimer?.invalidate()
        clockTimer = nil
        guard !previewMode, isOpen else { return }
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.now = Date()
        }
    }

    deinit {
        pollTimer?.invalidate()
        historyTimer?.invalidate()
        clockTimer?.invalidate()
    }
}
