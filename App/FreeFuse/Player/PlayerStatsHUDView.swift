import AppKit
import FuseCore
import SwiftUI

struct PlaybackStatsSample: Identifiable, Sendable {
    let id: Int
    let timestamp: TimeInterval
    let videoBitrateBps: Double
    let audioBitrateBps: Double
    let connectionSpeedBps: Double
    let networkActivityBytesPerSec: Double
    let bufferHealthSeconds: Double
    let didSeek: Bool
}

/// Fixed-window ring history for the YouTube "Stats for Nerds" style diagnostic HUD.
struct PlaybackStatsHistory: Sendable {
    static let maxSamples = 60

    private(set) var samples: [PlaybackStatsSample] = []
    private var nextID = 0
    private var lastTimestamp: TimeInterval?
    private var lastPosition: Double = 0
    private var lastVideoBytes: Int64 = 0
    private var lastAudioBytes: Int64 = 0
    private var lastNetworkBytes: Int64 = 0
    private var lastDemuxBytes: Int64 = 0
    private var lastValidVideoBitrateBps: Double = 0
    private var lastValidAudioBitrateBps: Double = 0
    private var lastValidConnectionSpeedBps: Double = 0

    var latest: PlaybackStatsSample? { samples.last }

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        nextID = 0
        lastTimestamp = nil
        lastPosition = 0
        lastVideoBytes = 0
        lastAudioBytes = 0
        lastNetworkBytes = 0
        lastDemuxBytes = 0
        lastValidVideoBitrateBps = 0
        lastValidAudioBitrateBps = 0
        lastValidConnectionSpeedBps = 0
    }

    mutating func record(
        _ stats: PlaybackStats,
        playbackPosition: Double,
        isPlaying: Bool,
        now: TimeInterval
    ) {
        if let prev = lastTimestamp {
            let dt = now - prev
            if dt < 0.45 { return }

            let counterRegressed =
                stats.videoBytesConsumed < lastVideoBytes
                || stats.audioBytesConsumed < lastAudioBytes
                || (stats.isNetworkSource && stats.networkBytes < lastNetworkBytes)
                || (!stats.isNetworkSource && stats.demuxBytesRead < lastDemuxBytes)

            if dt > 5.0 || counterRegressed {
                seedBaseline(stats, playbackPosition: playbackPosition, now: now)
                return
            }

            let didSeek = abs(playbackPosition - lastPosition) > 3.0
            let vDelta = max(0, stats.videoBytesConsumed - lastVideoBytes)
            let aDelta = max(0, stats.audioBytesConsumed - lastAudioBytes)

            let videoBps: Double
            let audioBps: Double
            if !isPlaying {
                videoBps = 0
                audioBps = 0
            } else if didSeek {
                videoBps = lastValidVideoBitrateBps
                audioBps = lastValidAudioBitrateBps
            } else {
                videoBps = Double(vDelta) * 8.0 / dt
                audioBps = Double(aDelta) * 8.0 / dt
                if videoBps > 0 { lastValidVideoBitrateBps = videoBps }
                if audioBps > 0 { lastValidAudioBitrateBps = audioBps }
            }

            let netActivityBps: Double
            if stats.isNetworkSource {
                netActivityBps = Double(max(0, stats.networkBytes - lastNetworkBytes)) / dt
            } else {
                netActivityBps = Double(max(0, stats.demuxBytesRead - lastDemuxBytes)) / dt
            }

            let connBps: Double
            if stats.isNetworkSource {
                let measured = max(0, stats.networkThroughput * 8.0)
                if measured > 0 {
                    lastValidConnectionSpeedBps = measured
                    connBps = measured
                } else {
                    connBps = lastValidConnectionSpeedBps
                }
            } else {
                let measured = netActivityBps * 8.0
                if measured > 0 {
                    lastValidConnectionSpeedBps = measured
                    connBps = measured
                } else {
                    connBps = lastValidConnectionSpeedBps
                }
            }

            appendSample(
                PlaybackStatsSample(
                    id: nextID,
                    timestamp: now,
                    videoBitrateBps: videoBps,
                    audioBitrateBps: audioBps,
                    connectionSpeedBps: connBps,
                    networkActivityBytesPerSec: netActivityBps,
                    bufferHealthSeconds: max(0, stats.bufferedSeconds),
                    didSeek: didSeek
                )
            )
            updateBaseline(stats, playbackPosition: playbackPosition, now: now)
        } else {
            seedBaseline(stats, playbackPosition: playbackPosition, now: now)
        }
    }

    private mutating func seedBaseline(_ stats: PlaybackStats, playbackPosition: Double, now: TimeInterval) {
        samples.removeAll(keepingCapacity: true)
        let initialVideoBps = stats.videoStreamBitrate > 0 ? Double(stats.videoStreamBitrate) : 0
        let initialAudioBps = stats.audioStreamBitrate > 0 ? Double(stats.audioStreamBitrate) : 0
        let initialConnBps = stats.isNetworkSource ? max(0, stats.networkThroughput * 8.0) : 0
        lastValidVideoBitrateBps = initialVideoBps
        lastValidAudioBitrateBps = initialAudioBps
        lastValidConnectionSpeedBps = initialConnBps

        appendSample(
            PlaybackStatsSample(
                id: nextID,
                timestamp: now,
                videoBitrateBps: initialVideoBps,
                audioBitrateBps: initialAudioBps,
                connectionSpeedBps: initialConnBps,
                networkActivityBytesPerSec: 0,
                bufferHealthSeconds: max(0, stats.bufferedSeconds),
                didSeek: false
            )
        )
        updateBaseline(stats, playbackPosition: playbackPosition, now: now)
    }

    private mutating func updateBaseline(_ stats: PlaybackStats, playbackPosition: Double, now: TimeInterval) {
        lastTimestamp = now
        lastPosition = playbackPosition
        lastVideoBytes = stats.videoBytesConsumed
        lastAudioBytes = stats.audioBytesConsumed
        lastNetworkBytes = stats.networkBytes
        lastDemuxBytes = stats.demuxBytesRead
    }

    private mutating func appendSample(_ sample: PlaybackStatsSample) {
        nextID &+= 1
        samples.append(sample)
        if samples.count > Self.maxSamples {
            samples.removeFirst(samples.count - Self.maxSamples)
        }
    }
}

