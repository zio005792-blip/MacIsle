//
//  IslandCompactViews.swift
//  MacIsle
//
//  Content for the resting, compact, HUD and alert presentations, plus the bubble.
//

import Defaults
import SwiftUI

@MainActor
struct IslandCompactContent: View {
    var presentation: IslandPresentation
    var size: CGSize
    var metrics: IslandMetrics
    var namespace: Namespace.ID

    @ObservedObject private var music = MusicManager.shared
    @ObservedObject private var awake = KeepAwakeManager.shared
    @ObservedObject private var battery = BatteryStatusViewModel.shared
    @ObservedObject private var coordinator = BoringViewCoordinator.shared
    @ObservedObject private var ui = IslandUIState.shared
    @ObservedObject private var agents = AgentCenter.shared
    @ObservedObject private var shots = ScreenshotShelf.shared
    @ObservedObject private var lyrics = IslandLyricsEngine.shared

    private var tint: Color { Color.islandTint(music.avgColor) }

    var body: some View {
        switch presentation {
        case .compact(let activity):
            compact(activity)
        case .hud(let kind):
            hud(kind)
        case .alert(let alert):
            alertView(alert)
        default:
            Color.clear.frame(width: size.width, height: size.height)
        }
    }

    // MARK: Compact activities

    @ViewBuilder
    private func compact(_ activity: IslandActivity) -> some View {
        let side = metrics.sideWidth(for: activity)
        let h = metrics.compactHeight
        switch activity {
        case .agent:
            if let session = agents.primary {
                IslandCompactLayout(size: size, sideWidth: side) {
                    AgentGlyph(session: session, size: h - 6)
                } trailing: {
                    Group {
                        if session.state == .attention {
                            Text(tr("确认", "Review"))
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(Color.orange)
                                .islandBreathing()
                        } else {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                Text(session.elapsed(at: ctx.date).islandClock)
                                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(session.tool.tint)
                                    .contentTransition(.numericText())
                            }
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if agents.active.count > 1 {
                            Text("\(agents.active.count)")
                                .font(.system(size: 8, weight: .bold, design: .rounded))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 3)
                                .background(Capsule().fill(Color.white.opacity(0.85)))
                                .offset(x: 6, y: -1)
                        }
                    }
                }
            }
        case .music:
            if lyrics.hasCompactLine {
                if !metrics.hasHardwareNotch {
                    // Snug floating pill with zero wasted empty gap in the center
                    let artSize = h - 6
                    let leftBlock = artSize + 6 + 16
                    let lyricAvail = max(72, size.width - leftBlock - 30)
                    HStack(spacing: 10) {
                        HStack(spacing: 6) {
                            IslandAlbumArt(image: music.albumArt, size: artSize, radius: artSize * 0.26, dimmed: !music.isPlaying)
                                .matchedGeometryEffect(id: "island.art", in: namespace)
                            IslandWaveform(color: tint, isPlaying: music.isPlaying, bars: 4, barWidth: 2.1, spacing: 1.8)
                                .frame(width: 16, height: max(13, h - 10))
                        }
                        IslandCompactLyricView(tint: tint, availableWidth: lyricAvail)
                    }
                    .padding(.leading, 6)
                    .padding(.trailing, 10)
                    .frame(width: size.width, height: size.height, alignment: .leading)
                } else {
                    IslandCompactLayout(size: size, sideWidth: side) {
                        HStack(spacing: 6) {
                            IslandAlbumArt(image: music.albumArt, size: h - 6, radius: (h - 6) * 0.26, dimmed: !music.isPlaying)
                                .matchedGeometryEffect(id: "island.art", in: namespace)
                            IslandWaveform(color: tint, isPlaying: music.isPlaying, bars: 4, barWidth: 2.1, spacing: 1.8)
                                .frame(width: 16, height: max(13, h - 10))
                            Spacer(minLength: 0)
                        }
                        .padding(.leading, 3)
                    } trailing: {
                        IslandCompactLyricView(tint: tint, availableWidth: max(56, side - 12))
                            .padding(.trailing, 4)
                    }
                }
            } else {
                IslandCompactLayout(size: size, sideWidth: side) {
                    IslandAlbumArt(image: music.albumArt, size: h - 6, radius: (h - 6) * 0.26, dimmed: !music.isPlaying)
                        .matchedGeometryEffect(id: "island.art", in: namespace)
                } trailing: {
                    IslandWaveform(color: tint, isPlaying: music.isPlaying, bars: 4, barWidth: 2.3, spacing: 2.0)
                        .frame(width: 18, height: max(15, h - 8))
                }
            }
        case .keepAwake:
            IslandCompactLayout(size: size, sideWidth: side) {
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.85, green: 0.62, blue: 0.38))
                    .islandBreathing()
            } trailing: {
                Image(systemName: "infinity")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color(red: 0.85, green: 0.62, blue: 0.38))
            }
        case .charging:
            IslandCompactLayout(size: size, sideWidth: side) {
                Image(systemName: "bolt.fill").font(.system(size: 12, weight: .bold)).foregroundStyle(.green)
            } trailing: {
                Text("\(Int(battery.levelBattery))%").font(.system(size: 13, weight: .semibold, design: .rounded)).foregroundStyle(.green)
            }
        }
    }

    // MARK: HUD (volume / brightness / backlight / mic)

    @ViewBuilder
    private func hud(_ kind: IslandHUDKind) -> some View {
        let value = Double(coordinator.sneakPeek.value)
        IslandCompactLayout(size: size, sideWidth: metrics.compactHeight + 46) {
            HStack {
                Image(systemName: hudSymbol(kind, value: value), variableValue: kind == .mic ? nil : value)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 20)
                Spacer(minLength: 0)
            }
            .padding(.leading, 4)
        } trailing: {
            if kind == .mic {
                Text(value > 0 ? tr("已开启", "On") : tr("已静音", "Muted"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(value > 0 ? .white : .red)
            } else {
                HStack(spacing: 6) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.2))
                            Capsule().fill(Color.white)
                                .frame(width: max(4, geo.size.width * value))
                        }
                    }
                    .frame(width: 40, height: 4)
                    .animation(.spring(response: 0.25, dampingFraction: 0.85), value: value)
                    Text("\(Int((value * 100).rounded()))")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 22, alignment: .trailing)
                        .contentTransition(.numericText())
                        .animation(.snappy, value: Int(value * 100))
                }
                .padding(.trailing, 4)
            }
        }
    }

    private func hudSymbol(_ kind: IslandHUDKind, value: Double) -> String {
        switch kind {
        case .volume: return value <= 0.001 ? "speaker.slash.fill" : "speaker.wave.3.fill"
        case .brightness: return "sun.max.fill"
        case .backlight: return "light.max"
        case .mic: return value > 0 ? "mic.fill" : "mic.slash.fill"
        }
    }

    // MARK: Alerts

    @ViewBuilder
    private func alertView(_ alert: IslandAlert) -> some View {
        switch alert {
        case .power(let plugged):
            IslandCompactLayout(size: size, sideWidth: metrics.compactHeight + 58) {
                HStack(spacing: 5) {
                    Image(systemName: plugged ? "bolt.fill" : "powerplug.portrait")
                        .font(.system(size: 11.5, weight: .bold))
                        .symbolEffect(.bounce, value: plugged)
                    Text(plugged ? tr("充电中", "Charging") : tr("使用电池", "On battery"))
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(plugged ? Color.green : Color.white)
            } trailing: {
                HStack(spacing: 5) {
                    Text("\(Int(battery.levelBattery))%")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                    batteryGlyph
                }
                .foregroundStyle(plugged ? Color.green : Color.white)
            }
        case .track:
            HStack(spacing: 10) {
                IslandAlbumArt(image: music.albumArt, size: size.height - 22, radius: 9)
                    .matchedGeometryEffect(id: "island.art", in: namespace)
                VStack(alignment: .leading, spacing: 1) {
                    Text(music.songTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(music.artistName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(tint.opacity(0.9))
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                IslandWaveform(color: tint, isPlaying: music.isPlaying, bars: 4, barWidth: 2.6, spacing: 2.2)
                    .frame(width: 24, height: 18)
            }
            .padding(.horizontal, 12)
            .frame(width: size.width, height: size.height)
        case .agent:
            if let session = agents.spotlight {
                HStack(spacing: 10) {
                    AgentGlyph(session: session, size: size.height - 24)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agentHeadline(session))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                        Text(session.detail.isEmpty ? session.title : "\(session.title) · \(session.detail)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .lineLimit(1)
                    Spacer(minLength: 6)
                    if (session.state == .done || session.state == .failed) && session.elapsed() >= 1 {
                        Text(session.elapsed().islandClock)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }
                .padding(.horizontal, 12)
                .frame(width: size.width, height: size.height)
            }
        case .screenshot:
            HStack(spacing: 10) {
                if let item = shots.items.first {
                    Image(nsImage: item.thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: (size.height - 22) * 1.5, height: size.height - 22)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
                        .onDrag { item.dragProvider() } preview: { item.dragPreview }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(tr("截图已收进岛里", "Screenshot saved to the island"))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(tr("拖走缩略图，或点开截图板", "Drag the thumbnail, or open the shelf"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(width: size.width, height: size.height)
        case .copied:
            IslandCompactLayout(size: size, sideWidth: metrics.compactHeight + 70) {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .bold))
                        .symbolEffect(.bounce, value: ui.copiedPreview)
                    Text(tr("已复制", "Copied")).font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.green)
            } trailing: {
                Text(ui.copiedPreview)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.trailing, 6)
            }
        case .desk(let icon, let text):
            IslandCompactLayout(size: size, sideWidth: metrics.compactHeight + 78) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .bold))
                    Text(tr("光轨", "Desk"))
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(Color(red: 0.38, green: 0.93, blue: 0.87))
            } trailing: {
                Text(text)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.trailing, 6)
            }
        }
    }

    private func agentHeadline(_ s: AgentSession) -> String {
        switch s.state {
        case .attention: return tr("\(s.tool.name) 等你确认", "\(s.tool.name) needs you")
        case .done: return s.tool == .shell ? tr("命令已完成", "Command finished") : tr("\(s.tool.name) 已完成", "\(s.tool.name) finished")
        case .failed: return s.tool == .shell ? tr("命令失败", "Command failed") : tr("\(s.tool.name) 出错了", "\(s.tool.name) failed")
        case .working: return tr("\(s.tool.name) 运行中", "\(s.tool.name) running")
        }
    }

    private var batteryGlyph: some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .stroke(Color.white.opacity(0.45), lineWidth: 1)
                .frame(width: 22, height: 11)
            RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                .fill(battery.isPluggedIn ? Color.green : (battery.levelBattery <= 20 ? Color.red : Color.white))
                .frame(width: max(2, 18 * CGFloat(battery.levelBattery) / 100), height: 7)
                .padding(.leading, 2)
        }
    }
}

