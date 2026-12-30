import Foundation

final class Inventory {
    private let collectors: [ProviderCollector] = [
        AntigravityProvider(),
        OpenCodeProvider(),
        ClaudeProvider(),
        CodexProvider(),
        CursorProvider(),
        KimiProvider(),
        GrokProvider(),
    ]

    private let lock = NSLock()
    private var lastGoodAccounts: [String: AccountSnapshot] = [:]

    func snapshot(config: Config = .load(), now: Date = Date()) -> UsageSnapshot {
        let enabled = collectors.filter { config.isEnabled($0.id) }
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        let resultsLock = NSLock()
        var results: [ProviderID: [AccountSnapshot]] = [:]

        for collector in enabled {
            group.enter()
            queue.async {
                let accounts = collector.collect(config: config, now: now)
                resultsLock.lock()
                results[collector.id] = accounts
                resultsLock.unlock()
                group.leave()
            }
        }

        group.wait()

        var sections: [ProviderSectionSnapshot] = []
        let sortedIDs = results.keys.sorted { $0.order < $1.order }

        lock.lock()
        for providerID in sortedIDs {
            guard let rawAccounts = results[providerID], !rawAccounts.isEmpty else { continue }
            let merged = rawAccounts.map { applyCacheLocked($0) }
            sections.append(ProviderSectionSnapshot(provider: providerID, accounts: merged))
        }
        lock.unlock()

        return UsageSnapshot(sections: sections, generatedAt: now)
    }

    func detectedProviders(config: Config = .load()) -> [(provider: ProviderID, accounts: [(label: String?, source: String)])] {
        ProviderID.allCases
            .sorted { $0.order < $1.order }
            .map { providerID in
                let accounts = collectors.first(where: { $0.id == providerID })?.detectAccounts(config: config) ?? []
                return (provider: providerID, accounts: accounts)
            }
    }

    private func applyCacheLocked(_ account: AccountSnapshot) -> AccountSnapshot {
        if !account.windows.isEmpty && account.error == nil {
            lastGoodAccounts[account.id] = account
            return account
        }

        if account.windows.isEmpty,
           let error = account.error,
           !account.verifyAccount,
           isTransientError(error),
           let previous = lastGoodAccounts[account.id] {
            var preserved = previous
            preserved.error = error
            preserved.label = account.label ?? previous.label
            preserved.source = account.source
            return preserved
        }

        return account
    }

    private func isTransientError(_ error: String) -> Bool {
        let lower = error.lowercased()
        let markers = [
            "network",
            "timeout",
            "timed out",
            "rate-limit",
            "rate limit",
            "http 429",
            "http 5",
            "offline",
            "unreachable",
            "connection",
            "temporary",
            "could not connect",
            "failed to reach",
        ]
        return markers.contains { lower.contains($0) }
    }
}
