import SwiftUI

struct UsageHistoryCard: View {
    @ObservedObject var store: Store
    @State private var hoveredIndex: Int? = nil
    @State private var expandedProviders = Set<String>()

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                headerRow

                if let summary = store.historySummary, summary.range == store.historyRange {
                    if summary.isEmpty {
                        emptyView(scanning: store.historyScanning)
                    } else {
                        totalsAndCaption(summary)
                        chartView(summary)
                        providerList(summary)
                        footerLine(summary)
                    }
                } else {
                    scanningView
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
        }
        .onChange(of: store.historyRange) { _, _ in
            hoveredIndex = nil
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Text("Usage")
                .font(Theme.sans(12, .semibold))
                .foregroundStyle(Theme.text)
                .tracking(-0.1)
            Spacer(minLength: 6)
            HistoryRangeControl(selection: Binding(
                get: { store.historyRange },
                set: { store.selectHistoryRange($0) }
            ))
        }
    }

    private func totalsAndCaption(_ summary: HistorySummary) -> some View {
        let hovered: HistoryTimelinePoint? = hoveredIndex.flatMap { idx in
            summary.timeline.indices.contains(idx) ? summary.timeline[idx] : nil
        }
        let hasPriced = summary.hasAnyPricedUsage

        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(HistoryFormat.cost(summary.totalCostUsd, unpriced: !hasPriced && summary.totalTokens > 0))
                    .font(Theme.mono(19))
                    .monospacedDigit()
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Text(HistoryFormat.tokens(summary.totalTokens))
                    .font(Theme.mono(12.5))
                    .monospacedDigit()
                    .foregroundStyle(Theme.t2)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 4)

                if store.historyScanning {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                }
            }

            if let hovered {
                let pointUnpriced = !hasPriced || (hovered.records > 0 && hovered.unpricedRecords == hovered.records && hovered.costUsd == 0)
                Text("\(hovered.label) · \(HistoryFormat.cost(hovered.costUsd, unpriced: pointUnpriced)) · \(HistoryFormat.tokens(hovered.totalTokens))")
                    .font(Theme.mono(10.5))
                    .monospacedDigit()
                    .foregroundStyle(Theme.t2)
                    .lineLimit(1)
            } else {
                Text("at API prices")
                    .font(Theme.sans(10.5))
                    .foregroundStyle(Theme.t3)
                    .lineLimit(1)
            }
        }
    }

    private func chartView(_ summary: HistorySummary) -> some View {
        let points = summary.timeline
        let useCost = summary.hasAnyPricedUsage
        let values: [Double] = points.map { useCost ? $0.costUsd : Double($0.totalTokens) }
        let maxVal = max(values.max() ?? 0, 0.000_001)
        let barSpacing: CGFloat = points.count >= 24 ? 2.5 : 4.5

        return VStack(spacing: 4) {
            HStack(alignment: .bottom, spacing: barSpacing) {
                ForEach(Array(points.enumerated()), id: \.element.id) { idx, _ in
                    let fraction = max(0, min(1, values[idx] / maxVal))
                    let isHovered = hoveredIndex == idx
                    let anyHovered = hoveredIndex != nil

                    GeometryReader { geo in
                        let h = geo.size.height
                        let fillHeight: CGFloat = values[idx] > 0 ? max(2, h * fraction) : 0
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 2)
                                .fill(Theme.ink.opacity(0.08))
                                .frame(height: h)
                            if fillHeight > 0 {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(Theme.ink.opacity(isHovered ? 1.0 : (anyHovered ? 0.55 : 0.88)))
                                    .frame(height: fillHeight)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .onHover { inside in
                        if inside {
                            hoveredIndex = idx
                        } else if hoveredIndex == idx {
                            hoveredIndex = nil
                        }
                    }
                }
            }
            .frame(height: 56)

            if let first = points.first, let last = points.last {
                HStack {
                    Text(first.shortLabel)
                        .font(Theme.mono(9.5))
                        .foregroundStyle(Theme.t3)
                    Spacer()
                    Text(last.shortLabel)
                        .font(Theme.mono(9.5))
                        .foregroundStyle(Theme.t3)
                }
            }
        }
    }

    private func providerList(_ summary: HistorySummary) -> some View {
        let useCost = summary.hasAnyPricedUsage
        let maxShare: Double = summary.providers.map {
            useCost ? $0.costUsd : Double($0.totalTokens)
        }.max() ?? 1.0

        return VStack(spacing: 0) {
            Rule().padding(.bottom, 6)
            ForEach(Array(summary.providers.enumerated()), id: \.element.id) { index, provider in
                if index > 0 {
                    Rule().opacity(0.55).padding(.vertical, 3)
                }
                let isExpanded = expandedProviders.contains(provider.id)
                let shareVal = useCost ? provider.costUsd : Double(provider.totalTokens)
                let shareFrac = maxShare > 0 ? max(0, min(1, shareVal / maxShare)) : 0

                VStack(spacing: 0) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            if isExpanded {
                                expandedProviders.remove(provider.id)
                            } else {
                                expandedProviders.insert(provider.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundStyle(Theme.t3)
                                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                                .frame(width: 9, alignment: .leading)

                            Text(provider.displayName)
                                .font(Theme.sans(11.5, .medium))
                                .foregroundStyle(Theme.text)
                                .lineLimit(1)
                                .frame(width: 76, alignment: .leading)

                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Theme.ink.opacity(0.09))
                                        .frame(height: 3.5)
                                    if shareFrac > 0 {
                                        Capsule()
                                            .fill(Theme.ink.opacity(0.85))
                                            .frame(width: max(3, geo.size.width * shareFrac), height: 3.5)
                                    }
                                }
                                .frame(maxHeight: .infinity)
                            }
                            .frame(height: 10)

                            Text(HistoryFormat.tokens(provider.totalTokens))
                                .font(Theme.mono(10.5))
                                .monospacedDigit()
                                .foregroundStyle(Theme.t2)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(width: 52, alignment: .trailing)

                            Text(HistoryFormat.cost(provider.costUsd, unpriced: provider.isUnpriced))
                                .font(Theme.mono(10.5))
                                .monospacedDigit()
                                .foregroundStyle(provider.isUnpriced ? Theme.t3 : Theme.text)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(width: 76, alignment: .trailing)
                        }
                        .padding(.vertical, 3.5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if isExpanded {
                        let visibleModels = Array(provider.models.prefix(6))
                        let hiddenCount = max(0, provider.models.count - visibleModels.count)
                        VStack(spacing: 3) {
                            ForEach(visibleModels) { m in
                                HStack(spacing: 6) {
                                    Text(m.model)
                                        .font(Theme.mono(10))
                                        .foregroundStyle(Theme.t2)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .padding(.leading, 15)
                                    Spacer(minLength: 4)
                                    Text(HistoryFormat.tokens(m.totalTokens))
                                        .font(Theme.mono(10))
                                        .monospacedDigit()
                                        .foregroundStyle(Theme.t3)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .frame(width: 52, alignment: .trailing)
                                    Text(HistoryFormat.cost(m.costUsd, unpriced: m.isUnpriced))
                                        .font(Theme.mono(10))
                                        .monospacedDigit()
                                        .foregroundStyle(m.isUnpriced ? Theme.t3 : Theme.t2)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .frame(width: 76, alignment: .trailing)
                                }
                            }
                            if hiddenCount > 0 {
                                HStack {
                                    Text("\(hiddenCount) more")
                                        .font(Theme.sans(10))
                                        .foregroundStyle(Theme.t3)
                                        .padding(.leading, 15)
                                    Spacer()
                                }
                                .padding(.top, 1)
                            }
                        }
                        .padding(.top, 2)
                        .padding(.bottom, 4)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func footerLine(_ summary: HistorySummary) -> some View {
        if let text = footerText(summary) {
            Text(text)
                .font(Theme.sans(10.5))
                .foregroundStyle(Theme.t3)
                .lineLimit(1)
                .padding(.top, 2)
        }
    }

    private func footerText(_ summary: HistorySummary) -> String? {
        var parts: [String] = []
        if summary.unpricedTokens > 0 {
            parts.append("\(HistoryFormat.tokens(summary.unpricedTokens)) unpriced")
        }
        if summary.unreadFiles > 0 {
            let noun = summary.unreadFiles == 1 ? "file" : "files"
            parts.append("\(summary.unreadFiles) unread \(noun)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var scanningView: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.75)
            Text("Reading local logs…")
                .font(Theme.sans(11.5))
                .foregroundStyle(Theme.t2)
            Spacer(minLength: 4)
            if let p = store.historyProgress, p.filesTotal > 0 {
                Text("\(p.filesProcessed)/\(p.filesTotal)")
                    .font(Theme.mono(10.5))
                    .monospacedDigit()
                    .foregroundStyle(Theme.t3)
            }
        }
        .padding(.vertical, 12)
    }

    private func emptyView(scanning: Bool) -> some View {
        HStack(spacing: 8) {
            if scanning {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                Text("Reading local logs…")
                    .font(Theme.sans(11.5))
                    .foregroundStyle(Theme.t2)
            } else {
                Text("No usage in this window")
                    .font(Theme.sans(11.5))
                    .foregroundStyle(Theme.t2)
            }
            Spacer()
        }
        .padding(.vertical, 10)
    }
}

private struct HistoryRangeControl: View {
    @Binding var selection: HistoryWindowRange

    var body: some View {
        HStack(spacing: 1) {
            ForEach(HistoryWindowRange.allCases) { range in
                let selected = range == selection
                Button {
                    selection = range
                } label: {
                    Text(range.label)
                        .font(Theme.sans(10, .medium))
                        .foregroundStyle(selected ? Color.black : Theme.t2)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5)
                                .fill(selected ? Theme.ink : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 6).fill(Theme.ink.opacity(0.07)))
    }
}