private struct StatsSparklineView: View {
    enum Style {
        case lineArea
        case bars
    }

    let values: [Double]
    let seekFlags: [Bool]
    let color: Color
    let style: Style
    var minCeiling: Double = 1

    var body: some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            guard w > 4, h > 4 else { return }

            let rect = CGRect(origin: .zero, size: size)
            let bg = Path(roundedRect: rect, cornerRadius: 3)
            context.fill(bg, with: .color(.white.opacity(0.06)))

            // Subtle horizontal reference grid lines (33% & 66%)
            for ratio in [0.33, 0.66] {
                let y = h * ratio
                var guide = Path()
                guide.move(to: CGPoint(x: 0, y: y))
                guide.addLine(to: CGPoint(x: w, y: y))
                context.stroke(
                    guide,
                    with: .color(.white.opacity(0.1)),
                    style: StrokeStyle(lineWidth: 0.5, dash: [2, 2])
                )
            }

            let count = values.count
            guard count > 0 else {
                context.stroke(bg, with: .color(.white.opacity(0.1)), lineWidth: 0.6)
                return
            }

            let maxVal = max(minCeiling, (values.max() ?? 0) * 1.15)
            let capacity = PlaybackStatsHistory.maxSamples
            let stepX = w / CGFloat(max(1, capacity - 1))
            let startOffset = capacity - count

            // Draw seek markers behind data
            for i in 0..<count where i < seekFlags.count && seekFlags[i] {
                let x = CGFloat(startOffset + i) * stepX
                var mark = Path()
                mark.move(to: CGPoint(x: x, y: 1))
                mark.addLine(to: CGPoint(x: x, y: h - 1))
                context.stroke(mark, with: .color(.white.opacity(0.38)), lineWidth: 1)
            }

            let insetY: CGFloat = 2
            let plotH = max(1, h - insetY * 2)

