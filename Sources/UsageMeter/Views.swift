import AppKit
import SwiftUI

// MARK: - Root

struct RootView: View {
    @ObservedObject var store: Store
    var maxHeight: CGFloat = 640
    @State private var contentHeight: CGFloat = 320

    var body: some View {
        VStack(spacing: 0) {
            Header(store: store)
            Rule()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if !store.hasLoadedOnce && store.refreshing {
                            LoadingStateView()
                        } else if store.hasLoadedOnce && store.snapshot.sections.isEmpty {
                            EmptyStateView(store: store)
                        } else {
                            if store.snapshot.sections.count >= 2 {
                                OverviewRingsSection(
                                    sections: store.snapshot.sections,
                                    showPace: store.showPaceLines,
                                    now: store.now
                                ) { id in
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        proxy.scrollTo(id, anchor: .top)
                                    }
                                }
                            }
                            UsageHistoryCard(store: store)
                            ForEach(store.snapshot.sections) { section in
                                ProviderSectionView(
                                    section: section,
                                    showPace: store.showPaceLines,
                                    warnBelow: store.warnThreshold,
                                    now: store.now
                                )
                                .id(section.id)
                            }
                        }
                    }
                    .padding(12)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: HeightKey.self, value: g.size.height)
                    })
                }
                .frame(height: min(max(contentHeight, 88), maxHeight))
                .onPreferenceChange(HeightKey.self) { contentHeight = $0 }
            }
        }
        .frame(width: 388)
        .font(Theme.sans(13))
        .foregroundStyle(Theme.text)
        .tint(Theme.ink)
        .background(Theme.bg)
        .environment(\.colorScheme, .dark)
    }
}

private struct HeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

// MARK: - Header

struct Header: View {
    @ObservedObject var store: Store

    var body: some View {
        HStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("Usage Meter")
                    .font(Theme.sans(13.5, .semibold))
                    .tracking(-0.2)
                if store.hasLoadedOnce {
                    Text("Updated \(Format.relativeAge(since: store.snapshot.generatedAt, now: store.now))")
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.t3)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Button {
                store.showPaceLines.toggle()
            } label: {
                Image(systemName: store.showPaceLines ? "eye" : "eye.slash")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(IconButtonStyle(active: store.showPaceLines))
            .help(store.showPaceLines ? "Hide pace ticks" : "Show pace ticks")

            Button {
                store.refresh(force: true)
            } label: {
                if store.refreshing {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.72)
                } else {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .buttonStyle(IconButtonStyle())
            .help("Refresh usage")

            Menu {
                Toggle("Show Pace Lines", isOn: $store.showPaceLines)
                Toggle("Show Lowest % in Menu Bar", isOn: $store.showMenuBarPercent)
                Toggle("Launch at Login", isOn: Binding(
                    get: { store.launchAtLogin },
                    set: { _ in store.toggleLaunchAtLogin() }
                ))
                Divider()
                Button("Edit Config…") { store.editConfig() }
                Divider()
                Button("Quit Usage Meter") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 13))
            }
            .menuStyle(.button)
            .buttonStyle(IconButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - States

private struct LoadingStateView: View {
    var body: some View {
        Card {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading usage limits…")
                    .font(Theme.sans(12))
                    .foregroundStyle(Theme.t2)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 18)
        }
    }
}

private struct EmptyStateView: View {
    @ObservedObject var store: Store

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                Text("No providers detected")
                    .font(Theme.sans(12.5, .semibold))
                    .foregroundStyle(Theme.text)
                Text("Sign in to Antigravity, OpenCode, Claude, Codex, Cursor, Kimi, or Grok on this Mac, or add an API key in config.")
                    .font(Theme.sans(11.5))
                    .foregroundStyle(Theme.t2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Edit Config…") { store.editConfig() }
                        .buttonStyle(SecondaryButtonStyle())
                    Button("Refresh") { store.refresh(force: true) }
                        .buttonStyle(PrimaryButtonStyle())
                }
                .padding(.top, 2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Shared Chrome

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 9).fill(Theme.card))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.line))
    }
}

struct PlanBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(Theme.sans(9.5, .medium))
            .foregroundStyle(Theme.t2)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Theme.ink.opacity(0.08)))
            .lineLimit(1)
    }
}

// MARK: - Overview Rings

struct OverviewRingsSection: View {
    let sections: [ProviderSectionSnapshot]
    let showPace: Bool
    let now: Date
    let onSelect: (String) -> Void

