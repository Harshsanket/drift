// SPDX-License-Identifier: GPL-3.0-only
import Charts
import SwiftUI

/// Full-page statistics dashboard: KPI summary strip, always-available live
/// transfer chart with hover scrubbing, session/all-time/lifetime transfer
/// breakdown, and on-demand internet speed test.
struct StatisticsPaneView: View {
    var model: ListViewModel
    let dockClearance: CGFloat

    @State private var contentWidth: CGFloat = 0
    @State private var confirmingClear = false
    @State private var runningSpeedTest = false
    enum ChartWindow: String, CaseIterable, Identifiable {
        case fiveMin = "5m"
        case fifteenMin = "15m"
        case all = "All"
        var id: String { rawValue }
        var maxSeconds: TimeInterval? {
            switch self {
            case .fiveMin: 5 * 60
            case .fifteenMin: 15 * 60
            case .all: nil
            }
        }
    }

    @State private var speedTestResult: SpeedTest.Result?
    @State private var speedTestError: String?
    @State private var hoveredSample: SpeedSample?
    @State private var chartWindow: ChartWindow = .all
    @State private var availableInterfaces: [NetworkInterfaceChoice] = []
    @State private var selectedInterfaceID: String = ""
    @State private var activeTestInterfaceID: String?
    @State private var downloadHeatmapRange: ActivityTracker.HeatmapRange = .year
    @State private var heatmapWidth: CGFloat = 0

    private var downloadColor: Color { DesignSystem.Palette.accent }
    private var uploadColor: Color { DesignSystem.Palette.connectionOK }
    private var wastedColor: Color { Color.orange }

    var body: some View {
        let kpiColumns = Array(
            repeating: GridItem(.flexible(minimum: 150), spacing: 12),
            count: contentWidth >= 820 ? 4 : 2
        )
        let isWide = contentWidth >= 860

        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                LazyVGrid(columns: kpiColumns, spacing: 12) {
                    liveThroughputTile
                    peakSpeedsTile
                    ratioAndTimeTile
                    diskSpaceTile
                    peersTile
                    dhtAndPortTile
                    overheadWasteTile
                    diskIOTile
                }

                cardPair(wide: isWide) {
                    speedTestCard
                    networkDiagnosticsCard
                }

                speedCard

                downloadHeatmapCard

                cardPair(wide: isWide) {
                    transferBreakdownCard
                    torrentDiskActivityCard
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, DesignSystem.Spacing.lg + dockClearance)
            .frame(maxWidth: .infinity)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        .safeAreaInset(edge: .top, spacing: 0) { paneHeader }
        .background(DesignSystem.Palette.windowSurface)
        .task(id: runningSpeedTest) {
            guard runningSpeedTest else { return }
            await runSpeedTest()
        }
        .task {
            availableInterfaces = await NetworkInterfaces.activeChoices()
            if selectedInterfaceID.isEmpty, let tether = availableInterfaces.first(where: \.isTetherOrCellular) {
                selectedInterfaceID = tether.id
            }
        }
    }

    // MARK: - Header

    private var paneHeader: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Statistics")
                    .font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    Circle()
                        .fill(model.isConnected ? DesignSystem.Palette.connectionOK : Color.secondary)
                        .frame(width: 6, height: 6)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button {
                model.refreshStatistics()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(!model.isConnected)

            Button("Clear App Stats…") { confirmingClear = true }
                .buttonStyle(.bordered)
                .confirmationDialog("Clear Drift’s transfer history?", isPresented: $confirmingClear) {
                    Button("Clear App Stats", role: .destructive) { AppStats.shared.resetAll() }
                } message: {
                    Text("This clears Drift’s recorded speeds and transfer totals.")
                }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(
            DesignSystem.Palette.windowSurface
                .overlay(alignment: .bottom) {
                    Divider().opacity(0.45)
                }
                .ignoresSafeArea(edges: .top)
        )
    }

    private var subtitle: String {
        model.isConnected
            ? "Live throughput, session metrics, and lifetime totals"
            : model.connectionState.label
    }

    // MARK: - KPI Strip