// MARK: - Bubble ("minimal" presentation of the second activity)

@MainActor
struct IslandBubbleContent: View {
    var activity: IslandActivity
    var diameter: CGFloat

    @ObservedObject private var music = MusicManager.shared

    var body: some View {
        Group {
            switch activity {
            case .agent:
                if let session = AgentCenter.shared.primary {
                    AgentGlyph(session: session, size: diameter - 6)
                }
            case .music:
                Image(nsImage: music.albumArt)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: diameter - 6, height: diameter - 6)
                    .clipShape(Circle())
            case .keepAwake:
                Image(systemName: "cup.and.saucer.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.85, green: 0.62, blue: 0.38))
            case .charging:
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.green)
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

// MARK: - Agent glyph

/// Tool icon inside a ring that spins while working and pulses orange when it needs you.
struct AgentGlyph: View {
    var session: AgentSession
    var size: CGFloat

    var body: some View {
        ZStack {
            switch session.state {
            case .working:
                Circle().fill(session.tool.tint.opacity(0.16))
                Circle().stroke(session.tool.tint.opacity(0.65), lineWidth: 1.4)
            case .attention:
                Circle().fill(Color.orange.opacity(0.25))
                    .islandBreathing()
            case .done:
                Circle().fill(Color.green.opacity(0.22))
            case .failed:
                Circle().fill(Color.red.opacity(0.25))
            }
            Image(systemName: glyph)
                .font(.system(size: size * 0.48, weight: .bold))
                .foregroundStyle(color)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: size, height: size)
    }

    private var glyph: String {
        switch session.state {
        case .working: return session.tool.symbol
        case .attention: return "hand.raised.fill"
        case .done: return "checkmark"
        case .failed: return "xmark"
        }
    }

    private var color: Color {
        switch session.state {
        case .working: return session.tool.tint
        case .attention: return .orange
        case .done: return .green
        case .failed: return .red
        }
    }
}