    var body: some View {
        Card {
            let columns = sections.count <= 4
                ? Array(repeating: GridItem(.flexible(), spacing: 4), count: sections.count)
                : Array(repeating: GridItem(.flexible(), spacing: 2), count: min(sections.count, 5))
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(sections) { section in
                    OverviewRingTile(section: section, showPace: showPace, now: now) {
                        onSelect(section.id)
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)
        }
    }
}

private struct OverviewRingTile: View {
    let section: ProviderSectionSnapshot
    let showPace: Bool
    let now: Date
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let pct = section.bindingRemainingPercent
        Button(action: action) {
            VStack(spacing: 4) {
                UsageRingView(
                    windows: section.primaryAccount?.ringWindows ?? [],
                    showPace: showPace,
                    now: now,
                    size: 34,
                    centerLabel: section.provider.shortMark
                )
                VStack(spacing: 1) {
                    Text(section.provider.displayName)
                        .font(Theme.sans(10, .medium))
                        .foregroundStyle(Theme.t2)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(pct.map { "\($0)%" } ?? "—")
                        .font(Theme.mono(10.5))
                        .monospacedDigit()
                        .foregroundStyle(pct == 0 ? Theme.danger : pct == nil ? Theme.t3 : Theme.text)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .padding(.horizontal, 2)
            .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? Theme.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(tooltip(for: section))
    }

    private func tooltip(for section: ProviderSectionSnapshot) -> String {
        guard let primary = section.primaryAccount else { return section.provider.displayName }
        if primary.windows.isEmpty {
            return "\(section.provider.displayName) — \(primary.error ?? "No usage reported")"
        }
        let summary = primary.windows.map { "\($0.label) \($0.remainingPercent)%" }.joined(separator: " · ")
        return "\(section.provider.displayName): \(summary)"
    }
}

// MARK: - Provider Section

struct ProviderSectionView: View {
    let section: ProviderSectionSnapshot
    let showPace: Bool
    let warnBelow: Double
    let now: Date

    var body: some View {
        let primary = section.primaryAccount
        let single = section.accounts.count == 1 ? primary : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                StatusDot(health: section.health(warnBelow: warnBelow))
                    .frame(width: 10)
                Text(section.provider.displayName)
                    .font(Theme.sans(12, .semibold))
                    .foregroundStyle(Theme.text)
                    .tracking(-0.1)
                if let account = single {
                    if let label = account.label, !label.isEmpty {
                        Text(label)
                            .font(Theme.sans(11))
                            .foregroundStyle(Theme.t2)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let plan = account.plan, !plan.isEmpty {
                        PlanBadge(text: plan)
                    }
                } else if section.accounts.count > 1 {
                    Text("\(section.accounts.count) accounts")
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.t3)
                }
                Spacer(minLength: 6)
                if let primary {
                    UsageRingView(
                        windows: primary.ringWindows,
                        showPace: showPace,
                        now: now,
                        size: 18
                    )
                }
            }
            .padding(.horizontal, 4)

            Card {
                if section.accounts.count > 1 {
                    MultiAccountListView(
                        accounts: section.accounts,
                        showPace: showPace,
                        warnBelow: warnBelow,
                        now: now
                    )
                } else if let account = primary {
                    SingleAccountBodyView(account: account, showPace: showPace, now: now)
                }
            }
        }
    }
}

// MARK: - Single Account

private struct SingleAccountBodyView: View {
    let account: AccountSnapshot
    let showPace: Bool
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if account.windows.isEmpty {
                UnavailableRow(account: account)
            } else if account.windows.contains(where: { $0.groupName != nil }) {
                GroupedWindowsView(windows: account.windows, showPace: showPace, now: now)
            } else {
                FlatMetersView(windows: account.windows, showPace: showPace, now: now)
            }

            if hasFooter {
                Rule()
                AccountFooterView(account: account)
            }
        }
    }

    private var hasFooter: Bool {
        if let extra = account.extraSummary, !extra.isEmpty { return true }
        if !account.windows.isEmpty && (account.verifyAccount || !(account.error ?? "").isEmpty) { return true }
        return false
    }
}

private struct GroupedWindowsView: View {
    let windows: [UsageWindow]
    let showPace: Bool
    let now: Date

    private struct WindowGroup: Identifiable {
        let name: String
        let windows: [UsageWindow]
        var id: String { name }
    }

