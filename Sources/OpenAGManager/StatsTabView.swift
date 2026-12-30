import SwiftUI
import Charts
import AppKit
import UniformTypeIdentifiers
import OpenAGCore

private enum HeroChartMetric: String, CaseIterable, Identifiable {
    case tokens = "Tokens"
    case requests = "Requests"
    case latency = "Latency"
    case speed = "Speed"

    var id: String { rawValue }
}

private enum TokenChartMode: String, CaseIterable, Identifiable {
    case curves = "Curves"
    case terraces = "Terraces"
    case ioSplit = "In / Out"

    var id: String { rawValue }
    var isByModel: Bool { self != .ioSplit }
}

private struct ModelPaletteColor {
    let top: Color
    let bottom: Color
    var swatch: Color { top }
}

private struct CurveModelPoint: Identifiable {
    let id: String
    let bucketId: Int64
    let bucketStart: Date
    let modelName: String
    let value: Double
    let tokens: Int
    let isPartial: Bool
}

private struct CurveModelSeries: Identifiable {
    let id: String
    let modelName: String
    let points: [CurveModelPoint]
}

private struct CurvePeakBadge: Identifiable {
    let id: String
    let bucketStart: Date
    let value: Double
    let label: String
    let color: Color
}

private struct TerraceSliceRect: Identifiable {
    let id: String
    let bucketId: Int64
    let xStart: Date
    let xEnd: Date
    let xMid: Date
    let modelName: String
    let yStart: Double
    let yEnd: Double
    let tokens: Int
    let isTopOfStack: Bool
    let isPartial: Bool
}

private struct TerraceColumnTotal: Identifiable {
    let id: Int64
    let xMid: Date
    let yTop: Double
    let label: String
    let isPartial: Bool
}

private enum DetailBreakdownTab: String, CaseIterable, Identifiable {
    case sources = "Sources"
    case models = "Models"
    case accounts = "Accounts"
    case recent = "Recent"

    var id: String { rawValue }
}

private struct TokenSegment: Identifiable {
    let id: String
    let label: String
    let tokens: Int
    let color: Color
}

private func saturatedCount(_ a: Int, _ b: Int) -> Int {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? Int.max : sum
}

private func chartCount(_ value: Double) -> Int {
    guard value.isFinite, value > 0 else { return 0 }
    return Int(exactly: value.rounded()) ?? Int.max
}

struct StatsTabView: View {
    @ObservedObject var engine: StatsEngine
    var managedAccounts: [ManagedAccount] = []
    let isProxyRunning: Bool
    let onOpenProxy: () -> Void

    @State private var metric: HeroChartMetric = .tokens
    @AppStorage("stats.tokenChartMode") private var tokenChartModeRaw: String = TokenChartMode.curves.rawValue
    @State private var normalizeModelShare: Bool = false
    @State private var focusedModelName: String? = nil
    @State private var detailTab: DetailBreakdownTab = .sources

    private var tokenChartMode: TokenChartMode {
        TokenChartMode(rawValue: tokenChartModeRaw) ?? .curves
    }
    @State private var recentErrorsOnly: Bool = false
    @State private var showAllModels: Bool = false
    @State private var showAllAccounts = false
    @State private var showAllRecent: Bool = false
    @State private var hoveredBucketId: Int64? = nil
    @State private var showClearConfirm: Bool = false

    private var snapshot: StatsSnapshot { engine.snapshot }
    private var summary: UsageSummary { snapshot.summary }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()