            switch style {
            case .bars:
                let barW = max(1.3, stepX * 0.72)
                for i in 0..<count {
                    let norm = min(1, max(0, values[i] / maxVal))
                    guard norm > 0.002 else { continue }
                    let barH = max(1.5, CGFloat(norm) * plotH)
                    let x = CGFloat(startOffset + i) * stepX - barW * 0.5
                    let barRect = CGRect(x: max(0, min(w - barW, x)), y: h - insetY - barH, width: barW, height: barH)
                    context.fill(Path(roundedRect: barRect, cornerRadius: 0.6), with: .color(color.opacity(0.9)))
                }

            case .lineArea:
                let points: [CGPoint] = (0..<count).map { i in
                    let x = CGFloat(startOffset + i) * stepX
                    let norm = min(1, max(0, values[i] / maxVal))
                    let y = h - insetY - CGFloat(norm) * plotH
                    return CGPoint(x: x, y: y)
                }

                if points.count == 1, let p = points.first {
                    let dot = Path(ellipseIn: CGRect(x: p.x - 1.5, y: p.y - 1.5, width: 3, height: 3))
                    context.fill(dot, with: .color(color))
                } else if points.count > 1 {
                    var line = Path()
                    line.move(to: points[0])
                    for p in points.dropFirst() { line.addLine(to: p) }

                    var area = line
                    area.addLine(to: CGPoint(x: points.last!.x, y: h))
                    area.addLine(to: CGPoint(x: points.first!.x, y: h))
                    area.closeSubpath()

                    context.fill(
                        area,
                        with: .linearGradient(
                            Gradient(colors: [color.opacity(0.36), color.opacity(0.03)]),
                            startPoint: CGPoint(x: 0, y: 0),
                            endPoint: CGPoint(x: 0, y: h)
                        )
                    )
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                }
            }

            context.stroke(bg, with: .color(.white.opacity(0.1)), lineWidth: 0.6)
        }
        .frame(width: 126, height: 22)
    }
}

/// YouTube "Stats for Nerds" inspired diagnostic HUD with real-time sparkline graphs.
struct PlayerStatsHUDView: View {
    @EnvironmentObject var player: PlayerController
    let viewportSize: CGSize
    @State private var showAdvancedDetails = false

    private var backingScale: CGFloat {
        NSApp.keyWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    }