    private var groups: [WindowGroup] {
        var order: [String] = []
        var map: [String: [UsageWindow]] = [:]
        for w in windows {
            let key = w.groupName ?? "Limits"
            if map[key] == nil {
                order.append(key)
                map[key] = []
            }
            map[key]?.append(w)
        }
        return order.map { WindowGroup(name: $0, windows: map[$0] ?? []) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 { Rule() }
                VStack(alignment: .leading, spacing: 7) {
                    Text(group.name)
                        .font(Theme.sans(11.5, .medium))
                        .foregroundStyle(Theme.text)
                    VStack(spacing: 6) {
                        ForEach(group.windows) { w in
                            CompactWindowRow(window: w, showPace: showPace, now: now)
                        }
                    }
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 9)
            }
        }
    }
}

private struct CompactWindowRow: View {
    let window: UsageWindow
    let showPace: Bool
    let now: Date

    var body: some View {
        let reset = Format.resetIn(until: window.resetsAt, now: now)
        HStack(spacing: 8) {
            Text(window.label)
                .font(Theme.sans(11))
                .foregroundStyle(Theme.t2)
                .lineLimit(1)
                .frame(width: 58, alignment: .leading)

            UsageBarView(window: window, showPace: showPace, now: now)

            Text("\(window.remainingPercent)% left")
                .font(Theme.mono(11))
                .monospacedDigit()
                .foregroundStyle(window.remainingPercent == 0 ? Theme.danger : Theme.text)
                .lineLimit(1)
                .frame(width: 68, alignment: .trailing)

            Text(reset ?? "—")
                .font(Theme.mono(10.5))
                .monospacedDigit()
                .foregroundStyle(Theme.t3)
                .frame(width: 52, alignment: .trailing)
                .help(Format.resetAt(window.resetsAt) ?? "")
        }
    }
}

private struct FlatMetersView: View {
    let windows: [UsageWindow]
    let showPace: Bool
    let now: Date

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(windows.enumerated()), id: \.element.id) { index, w in
                if index > 0 { Rule().padding(.horizontal, 11) }
                FlatMeterRow(window: w, showPace: showPace, now: now)
            }
        }
    }
}

private struct FlatMeterRow: View {
    let window: UsageWindow
    let showPace: Bool
    let now: Date

    var body: some View {
        let reset = Format.resetIn(until: window.resetsAt, now: now)
        let delta = showPace ? window.paceDeltaPercent(now: now) : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(window.remainingPercent)%")
                    .font(Theme.mono(14.5))
                    .monospacedDigit()
                    .foregroundStyle(window.remainingPercent == 0 ? Theme.danger : Theme.text)
                Text("\(displayLabel(window)) left")
                    .font(Theme.sans(11.5, .medium))
                    .foregroundStyle(Theme.t2)
                    .lineLimit(1)
                if let delta {
                    Text(formatDelta(delta))
                        .font(Theme.mono(10))
                        .monospacedDigit()
                        .foregroundStyle(Theme.t3)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.ink.opacity(0.06)))
                        .help("Remaining vs even pace across this window")
                }
                Spacer(minLength: 6)
                if let reset {
                    Text("Resets in \(reset)")
                        .font(Theme.sans(11))
                        .foregroundStyle(Theme.t3)
                        .lineLimit(1)
                        .help(Format.resetAt(window.resetsAt) ?? "")
                }
            }
            UsageBarView(window: window, showPace: showPace, now: now)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
    }

    private func displayLabel(_ window: UsageWindow) -> String {
        window.label == "5-hour" ? "Session" : window.label
    }

    private func formatDelta(_ delta: Int) -> String {
        if delta > 0 { return "+\(delta)%" }
        if delta < 0 { return "−\(abs(delta))%" }
        return "0%"
    }
}

private struct UnavailableRow: View {
    let account: AccountSnapshot

