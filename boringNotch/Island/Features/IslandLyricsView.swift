//
//  IslandLyricsView.swift
//  MacIsle
//
//  Minimalist Apple-grade synced lyrics views for both the compact Dynamic Island
//  and the expanded media card.
//

import AppKit
import SwiftUI

/// Apple Music style Gaussian blur + gentle scale + vertical glide transition.
private struct LyricSlideBlurModifier: ViewModifier {
    var offsetY: CGFloat
    var scale: CGFloat
    var blur: CGFloat
    var opacity: Double

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .offset(y: offsetY)
            .blur(radius: blur)
            .opacity(opacity)
    }
}

private extension AnyTransition {
    static var islandLyricLine: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: LyricSlideBlurModifier(offsetY: 11, scale: 0.90, blur: 6.5, opacity: 0),
                identity: LyricSlideBlurModifier(offsetY: 0, scale: 1.0, blur: 0, opacity: 1)
            ),
            removal: .modifier(
                active: LyricSlideBlurModifier(offsetY: -11, scale: 0.90, blur: 6.5, opacity: 0),
                identity: LyricSlideBlurModifier(offsetY: 0, scale: 1.0, blur: 0, opacity: 1)
            )
        )
    }
}

/// Measures single-line text width cleanly without SwiftUI preference feedback loops.
enum IslandLyricMetrics {
    static func width(of text: String, fontSize: CGFloat = 11.5, weight: NSFont.Weight = .medium) -> CGFloat {
        let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let size = (text as NSString).size(withAttributes: [.font: font])
        return ceil(size.width)
    }

    /// Ideal compact ear width for a lyric line, clamped neatly inside the island's 520pt window.
    static func compactEarWidth(for text: String, baseEar: CGFloat, maxEar: CGFloat) -> CGFloat {
        let measured = width(of: text) + 22
        return min(maxEar, max(baseEar, measured))
    }
}

/// Minimalist single-line synced lyric for the compact Dynamic Island's trailing ear.
@MainActor
struct IslandCompactLyricView: View {
    var tint: Color
    var availableWidth: CGFloat

    @ObservedObject private var lyrics = IslandLyricsEngine.shared
    @ObservedObject private var music = MusicManager.shared

    var body: some View {
        ZStack(alignment: .leading) {
            if let line = lyrics.activeLine {
                CompactLyricLineRow(
                    line: line,
                    range: lyrics.activeLineRange,
                    tint: tint,
                    availableWidth: availableWidth,
                    isPlaying: music.isPlaying
                )
                .id(line.id)
                .transition(.islandLyricLine)
            }
        }
        .frame(width: availableWidth, alignment: .leading)
        .clipped()
        .animation(.spring(response: 0.54, dampingFraction: 0.86), value: lyrics.activeLine?.id)
    }
}

@MainActor
private struct CompactLyricLineRow: View {
    let line: LyricLine
    let range: (start: TimeInterval, end: TimeInterval)?
    let tint: Color
    let availableWidth: CGFloat
    let isPlaying: Bool

    @ObservedObject private var music = MusicManager.shared