    var body: some View {
        let s = player.stats
        let samples = player.statsHistory.samples
        let latest = player.statsHistory.latest
        let seekFlags = samples.map(\.didSeek)
        let cardWidth = min(468, max(320, viewportSize.width - 40))

        VStack(alignment: .leading, spacing: 6) {
            headerBar(s)

            Divider().overlay(.white.opacity(0.14))

            VStack(alignment: .leading, spacing: 3) {
                kvRow("媒体 / 来源", mediaSummary(s))
                kvRow("视口 / 帧数", viewportSummary(s))
                kvRow("分辨率", resolutionSummary(s))
                kvRow("编解码器", codecsSummary(s))
                kvRow("色彩 / HDR", colorSummary(s))
                kvRow("音量 / 输出", volumeSummary(s))
            }

            Divider().overlay(.white.opacity(0.12))

            VStack(alignment: .leading, spacing: 5) {
                let videoBitrate = latest?.videoBitrateBps ?? Double(s.videoStreamBitrate)
                let audioBitrate = latest?.audioBitrateBps ?? Double(s.audioStreamBitrate)
                sparklineRow(
                    label: "实时码率",
                    values: samples.map(\.videoBitrateBps),
                    seekFlags: seekFlags,
                    color: Color(red: 0.58, green: 0.50, blue: 1.0),
                    style: .lineArea,
                    minCeiling: 500_000,
                    valueText: formatBitrate(videoBitrate),
                    subtitle: bitrateSubtitle(s, audioBitrateBps: audioBitrate)
                )

                let connSpeed = latest?.connectionSpeedBps ?? (s.isNetworkSource ? s.networkThroughput * 8 : 0)
                sparklineRow(
                    label: s.isNetworkSource ? "连接速度" : "读取速度",
                    values: samples.map(\.connectionSpeedBps),
                    seekFlags: seekFlags,
                    color: Color(red: 0.28, green: 0.68, blue: 1.0),
                    style: .lineArea,
                    minCeiling: 1_000_000,
                    valueText: formatBitrate(connSpeed),
                    subtitle: nil
                )

                let netActivity = latest?.networkActivityBytesPerSec ?? 0
                sparklineRow(
                    label: s.isNetworkSource ? "网络活动" : "IO 活动",
                    values: samples.map(\.networkActivityBytesPerSec),
                    seekFlags: seekFlags,
                    color: Color(red: 1.0, green: 0.62, blue: 0.22),
                    style: .bars,
                    minCeiling: 64 * 1024,
                    valueText: formatByteRate(netActivity),
                    subtitle: networkActivitySubtitle(s)
                )

                let bufSec = latest?.bufferHealthSeconds ?? s.bufferedSeconds
                sparklineRow(
                    label: "缓冲健康度",
                    values: samples.map(\.bufferHealthSeconds),
                    seekFlags: seekFlags,
                    color: bufferHealthColor(bufSec),
                    style: .lineArea,
                    minCeiling: 10,
                    valueText: String(format: "%.1f s", bufSec),
                    subtitle: bufferHealthSubtitle(s)
                )
            }

            if showAdvancedDetails {
                Divider().overlay(.white.opacity(0.12))
                advancedDiagnosticsSection(s)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(.white)
        .padding(12)
        .frame(width: cardWidth, alignment: .leading)
        .background(.black.opacity(0.76), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        )
        .onHover { player.setHovering("hud", $0) }
    }

    // MARK: - Header & Actions

    private func headerBar(_ stats: PlaybackStats) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "chart.xyaxis.line")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Theme.accent)
            Text("详细统计信息")
                .font(.system(size: 11.5, weight: .semibold, design: .default))
            Spacer(minLength: 0)
            Button {
                withAnimation(.easeInOut(duration: 0.16)) { showAdvancedDetails.toggle() }
            } label: {
                Label(showAdvancedDetails ? "收起诊断" : "深度诊断", systemImage: showAdvancedDetails ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .medium, design: .default))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.1), in: Capsule())
            }
            .buttonStyle(.plain)
            .help(showAdvancedDetails ? "收起深度诊断字段" : "展开深度诊断字段")

            Button { copyDebugInfo(stats) } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("复制调试信息")

            Button { player.perform(.hud) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭统计浮窗")
        }
    }

    // MARK: - Core Rows

    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(key)
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 78, alignment: .leading)
            Text(value.isEmpty ? "—" : value)
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(2)
        }
    }

    private func sparklineRow(
        label: String,
        values: [Double],
        seekFlags: [Bool],
        color: Color,
        style: StatsSparklineView.Style,
        minCeiling: Double,
        valueText: String,
        subtitle: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text(label)
                    .foregroundStyle(.white.opacity(0.68))
                    .frame(width: 76, alignment: .leading)
                StatsSparklineView(
                    values: values,
                    seekFlags: seekFlags,
                    color: color,
                    style: style,
                    minCeiling: minCeiling
                )
                Spacer(minLength: 4)
                Text(valueText)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white)
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.56))
                    .padding(.leading, 84)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func advancedDiagnosticsSection(_ s: PlaybackStats) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            kvRow("解码详情", "\(s.videoDecoder)\(s.renderPath == "AVSampleBufferDisplayLayer" ? "（系统管理）" : s.hardwareDecoding ? "（硬件）" : "（软件）")\(s.fallbackReason.map { " · \($0)" } ?? "")")
            kvRow("HDR 状态", s.hdrOutputStatus)
            kvRow("音频详情", s.audioInfo)
            kvRow("Atmos 状态", s.atmosStatus)
            if let a = s.audioOutput {
                kvRow("音频供数", "\(a.mode) · \(a.channels) 声道 · \(a.sampleRate) Hz · \(a.buffersEnqueued) 帧")
                kvRow("空间音频", "\(a.spatialAudioMode) · \(a.spatialAudioRoute)")
                kvRow("音频状态", String(format: "峰值 %.3f · RMS %.3f · 自动清空 %d 次", a.lastPeak, a.lastRMS, a.automaticFlushes))
                if let error = a.error { kvRow("音频错误", error) }
            }
            kvRow("字幕", s.subtitleInfo.isEmpty ? "无" : s.subtitleInfo)
            if !s.cacheMode.isEmpty || s.cacheReFetches > 0 {
                let cacheText = [
                    s.cacheMode.isEmpty ? nil : "模式 \(s.cacheMode)",
                    s.cacheReFetches > 0 ? "重下 \(s.cacheReFetches)" : nil,
                ].compactMap { $0 }.joined(separator: " · ")
                kvRow("缓存策略", cacheText)
            }
            if !s.videoRouteReason.isEmpty { kvRow("视频路由", s.videoRouteReason) }
            if !s.audioRouteReason.isEmpty { kvRow("音频路由", s.audioRouteReason) }
        }
        .font(.system(size: 10.5, design: .monospaced))
    }

    // MARK: - Summaries & Formatting

    private func mediaSummary(_ s: PlaybackStats) -> String {
        var parts: [String] = []
        if !s.container.isEmpty { parts.append(s.container) }
        if !s.demuxer.isEmpty { parts.append(s.demuxer) }
        if !player.playMethod.isEmpty { parts.append(player.playMethod) }
        return parts.joined(separator: " · ")
    }

    private func viewportSummary(_ s: PlaybackStats) -> String {
        let scaleText = backingScale.truncatingRemainder(dividingBy: 1) == 0
            ? String(format: "%.0f", backingScale)
            : String(format: "%.2f", backingScale)
        return "\(Int(viewportSize.width))×\(Int(viewportSize.height))*\(scaleText) / 丢帧 \(s.droppedFrames) / \(s.presentedFrames)"
    }

    private func resolutionSummary(_ s: PlaybackStats) -> String {
        let fpsText = s.sourceFPS > 0 ? String(format: "@%.3g fps", s.sourceFPS) : ""
        let res = (s.videoWidth > 0 && s.videoHeight > 0) ? "\(s.videoWidth)×\(s.videoHeight)\(fpsText)" : "—"
        if s.containerBitrate > 0 {
            return "\(res) · 总码率 \(formatBitrate(Double(s.containerBitrate)))"
        }
        return res
    }

    private func codecsSummary(_ s: PlaybackStats) -> String {
        let decodeTag = s.renderPath == "AVSampleBufferDisplayLayer"
            ? "系统"
            : (s.hardwareDecoding ? "硬解" : "软解")
        let vPart = s.videoCodec.isEmpty ? "—" : "\(s.videoCodec) (\(decodeTag))"
        let aPart = s.audioCodec.isEmpty ? "无音频" : s.audioCodec
        return "\(vPart) / \(aPart)"
    }

    private func colorSummary(_ s: PlaybackStats) -> String {
        var parts: [String] = []
        if !s.colorInfo.isEmpty { parts.append(s.colorInfo) }
        if !s.hdr.isEmpty { parts.append(s.hdr) }
        if !s.renderPath.isEmpty { parts.append(s.renderPath) }
        return parts.joined(separator: " · ")
    }

    private func volumeSummary(_ s: PlaybackStats) -> String {
        let vol = s.isMuted ? "静音" : "\(s.volumePercent)%"
        let norm = s.loudnessNormalized ? " (响度均衡)" : ""
        let dev = s.audioDevice.isEmpty ? "" : " · \(s.audioDevice)"
        return "\(vol)\(norm)\(dev)"
    }

    private func bitrateSubtitle(_ s: PlaybackStats, audioBitrateBps: Double) -> String {
        var parts = ["音频 \(formatBitrate(audioBitrateBps))"]
        if s.videoStreamBitrate > 0 {
            parts.append("流标称 \(formatBitrate(Double(s.videoStreamBitrate)))")
        } else if s.containerBitrate > 0 {
            parts.append("容器 \(formatBitrate(Double(s.containerBitrate)))")
        }
        return parts.joined(separator: " · ")
    }

    private func networkActivitySubtitle(_ s: PlaybackStats) -> String? {
        if s.isNetworkSource {
            var parts = [
                "已拉取 \(formatBytes(s.networkBytes))",
                "请求 \(s.httpRequests)",
                "重连 \(s.httpReconnects)",
            ]
            if s.httpRateLimits > 0 { parts.append("限速 \(s.httpRateLimits)") }
            return parts.joined(separator: " · ")
        }
        if s.demuxBytesRead > 0 {
            return "累计解封装 \(formatBytes(s.demuxBytesRead))"
        }
        return nil
    }

    private func bufferHealthSubtitle(_ s: PlaybackStats) -> String {
        var line = String(
            format: "视频 %.1fs · 音频 %.1fs · 重缓冲 %d 次",
            s.videoBufferedSeconds,
            s.audioBufferedSeconds,
            s.bufferReloads
        )
        var cacheParts: [String] = []
        if s.cacheAhead > 0 {
            cacheParts.append("预读 \(formatBytes(s.cacheAhead))")
        }
        if s.cacheMemoryBytes > 0 || s.cacheMemoryLimit > 0 {
            let mem = s.cacheMemoryLimit > 0
                ? "\(formatBytes(s.cacheMemoryBytes))/\(formatBytes(s.cacheMemoryLimit))"
                : formatBytes(s.cacheMemoryBytes)
            cacheParts.append("内存 \(mem)")
        }
        if s.cacheDiskBytes > 0 || s.cacheDiskLimit > 0 {
            let disk = s.cacheDiskLimit > 0
                ? "\(formatBytes(s.cacheDiskBytes))/\(formatBytes(s.cacheDiskLimit))"
                : formatBytes(s.cacheDiskBytes)
            cacheParts.append("磁盘 \(disk)")
        }
        if s.cacheDiskHits > 0 {
            cacheParts.append("命中 \(s.cacheDiskHits)")
        }
        if !cacheParts.isEmpty {
            line += "\n" + cacheParts.joined(separator: " · ")
        }
        return line
    }

    private func bufferHealthColor(_ seconds: Double) -> Color {
        if seconds < 2.0 { return Color(red: 0.98, green: 0.34, blue: 0.34) }
        if seconds < 8.0 { return Color(red: 1.0, green: 0.68, blue: 0.22) }
        return Color(red: 0.25, green: 0.85, blue: 0.48)
    }

    private func formatBitrate(_ bps: Double) -> String {
        guard bps.isFinite, bps > 0 else { return "0 Kbps" }
        if bps >= 1_000_000 { return String(format: "%.1f Mbps", bps / 1_000_000) }
        if bps >= 1_000 { return String(format: "%.0f Kbps", bps / 1_000) }
        return String(format: "%.0f bps", bps)
    }

    private func formatByteRate(_ bytesPerSec: Double) -> String {
        guard bytesPerSec.isFinite, bytesPerSec > 0 else { return "0 KB/s" }
        return "\(formatBytes(Int64(bytesPerSec.rounded())))/s"
    }

    // MARK: - Copy Debug Info

    private func copyDebugInfo(_ rawStats: PlaybackStats) {
        struct DebugPayload: Encodable {
            let capturedAt: Date
            let viewport: String
            let playMethod: String
            let positionSeconds: Double
            let durationSeconds: Double
            let liveVideoBitrateBps: Double?
            let liveAudioBitrateBps: Double?
            let connectionSpeedBps: Double?
            let networkActivityBytesPerSec: Double?
            let stats: PlaybackStats
        }

        // Sanitize arbitrary backend error/path strings before exporting.
        var sanitized = rawStats
        sanitized.fallbackReason = nil
        if sanitized.audioOutput?.error != nil { sanitized.audioOutput?.error = "audio-output-error" }
        sanitized.subtitleInfo = sanitized.subtitleInfo.isEmpty ? "" : "subtitle-active"

        let latest = player.statsHistory.latest
        let payload = DebugPayload(
            capturedAt: Date(),
            viewport: "\(Int(viewportSize.width))x\(Int(viewportSize.height))*\(String(format: "%.2g", backingScale))",
            playMethod: player.playMethod,
            positionSeconds: player.position,
            durationSeconds: player.duration,
            liveVideoBitrateBps: latest?.videoBitrateBps,
            liveAudioBitrateBps: latest?.audioBitrateBps,
            connectionSpeedBps: latest?.connectionSpeedBps,
            networkActivityBytesPerSec: latest?.networkActivityBytesPerSec,
            stats: sanitized
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(payload), let text = String(data: data, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            player.showOSD(symbol: "doc.on.doc", text: "已复制调试信息")
        }
    }
}