    var body: some View {
        HStack(spacing: 8) {
            let message = account.verifyAccount
                ? "Verify account to view usage limits"
                : (account.error ?? "No usage reported")
            Text(message)
                .font(Theme.sans(11.5))
                .foregroundStyle(account.error != nil ? Theme.danger : Theme.t2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
    }
}

private struct AccountFooterView: View {
    let account: AccountSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let extra = account.extraSummary, !extra.isEmpty {
                Text(extra)
                    .font(Theme.mono(11))
                    .foregroundStyle(Theme.t2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if account.verifyAccount {
                Text("Verify account in provider app to refresh full limits.")
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.text)
            } else if let error = account.error, !error.isEmpty {
                Text(error)
                    .font(Theme.sans(11))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Multi Account

private struct MultiAccountListView: View {
    let accounts: [AccountSnapshot]
    let showPace: Bool
    let warnBelow: Double
    let now: Date
    @State private var expandedID: String?

    var body: some View {
        let activeID = expandedID ?? defaultExpandedID
        VStack(spacing: 0) {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                if index > 0 { Rule() }
                let isExpanded = account.id == activeID
                VStack(spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            expandedID = isExpanded ? "" : account.id
                        }
                    } label: {
                        HStack(spacing: 7) {
                            StatusDot(health: account.health(warnBelow: warnBelow))
                                .frame(width: 10)
                            Text(account.label ?? "Default")
                                .font(Theme.sans(12, .medium))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let plan = account.plan, !plan.isEmpty {
                                PlanBadge(text: plan)
                            }
                            Spacer(minLength: 6)
                            Text(summaryText(for: account))
                                .font(Theme.mono(11))
                                .monospacedDigit()
                                .foregroundStyle(summaryColor(for: account))
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Theme.t3)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8.5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        Rule().padding(.horizontal, 11)
                        if account.windows.isEmpty {
                            UnavailableRow(account: account)
                        } else if account.windows.contains(where: { $0.groupName != nil }) {
                            GroupedWindowsView(windows: account.windows, showPace: showPace, now: now)
                        } else {
                            VStack(spacing: 6) {
                                ForEach(account.windows) { w in
                                    CompactWindowRow(window: w, showPace: showPace, now: now)
                                }
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                        }
                        if let extra = account.extraSummary, !extra.isEmpty {
                            Rule().padding(.horizontal, 11)
                            Text(extra)
                                .font(Theme.mono(11))
                                .foregroundStyle(Theme.t2)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !account.windows.isEmpty, let error = account.error, !error.isEmpty {
                            Rule().padding(.horizontal, 11)
                            Text(error)
                                .font(Theme.sans(11))
                                .foregroundStyle(Theme.danger)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 7)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private var defaultExpandedID: String? {
        accounts.min {
            ($0.bindingRemainingPercent ?? 101) < ($1.bindingRemainingPercent ?? 101)
        }?.id ?? accounts.first?.id
    }

    private func summaryText(for account: AccountSnapshot) -> String {
        if account.windows.isEmpty {
            return account.verifyAccount ? "Verify" : (account.error != nil ? "Error" : "—")
        }
        if account.windows.count <= 2 && !account.windows.contains(where: { $0.groupName != nil }) {
            return account.windows.map { "\($0.remainingPercent)%" }.joined(separator: " · ") + " left"
        }
        return account.bindingRemainingPercent.map { "\($0)% left" } ?? "—"
    }

    private func summaryColor(for account: AccountSnapshot) -> Color {
        if account.bindingRemainingPercent == 0 || (account.windows.isEmpty && account.error != nil) {
            return Theme.danger
        }
        return Theme.t2
    }
}

// MARK: - Usage Ring & Bar

struct UsageRingView: View {
    let windows: [UsageWindow]
    let showPace: Bool
    let now: Date
    var size: CGFloat = 34
    var centerLabel: String? = nil

    /// Outer ring = longer window (e.g. Weekly), inner ring = shorter window (e.g. 5-hour).
    private var orderedRings: [UsageWindow] {
        let sorted = windows.sorted {
            ($0.durationMins ?? Int.max) > ($1.durationMins ?? Int.max)
        }
        return Array(sorted.prefix(2))
    }

    var body: some View {
        let stroke: CGFloat = size >= 28 ? 2.3 : 1.7
        let ringSpacing: CGFloat = size >= 28 ? 4.4 : 3.2
        let outerRadius = (size - stroke) / 2
        let rings = orderedRings

        ZStack {
            Canvas { context, canvasSize in
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)

                if rings.isEmpty {
                    let rect = CGRect(
                        x: center.x - outerRadius,
                        y: center.y - outerRadius,
                        width: outerRadius * 2,
                        height: outerRadius * 2
                    )
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(Theme.ink.opacity(0.18)),
                        style: StrokeStyle(lineWidth: stroke, dash: [2.2, 2.8])
                    )
                    return
                }

                for (index, window) in rings.enumerated() {
                    let radius = outerRadius - CGFloat(index) * ringSpacing
                    guard radius > 1 else { continue }
                    let rect = CGRect(
                        x: center.x - radius,
                        y: center.y - radius,
                        width: radius * 2,
                        height: radius * 2
                    )
                    let exhausted = window.remainingPercent == 0

                    // Track
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(exhausted ? Theme.danger.opacity(0.28) : Theme.ink.opacity(0.13)),
                        lineWidth: stroke
                    )

                    // Remaining arc starting at 12 o'clock (-90°)
                    let fraction = max(0, min(1, window.exactRemainingPercent / 100))
                    if fraction > 0.002 {
                        let start = Angle.degrees(-90)
                        let end = Angle.degrees(-90 + 360 * fraction)
                        var arc = Path()
                        arc.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
                        context.stroke(
                            arc,
                            with: .color(exhausted ? Theme.danger : Theme.ink),
                            style: StrokeStyle(lineWidth: stroke, lineCap: .round)
                        )
                    }

                    // Radial pace tick
                    if showPace, let pace = window.paceRemainingPercent(now: now) {
                        let angle = (-90 + 360 * max(0, min(1, pace / 100))) * .pi / 180
                        let tickHalf = stroke * 0.85
                        let r0 = radius - tickHalf
                        let r1 = radius + tickHalf
                        var tick = Path()
                        tick.move(to: CGPoint(x: center.x + r0 * cos(angle), y: center.y + r0 * sin(angle)))
                        tick.addLine(to: CGPoint(x: center.x + r1 * cos(angle), y: center.y + r1 * sin(angle)))
                        context.stroke(tick, with: .color(.black.opacity(0.85)), style: StrokeStyle(lineWidth: size >= 28 ? 2.6 : 2.1, lineCap: .round))
                        context.stroke(tick, with: .color(Theme.ink), style: StrokeStyle(lineWidth: size >= 28 ? 1.25 : 1.0, lineCap: .round))
                    }
                }
            }

            if let centerLabel, size >= 28 {
                Text(centerLabel)
                    .font(Theme.mono(rings.count > 1 ? 7.5 : 8.5))
                    .foregroundStyle(Theme.t2)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct UsageBarView: View {
    let window: UsageWindow
    let showPace: Bool
    let now: Date

    var body: some View {
        let fraction = max(0, min(1, window.exactRemainingPercent / 100))
        let exhausted = window.remainingPercent == 0
        let pace = showPace ? window.paceRemainingPercent(now: now) : nil

        GeometryReader { geo in
            let width = geo.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(exhausted ? Theme.danger.opacity(0.22) : Theme.ink.opacity(0.12))
                    .frame(height: 5)

                if fraction > 0 {
                    Capsule()
                        .fill(exhausted ? Theme.danger : Theme.ink)
                        .frame(width: max(4, width * fraction), height: 5)
                }

                if let pace {
                    let clamped = max(0, min(1, pace / 100))
                    let x = max(1, min(width - 1, width * clamped))
                    ZStack {
                        RoundedRectangle(cornerRadius: 1.2)
                            .fill(Color.black.opacity(0.9))
                            .frame(width: 3.1, height: 10)
                        RoundedRectangle(cornerRadius: 0.75)
                            .fill(Theme.ink)
                            .frame(width: 1.5, height: 9)
                    }
                    .position(x: x, y: geo.size.height / 2)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 10)
        .accessibilityHidden(true)
    }
}

// MARK: - Status Shape

/// Suite quota health by shape: ● ok, ▲ warn, ✕ exhausted/error (the only red), ○ off/unknown.
struct StatusDot: View {
    let health: QuotaHealth

    var body: some View {
        Group {
            switch health {
            case .off:
                Circle().strokeBorder(Theme.t3, lineWidth: 1.2)
            case .ok:
                Circle().fill(Theme.ink)
            case .warn:
                Triangle().fill(Theme.ink).frame(width: 9, height: 8)
            case .failing:
                Path { p in
                    p.move(to: CGPoint(x: 1, y: 1)); p.addLine(to: CGPoint(x: 8, y: 8))
                    p.move(to: CGPoint(x: 8, y: 1)); p.addLine(to: CGPoint(x: 1, y: 8))
                }
                .stroke(Theme.danger, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .frame(width: 9, height: 9)
            }
        }
        .frame(width: 9, height: 9)
    }
}

private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            p.closeSubpath()
        }
    }
}