            if let banner = engine.banner {
                HStack(spacing: 8) {
                    Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(banner.isError ? .orange : .green)
                        .font(.system(size: 11.5))
                    Text(banner.message)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background((banner.isError ? Color.orange : Color.green).opacity(0.1))
                Divider()
            }

            if snapshot.filteredEventsCount == 0 {
                emptyStateView
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        kpiRow
                        if summary.totalTokens > 0 {
                            tokenCompositionCard
                        }
                        heroChartCard
                        breakdownRow
                        insightsRow
                        detailBreakdownCard
                    }
                    .padding(16)
                }
            }
        }
        .onAppear {
            engine.refreshNativeStatsIfStale(minInterval: 3)
        }
        .alert("Clear Saved Proxy Statistics?", isPresented: $showClearConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Clear Proxy Stats", role: .destructive) {
                engine.clearAll()
            }
        } message: {
            Text("Deletes \(engine.proxyEventsCount) saved proxy request(s) from usage_stats.json. Native agy CLI & Antigravity IDE conversation history is read-only and will not be deleted.")
        }
    }

    // MARK: - Top Toolbar

    private var toolbar: some View {
        HStack(spacing: 10) {
            Picker("", selection: $engine.selectedRange) {
                ForEach(StatsTimeRange.allCases) { r in
                    Text(r.rawValue).tag(r)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 186)

            if snapshot.availableProviders.count > 1 || engine.selectedProvider != nil {
                Menu {
                    Button {
                        engine.selectedProvider = nil
                    } label: {
                        HStack {
                            Text("All Providers")
                            if engine.selectedProvider == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Divider()
                    ForEach(snapshot.availableProviders, id: \.self) { prov in
                        Button {
                            engine.selectedProvider = prov
                        } label: {
                            HStack {
                                Text(prov)
                                if engine.selectedProvider == prov {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label(engine.selectedProvider ?? "All Providers", systemImage: "line.3.horizontal.decrease.circle")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .fixedSize()
            }

            HStack(spacing: 5) {
                Circle()
                    .fill(isProxyRunning ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 6.5, height: 6.5)
                Text("\(snapshot.filteredEventsCount) req")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Color.secondary.opacity(0.1), in: Capsule())

            Spacer()

            Button {
                engine.refreshNativeStats(force: true)
            } label: {
                if engine.isRefreshingNative {
                    ProgressView().controlSize(.small).scaleEffect(0.65)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Refresh agy CLI & Antigravity IDE local usage history")
            .disabled(engine.isRefreshingNative)

            Menu {
                Button {
                    presentExportPanel(format: .csv)
                } label: {
                    Label("Export CSV…", systemImage: "tablecells")
                }
                Button {
                    presentExportPanel(format: .json)
                } label: {
                    Label("Export JSON…", systemImage: "curlybraces")
                }
                Divider()
                Button {
                    engine.copySummaryToClipboard()
                } label: {
                    Label("Copy Summary", systemImage: "doc.on.doc")
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize()
            .disabled(snapshot.filteredEventsCount == 0)

            Button {
                showClearConfirm = true
            } label: {
                Label("Clear", systemImage: "trash")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Clear saved Local Proxy stats (agy CLI & IDE history is read-only)")
            .disabled(engine.proxyEventsCount == 0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 14) {
            Spacer()
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.indigo.opacity(0.22), Color.cyan.opacity(0.14)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 58, height: 58)
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.indigo)
            }

            if engine.events.isEmpty {
                Text("No Usage Statistics Yet")
                    .font(.system(size: 15, weight: .semibold))
                Text("Every request from agy CLI, Antigravity IDE, and the local proxy is automatically tracked here — tokens, cache hits, speed, latency, reasoning tokens, and effort levels.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 430)

                Button {
                    onOpenProxy()
                } label: {
                    Label(isProxyRunning ? "View Local Proxy" : "Open Proxy", systemImage: "network")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .padding(.top, 4)
            } else {
                Text("No Requests in \(engine.selectedRange.displayTitle)")
                    .font(.system(size: 15, weight: .semibold))
                Text("You have \(engine.events.count) recorded request(s) in older periods.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                Button("Show All Time") {
                    engine.selectedRange = .all
                    engine.selectedProvider = nil
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .padding(.top, 4)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - KPI Cards Row

    private var kpiRow: some View {
        HStack(spacing: 10) {
            kpiCard(
                title: "Total Tokens",
                value: UsageAnalytics.formatCompactNumber(summary.totalTokens),
                badge: nil,
                badgeColor: .indigo,
                subtitle: "In \(UsageAnalytics.formatCompactNumber(summary.totalInputTokens)) · Out \(UsageAnalytics.formatCompactNumber(summary.totalOutputTokens))",
                icon: "sparkles",
                tint: .indigo
            )

            let onlyCancelled = (summary.successfulRequests == 0 && summary.errorRequests == 0 && summary.cancelledRequests > 0)
            kpiCard(
                title: "Requests",
                value: UsageAnalytics.formatCompactNumber(summary.totalRequests),
                badge: onlyCancelled ? "\(summary.cancelledRequests) stop" : "\(UsageAnalytics.formatPercent(summary.successRate)) OK",
                badgeColor: onlyCancelled ? .secondary : (summary.successRate >= 0.95 ? .green : (summary.successRate >= 0.8 ? .orange : .red)),
                subtitle: requestsSubtitle,
                icon: "arrow.left.arrow.right",
                tint: .blue
            )

            kpiCard(
                title: "Avg TTFT",
                value: summary.avgTTFTMs.map(UsageAnalytics.formatDurationMs) ?? "—",
                badge: summary.avgTokensPerSec.map(UsageAnalytics.formatTokensPerSec),
                badgeColor: .cyan,
                subtitle: latencySubtitle,
                icon: "bolt.fill",
                tint: .cyan
            )

            if summary.totalCacheReadTokens > 0 || summary.totalCacheWriteTokens > 0 {
                kpiCard(
                    title: "Cache Hit",
                    value: UsageAnalytics.formatPercent(summary.cacheHitRate),
                    badge: nil,
                    badgeColor: .mint,
                    subtitle: cacheSubtitle,
                    icon: "memorychip.fill",
                    tint: .mint
                )
            } else {
                kpiCard(
                    title: "Active Models",
                    value: "\(summary.uniqueModels)",
                    badge: "\(summary.uniqueProviders) src",
                    badgeColor: .purple,
                    subtitle: summary.topModelName.map { "Top: \($0)" } ?? "Multi-provider",
                    icon: "cpu.fill",
                    tint: .purple
                )
            }
        }
    }

    private var requestsSubtitle: String {
        let nonOk = summary.statusBreakdown.filter { $0.id != "2xx" }
        if !nonOk.isEmpty {
            return nonOk.prefix(2).map { "\($0.label): \($0.count)" }.joined(separator: " · ")
        }
        return "0 errors · \(summary.uniqueProviders) provider\(summary.uniqueProviders == 1 ? "" : "s")"
    }

    private var latencySubtitle: String {
        if let p50 = summary.p50DurationMs, let p95 = summary.p95DurationMs {
            return "p50 \(UsageAnalytics.formatDurationMs(p50)) · p95 \(UsageAnalytics.formatDurationMs(p95))"
        }
        if let p50 = summary.p50DurationMs {
            return "Median \(UsageAnalytics.formatDurationMs(p50))"
        }
        return "Streaming & sync"
    }

    private var cacheSubtitle: String {
        if summary.totalCacheWriteTokens > 0 {
            return "\(UsageAnalytics.formatCompactNumber(summary.totalCacheReadTokens)) read · \(UsageAnalytics.formatCompactNumber(summary.totalCacheWriteTokens)) write"
        }
        return "\(UsageAnalytics.formatCompactNumber(summary.totalCacheReadTokens)) cached tok"
    }

    private func kpiCard(
        title: String,
        value: String,
        badge: String?,
        badgeColor: Color,
        subtitle: String,
        icon: String,
        tint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if let badge {
                    Text(badge)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.14), in: Capsule())
                        .lineLimit(1)
                }
            }

            Text(value)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Text(subtitle)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.18), lineWidth: 1)
        )
    }

    // MARK: - Token Composition Bar Card

    private var tokenSegments: [TokenSegment] {
        var list: [TokenSegment] = []
        if summary.totalCacheReadTokens > 0 {
            list.append(TokenSegment(id: "cache-read", label: "Cache Read", tokens: summary.totalCacheReadTokens, color: .mint))
        }
        if summary.totalCacheWriteTokens > 0 {
            list.append(TokenSegment(id: "cache-write", label: "Cache Write", tokens: summary.totalCacheWriteTokens, color: .cyan))
        }
        if summary.totalUncachedInputTokens > 0 {
            list.append(TokenSegment(id: "fresh-in", label: "Fresh In", tokens: summary.totalUncachedInputTokens, color: .indigo))
        }
        if summary.totalVisibleOutputTokens > 0 {
            list.append(TokenSegment(id: "output", label: "Output", tokens: summary.totalVisibleOutputTokens, color: .orange))
        }
        if summary.totalReasoningTokens > 0 {
            list.append(TokenSegment(id: "reasoning", label: "Thinking", tokens: summary.totalReasoningTokens, color: .purple))
        }
        return list
    }

    private var tokenCompositionCard: some View {
        let segs = tokenSegments
        // Use a floating denominator so even several saturated counters fit in the bar.
        let total = max(1, segs.reduce(0.0) { $0 + Double($1.tokens) })
        let protoParts: [String] = [
            summary.agyCLIRequests > 0 ? "agy CLI \(UsageAnalytics.formatCompactNumber(summary.agyCLIRequests))" : nil,
            summary.agyIDERequests > 0 ? "IDE \(UsageAnalytics.formatCompactNumber(summary.agyIDERequests))" : nil,
            summary.anthropicRequests > 0 ? "Anthropic \(UsageAnalytics.formatCompactNumber(summary.anthropicRequests))" : nil,
            summary.openAIRequests > 0 ? "OpenAI \(UsageAnalytics.formatCompactNumber(summary.openAIRequests))" : nil
        ].compactMap { $0 }

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Label("Token Breakdown", systemImage: "chart.bar.doc.horizontal.fill")
                    .font(.system(size: 12, weight: .semibold))

                Spacer()

                if !protoParts.isEmpty {
                    Text(protoParts.joined(separator: " · "))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.1), in: Capsule())
                }
            }

            GeometryReader { geo in
                let gap: CGFloat = 2
                let available = max(1, geo.size.width - gap * CGFloat(max(0, segs.count - 1)))
                HStack(spacing: gap) {
                    ForEach(segs) { seg in
                        let frac = Double(seg.tokens) / Double(total)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(seg.color.opacity(0.9))
                            .frame(width: max(5, available * frac))
                    }
                }
            }
            .frame(height: 9)

            HStack(spacing: 0) {
                ForEach(Array(segs.enumerated()), id: \.element.id) { idx, seg in
                    if idx > 0 {
                        Spacer(minLength: 6)
                    }
                    let pct = Double(seg.tokens) / Double(total)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(seg.color)
                            .frame(width: 6, height: 6)
                        Text(seg.label)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(UsageAnalytics.formatCompactNumber(seg.tokens))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                        Text(UsageAnalytics.formatPercent(pct))
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Hero Time-Series Chart Card

    private var hoveredBucket: UsageTimeBucket? {
        guard let id = hoveredBucketId else { return nil }
        return snapshot.timeBuckets.first { $0.id == id }
    }

    private var activeFocusedModel: String? {
        guard let name = focusedModelName, snapshot.topTimeSeriesModels.contains(name) else { return nil }
        return name
    }

    private var activeModelPalette: [String: ModelPaletteColor] {
        modelPaletteMap(for: snapshot.topTimeSeriesModels)
    }

    private var activeModelColors: [String: Color] {
        activeModelPalette.mapValues(\.swatch)
    }

    private var periodTokensByTimeSeriesModel: [String: Int] {
        var totals: [String: Int] = [:]
        for b in snapshot.timeBuckets {
            for s in b.modelSlices {
                // Core reserves "Other" for the tail; the slice ID matches topTimeSeriesModels.
                totals[s.id] = saturatedCount(totals[s.id] ?? 0, s.tokens)
            }
        }
        return totals
    }

    private var heroChartCard: some View {
        let showModelBreakdown = (metric == .tokens && !snapshot.topTimeSeriesModels.isEmpty)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(heroTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    if let hovered = hoveredBucket {
                        Text(hoverReadout(for: hovered))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.indigo)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else {
                        let scope = snapshot.providerFilter.map { "\(snapshot.range.displayTitle) · \($0)" } ?? snapshot.range.displayTitle
                        let suffix = (metric == .tokens && tokenChartMode.isByModel && activeFocusedModel != nil)
                            ? " · \(activeFocusedModel!)"
                            : ""
                        Text(scope + suffix)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if showModelBreakdown {
                    tokenModeControls
                } else {
                    heroLegend
                }

                Picker("", selection: $metric) {
                    ForEach(HeroChartMetric.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 248)
            }

            if showModelBreakdown {
                tokenChartLegendRow
            }

            heroChart
                .frame(height: showModelBreakdown && tokenChartMode.isByModel ? 202 : 184)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var tokenModeControls: some View {
        HStack(spacing: 5) {
            if tokenChartMode == .terraces {
                Button {
                    normalizeModelShare.toggle()
                } label: {
                    Text("%")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(normalizeModelShare ? Color.indigo : .secondary)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 3.5)
                        .background(
                            (normalizeModelShare ? Color.indigo.opacity(0.16) : Color.primary.opacity(0.06)),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(normalizeModelShare ? Color.indigo.opacity(0.45) : Color.clear, lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
                .help(normalizeModelShare ? "Showing 100% model share — click for absolute tokens" : "Switch to 100% stacked terraces to compare daily mix")
            }

            HStack(spacing: 2) {
                ForEach(TokenChartMode.allCases) { mode in
                    let selected = (tokenChartMode == mode)
                    Button {
                        tokenChartModeRaw = mode.rawValue
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 9.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? .primary : .secondary)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 3)
                            .background(
                                selected ? Color(nsColor: .controlBackgroundColor) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                            )
                            .shadow(color: selected ? Color.black.opacity(0.12) : .clear, radius: 1, y: 0.5)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .fixedSize()
    }

    private var tokenChartLegendRow: some View {
        let models = snapshot.topTimeSeriesModels
        let colors = activeModelColors
        let periodTotals = periodTokensByTimeSeriesModel
        let hovered = hoveredBucket
        let hoveredTotal = max(1, hovered?.totalTokens ?? 0)
        let hoveredMap: [String: Int] = {
            guard let h = hovered else { return [:] }
            var m: [String: Int] = [:]
            for s in h.modelSlices { m[s.id] = s.tokens }
            return m
        }()

        return Group {
            if tokenChartMode.isByModel {
                StatsTagFlowLayout(horizontalSpacing: 6, verticalSpacing: 5) {
                    ForEach(models, id: \.self) { modelName in
                        let color = colors[modelName] ?? .indigo
                        let isFocused = (activeFocusedModel == modelName)
                        let isDimmedByFocus = (activeFocusedModel != nil && !isFocused)
                        let valueTokens = hovered != nil ? (hoveredMap[modelName] ?? 0) : (periodTotals[modelName] ?? 0)
                        let isDimmedByHover = (hovered != nil && valueTokens == 0)
                        let shareText: String? = {
                            guard let h = hovered, h.totalTokens > 0, valueTokens > 0 else { return nil }
                            return UsageAnalytics.formatPercent(Double(valueTokens) / Double(hoveredTotal))
                        }()

                        Button {
                            if activeFocusedModel == modelName {
                                focusedModelName = nil
                            } else {
                                focusedModelName = modelName
                            }
                        } label: {
                            HStack(spacing: 4.5) {
                                Circle()
                                    .fill(color)
                                    .frame(width: 6.5, height: 6.5)
                                Text(modelName)
                                    .font(.system(size: 10, weight: isFocused ? .semibold : .medium))
                                    .foregroundStyle(isFocused ? .primary : .secondary)
                                Text(UsageAnalytics.formatCompactNumber(valueTokens))
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(valueTokens > 0 ? Color.primary : Color.secondary.opacity(0.5))
                                if let shareText {
                                    Text(shareText)
                                        .font(.system(size: 9, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                }
                                if isFocused {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 9))
                                        .foregroundStyle(color)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                (isFocused ? color.opacity(0.16) : Color.primary.opacity(0.045)),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(isFocused ? color.opacity(0.55) : Color.clear, lineWidth: 0.9)
                            )
                            .opacity((isDimmedByFocus || isDimmedByHover) ? 0.42 : 1.0)
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help(isFocused ? "Click to show all models" : "Click to isolate \(modelName)")
                    }
                }
            } else {
                HStack(spacing: 10) {
                    legendDot(color: .indigo, label: "Input")
                    legendDot(color: .mint, label: "Output")
                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var heroTitle: String {
        switch metric {
        case .tokens:
            if tokenChartMode.isByModel && !snapshot.topTimeSeriesModels.isEmpty {
                if tokenChartMode == .terraces && normalizeModelShare {
                    return "Token Share by Model"
                }
                return "Tokens by Model"
            }
            return "Token Throughput"
        case .requests: return "Request Volume"
        case .latency: return "Time to First Token (TTFT)"
        case .speed: return "Generation Speed (tok/s)"
        }
    }

    @ViewBuilder
    private var heroLegend: some View {
        HStack(spacing: 10) {
            switch metric {
            case .tokens:
                legendDot(color: .indigo, label: "Input")
                legendDot(color: .mint, label: "Output")
            case .requests:
                legendDot(color: .indigo, label: "OK")
                legendDot(color: .orange, label: "Err")
                if summary.cancelledRequests > 0 {
                    legendDot(color: .secondary, label: "Stop")
                }
            case .latency:
                legendDot(color: .cyan, label: "Avg TTFT")
            case .speed:
                legendDot(color: .purple, label: "tok/s")
            }
        }
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private func hoverReadout(for b: UsageTimeBucket) -> String {
        let timeTag = b.isPartial ? "\(b.label) (live)" : b.label
        switch metric {
        case .tokens:
            if tokenChartMode.isByModel && !snapshot.topTimeSeriesModels.isEmpty {
                if let focused = activeFocusedModel {
                    let slice = b.modelSlices.first(where: { $0.id == focused })
                    let tok = slice?.tokens ?? 0
                    let req = slice?.requests ?? 0
                    let pctPart: String = b.totalTokens > 0
                        ? " (\(UsageAnalytics.formatPercent(Double(tok) / Double(b.totalTokens))) of bucket)"
                        : ""
                    return "\(timeTag) · \(focused): \(UsageAnalytics.formatCompactNumber(tok)) tok\(pctPart) · \(req) req"
                }
                let top2 = b.modelSlices
                    .filter { $0.tokens > 0 }
                    .sorted { $0.tokens > $1.tokens }
                    .prefix(2)
                    .map { s in
                        let pct = b.totalTokens > 0 ? UsageAnalytics.formatPercent(Double(s.tokens) / Double(b.totalTokens)) : "0%"
                        return "\(s.id) \(pct)"
                    }
                    .joined(separator: " · ")
                let detail = top2.isEmpty ? "\(b.requests) req" : top2
                return "\(timeTag) · \(UsageAnalytics.formatCompactNumber(b.totalTokens)) tok · \(detail)"
            }
            let cachePart = b.cacheReadTokens > 0 ? " · Cache \(UsageAnalytics.formatCompactNumber(b.cacheReadTokens))" : ""
            return "\(timeTag) · \(UsageAnalytics.formatCompactNumber(b.totalTokens)) tok (In \(UsageAnalytics.formatCompactNumber(b.inputTokens)) · Out \(UsageAnalytics.formatCompactNumber(b.outputTokens))\(cachePart))"
        case .requests:
            let cancelPart = b.cancelledCount > 0 ? ", \(b.cancelledCount) stop" : ""
            return "\(timeTag) · \(b.requests) req (\(b.successCount) OK, \(b.errorCount) err\(cancelPart))"
        case .latency:
            let ttftStr = b.avgTTFTMs.map(UsageAnalytics.formatDurationMs) ?? "—"
            let durStr = b.avgDurationMs.map(UsageAnalytics.formatDurationMs) ?? "—"
            return "\(timeTag) · TTFT \(ttftStr) · Total \(durStr)"
        case .speed:
            let spdStr = b.avgTokensPerSec.map(UsageAnalytics.formatTokensPerSec) ?? "—"
            return "\(timeTag) · \(spdStr) · Out \(UsageAnalytics.formatCompactNumber(b.outputTokens))"
        }
    }

    // MARK: - Variant 2 Data: Independent Glowing Curves

    private func buildCurveSeriesData(
        from buckets: [UsageTimeBucket],
        palette: [String: ModelPaletteColor]
    ) -> (series: [CurveModelSeries], peaks: [CurvePeakBadge], yCeiling: Double) {
        guard !buckets.isEmpty else { return ([], [], 100) }
        let focused = activeFocusedModel
        let modelOrder = focused.map { [$0] } ?? snapshot.topTimeSeriesModels
        guard !modelOrder.isEmpty else { return ([], [], 100) }

        var allSeries: [CurveModelSeries] = []
        var maxVal: Double = 0

        for name in modelOrder {
            var allPts: [CurveModelPoint] = []
            allPts.reserveCapacity(buckets.count)

            for b in buckets {
                let tok = b.modelSlices.first(where: { $0.id == name })?.tokens ?? 0
                let val = Double(tok)
                maxVal = max(maxVal, val)
                let pt = CurveModelPoint(
                    id: "\(b.id)|\(name)",
                    bucketId: b.id,
                    bucketStart: b.bucketStart,
                    modelName: name,
                    value: val,
                    tokens: tok,
                    isPartial: b.isPartial
                )
                allPts.append(pt)
            }

            allSeries.append(CurveModelSeries(
                id: name,
                modelName: name,
                points: allPts
            ))
        }

        let yCeiling = max(10.0, maxVal * 1.18)

        // Annotate top 2 single-day peaks across models (or the focused model's peak), avoiding same-day collisions
        var peaks: [CurvePeakBadge] = []
        var claimedBucketIds = Set<Int64>()
        let candidateSeries = focused != nil ? allSeries : allSeries.filter { $0.modelName != "Other" }
        let rankedPeaks: [(series: CurveModelSeries, best: CurveModelPoint)] = candidateSeries.compactMap { s in
            guard let best = s.points.max(by: { $0.tokens < $1.tokens }), best.tokens > 0 else { return nil }
            return (s, best)
        }.sorted { $0.best.tokens > $1.best.tokens }

        for item in rankedPeaks {
            guard peaks.count < (focused != nil ? 1 : 2) else { break }
            guard !claimedBucketIds.contains(item.best.bucketId) else { continue }
            claimedBucketIds.insert(item.best.bucketId)
            let color = palette[item.series.modelName]?.top ?? .indigo
            peaks.append(CurvePeakBadge(
                id: "\(item.best.bucketId)|\(item.series.modelName)",
                bucketStart: item.best.bucketStart,
                value: item.best.value,
                label: UsageAnalytics.formatCompactNumber(item.best.tokens),
                color: color
            ))
        }

        return (allSeries, peaks, yCeiling)
    }

    // MARK: - Variant 3 Data: Stepped Stacked Terraces

    private func buildTerraceData(
        from buckets: [UsageTimeBucket]
    ) -> (rects: [TerraceSliceRect], totals: [TerraceColumnTotal], yCeiling: Double) {
        guard !buckets.isEmpty else { return ([], [], 100) }
        let focused = activeFocusedModel
        let modelOrder = focused.map { [$0] } ?? snapshot.topTimeSeriesModels
        guard !modelOrder.isEmpty else { return ([], [], 100) }

        var maxPeak: Double = 0
        var rects: [TerraceSliceRect] = []
        var totals: [TerraceColumnTotal] = []

        for b in buckets {
            let dur = max(60, b.bucketEnd.timeIntervalSince(b.bucketStart))
            let seam = dur * (buckets.count <= 14 ? 0.018 : 0.04)
            let x0 = b.bucketStart.addingTimeInterval(seam)
            let x1 = b.bucketEnd.addingTimeInterval(-seam)
            let xMid = b.bucketStart.addingTimeInterval(dur * 0.5)

            var sliceLookup: [String: Int] = [:]
            for s in b.modelSlices { sliceLookup[s.id] = s.tokens }

            let activeModels = modelOrder.filter { (sliceLookup[$0] ?? 0) > 0 }
            guard !activeModels.isEmpty else { continue }

            var running: Double = 0
            let denom = Double(max(1, b.totalTokens))

            for (idx, name) in activeModels.enumerated() {
                let tok = sliceLookup[name] ?? 0
                let delta: Double
                if normalizeModelShare {
                    delta = b.totalTokens > 0 ? (Double(tok) / denom) * 100.0 : 0.0
                } else {
                    delta = Double(tok)
                }
                let yLow = running
                let yHigh = running + delta
                running = yHigh

                rects.append(TerraceSliceRect(
                    id: "\(b.id)|\(name)",
                    bucketId: b.id,
                    xStart: x0,
                    xEnd: x1,
                    xMid: xMid,
                    modelName: name,
                    yStart: yLow,
                    yEnd: yHigh,
                    tokens: tok,
                    isTopOfStack: (idx == activeModels.count - 1),
                    isPartial: b.isPartial
                ))
            }

            maxPeak = max(maxPeak, running)
            let totalTok = focused.map { sliceLookup[$0] ?? 0 } ?? b.totalTokens
            let baseLbl: String
            if normalizeModelShare && focused != nil {
                baseLbl = "\(chartCount(running))%"
            } else {
                baseLbl = UsageAnalytics.formatCompactNumber(totalTok)
            }
            totals.append(TerraceColumnTotal(
                id: b.id,
                xMid: xMid,
                yTop: running,
                label: baseLbl,
                isPartial: b.isPartial
            ))
        }

        let yCeiling = normalizeModelShare ? 114.0 : max(10.0, maxPeak * 1.18)
        return (rects, totals, yCeiling)
    }

    private func shortModelCalloutName(_ full: String) -> String {
        let lower = full.lowercased()
        if lower.contains("neon") { return "Neon" }
        if lower.contains("opus") { return "Opus" }
        if lower.contains("sonnet") { return "Sonnet" }
        if lower.contains("helium") { return "Helium" }
        if lower.contains("hydrogen") { return "Hydro" }
        if lower.contains("carbon") { return "Carbon" }
        if lower.contains("astra") { return "Astra" }
        if lower.contains("sol") { return "Sol" }
        if lower.contains("deepseek") { return "DS" }
        if lower.contains("flash") { return "Flash" }
        return String(full.prefix(8))
    }

    private func paddedCurveXDomain(for buckets: [UsageTimeBucket]) -> ClosedRange<Date>? {
        guard let first = buckets.first, let last = buckets.last else { return nil }
        let step: TimeInterval
        if buckets.count >= 2 {
            step = max(3600, buckets[1].bucketStart.timeIntervalSince(first.bucketStart))
        } else {
            step = max(3600, first.bucketEnd.timeIntervalSince(first.bucketStart))
        }
        let padLeft = step * 0.28
        let padRight = step * 0.46
        return first.bucketStart.addingTimeInterval(-padLeft)...last.bucketStart.addingTimeInterval(padRight)
    }

    private func bucketMidpoint(_ b: UsageTimeBucket) -> Date {
        let dur = max(60, b.bucketEnd.timeIntervalSince(b.bucketStart))
        return b.bucketStart.addingTimeInterval(dur * 0.5)
    }

    private var heroChart: some View {
        let buckets = snapshot.timeBuckets
        let interpolation: InterpolationMethod = buckets.count >= 3 ? .monotone : .linear
        let hasModelData = (metric == .tokens && !snapshot.topTimeSeriesModels.isEmpty)
        let isCurvesMode = (hasModelData && tokenChartMode == .curves)
        let isTerracesMode = (hasModelData && tokenChartMode == .terraces)
        let palette = (isCurvesMode || isTerracesMode) ? activeModelPalette : [:]
        let isSingleFocused = (activeFocusedModel != nil)

        let curveData = isCurvesMode ? buildCurveSeriesData(from: buckets, palette: palette) : (series: [], peaks: [], yCeiling: 100.0)
        let terraceData = isTerracesMode ? buildTerraceData(from: buckets) : (rects: [], totals: [], yCeiling: 100.0)

        let curveXDomain = paddedCurveXDomain(for: buckets)
        let terraceXDomain: ClosedRange<Date>? = (isTerracesMode && !buckets.isEmpty)
            ? (buckets.first!.bucketStart...buckets.last!.bucketEnd)
            : nil
        let latencyValid = (metric == .latency) ? buckets.filter { $0.avgTTFTMs != nil } : []
        let speedValid = (metric == .speed) ? buckets.filter { $0.avgTokensPerSec != nil } : []
        let latencyCeiling = max(100, Double(latencyValid.compactMap(\.avgTTFTMs).max() ?? 100) * 1.18)
        let speedCeiling = max(10.0, (speedValid.compactMap(\.avgTokensPerSec).max() ?? 10.0) * 1.18)

        let baseChart = Chart {
            switch metric {
            case .tokens:
                if isCurvesMode {
                    // Independent smooth glowing curves for each model (seamless through live Today/Now bucket)
                    ForEach(curveData.series) { series in
                        let pal = palette[series.modelName] ?? ModelPaletteColor(top: .indigo, bottom: .indigo.opacity(0.7))
                        let isOther = (series.modelName == "Other" && !isSingleFocused)
                        let fillOpacity: Double = isSingleFocused ? 0.34 : (isOther ? 0.04 : 0.17)
                        let lineWidth: CGFloat = isSingleFocused ? 2.4 : (isOther ? 1.2 : 2.1)

                        ForEach(series.points) { pt in
                            AreaMark(
                                x: .value("Time", pt.bucketStart),
                                yStart: .value("Zero", 0.0),
                                yEnd: .value("Tokens", pt.value),
                                series: .value("Fill", "fill-\(series.modelName)")
                            )
                            .interpolationMethod(interpolation)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [pal.top.opacity(fillOpacity), pal.top.opacity(0.0)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value("Time", pt.bucketStart),
                                y: .value("Tokens", pt.value),
                                series: .value("Solid", "solid-\(series.modelName)")
                            )
                            .interpolationMethod(interpolation)
                            .foregroundStyle(pal.top.opacity(isOther ? 0.55 : 0.96))
                            .lineStyle(StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))

                            if buckets.count <= 14 && pt.tokens > 0 && !isOther {
                                if pt.isPartial {
                                    // Subtle glowing live halo around active endpoint while keeping the curve solid & uniform
                                    PointMark(
                                        x: .value("Time", pt.bucketStart),
                                        y: .value("Tokens", pt.value)
                                    )
                                    .foregroundStyle(pal.top.opacity(0.24))
                                    .symbolSize(hoveredBucketId == pt.bucketId ? 128 : 92)
                                }

                                PointMark(
                                    x: .value("Time", pt.bucketStart),
                                    y: .value("Tokens", pt.value)
                                )
                                .foregroundStyle(pal.top)
                                .symbolSize(hoveredBucketId == pt.bucketId ? 46 : (pt.isPartial ? 30 : 22))
                            }
                        }
                    }

                    // Peak value pills (when idle and <= 14 buckets)
                    if hoveredBucket == nil && buckets.count <= 14 {
                        ForEach(curveData.peaks) { pk in
                            PointMark(
                                x: .value("Time", pk.bucketStart),
                                y: .value("Peak", pk.value)
                            )
                            .opacity(0)
                            .annotation(position: .top, spacing: 6) {
                                Text(pk.label)
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(pk.color)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(pk.color.opacity(0.16), in: Capsule())
                                    .overlay(Capsule().strokeBorder(pk.color.opacity(0.35), lineWidth: 0.7))
                                    .fixedSize()
                            }
                        }
                    }

                    // Hover dots on hovered timestamp across all active models
                    if let hovered = hoveredBucket {
                        ForEach(curveData.series) { series in
                            if let pt = series.points.first(where: { $0.bucketId == hovered.id }), pt.tokens > 0 {
                                let pal = palette[series.modelName] ?? ModelPaletteColor(top: .indigo, bottom: .indigo)
                                PointMark(
                                    x: .value("Time", pt.bucketStart),
                                    y: .value("HoverVal", pt.value)
                                )
                                .foregroundStyle(pal.top)
                                .symbolSize(46)
                            }
                        }
                    }

                } else if isTerracesMode {
                    // Stepped stacked horizontal plateaus per bucket (uniform vibrant fill across all days including Today)
                    ForEach(terraceData.rects) { r in
                        let pal = palette[r.modelName] ?? ModelPaletteColor(top: .indigo, bottom: .indigo.opacity(0.7))
                        let isHoveredCol = (hoveredBucketId == r.bucketId)
                        let isDimmed = (hoveredBucketId != nil && !isHoveredCol)
                        let topAlpha: Double = isDimmed ? 0.34 : 0.86
                        let botAlpha: Double = isDimmed ? 0.24 : 0.66

                        RectangleMark(
                            xStart: .value("Start", r.xStart),
                            xEnd: .value("End", r.xEnd),
                            yStart: .value("Low", r.yStart),
                            yEnd: .value("High", r.yEnd)
                        )
                        .foregroundStyle(
                            LinearGradient(
                                colors: [pal.top.opacity(topAlpha), pal.bottom.opacity(botAlpha)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        // Crisp horizontal top ridge on every terrace cap
                        if r.isTopOfStack {
                            RuleMark(
                                xStart: .value("CapStart", r.xStart),
                                xEnd: .value("CapEnd", r.xEnd),
                                y: .value("Cap", r.yEnd)
                            )
                            .foregroundStyle(pal.top.opacity(isDimmed ? 0.4 : 0.96))
                            .lineStyle(StrokeStyle(lineWidth: 2.0))
                        }

                        // Subtle in-terrace callout for dominant blocks on 7D absolute view
                        if buckets.count <= 7 && !normalizeModelShare && hoveredBucketId == nil,
                           (r.yEnd - r.yStart) >= terraceData.yCeiling * 0.24 {
                            PointMark(
                                x: .value("Mid", r.xMid),
                                y: .value("CenterY", (r.yStart + r.yEnd) * 0.5)
                            )
                            .opacity(0)
                            .annotation(position: .overlay) {
                                Text("\(shortModelCalloutName(r.modelName)) \(UsageAnalytics.formatCompactNumber(r.tokens))")
                                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.9))
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                        }
                    }

                    // Floating column totals above each terrace
                    ForEach(terraceData.totals) { tot in
                        let isHovered = (hoveredBucketId == tot.id)
                        if buckets.count <= 14 || isHovered {
                            PointMark(
                                x: .value("Mid", tot.xMid),
                                y: .value("Top", tot.yTop)
                            )
                            .opacity(0)
                            .annotation(position: .top, spacing: 4) {
                                HStack(spacing: 4) {
                                    if tot.isPartial {
                                        Circle()
                                            .fill(Color.green)
                                            .frame(width: 5, height: 5)
                                            .shadow(color: Color.green.opacity(0.65), radius: 2.5)
                                    }
                                    Text(tot.label)
                                        .font(.system(size: isHovered ? 10 : 9.2, weight: (isHovered || tot.isPartial) ? .bold : .semibold, design: .monospaced))
                                        .foregroundStyle((isHovered || tot.isPartial) ? Color.primary : Color.secondary.opacity(0.9))
                                }
                                .lineLimit(1)
                                .fixedSize()
                            }
                        }
                    }
                } else {
                    ForEach(buckets) { b in
                        AreaMark(
                            x: .value("Time", b.bucketStart),
                            yStart: .value("Zero", 0),
                            yEnd: .value("Input", b.inputTokens),
                            series: .value("Series", "Input")
                        )
                        .interpolationMethod(interpolation)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.indigo.opacity(0.36), Color.indigo.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        LineMark(
                            x: .value("Time", b.bucketStart),
                            y: .value("Input", b.inputTokens),
                            series: .value("Series", "Input")
                        )
                        .interpolationMethod(interpolation)
                        .foregroundStyle(Color.indigo)
                        .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    }

                    ForEach(buckets) { b in
                        AreaMark(
                            x: .value("Time", b.bucketStart),
                            yStart: .value("Zero", 0),
                            yEnd: .value("Output", b.outputTokens),
                            series: .value("Series", "Output")
                        )
                        .interpolationMethod(interpolation)
                        .foregroundStyle(
                            LinearGradient(
                                colors: [Color.mint.opacity(0.32), Color.mint.opacity(0.02)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                        LineMark(
                            x: .value("Time", b.bucketStart),
                            y: .value("Output", b.outputTokens),
                            series: .value("Series", "Output")
                        )
                        .interpolationMethod(interpolation)
                        .foregroundStyle(Color.mint)
                        .lineStyle(StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    }
                }

            case .requests:
                ForEach(buckets) { b in
                    BarMark(
                        x: .value("Time", b.bucketStart),
                        y: .value("OK", b.successCount)
                    )
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.indigo, Color.blue.opacity(0.85)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .cornerRadius(4)

                    if b.errorCount > 0 {
                        BarMark(
                            x: .value("Time", b.bucketStart),
                            y: .value("Errors", b.errorCount)
                        )
                        .foregroundStyle(Color.orange)
                        .cornerRadius(4)
                    }

                    if b.cancelledCount > 0 {
                        BarMark(
                            x: .value("Time", b.bucketStart),
                            y: .value("Stop", b.cancelledCount)
                        )
                        .foregroundStyle(Color.secondary.opacity(0.65))
                        .cornerRadius(4)
                    }
                }

            case .latency:
                ForEach(latencyValid) { b in
                    let ms = b.avgTTFTMs ?? 0
                    AreaMark(
                        x: .value("Time", b.bucketStart),
                        yStart: .value("Zero", 0),
                        yEnd: .value("TTFT", ms)
                    )
                    .interpolationMethod(latencyValid.count >= 3 ? .monotone : .linear)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.cyan.opacity(0.32), Color.cyan.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    LineMark(
                        x: .value("Time", b.bucketStart),
                        y: .value("TTFT", ms)
                    )
                    .interpolationMethod(latencyValid.count >= 3 ? .monotone : .linear)
                    .foregroundStyle(Color.cyan)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))

                    PointMark(
                        x: .value("Time", b.bucketStart),
                        y: .value("TTFT", ms)
                    )
                    .foregroundStyle(Color.cyan)
                    .symbolSize(24)
                }

            case .speed:
                ForEach(speedValid) { b in
                    let tps = b.avgTokensPerSec ?? 0
                    AreaMark(
                        x: .value("Time", b.bucketStart),
                        yStart: .value("Zero", 0.0),
                        yEnd: .value("TPS", tps)
                    )
                    .interpolationMethod(speedValid.count >= 3 ? .monotone : .linear)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color.purple.opacity(0.34), Color.purple.opacity(0.02)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    LineMark(
                        x: .value("Time", b.bucketStart),
                        y: .value("TPS", tps)
                    )
                    .interpolationMethod(speedValid.count >= 3 ? .monotone : .linear)
                    .foregroundStyle(Color.purple)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round))

                    PointMark(
                        x: .value("Time", b.bucketStart),
                        y: .value("TPS", tps)
                    )
                    .foregroundStyle(Color.purple)
                    .symbolSize(24)
                }
            }

            if !isTerracesMode, let hovered = hoveredBucket {
                RuleMark(x: .value("Hover", hovered.bucketStart))
                    .foregroundStyle(Color.primary.opacity(0.32))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
        }
        .chartLegend(.hidden)
        .chartXAxis {
            if buckets.count <= 7 {
                let tickDates: [Date] = isTerracesMode ? buckets.map(bucketMidpoint) : buckets.map(\.bucketStart)
                AxisMarks(values: tickDates) { value in
                    if !isTerracesMode {
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                            .foregroundStyle(Color.primary.opacity(0.06))
                    }
                    AxisValueLabel(centered: false, anchor: .top) {
                        if let dt = value.as(Date.self),
                           let matched = buckets.min(by: {
                               let refA = isTerracesMode ? bucketMidpoint($0) : $0.bucketStart
                               let refB = isTerracesMode ? bucketMidpoint($1) : $1.bucketStart
                               return abs(refA.timeIntervalSince(dt)) < abs(refB.timeIntervalSince(dt))
                           }) {
                            let isHovered = (hoveredBucketId == matched.id)
                            HStack(spacing: 3) {
                                Text(formatAxisDate(matched.bucketStart))
                                    .font(.system(size: 10, weight: (isHovered || matched.isPartial) ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle((isHovered || matched.isPartial) ? Color.primary : Color.secondary)
                                if matched.isPartial && (isCurvesMode || isTerracesMode)
                                    && matched.bucketEnd.timeIntervalSince(matched.bucketStart) <= 90_000 {
                                    HStack(spacing: 3) {
                                        Circle()
                                            .fill(Color.green)
                                            .frame(width: 4.5, height: 4.5)
                                        Text(engine.selectedRange == .day24h ? "Now" : "Today")
                                            .font(.system(size: 8, weight: .semibold))
                                    }
                                    .foregroundStyle(Color.primary.opacity(0.88))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.primary.opacity(0.08), in: Capsule())
                                }
                            }
                            .fixedSize()
                        }
                    }
                }
            } else {
                AxisMarks(values: .automatic(desiredCount: 6)) { value in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                        .foregroundStyle(Color.primary.opacity(0.07))
                    AxisValueLabel {
                        if let dt = value.as(Date.self) {
                            Text(formatAxisDate(dt))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: (isCurvesMode || isTerracesMode) ? [3, 3] : []))
                    .foregroundStyle(Color.primary.opacity(0.075))
                AxisValueLabel {
                    if metric == .speed, let dbl = value.as(Double.self) {
                        Text(UsageAnalytics.formatTokensPerSec(dbl))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else if isTerracesMode && normalizeModelShare, let dbl = value.as(Double.self) {
                        if dbl <= 100.5 {
                            Text("\(chartCount(dbl))%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    } else if let dbl = value.as(Double.self) {
                        Text(formatYAxis(chartCount(dbl)))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else if let num = value.as(Int.self) {
                        Text(formatYAxis(num))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle()
                    .fill(Color.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            let origin = geo[proxy.plotAreaFrame].origin
                            let relX = location.x - origin.x
                            guard relX >= 0,
                                  relX <= proxy.plotAreaSize.width,
                                  let date: Date = proxy.value(atX: relX) else {
                                hoveredBucketId = nil
                                return
                            }
                            if isTerracesMode,
                               let inside = buckets.first(where: { date >= $0.bucketStart && date < $0.bucketEnd }) {
                                hoveredBucketId = inside.id
                            } else if let nearest = buckets.min(by: {
                                let refA = isTerracesMode ? bucketMidpoint($0) : $0.bucketStart
                                let refB = isTerracesMode ? bucketMidpoint($1) : $1.bucketStart
                                return abs(refA.timeIntervalSince(date)) < abs(refB.timeIntervalSince(date))
                            }) {
                                hoveredBucketId = nearest.id
                            }
                        case .ended:
                            hoveredBucketId = nil
                        }
                    }
            }
        }

        return Group {
            if metric == .latency && latencyValid.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "bolt.slash")
                        .font(.system(size: 18))
                        .foregroundStyle(.tertiary)
                    Text("No TTFT latency samples recorded in this period")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if metric == .speed && speedValid.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "gauge.with.dots.needle.0percent")
                        .font(.system(size: 18))
                        .foregroundStyle(.tertiary)
                    Text("No generation speed samples (≥20 output tokens) in this period")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if isCurvesMode, let curveXDomain {
                baseChart
                    .chartXScale(domain: curveXDomain)
                    .chartYScale(domain: 0...curveData.yCeiling)
            } else if isTerracesMode, let terraceXDomain {
                baseChart
                    .chartXScale(domain: terraceXDomain)
                    .chartYScale(domain: 0...terraceData.yCeiling)
            } else if metric == .latency, let curveXDomain {
                baseChart
                    .chartXScale(domain: curveXDomain)
                    .chartYScale(domain: 0...latencyCeiling)
            } else if metric == .speed, let curveXDomain {
                baseChart
                    .chartXScale(domain: curveXDomain)
                    .chartYScale(domain: 0...speedCeiling)
            } else {
                baseChart
            }
        }
    }

    private func formatAxisDate(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        switch engine.selectedRange {
        case .day24h: f.dateFormat = "HH:00"
        case .week7d: f.dateFormat = "EEE"
        case .month30d, .all: f.dateFormat = "MMM d"
        }
        return f.string(from: date)
    }

    private func formatYAxis(_ value: Int) -> String {
        switch metric {
        case .tokens, .requests:
            return UsageAnalytics.formatCompactNumber(value)
        case .latency:
            return UsageAnalytics.formatDurationMs(value)
        case .speed:
            return "\(value) t/s"
        }
    }

    // MARK: - Provider Mix & Top Models Row

    private var breakdownRow: some View {
        HStack(alignment: .top, spacing: 12) {
            providerMixCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            topModelsCard
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var providerMixCard: some View {
        let providers = snapshot.providers
        let items = Array(providers.prefix(6)) + providers.dropFirst(6).filter { $0.name == engine.selectedProvider }
        let totalRangeTokens = providers.reduce(0) { total, provider in
            let (sum, overflow) = total.addingReportingOverflow(provider.totalTokens)
            return overflow ? Int.max : sum
        }
        let useTokens = totalRangeTokens > 0
        let displayedTokens = engine.selectedProvider == nil ? totalRangeTokens : summary.totalTokens
        let centerValue = useTokens ? displayedTokens : summary.totalRequests

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Provider Share", systemImage: "square.stack.3d.up.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if let active = engine.selectedProvider {
                    Button {
                        engine.selectedProvider = nil
                    } label: {
                        HStack(spacing: 3) {
                            Text(active)
                            Image(systemName: "xmark.circle.fill")
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.indigo)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.indigo.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("\(snapshot.providers.count) active")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            if #available(macOS 14.0, *) {
                HStack(spacing: 14) {
                    ZStack {
                        Chart(providers) { item in
                            let isDimmed = engine.selectedProvider != nil && engine.selectedProvider != item.name
                            let sliceValue = useTokens ? item.totalTokens : item.requests
                            SectorMark(
                                angle: .value(useTokens ? "Tokens" : "Requests", max(0, sliceValue)),
                                innerRadius: .ratio(0.64),
                                angularInset: 2.0
                            )
                            .cornerRadius(4)
                            .foregroundStyle(colorForProvider(item.name).opacity(isDimmed ? 0.25 : 1.0))
                        }
                        .chartLegend(.hidden)
                        .frame(width: 124, height: 124)

                        VStack(spacing: 1) {
                            Text(UsageAnalytics.formatCompactNumber(centerValue))
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text(useTokens ? "tokens" : "req")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                    }

                    providerLegendList(items, useTokens: useTokens)
                }
                .frame(maxHeight: .infinity, alignment: .center)
            } else {
                VStack(spacing: 10) {
                    GeometryReader { geo in
                        HStack(spacing: 2) {
                            ForEach(items) { item in
                                let isDimmed = engine.selectedProvider != nil && engine.selectedProvider != item.name
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(colorForProvider(item.name).opacity(isDimmed ? 0.25 : 1.0))
                                    .frame(width: max(6, geo.size.width * item.tokenShare - 2))
                            }
                        }
                    }
                    .frame(height: 12)

                    providerLegendList(items, useTokens: useTokens)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func providerLegendList(_ items: [UsageCategoryStat], useTokens: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(items) { item in
                let isSelected = engine.selectedProvider == item.name
                let isDimmed = engine.selectedProvider != nil && !isSelected

                Button {
                    engine.toggleProviderFilter(item.name)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(colorForProvider(item.name))
                            .frame(width: 7.5, height: 7.5)
                        Text(item.name)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(UsageAnalytics.formatCompactNumber(useTokens ? item.totalTokens : item.requests))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(UsageAnalytics.formatPercent(item.tokenShare))
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .frame(width: 38, alignment: .trailing)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSelected ? Color.indigo.opacity(0.14) : Color.clear)
                    )
                    .opacity(isDimmed ? 0.45 : 1.0)
                }
                .buttonStyle(.plain)
                .help("Click to filter by \(item.name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func barScale(for items: [UsageCategoryStat]) -> (UsageCategoryStat) -> Double {
        let hasAnyTokens = items.contains { $0.totalTokens > 0 }
        let value: (UsageCategoryStat) -> Int = { hasAnyTokens ? $0.totalTokens : $0.requests }
        let maximum = Double(max(1, items.map(value).max() ?? 1))
        return { Double(value($0)) / maximum }
    }

    private var topModelsCard: some View {
        let items = Array(snapshot.models.prefix(5))
        let scale = barScale(for: items)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Top Models", systemImage: "cpu.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("\(snapshot.models.count) total")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 9) {
                ForEach(items) { item in
                    let prov = item.subtitle ?? ""
                    let tint = colorForProvider(prov)
                    let ratio = scale(item)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Text(item.name)
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                                .truncationMode(.tail)

                            if !prov.isEmpty {
                                Text(prov)
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(tint)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(tint.opacity(0.14), in: Capsule())
                                    .lineLimit(1)
                            }

                            Spacer(minLength: 4)

                            if let tps = item.avgTokensPerSec {
                                Text(UsageAnalytics.formatTokensPerSec(tps))
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.cyan)
                            }

                            Text("\(UsageAnalytics.formatCompactNumber(item.totalTokens)) · \(item.requests)r")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: [tint, tint.opacity(0.65)],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(width: geo.size.width * ratio)
                            }
                        }
                        .frame(height: 5.5)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Bottom Insights Row (Reasoning Effort + 24h Rhythm)

    private var insightsRow: some View {
        HStack(alignment: .top, spacing: 12) {
            if !snapshot.efforts.isEmpty {
                effortDistributionCard
                    .frame(maxWidth: .infinity)
            }
            hourlyActivityCard
                .frame(maxWidth: .infinity)
        }
    }

    private var effortDistributionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Reasoning Effort", systemImage: "brain.head.profile")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("\(snapshot.efforts.reduce(0) { saturatedCount($0, $1.requests) }) tagged")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Chart(snapshot.efforts) { item in
                BarMark(
                    x: .value("Effort", item.label),
                    y: .value("Requests", item.requests)
                )
                .foregroundStyle(colorForEffort(item.level))
                .cornerRadius(5)
                .annotation(position: .top, alignment: .center) {
                    Text("\(item.requests)")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .chartLegend(.hidden)
            .chartYAxis(.hidden)
            .chartXAxis {
                AxisMarks { value in
                    AxisValueLabel {
                        if let label = value.as(String.self) {
                            Text(label)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(height: 118)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var hourlyActivityCard: some View {
        let peakHour = snapshot.hourlyProfile.max(by: { $0.requests < $1.requests })

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Activity by Hour", systemImage: "clock.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                if let peak = peakHour, peak.requests > 0 {
                    Text("Peak \(String(format: "%02d:00", peak.hour))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            Chart(snapshot.hourlyProfile) { point in
                BarMark(
                    x: .value("Hour", point.hour),
                    y: .value("Requests", point.requests)
                )
                .foregroundStyle(
                    point.hour == peakHour?.hour && point.requests > 0
                        ? Color.cyan
                        : Color.indigo.opacity(0.75)
                )
                .cornerRadius(2.5)
            }
            .chartLegend(.hidden)
            .chartYAxis(.hidden)
            .chartXScale(domain: 0...23)
            .chartXAxis {
                AxisMarks(values: [0, 6, 12, 18, 23]) { value in
                    AxisValueLabel {
                        if let h = value.as(Int.self) {
                            Text("\(String(format: "%02d", h))h")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(height: 118)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    // MARK: - Detail Breakdown & Activity Card

    private var detailBreakdownCard: some View {
        VStack(alignment: .leading, spacing: 11) {
            detailCardHeader

            Divider()
                .opacity(0.6)

            switch detailTab {
            case .sources:
                sourcesBreakdownTable
            case .models:
                modelsBreakdownTable
            case .accounts:
                accountsBreakdownView
            case .recent:
                recentActivityTable
            }

            if !summary.statusBreakdown.isEmpty || summary.p50TTFTMs != nil || summary.p50DurationMs != nil {
                Divider()
                    .opacity(0.6)
                detailCardFooter
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var detailCardHeader: some View {
        HStack(spacing: 10) {
            Label(detailTabTitle, systemImage: detailTabIcon)
                .font(.system(size: 12.5, weight: .semibold))

            if detailTab == .recent {
                recentFilterPills
            } else {
                Text(detailTabSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Picker("", selection: $detailTab) {
                ForEach(DetailBreakdownTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 284)
        }
    }

    private var detailTabTitle: String {
        switch detailTab {
        case .sources: return "Sources & Routes"
        case .models: return "Model Matrix"
        case .accounts: return "Account Pool"
        case .recent: return "Recent Activity"
        }
    }

    private var detailTabIcon: String {
        switch detailTab {
        case .sources: return "point.3.connected.trianglepath.dotted"
        case .models: return "cpu.fill"
        case .accounts: return "person.2.fill"
        case .recent: return "clock.arrow.circlepath"
        }
    }

    private var detailTabSubtitle: String {
        switch detailTab {
        case .sources:
            let count = snapshot.providers.count
            return "\(count) source\(count == 1 ? "" : "s")"
        case .models:
            let count = snapshot.models.count
            return "\(count) model\(count == 1 ? "" : "s")"
        case .accounts:
            let active = snapshot.accounts.count
            if showIdlePool && !managedAccounts.isEmpty {
                return "\(active) active · \(managedAccounts.count) in pool"
            }
            return "\(active) account\(active == 1 ? "" : "s")"
        case .recent:
            return ""
        }
    }

    private var recentFilterPills: some View {
        HStack(spacing: 4) {
            Button {
                recentErrorsOnly = false
                showAllRecent = false
            } label: {
                Text("All \(snapshot.recentEvents.count)")
                    .font(.system(size: 10, weight: !recentErrorsOnly ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(!recentErrorsOnly ? Color.indigo : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (!recentErrorsOnly ? Color.indigo.opacity(0.15) : Color.secondary.opacity(0.1)),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)

            Button {
                recentErrorsOnly = true
                showAllRecent = false
            } label: {
                let errTotal = summary.errorRequests
                let errShown = snapshot.recentErrors.count
                let errLabel = errTotal > errShown
                    ? "Errors \(errShown)/\(UsageAnalytics.formatCompactNumber(errTotal))"
                    : "Errors \(errShown)"
                let hasErrors = errTotal > 0
                let active = recentErrorsOnly
                Text(errLabel)
                    .font(.system(size: 10, weight: active ? .semibold : .medium, design: .monospaced))
                    .foregroundStyle(active ? (hasErrors ? Color.red : .primary) : (hasErrors ? Color.orange : .secondary))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (active
                            ? (hasErrors ? Color.red.opacity(0.16) : Color.secondary.opacity(0.16))
                            : (hasErrors ? Color.orange.opacity(0.12) : Color.secondary.opacity(0.08))),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Sources Table

    private var sourcesBreakdownTable: some View {
        let items = snapshot.providers
        let scale = barScale(for: items)

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                tableHeader("SOURCE", alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                tableHeader("REQ", width: 54)
                tableHeader("STATUS", width: 88)
                tableHeader("TOKENS", width: 112)
                tableHeader("CACHE", width: 54)
                tableHeader("SPEED", width: 64)
                tableHeader("TTFT", width: 52)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)

            VStack(spacing: 4) {
                ForEach(items) { item in
                    let tint = colorForProvider(item.name)
                    let isSelected = engine.selectedProvider == item.name
                    let isDimmed = engine.selectedProvider != nil && !isSelected
                    let barRatio = scale(item)
                    let barColor: Color = (item.successCount == 0 && item.errorCount > 0) ? .orange : tint

                    Button {
                        engine.toggleProviderFilter(item.name)
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(tint)
                                        .frame(width: 7, height: 7)
                                    Text(item.name)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    if isSelected {
                                        Text("Filtered")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(.indigo)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(Color.indigo.opacity(0.16), in: Capsule())
                                    }
                                    Spacer(minLength: 0)
                                }

                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Capsule()
                                            .fill(Color.primary.opacity(0.07))
                                        Capsule()
                                            .fill(barColor.opacity(0.85))
                                            .frame(width: geo.size.width * barRatio)
                                    }
                                }
                                .frame(height: 3.5)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            Text(UsageAnalytics.formatCompactNumber(item.requests))
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.primary)
                                .frame(width: 54, alignment: .trailing)

                            categoryStatusBadge(for: item, compact: false)
                                .frame(width: 88, alignment: .trailing)

                            tokenPairCell(
                                total: item.totalTokens,
                                input: item.inputTokens,
                                output: item.outputTokens,
                                width: 112
                            )

                            Text(item.cacheReadTokens > 0 ? UsageAnalytics.formatPercent(item.cacheHitRate) : "—")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(item.cacheReadTokens > 0 ? Color.mint : Color.secondary.opacity(0.55))
                                .frame(width: 54, alignment: .trailing)

                            Text(item.avgTokensPerSec.map(UsageAnalytics.formatTokensPerSec) ?? "—")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(item.avgTokensPerSec != nil ? Color.cyan : Color.secondary.opacity(0.55))
                                .frame(width: 64, alignment: .trailing)

                            Text(item.avgTTFTMs.map(UsageAnalytics.formatDurationMs) ?? "—")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(item.avgTTFTMs != nil ? Color.secondary : Color.secondary.opacity(0.55))
                                .frame(width: 52, alignment: .trailing)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.indigo.opacity(0.11) : Color.primary.opacity(0.025))
                        )
                        .opacity(isDimmed ? 0.45 : 1.0)
                    }
                    .buttonStyle(.plain)
                    .help("Click to filter stats by \(item.name)")
                }
            }
        }
    }

    // MARK: - Models Matrix Table

    private var modelsBreakdownTable: some View {
        let allItems = snapshot.models
        let limit = showAllModels ? allItems.count : min(allItems.count, 8)
        let items = Array(allItems.prefix(limit))
        let scale = barScale(for: allItems)

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                tableHeader("MODEL", alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                tableHeader("REQ", width: 48)
                tableHeader("OK", width: 66)
                tableHeader("TOKENS", width: 104)
                tableHeader("CACHE", width: 52)
                tableHeader("THINK", width: 50)
                tableHeader("SPEED", width: 62)
                tableHeader("TTFT", width: 50)
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)

            VStack(spacing: 4) {
                ForEach(items) { item in
                    let prov = item.subtitle ?? ""
                    let tint = colorForProvider(prov)
                    let barRatio = scale(item)
                    let barColor: Color = (item.successCount == 0 && item.errorCount > 0) ? .orange : tint

                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text(item.name)
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if !prov.isEmpty {
                                    Text(prov)
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(tint)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(tint.opacity(0.14), in: Capsule())
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }

                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule()
                                        .fill(Color.primary.opacity(0.07))
                                    Capsule()
                                        .fill(barColor.opacity(0.85))
                                        .frame(width: geo.size.width * barRatio)
                                }
                            }
                            .frame(height: 3.5)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Text(UsageAnalytics.formatCompactNumber(item.requests))
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .frame(width: 48, alignment: .trailing)

                        categoryStatusBadge(for: item, compact: true)
                            .frame(width: 66, alignment: .trailing)

                        tokenPairCell(
                            total: item.totalTokens,
                            input: item.inputTokens,
                            output: item.outputTokens,
                            width: 104
                        )

                        Text(item.cacheReadTokens > 0 ? UsageAnalytics.formatPercent(item.cacheHitRate) : "—")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(item.cacheReadTokens > 0 ? Color.mint : Color.secondary.opacity(0.55))
                            .frame(width: 52, alignment: .trailing)

                        Text(item.reasoningTokens > 0 ? UsageAnalytics.formatPercent(item.thinkingShare) : "—")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(item.reasoningTokens > 0 ? Color.purple : Color.secondary.opacity(0.55))
                            .frame(width: 50, alignment: .trailing)

                        Text(item.avgTokensPerSec.map(UsageAnalytics.formatTokensPerSec) ?? "—")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(item.avgTokensPerSec != nil ? Color.cyan : Color.secondary.opacity(0.55))
                            .frame(width: 62, alignment: .trailing)

                        Text(item.avgTTFTMs.map(UsageAnalytics.formatDurationMs) ?? "—")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(item.avgTTFTMs != nil ? Color.secondary : Color.secondary.opacity(0.55))
                            .frame(width: 50, alignment: .trailing)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.025))
                    )
                }
            }

            if allItems.count > 8 {
                Button {
                    showAllModels.toggle()
                } label: {
                    Text(showAllModels ? "Show top 8 models" : "Show all \(allItems.count) models")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.indigo)
                        .padding(.top, 8)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Accounts Pool View

    private var showIdlePool: Bool {
        engine.selectedProvider == nil || engine.selectedProvider == "Antigravity"
    }

    private var accountsBreakdownView: some View {
        let managedMap = Dictionary(
            managedAccounts.map { ($0.email.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let activeItems = showAllAccounts ? snapshot.accounts : Array(snapshot.accounts.prefix(10))
        let activeAntigravityEmails = Set(
            snapshot.accounts
                .filter { ($0.subtitle ?? "Antigravity") == "Antigravity" }
                .map { $0.name.lowercased() }
        )
        let idleAccounts: [ManagedAccount] = showIdlePool
            ? managedAccounts.filter { !activeAntigravityEmails.contains($0.email.lowercased()) }
            : []
        let scale = barScale(for: snapshot.accounts)

        return VStack(alignment: .leading, spacing: 10) {
            if !activeItems.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        tableHeader("ACCOUNT", alignment: .leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        tableHeader("REQ", width: 48)
                        tableHeader("STATUS", width: 88)
                        tableHeader("TOKENS", width: 106)
                        tableHeader("CACHE", width: 54)
                        tableHeader("SPEED", width: 62)
                        tableHeader("TTFT", width: 52)
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)

                    VStack(spacing: 4) {
                        ForEach(activeItems) { item in
                            let prov = item.subtitle ?? "Antigravity"
                            let tint = colorForProvider(prov)
                            let managed = (prov == "Antigravity") ? managedMap[item.name.lowercased()] : nil
                            let barRatio = scale(item)
                            let barColor: Color = (item.successCount == 0 && item.errorCount > 0) ? .orange : tint

                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 3.5) {
                                    HStack(spacing: 5) {
                                        Text(item.name)
                                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)

                                        Text(prov)
                                            .font(.system(size: 8.5, weight: .medium))
                                            .foregroundStyle(tint)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(tint.opacity(0.14), in: Capsule())
                                            .fixedSize()

                                        Spacer(minLength: 0)
                                    }

                                    HStack(spacing: 6) {
                                        if let acct = managed {
                                            accountLiveBadges(for: acct)
                                        }
                                        GeometryReader { geo in
                                            ZStack(alignment: .leading) {
                                                Capsule()
                                                    .fill(Color.primary.opacity(0.07))
                                                Capsule()
                                                    .fill(barColor.opacity(0.85))
                                                    .frame(width: geo.size.width * barRatio)
                                            }
                                        }
                                        .frame(height: 3.5)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Text(UsageAnalytics.formatCompactNumber(item.requests))
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .frame(width: 48, alignment: .trailing)

                                categoryStatusBadge(for: item, compact: false)
                                    .frame(width: 88, alignment: .trailing)

                                tokenPairCell(
                                    total: item.totalTokens,
                                    input: item.inputTokens,
                                    output: item.outputTokens,
                                    width: 106
                                )

                                Text(item.cacheReadTokens > 0 ? UsageAnalytics.formatPercent(item.cacheHitRate) : "—")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(item.cacheReadTokens > 0 ? Color.mint : Color.secondary.opacity(0.55))
                                    .frame(width: 54, alignment: .trailing)

                                Text(item.avgTokensPerSec.map(UsageAnalytics.formatTokensPerSec) ?? "—")
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(item.avgTokensPerSec != nil ? Color.cyan : Color.secondary.opacity(0.55))
                                    .frame(width: 62, alignment: .trailing)

                                Text(item.avgTTFTMs.map(UsageAnalytics.formatDurationMs) ?? "—")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(item.avgTTFTMs != nil ? Color.secondary : Color.secondary.opacity(0.55))
                                    .frame(width: 52, alignment: .trailing)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.primary.opacity(0.025))
                            )
                        }
                    }
                    if snapshot.accounts.count > 10 {
                        Button(showAllAccounts ? "Show top 10 accounts" : "Show all \(snapshot.accounts.count) accounts") {
                            showAllAccounts.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.indigo)
                        .padding(.top, 8)
                    }
                }
            } else if idleAccounts.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.secondary)
                    Text("No per-account OAuth proxy requests recorded in \(snapshot.range.displayTitle.lowercased()).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }

            if !idleAccounts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Idle in Local Proxy Pool (\(idleAccounts.count))")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 6) {
                        ForEach(idleAccounts) { acct in
                            idleAccountChip(acct)
                        }
                    }
                }
            }

            if summary.agyCLIRequests > 0 || summary.agyIDERequests > 0 {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Text("Native agy CLI & Antigravity IDE conversation databases do not store account emails per request.")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                }
                .padding(.top, 2)
            }
        }
    }

    private func accountWarning(for acct: ManagedAccount) -> (label: String, color: Color, help: String)? {
        if acct.isDisabled { return ("Paused", .orange, "Account paused") }
        if acct.quota?.needsVerification == true { return ("Verify", .orange, "Verification required") }
        if acct.quota?.isForbidden == true { return ("Forbidden", .red, "Access forbidden") }
        if let error = acct.lastError, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ("Error", .red, error)
        }
        return nil
    }

    @ViewBuilder
    private func accountLiveBadges(for acct: ManagedAccount) -> some View {
        if let tier = acct.tierBadgeText {
            let tierColor: Color = acct.isTrialSubscription ? .orange : (acct.normalizedTier == "ULTRA" ? .purple : .blue)
            Text(tier)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(tierColor)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(tierColor.opacity(0.14), in: Capsule())
        }
        if let warning = accountWarning(for: acct) {
            Text(warning.label)
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(warning.color)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(warning.color.opacity(0.16), in: Capsule())
                .help(warning.help)
        } else if acct.quota != nil {
            let pct = acct.effectiveQuotaPercentage()
            let qColor: Color = pct >= 50 ? .green : (pct >= 20 ? .orange : .red)
            Text("\(pct)% left")
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(qColor)
                .padding(.horizontal, 4.5)
                .padding(.vertical, 1)
                .background(qColor.opacity(0.13), in: Capsule())
        }
    }

    private func idleAccountChip(_ acct: ManagedAccount) -> some View {
        let warning = accountWarning(for: acct)
        let missingToken = acct.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let dotColor: Color = warning?.color ?? (missingToken ? .red : .green)

        return HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)

            Text(acct.email)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(acct.isDisabled ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 4)

            if let tier = acct.tierBadgeText {
                let tierColor: Color = acct.isTrialSubscription ? .orange : (acct.normalizedTier == "ULTRA" ? .purple : .blue)
                Text(tier)
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(tierColor)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1)
                    .background(tierColor.opacity(0.13), in: Capsule())
            }

            if let warning {
                Text(warning.label)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(warning.color)
                    .help(warning.help)
            } else if acct.quota != nil {
                let pct = acct.effectiveQuotaPercentage()
                Text("\(pct)%")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(pct >= 50 ? .green : (pct >= 20 ? .orange : .red))
            } else {
                Text("0 req")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5.5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
    }

    // MARK: - Recent Activity Table

    private var recentActivityTable: some View {
        let sourceList = recentErrorsOnly ? snapshot.recentErrors : snapshot.recentEvents
        let limit = showAllRecent ? sourceList.count : min(sourceList.count, 10)
        let items = Array(sourceList.prefix(limit))

        return VStack(spacing: 0) {
            if items.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: recentErrorsOnly ? "checkmark.seal.fill" : "clock")
                        .foregroundStyle(recentErrorsOnly ? .green : .secondary)
                    Text(recentErrorsOnly ? "No failed requests in \(snapshot.range.displayTitle.lowercased())." : "No recent activity in this range.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 8) {
                    tableHeader("TIME", width: 56, alignment: .leading)
                    tableHeader("CODE", width: 42, alignment: .center)
                    tableHeader("MODEL & ROUTE", alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    tableHeader("TOKENS", width: 98)
                    tableHeader("CACHE", width: 50)
                    tableHeader("SPEED", width: 60)
                    tableHeader("TTFT", width: 52)
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)

                VStack(spacing: 4) {
                    ForEach(items) { ev in
                        let provTint = colorForProvider(ev.provider)
                        let statusColor = colorForStatusCode(ev.statusCode)
                        let cacheRatio: Double? = (ev.cacheReadTokens > 0 && ev.inputTokens > 0)
                            ? min(1.0, Double(ev.cacheReadTokens) / Double(ev.inputTokens))
                            : nil
                        let timingMs = ev.ttftMs
                        let cleanedError = ev.error?
                            .replacingOccurrences(of: "\n", with: " ")
                            .replacingOccurrences(of: "  ", with: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)

                        HStack(spacing: 8) {
                            Text(UsageAnalytics.formatRelativeTime(timestamp: ev.timestamp, now: snapshot.generatedAt))
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 56, alignment: .leading)

                            Text("\(ev.statusCode)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(statusColor)
                                .frame(width: 38)
                                .padding(.vertical, 1.5)
                                .background(statusColor.opacity(0.14), in: Capsule())
                                .frame(width: 42, alignment: .center)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 5) {
                                    Text(ev.displayModelName)
                                        .font(.system(size: 11, weight: .semibold))
                                        .lineLimit(1)
                                        .truncationMode(.tail)

                                    if let eff = ev.effort, !eff.isEmpty {
                                        let effColor = colorForEffort(eff)
                                        Text(eff.uppercased())
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(effColor)
                                            .padding(.horizontal, 4.5)
                                            .padding(.vertical, 1)
                                            .background(effColor.opacity(0.14), in: Capsule())
                                    }

                                    Text(ev.provider)
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(provTint)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(provTint.opacity(0.13), in: Capsule())
                                        .lineLimit(1)

                                    Spacer(minLength: 0)
                                }

                                if let errText = cleanedError, !errText.isEmpty {
                                    Text(errText)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(ev.isCancelled ? Color.secondary : Color.orange)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                } else if let acct = ev.account, !acct.isEmpty {
                                    Text(acct)
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            tokenPairCell(
                                total: ev.totalTokens,
                                input: ev.inputTokens,
                                output: ev.outputTokens,
                                width: 98
                            )

                            Text(cacheRatio.map(UsageAnalytics.formatPercent) ?? "—")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(cacheRatio != nil ? Color.mint : Color.secondary.opacity(0.55))
                                .frame(width: 50, alignment: .trailing)

                            Text(ev.tokensPerSecond.map(UsageAnalytics.formatTokensPerSec) ?? "—")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(ev.tokensPerSecond != nil ? Color.cyan : Color.secondary.opacity(0.55))
                                .frame(width: 60, alignment: .trailing)

                            Text(timingMs.map(UsageAnalytics.formatDurationMs) ?? "—")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(timingMs != nil ? Color.secondary : Color.secondary.opacity(0.55))
                                .frame(width: 52, alignment: .trailing)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5.5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(ev.isError ? Color.orange.opacity(0.06) : Color.primary.opacity(0.025))
                        )
                        .help(cleanedError ?? "\(ev.model) · \(ev.provider)")
                    }
                }

                if sourceList.count > 10 {
                    Button {
                        showAllRecent.toggle()
                    } label: {
                        Text(showAllRecent ? "Show latest 10" : "Show all \(sourceList.count) recent")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.indigo)
                            .padding(.top, 8)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Detail Card Footer (HTTP Status & Latency Percentiles)

    private var detailCardFooter: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                ForEach(summary.statusBreakdown) { st in
                    let tint = colorForStatusBucket(st.id)
                    let pill = HStack(spacing: 4) {
                        Circle()
                            .fill(tint)
                            .frame(width: 5.5, height: 5.5)
                        Text(st.label)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(UsageAnalytics.formatCompactNumber(st.count))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(st.isError ? tint : .primary)
                    }
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 6.5)
                    .padding(.vertical, 2.5)
                    .background(tint.opacity(st.isError ? 0.13 : 0.08), in: Capsule())

                    if st.isError {
                        Button {
                            detailTab = .recent
                            recentErrorsOnly = true
                        } label: {
                            pill
                        }
                        .buttonStyle(.plain)
                        .help("Inspect recent error requests")
                    } else {
                        pill
                    }
                }
            }

            Spacer(minLength: 8)

            if let p50 = summary.p50TTFTMs, let p95 = summary.p95TTFTMs {
                Text("TTFT p50 \(UsageAnalytics.formatDurationMs(p50)) · p95 \(UsageAnalytics.formatDurationMs(p95))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            } else if let p50 = summary.p50DurationMs, let p95 = summary.p95DurationMs {
                Text("Dur p50 \(UsageAnalytics.formatDurationMs(p50)) · p95 \(UsageAnalytics.formatDurationMs(p95))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Shared Table Cell Helpers

    private func tableHeader(_ title: String, width: CGFloat? = nil, alignment: Alignment = .trailing) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold, design: .monospaced))
            .foregroundStyle(.tertiary)
            .frame(width: width, alignment: alignment)
    }

    private func tokenPairCell(total: Int, input: Int, output: Int, width: CGFloat) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(total > 0 ? UsageAnalytics.formatCompactNumber(total) : "0 tok")
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(total > 0 ? Color.primary : Color.secondary.opacity(0.6))
            if total > 0 {
                Text("\(UsageAnalytics.formatCompactNumber(input)) · \(UsageAnalytics.formatCompactNumber(output))")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: width, alignment: .trailing)
    }

    private func categoryStatusBadge(for item: UsageCategoryStat, compact: Bool) -> some View {
        let text: String
        let tint: Color

        if item.completedRequests == 0 && item.cancelledCount > 0 {
            text = "\(item.cancelledCount) stop"
            tint = .secondary
        } else if item.errorCount == 0 {
            text = compact ? "100%" : "100% OK"
            tint = .green
        } else if item.successCount == 0 {
            text = compact ? "0% · \(item.errorCount)e" : "0% · \(item.errorCount) err"
            tint = .red
        } else {
            let pct = UsageAnalytics.formatPercent(item.successRate)
            text = compact ? pct : "\(pct) · \(item.errorCount)e"
            tint = item.successRate >= 0.98 ? .green : (item.successRate >= 0.7 ? .orange : .red)
        }

        return Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
            .lineLimit(1)
    }

    private func colorForStatusCode(_ code: Int) -> Color {
        if (200..<300).contains(code) { return .green }
        if code == 499 { return .secondary }
        if code == 429 { return .orange }
        return .red
    }

    private func colorForStatusBucket(_ id: String) -> Color {
        switch id {
        case "2xx": return .green
        case "499": return .secondary
        case "429": return .orange
        case "401", "5xx", "4xx": return .red
        default: return id.hasPrefix("err-") ? .red : .secondary
        }
    }

    // MARK: - Color Palette

    private func colorForProvider(_ name: String) -> Color {
        let lower = name.lowercased()
        if lower.contains("agy cli") { return .blue }
        if lower.contains("antigravity ide") { return .purple }
        if lower.contains("antigravity") { return .indigo }
        if lower.contains("codex") || lower.contains("openai") { return .mint }
        if lower.contains("skd") || lower.contains("claude") || lower.contains("anthropic") { return .orange }
        if lower.contains("deepseek") { return .cyan }
        if lower.contains("openrouter") { return .pink }
        let palette: [Color] = [.blue, .pink, .teal, .yellow, .indigo]
        let hash = lower.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        return palette[Int(hash.magnitude % UInt(palette.count))]
    }

    private func colorForEffort(_ level: String) -> Color {
        switch level.lowercased() {
        case "low": return .teal
        case "medium": return .blue
        case "high": return .indigo
        case "xhigh": return .purple
        case "max": return .orange
        case "ultra": return .pink
        case "persistent": return .red
        default: return .secondary
        }
    }

    private func modelPaletteMap(for modelNames: [String]) -> [String: ModelPaletteColor] {
        let indigo   = ModelPaletteColor(top: Color(red: 0.45, green: 0.47, blue: 0.98), bottom: Color(red: 0.33, green: 0.34, blue: 0.86))
        let amber    = ModelPaletteColor(top: Color(red: 0.98, green: 0.64, blue: 0.22), bottom: Color(red: 0.89, green: 0.43, blue: 0.14))
        let emerald  = ModelPaletteColor(top: Color(red: 0.16, green: 0.82, blue: 0.56), bottom: Color(red: 0.08, green: 0.64, blue: 0.43))
        let sky      = ModelPaletteColor(top: Color(red: 0.24, green: 0.77, blue: 0.98), bottom: Color(red: 0.12, green: 0.56, blue: 0.84))
        let rose     = ModelPaletteColor(top: Color(red: 0.96, green: 0.34, blue: 0.54), bottom: Color(red: 0.80, green: 0.19, blue: 0.39))
        let royal    = ModelPaletteColor(top: Color(red: 0.28, green: 0.55, blue: 0.99), bottom: Color(red: 0.18, green: 0.39, blue: 0.86))
        let violet   = ModelPaletteColor(top: Color(red: 0.70, green: 0.40, blue: 0.98), bottom: Color(red: 0.53, green: 0.24, blue: 0.85))
        let teal     = ModelPaletteColor(top: Color(red: 0.15, green: 0.76, blue: 0.72), bottom: Color(red: 0.08, green: 0.57, blue: 0.56))
        let gold     = ModelPaletteColor(top: Color(red: 0.97, green: 0.81, blue: 0.26), bottom: Color(red: 0.82, green: 0.62, blue: 0.12))
        let slate    = ModelPaletteColor(top: Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.72), bottom: Color(red: 0.43, green: 0.49, blue: 0.57).opacity(0.62))

        let slotPalette: [(key: String, color: ModelPaletteColor)] = [
            ("indigo", indigo),
            ("amber", amber),
            ("emerald", emerald),
            ("sky", sky),
            ("rose", rose),
            ("royal", royal),
            ("violet", violet),
            ("teal", teal),
            ("gold", gold)
        ]

        func preferredSlot(for name: String) -> (key: String, color: ModelPaletteColor)? {
            let lower = name.lowercased()
            if lower.contains("neon") { return ("indigo", indigo) }
            if lower.contains("opus") { return ("amber", amber) }
            if lower.contains("gpt") || lower.contains("codex") {
                return lower.contains("astra") ? ("emerald", emerald) : ("sky", sky)
            }
            if lower.contains("sonnet") { return ("rose", rose) }
            if lower.contains("deepseek") { return ("royal", royal) }
            if lower.contains("orchestrator") { return ("violet", violet) }
            if lower.contains("carbon") { return ("sky", sky) }
            if lower.contains("helium") { return ("emerald", emerald) }
            if lower.contains("hydrogen") { return ("teal", teal) }
            if lower.contains("flash") || lower.contains("haiku") { return ("gold", gold) }
            return nil
        }

        var map: [String: ModelPaletteColor] = [:]
        var usedKeys = Set<String>()
        for name in modelNames {
            if name == "Other" {
                map[name] = slate
                continue
            }
            if let pref = preferredSlot(for: name), !usedKeys.contains(pref.key) {
                map[name] = pref.color
                usedKeys.insert(pref.key)
            } else if let unused = slotPalette.first(where: { !usedKeys.contains($0.key) }) {
                map[name] = unused.color
                usedKeys.insert(unused.key)
            } else {
                let hash = name.lowercased().unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
                map[name] = slotPalette[Int(hash.magnitude % UInt(slotPalette.count))].color
            }
        }
        return map
    }

    // MARK: - Export Save Panel

    private func presentExportPanel(format: StatsExportFormat) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let stamp: String = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd"
            return f.string(from: Date())
        }()
        switch format {
        case .csv:
            panel.title = "Export Usage Statistics (CSV)"
            panel.nameFieldStringValue = "open-agmanager-stats-\(stamp).csv"
            panel.allowedContentTypes = [.commaSeparatedText]
        case .json:
            panel.title = "Export Usage Statistics (JSON)"
            panel.nameFieldStringValue = "open-agmanager-stats-\(stamp).json"
            panel.allowedContentTypes = [.json]
        }
        if panel.runModal() == .OK, let url = panel.url {
            engine.export(to: url, format: format, background: true)
        }
    }
}

private struct StatsTagFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 5

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var curX: CGFloat = 0
        var curY: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if curX > 0 && curX + sz.width > maxWidth {
                curX = 0
                curY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, sz.height)
            curX += sz.width + horizontalSpacing
            usedWidth = max(usedWidth, min(maxWidth, curX - horizontalSpacing))
        }
        return CGSize(width: maxWidth.isFinite ? maxWidth : usedWidth, height: curY + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var curX = bounds.minX
        var curY = bounds.minY
        var rowHeight: CGFloat = 0

        for sub in subviews {
            let sz = sub.sizeThatFits(.unspecified)
            if curX > bounds.minX && curX + sz.width > bounds.maxX + 0.5 {
                curX = bounds.minX
                curY += rowHeight + verticalSpacing
                rowHeight = 0
            }
            sub.place(at: CGPoint(x: curX, y: curY), proposal: ProposedViewSize(sz))
            rowHeight = max(rowHeight, sz.height)
            curX += sz.width + horizontalSpacing
        }
    }
}