    var body: some View {
        let textWidth = IslandLyricMetrics.width(of: line.text, fontSize: 11.5, weight: .medium)
        let overflow = max(0, textWidth - (availableWidth - 10))

        let interval: TimeInterval? = isPlaying ? (overflow > 0 ? (1.0 / 24.0) : (1.0 / 12.0)) : nil
        TimelineView(.animation(minimumInterval: interval, paused: !isPlaying)) { ctx in
            let progress = lineProgress(at: ctx.date)
            // Gentle smoothstep scroll for long lines so the sung words stay centered in view
            let scrollPhase = min(1, max(0, (progress - 0.12) / 0.78))
            let easedScroll = scrollPhase * scrollPhase * (3 - 2 * scrollPhase)
            let scrollOffset = -overflow * easedScroll

            lyricText(progress: progress)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: scrollOffset)
        }
        .frame(width: availableWidth, alignment: overflow > 0 ? .leading : .trailing)
        .mask(edgeMask(hasOverflow: overflow > 0))
    }

    private func lineProgress(at date: Date) -> Double {
        guard let range else { return 1 }
        let elapsed = music.estimatedPlaybackPosition(at: date)
        let span = max(0.5, range.end - range.start)
        return min(1, max(0, (elapsed - range.start) / span))
    }

    private func lyricText(progress: Double) -> some View {
        let lead = min(1.0, max(0.0, progress))
        let softEdge = min(1.0, lead + 0.18)
        let sungColor = Color.white.opacity(0.95)
        let unsungColor = Color.white.opacity(0.50)

        return Text(line.text)
            .font(.system(size: 11.5, weight: .medium))
            .lineLimit(1)
            .foregroundStyle(
                LinearGradient(
                    stops: [
                        .init(color: sungColor, location: 0),
                        .init(color: sungColor, location: lead),
                        .init(color: tint.opacity(0.88), location: min(1, lead + 0.05)),
                        .init(color: unsungColor, location: softEdge),
                        .init(color: unsungColor, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
    }

    private func edgeMask(hasOverflow: Bool) -> some View {
        LinearGradient(
            stops: [
                .init(color: hasOverflow ? .clear : .black, location: 0),
                .init(color: .black, location: hasOverflow ? 0.08 : 0),
                .init(color: .black, location: hasOverflow ? 0.90 : 1),
                .init(color: hasOverflow ? .clear : .black, location: 1)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
    }
}

/// Minimalist 3-line Apple Music style lyrics view inside the expanded media card (278 × 148 pt).
@MainActor
struct IslandExpandedLyricsView: View {
    var tint: Color

    @ObservedObject private var lyrics = IslandLyricsEngine.shared
    @ObservedObject private var music = MusicManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if lyrics.isLoading {
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini).tint(.white.opacity(0.6))
                    Text(tr("正在匹配歌词…", "Loading lyrics…"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 0)
            } else if lyrics.lines.isEmpty {
                Spacer(minLength: 0)
                Text(tr("暂无同步歌词", "No synced lyrics"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.38))
                    .frame(maxWidth: .infinity, alignment: .center)
                Spacer(minLength: 0)
            } else {
                Spacer(minLength: 0)

                // Previous line (Apple Music Gaussian depth blur, clickable to seek)
                if let prev = lyrics.previousLine {
                    Button { music.seek(to: prev.time) } label: {
                        Text(prev.text)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.28))
                            .scaleEffect(0.93, anchor: .leading)
                            .blur(radius: 1.6)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .id("prev-\(prev.id)")
                    .transition(.islandLyricLine)
                }

                // Active current line (razor sharp, gentle album tint glow)
                if let active = lyrics.activeLine {
                    Text(active.text)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.98))
                        .shadow(color: tint.opacity(0.38), radius: 7, x: 0, y: 0)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id("cur-\(active.id)")
                        .transition(.islandLyricLine)
                } else {
                    // Instrumental interlude breathing dots
                    HStack(spacing: 5) {
                        ForEach(0..<3, id: \.self) { _ in
                            Circle()
                                .fill(tint.opacity(0.75))
                                .frame(width: 5, height: 5)
                        }
                    }
                    .islandBreathing()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                    .id("interlude")
                    .transition(.opacity)
                }

                // Next line (soft Gaussian depth blur, clickable to seek)
                if let next = lyrics.nextLine {
                    Button { music.seek(to: next.time) } label: {
                        Text(next.text)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.38))
                            .scaleEffect(0.95, anchor: .leading)
                            .blur(radius: 1.1)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .id("next-\(next.id)")
                    .transition(.islandLyricLine)
                }

                Spacer(minLength: 0)
            }
        }
        .animation(.spring(response: 0.54, dampingFraction: 0.86), value: lyrics.activeIndex)
    }
}