    private var liveThroughputTile: some View {
        kpiTile("Live Throughput", icon: "arrow.up.arrow.down", tint: downloadColor) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("↓ \(DesignSystem.Format.speed(model.globalDownloadSpeed))")
                    .font(.headline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(downloadColor)
                Text("↑ \(DesignSystem.Format.speed(model.globalUploadSpeed))")
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(uploadColor)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        } footer: {
            Text("\(model.count(for: .downloading)) downloading · \(model.count(for: .seeding)) seeding")
        }
    }

    private var peakSpeedsTile: some View {
        let stats = AppStats.shared
        return kpiTile("Peak Speeds", icon: "bolt.fill", tint: .orange) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("↓ \(DesignSystem.Format.speed(stats.peakDownloadBps))")
                    .font(.headline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(downloadColor)
                Text("↑ \(DesignSystem.Format.speed(stats.peakUploadBps))")
                    .font(.subheadline.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(uploadColor)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        } footer: {
            if let peakAt = stats.peakDownloadAt {
                Text("Peak \(peakAt.formatted(.dateTime.month(.abbreviated).day().hour().minute()))")
            } else {
                Text("No peak recorded yet")
            }
        }
    }

    private var ratioAndTimeTile: some View {
        let ratio = model.statistics.map { String(format: "%.2f", $0.globalRatio) } ?? "—"
        return kpiTile("Global Share Ratio", icon: "chart.pie.fill", tint: uploadColor) {
            Text(ratio)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        } footer: {
            Text("Active transfer \(Self.durationText(AppStats.shared.transferSeconds))")
        }
    }

    private var diskSpaceTile: some View {
        let free = model.statistics.map { DesignSystem.Format.size(max(0, $0.freeSpaceOnDisk)) } ?? "—"
        return kpiTile("Free Disk Space", icon: "internaldrive.fill", tint: .secondary) {
            Text(free)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        } footer: {
            if let first = AppStats.shared.firstConnectedAt {
                Text("Tracking since \(first.formatted(.dateTime.year().month(.abbreviated).day()))")
            } else {
                Text("Default download volume")
            }
        }
    }

    private var peersTile: some View {
        let stats = model.statistics
        let connected = stats?.peersConnected ?? 0
        let halfOpen = stats?.peersHalfOpen ?? 0
        let seeds = stats?.totalSeeds ?? 0
        let leeches = stats?.totalLeeches ?? 0
        return kpiTile("Peers & Swarm", icon: "person.2.fill", tint: downloadColor) {
            Text("\(connected) connected")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        } footer: {
            Text("\(seeds) seeds · \(leeches) peers · \(halfOpen) half-open")
        }
    }

    private var dhtAndPortTile: some View {
        let stats = model.statistics
        let dhtNodes = stats?.dhtNodes ?? 0
        let port = stats?.listenPort ?? 0
        let incoming = stats?.hasIncomingConnections ?? false
        return kpiTile("DHT & Port", icon: "dot.radiowaves.left.and.right", tint: .purple) {
            Text("\(dhtNodes) DHT nodes")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        } footer: {
            Text(port > 0
                 ? "Port \(String(port)) · \(incoming ? "Incoming OK" : "No incoming yet")"
                 : "Port pending")
        }
    }

    private var overheadWasteTile: some View {
        let stats = model.statistics
        let overhead = (stats?.protocolOverheadDown ?? 0) + (stats?.protocolOverheadUp ?? 0)
        let wasted = stats?.wasted ?? 0
        return kpiTile("Overhead & Waste", icon: "exclamationmark.triangle.fill", tint: wastedColor) {
            Text(DesignSystem.Format.size(overhead))
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        } footer: {
            Text("\(DesignSystem.Format.size(wasted)) wasted (failed/redundant)")
        }
    }

    private var diskIOTile: some View {
        let stats = model.statistics
        let queued = stats?.diskQueuedBytes ?? 0
        let ops = (stats?.diskReadOps ?? 0) + (stats?.diskWriteOps ?? 0)
        let hits = stats?.diskFilePoolHits ?? 0
        let misses = stats?.diskFilePoolMisses ?? 0
        let totalPool = hits + misses
        let hitPct = totalPool > 0 ? Int((Double(hits) / Double(totalPool) * 100).rounded()) : 0
        return kpiTile("Disk I/O & Queue", icon: "memorychip.fill", tint: .teal) {
            Text(DesignSystem.Format.size(queued) + " queued")
                .font(.title3.weight(.semibold))
                .monospacedDigit()
        } footer: {
            Text("\(ops) ops · \(totalPool > 0 ? "\(hitPct)% pool hit" : "Pool idle")")
        }
    }

    private func kpiTile<Value: View, Footer: View>(
        _ title: String,
        icon: String,
        tint: Color,
        @ViewBuilder value: () -> Value,
        @ViewBuilder footer: () -> Footer
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption)
                    .foregroundStyle(tint)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            value()
            footer()
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardSurface)
    }

    // MARK: - Speed graph

    private var filteredSpeedSamples: [SpeedSample] {
        let all = AppStats.shared.speedHistory
        guard let maxSeconds = chartWindow.maxSeconds, let latest = all.last?.at else { return all }
        let cutoff = latest.addingTimeInterval(-maxSeconds)
        return all.filter { $0.at >= cutoff }
    }

    private var speedCard: some View {
        let samples = filteredSpeedSamples
        let activeSample = hoveredSample ?? samples.last
        let peak = max(
            samples.map(\.down).max() ?? 0,
            samples.map(\.up).max() ?? 0
        )
        let avgDown = samples.isEmpty ? 0 : samples.reduce(Int64(0)) { $0 + $1.down } / Int64(samples.count)
        let avgUp = samples.isEmpty ? 0 : samples.reduce(Int64(0)) { $0 + $1.up } / Int64(samples.count)

        return statsCard("Live transfer speed", icon: "waveform.path.ecg") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 16) {
                    speedPill(
                        "Download",
                        value: DesignSystem.Format.speed(activeSample?.down ?? model.globalDownloadSpeed),
                        color: downloadColor,
                        symbol: "arrow.down"
                    )
                    speedPill(
                        "Upload",
                        value: DesignSystem.Format.speed(activeSample?.up ?? model.globalUploadSpeed),
                        color: uploadColor,
                        symbol: "arrow.up"
                    )
                    Spacer()
                    Picker("Window", selection: $chartWindow) {
                        ForEach(ChartWindow.allCases) { window in
                            Text(window.rawValue).tag(window)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 140)
                    if let hoveredSample {
                        Text(hoveredSample.at, format: .dateTime.hour().minute().second())
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(.quaternary))
                    } else if samples.count >= 2, let first = samples.first, let last = samples.last {
                        Text("\(Self.durationText(last.at.timeIntervalSince(first.at))) window")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                ZStack {
                    Chart {
                        ForEach(samples) { sample in
                            AreaMark(
                                x: .value("Time", sample.at),
                                y: .value("Speed", sample.down),
                                series: .value("Series", "Download")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [downloadColor.opacity(0.28), downloadColor.opacity(0.02)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value("Time", sample.at),
                                y: .value("Speed", sample.down),
                                series: .value("Series", "Download")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(downloadColor)
                            .lineStyle(StrokeStyle(lineWidth: 2))

                            AreaMark(
                                x: .value("Time", sample.at),
                                y: .value("Speed", sample.up),
                                series: .value("Series", "Upload")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [uploadColor.opacity(0.18), uploadColor.opacity(0.01)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )

                            LineMark(
                                x: .value("Time", sample.at),
                                y: .value("Speed", sample.up),
                                series: .value("Series", "Upload")
                            )
                            .interpolationMethod(.monotone)
                            .foregroundStyle(uploadColor)
                            .lineStyle(StrokeStyle(lineWidth: 1.5))
                        }

                        if AppStats.shared.peakDownloadBps > 0, peak > 0 {
                            RuleMark(y: .value("Peak", AppStats.shared.peakDownloadBps))
                                .foregroundStyle(downloadColor.opacity(0.35))
                                .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        }

                        if let hoveredSample {
                            RuleMark(x: .value("Selected", hoveredSample.at))
                                .foregroundStyle(Color.primary.opacity(0.25))
                                .lineStyle(StrokeStyle(lineWidth: 1))
                            PointMark(x: .value("Time", hoveredSample.at), y: .value("Speed", hoveredSample.down))
                                .foregroundStyle(downloadColor)
                            PointMark(x: .value("Time", hoveredSample.at), y: .value("Speed", hoveredSample.up))
                                .foregroundStyle(uploadColor)
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: .automatic(desiredCount: 5)) { _ in
                            AxisGridLine().foregroundStyle(.quaternary)
                            AxisValueLabel(format: .dateTime.hour().minute().second())
                                .font(.caption2)
                        }
                    }
                    .chartYAxis {
                        AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                            AxisGridLine().foregroundStyle(.quaternary)
                            AxisValueLabel {
                                if let bytes = value.as(Int64.self) {
                                    Text(axisSpeed(bytes))
                                        .font(.caption2)
                                }
                            }
                        }
                    }
                    .chartYScale(domain: 0...max(Double(peak) * 1.15, 1024))
                    .chartOverlay { proxy in
                        GeometryReader { geo in
                            Color.clear
                                .contentShape(Rectangle())
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let location):
                                        if let plotFrame = proxy.plotFrame {
                                            let frame = geo[plotFrame]
                                            let relativeX = location.x - frame.origin.x
                                            if relativeX >= 0, relativeX <= frame.width,
                                               let date: Date = proxy.value(atX: relativeX) {
                                                hoveredSample = nearestSample(to: date, in: samples)
                                            }
                                        }
                                    case .ended:
                                        hoveredSample = nil
                                    }
                                }
                        }
                    }
                    .frame(height: 200)

                    if samples.count < 2 {
                        VStack(spacing: 6) {
                            Image(systemName: "waveform.path")
                                .font(.title3)
                                .foregroundStyle(.tertiary)
                            Text(model.isConnected
                                 ? "Collecting live transfer samples…"
                                 : "Live speeds appear when Drift is ready.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.background.opacity(0.45))
                    }
                }

                HStack(spacing: 14) {
                    legendDot(downloadColor, "Download", symbol: "arrow.down")
                    legendDot(uploadColor, "Upload", symbol: "arrow.up")
                    if !samples.isEmpty {
                        Text("Avg ↓ \(DesignSystem.Format.speed(avgDown)) · ↑ \(DesignSystem.Format.speed(avgUp))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if AppStats.shared.peakDownloadBps > 0 {
                        Text("Peak \(DesignSystem.Format.speed(AppStats.shared.peakDownloadBps))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Text("Hover chart to inspect samples")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func nearestSample(to date: Date, in samples: [SpeedSample]) -> SpeedSample? {
        samples.min { abs($0.at.timeIntervalSince(date)) < abs($1.at.timeIntervalSince(date)) }
    }

    private func speedPill(_ title: String, value: String, color: Color, symbol: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.1))
        )
    }

    private func legendDot(_ color: Color, _ title: String, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.caption2)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func axisSpeed(_ bytes: Int64) -> String {
        if bytes == 0 { return "0" }
        return DesignSystem.Format.speed(bytes)
    }

    // MARK: - Transfer breakdown (Session + Drift Lifetime)

    private var transferBreakdownCard: some View {
        let appStats = AppStats.shared
        return statsCard("Transfer totals", icon: "arrow.down.arrow.up") {
            VStack(alignment: .leading, spacing: 16) {
                if let stats = model.statistics {
                    sessionSection(stats)
                } else {
                    Text(model.isConnected
                         ? "Session totals appear after your first transfer."
                         : "Session totals appear when Drift is ready.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider().opacity(0.4)

                proportionalTotalsSection(
                    title: "Drift lifetime",
                    downloaded: appStats.totalReceivedBytes,
                    uploaded: appStats.totalSentBytes
                )

                if appStats.boosterReceivedBytes > 0 {
                    boosterShareBar(appStats)
                }
            }
        }
    }

    private func sessionSection(_ stats: EngineStatistics) -> some View {
        let total = max(stats.received + stats.sent + stats.wasted, 0)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("This session")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(total == 0 ? "No transfer yet" : DesignSystem.Format.size(total) + " total")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if total > 0 {
                GeometryReader { proxy in
                    HStack(spacing: 2) {
                        segmentBar(bytes: stats.received, total: total, width: proxy.size.width, color: downloadColor)
                        segmentBar(bytes: stats.sent, total: total, width: proxy.size.width, color: uploadColor)
                        segmentBar(bytes: stats.wasted, total: total, width: proxy.size.width, color: wastedColor)
                    }
                }
                .frame(height: 10)
            } else {
                Capsule()
                    .fill(.quaternary)
                    .frame(height: 10)
            }

            HStack(spacing: 14) {
                sessionLegend(downloadColor, "Downloaded", stats.received)
                sessionLegend(uploadColor, "Uploaded", stats.sent)
                sessionLegend(wastedColor, "Wasted", stats.wasted)
            }

            HStack(spacing: 14) {
                Text("Payload ↓ \(DesignSystem.Format.size(stats.payloadDownload)) · ↑ \(DesignSystem.Format.size(stats.payloadUpload))")
                Spacer()
                Text("Hash fail \(DesignSystem.Format.size(stats.totalFailedBytes)) · Redundant \(DesignSystem.Format.size(stats.totalRedundantBytes))")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .monospacedDigit()
        }
    }

    @ViewBuilder
    private func segmentBar(bytes: Int64, total: Int64, width: CGFloat, color: Color) -> some View {
        if bytes > 0, total > 0 {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(color)
                .frame(width: max(4, width * CGFloat(bytes) / CGFloat(total) - 2))
        }
    }

    private func sessionLegend(_ color: Color, _ title: String, _ bytes: Int64) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(title) \(DesignSystem.Format.size(bytes))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private func proportionalTotalsSection(title: String, downloaded: Int64, uploaded: Int64) -> some View {
        let maxTotal = max(downloaded, uploaded, 1)
        return VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.medium))

            proportionRow(
                label: "Downloaded",
                bytes: downloaded,
                fraction: Double(downloaded) / Double(maxTotal),
                color: downloadColor
            )
            proportionRow(
                label: "Uploaded",
                bytes: uploaded,
                fraction: Double(uploaded) / Double(maxTotal),
                color: uploadColor
            )
        }
    }

    private func proportionRow(label: String, bytes: Int64, fraction: Double, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(DesignSystem.Format.size(bytes))
                    .font(.caption.weight(.medium).monospacedDigit())
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.quaternary)
                    if bytes > 0 {
                        Capsule()
                            .fill(color)
                            .frame(width: max(8, proxy.size.width * CGFloat(min(1, max(0, fraction)))))
                    }
                }
            }
            .frame(height: 7)
        }
    }

    /// Thin two-segment bar: direct downloads vs Booster-fetched bytes.
    private func boosterShareBar(_ stats: AppStats) -> some View {
        let total = max(stats.totalReceivedBytes, 1)
        let booster = stats.boosterReceivedBytes
        let direct = max(total - booster, 0)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Booster share of downloads")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int((Double(booster) / Double(total) * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    segmentBar(bytes: direct, total: total, width: proxy.size.width, color: downloadColor.opacity(0.45))
                    segmentBar(bytes: booster, total: total, width: proxy.size.width, color: Color.orange)
                }
            }
            .frame(height: 8)
            HStack(spacing: 12) {
                sessionLegend(downloadColor.opacity(0.45), "Direct", direct)
                sessionLegend(Color.orange, "Booster", booster)
            }
        }
    }

    // MARK: - Detailed Network & Disk Cards

    private var networkDiagnosticsCard: some View {
        let stats = model.statistics
        return statsCard("Network & Protocol", icon: "network") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    statusChip("DHT", active: stats?.dhtEnabled ?? false)
                    statusChip("PeX", active: stats?.pexEnabled ?? false)
                    statusChip("LSD", active: stats?.lsdEnabled ?? false)
                    statusChip("UPnP", active: stats?.upnpEnabled ?? false)
                    statusChip("NAT-PMP", active: stats?.natpmpEnabled ?? false)
                    if stats?.anonymousMode == true {
                        statusChip("Anon", active: true)
                    }
                }

                Divider().opacity(0.4)

                VStack(spacing: 6) {
                    detailMetricRow("Listen port", stats.map { $0.listenPort > 0 ? String($0.listenPort) : "Pending" } ?? "—")
                    detailMetricRow("Incoming connections", (stats?.hasIncomingConnections ?? false) ? "Verified" : "None yet")
                    detailMetricRow("Encryption / Proxy", "\(stats?.encryptionMode.capitalized ?? "—") · \(stats?.proxyType.uppercased() ?? "NONE")")
                    detailMetricRow("Connected peers", "\(stats?.peersConnected ?? 0) (TCP \(stats?.peersTCP ?? 0) · μTP \(stats?.peersUTP ?? 0))")
                    detailMetricRow("Half-open / Unchoke slots", "\(stats?.peersHalfOpen ?? 0) half-open · \(stats?.unchokeSlots ?? 0) unchoked")
                    detailMetricRow("Peers banned (manual / hash)", "\(stats?.peersBanned ?? 0) / \(stats?.peersBannedHash ?? 0)")
                    detailMetricRow("DHT nodes / Torrents", "\(stats?.dhtNodes ?? 0) nodes · \(stats?.dhtTorrents ?? 0) torrents")
                    detailMetricRow("DHT traffic", "↓ \(DesignSystem.Format.size(stats?.dhtBytesIn ?? 0)) · ↑ \(DesignSystem.Format.size(stats?.dhtBytesOut ?? 0))")
                    detailMetricRow("Tracker traffic", "↓ \(DesignSystem.Format.size(stats?.trackerDownload ?? 0)) · ↑ \(DesignSystem.Format.size(stats?.trackerUpload ?? 0))")
                    detailMetricRow("IP/Protocol overhead", "↓ \(DesignSystem.Format.size(stats?.protocolOverheadDown ?? 0)) · ↑ \(DesignSystem.Format.size(stats?.protocolOverheadUp ?? 0))")
                }
            }
        }
    }

    private var torrentDiskActivityCard: some View {
        let stats = model.statistics
        return statsCard("Torrents & Disk I/O", icon: "internaldrive") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    miniCountBadge("Downloading", model.count(for: .downloading), DesignSystem.Palette.downloading)
                    miniCountBadge("Seeding", model.count(for: .seeding), DesignSystem.Palette.seeding)
                    miniCountBadge("Stalled", model.count(for: .stalled), DesignSystem.Palette.stalled)
                    miniCountBadge("Stopped", model.count(for: .stopped), DesignSystem.Palette.stopped)
                    miniCountBadge("Error", model.count(for: .error), DesignSystem.Palette.error)
                }

                Divider().opacity(0.4)

                VStack(spacing: 6) {
                    detailMetricRow("Total torrents", "\(model.torrents.count)")
                    detailMetricRow("Library size / Remaining", "\(DesignSystem.Format.size(stats?.totalSize ?? 0)) / \(DesignSystem.Format.size(stats?.totalRemaining ?? 0))")
                    detailMetricRow("Session uptime", Self.durationText(TimeInterval(stats?.uptimeSeconds ?? 0)))
                    detailMetricRow("Queued disk jobs / write bytes", "\(stats?.diskQueuedJobs ?? 0) jobs · \(DesignSystem.Format.size(stats?.diskQueuedBytes ?? 0))")
                    detailMetricRow("Disk read / write ops", "\(stats?.diskReadOps ?? 0) reads · \(stats?.diskWriteOps ?? 0) writes")
                    detailMetricRow("Blocks read / written", "\(stats?.diskBlocksRead ?? 0) / \(stats?.diskBlocksWritten ?? 0)")
                    detailMetricRow("File pool hits / misses", "\(stats?.diskFilePoolHits ?? 0) / \(stats?.diskFilePoolMisses ?? 0)")
                    detailMetricRow("RSS feeds / Watched folders", "\(RSSManager.shared.feeds.count) feeds · \(WatchedFolderMonitor.shared.rules.count) folders")
                }
            }
        }
    }

    private func detailMetricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium).monospacedDigit())
        }
    }

    private func statusChip(_ title: String, active: Bool) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(active ? DesignSystem.Palette.connectionOK : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(active ? DesignSystem.Palette.connectionOK.opacity(0.14) : Color.secondary.opacity(0.12))
            )
    }

    private func miniCountBadge(_ title: String, _ count: Int, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(count)")
                .font(.callout.weight(.semibold).monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Speed test

    private var speedTestCard: some View {
        let tetherChoice = availableInterfaces.first(where: \.isTetherOrCellular)
        let primaryChoice = availableInterfaces.first(where: { !$0.isTetherOrCellular })
        return statsCard("Internet speed test", icon: "gauge.with.dots.needle.50percent") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Compare your primary route against a USB-tethered iPhone or secondary connection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button("Test Default") {
                        activeTestInterfaceID = nil
                        speedTestResult = nil
                        speedTestError = nil
                        runningSpeedTest = true
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(runningSpeedTest)
                    .accessibilityIdentifier("stats.run-speed-test")

                    Button("Test Tether") {
                        activeTestInterfaceID = tetherChoice?.id
                        speedTestResult = nil
                        speedTestError = nil
                        runningSpeedTest = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(runningSpeedTest || tetherChoice == nil)
                    .accessibilityIdentifier("stats.run-tether-speed-test")

                    Spacer()

                    Button {
                        Task {
                            availableInterfaces = await NetworkInterfaces.activeChoices()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(runningSpeedTest)
                    .help("Refresh detected tether devices")
                }

                HStack(spacing: 10) {
                    speedTestMetricTile(
                        "Download",
                        value: speedTestResult.map { speedTestRate($0.downloadMbps) } ?? "—",
                        color: downloadColor,
                        symbol: "arrow.down"
                    )
                    speedTestMetricTile(
                        "Upload",
                        value: speedTestResult.map { speedTestRate($0.uploadMbps) } ?? "—",
                        color: uploadColor,
                        symbol: "arrow.up"
                    )
                }
                .accessibilityIdentifier("stats.speed-test-result")

                if runningSpeedTest {
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text(activeTestInterfaceID != nil
                             ? "Testing \(tetherChoice?.displayName ?? "tether")…"
                             : "Testing default route…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let speedTestError {
                    Label(speedTestError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider().opacity(0.4)

                VStack(spacing: 6) {
                    detailMetricRow(
                        "Primary interface",
                        primaryChoice?.displayName ?? "System default"
                    )
                    detailMetricRow(
                        "Tether interface",
                        tetherChoice?.displayName ?? "None detected"
                    )
                    detailMetricRow(
                        "Active network routes",
                        "\(availableInterfaces.count)"
                    )
                    detailMetricRow(
                        "Last tested route",
                        speedTestResult?.interfaceLabel ?? "Not run yet"
                    )
                }
            }
        }
    }

    private func speedTestMetricTile(_ title: String, value: String, color: Color, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(color)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.1))
        )
    }

    private func speedTestRate(_ megabitsPerSecond: Double) -> String {
        if AppSettings.shared.speedUnit == .bytes {
            return (megabitsPerSecond / 8.0).formatted(.number.precision(.fractionLength(1))) + " MB/s"
        }
        return megabitsPerSecond.formatted(.number.precision(.fractionLength(1))) + " Mbps"
    }

    private func runSpeedTest() async {
        defer { runningSpeedTest = false }
        let ifaceID = activeTestInterfaceID
        let ifaceLabel = ifaceID.flatMap { id in
            availableInterfaces.first { $0.id == id }?.displayName
        }
        do {
            let result = try await SpeedTest.run(interfaceName: ifaceID, interfaceLabel: ifaceLabel)
            guard !Task.isCancelled else { return }
            speedTestResult = result
        } catch {
            guard !Task.isCancelled else { return }
            speedTestError = (error as? TunnelProxy.RouteError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    // MARK: - Download Activity Heatmap

    private var downloadHeatmapCard: some View {
        let tracker = ActivityTracker.shared
        return statsCard("Download activity", icon: "square.grid.3x3.fill") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(tracker.totalDownloadDays) \(tracker.totalDownloadDays == 1 ? "day" : "days") with downloads")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Picker("Range", selection: $downloadHeatmapRange) {
                        ForEach(ActivityTracker.HeatmapRange.allCases) { range in
                            Text(range.rawValue).tag(range)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 130)
                }

                let weekCount = ActivityTracker.weekColumnsFit(width: heatmapWidth, spacing: 3, targetBox: 11)
                let dayCount = ActivityTracker.dayBoxesFit(width: heatmapWidth, spacing: 4, targetBox: 16)
                Group {
                    if downloadHeatmapRange == .year {
                        let columns = tracker.downloadWeeks(weekCount: weekCount)
                        HStack(alignment: .top, spacing: 3) {
                            ForEach(Array(columns.enumerated()), id: \.offset) { _, week in
                                VStack(spacing: 3) {
                                    ForEach(week) { entry in
                                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                                            .fill(downloadHeatColor(for: entry.level))
                                            .frame(maxWidth: .infinity)
                                            .aspectRatio(1, contentMode: .fit)
                                            .help(downloadTooltip(for: entry))
                                    }
                                }
                            }
                        }
                    } else {
                        let days = tracker.monthDownloadDays(dayCount: dayCount)
                        HStack(spacing: 4) {
                            ForEach(days) { entry in
                                RoundedRectangle(cornerRadius: 3, style: .continuous)
                                    .fill(downloadHeatColor(for: entry.level))
                                    .frame(maxWidth: .infinity)
                                    .aspectRatio(1, contentMode: .fit)
                                    .help(downloadTooltip(for: entry))
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { heatmapWidth = $0 }

                HStack(spacing: 6) {
                    Text("Less").font(.caption2).foregroundStyle(.secondary)
                    ForEach(0..<5, id: \.self) { level in
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(downloadHeatColor(for: level))
                            .frame(width: 10, height: 10)
                    }
                    Text("More").font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(downloadHeatmapRange == .year ? "Last \(weekCount) weeks" : "Last \(dayCount) days")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func downloadHeatColor(for level: Int) -> Color {
        switch level {
        case 0: Color.secondary.opacity(0.16)
        case 1: Color.blue.opacity(0.32)
        case 2: Color.blue.opacity(0.55)
        case 3: Color.blue.opacity(0.78)
        default: Color.blue
        }
    }

    private func downloadTooltip(for entry: ActivityTracker.DownloadDayEntry) -> String {
        let dateStr = entry.date.formatted(date: .abbreviated, time: .omitted)
        if entry.bytes <= 0 {
            return "\(dateStr): No downloads"
        }
        return "\(dateStr): \(DesignSystem.Format.size(entry.bytes)) downloaded"
    }

    // MARK: - Shared chrome

    private var cardSurface: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(.quaternary.opacity(0.35))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: DesignSystem.Metrics.hairline)
            }
    }

    @ViewBuilder
    private func cardPair<Content: View>(
        wide: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if wide {
            Grid(horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    content()
                }
            }
        } else {
            VStack(spacing: 14) {
                content()
            }
        }
    }

    private func statsCard<Content: View>(
        _ title: String,
        icon: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
            content()
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(cardSurface)
    }

    private static func durationText(_ seconds: TimeInterval) -> String {
        var remaining = Int(seconds)
        var parts: [String] = []
        for (size, unit) in [(86400, "d"), (3600, "h"), (60, "m"), (1, "s")] {
            let value = remaining / size
            remaining %= size
            if value > 0 || !parts.isEmpty { parts.append("\(value)\(unit)") }
        }
        return parts.isEmpty ? "0s" : parts.joined(separator: " ")
    }
}
