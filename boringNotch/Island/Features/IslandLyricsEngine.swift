//
//  IslandLyricsEngine.swift
//  MacIsle
//
//  Minimalist synced lyrics engine for the Dynamic Island:
//  - Local disk cache (Caches/MacIsle/lyrics) for instant repeat loads
//  - LRCLIB exact match (/api/get with duration) -> LRCLIB duration-ranked search
//  - NetEase Cloud Music fallback for CJK/Mandarin tracks
//  - Low-overhead index tracking (publishes only when the active lyric line changes)
//

import Combine
import CryptoKit
import Foundation

struct LyricLine: Equatable, Identifiable {
    let id: Int
    let time: TimeInterval
    let text: String
}

enum IslandLyricsMode: String, CaseIterable, Identifiable {
    case both = "both"
    case expandedOnly = "expanded"
    case off = "off"

    var id: String { rawValue }
    var label: String {
        switch self {
        case .both: return tr("收起与展开", "Compact & Expanded")
        case .expandedOnly: return tr("仅展开卡片", "Expanded Only")
        case .off: return tr("关闭", "Off")
        }
    }
}

@MainActor
final class IslandLyricsEngine: ObservableObject {
    static let shared = IslandLyricsEngine()

    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var activeIndex: Int? = nil
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var trackKey: String = ""

    private var cancellables: Set<AnyCancellable> = []
    private var fetchTask: Task<Void, Never>?
    private var syncTimer: Timer?
    private var currentTitle: String = ""
    private var currentArtist: String = ""
    private var currentDuration: TimeInterval = 0

    /// Seconds before a long instrumental gap where compact lyrics gracefully fade back to the waveform.
    private let maxLineHoldDuringGap: TimeInterval = 9.0

    private init() {
        let music = MusicManager.shared
        Publishers.CombineLatest3(music.$songTitle, music.$artistName, music.$songDuration)
            .debounce(for: .milliseconds(160), scheduler: RunLoop.main)
            .sink { [weak self] title, artist, duration in
                self?.handleTrackChange(title: title, artist: artist, duration: duration)
            }
            .store(in: &cancellables)

        music.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                self?.updateTimer(playing: playing)
            }
            .store(in: &cancellables)

        handleTrackChange(title: music.songTitle, artist: music.artistName, duration: music.songDuration)
        updateTimer(playing: music.isPlaying)
    }

    var activeLine: LyricLine? {
        guard let i = activeIndex, lines.indices.contains(i) else { return nil }
        return lines[i]
    }

    var previousLine: LyricLine? {
        guard let i = activeIndex, i > 0, lines.indices.contains(i - 1) else { return nil }
        return lines[i - 1]
    }

    var nextLine: LyricLine? {
        guard let i = activeIndex, lines.indices.contains(i + 1) else { return nil }
        return lines[i + 1]
    }

    /// True when the compact island should display the active lyric line (not paused, not instrumental gap).
    var hasCompactLine: Bool {
        guard IslandSettings.shared.lyricsMode == .both else { return false }
        guard MusicManager.shared.isPlaying, let line = activeLine else { return false }
        return !line.text.isEmpty
    }

    /// Start and end timestamps of the current active line (for subtle progress sheen).
    var activeLineRange: (start: TimeInterval, end: TimeInterval)? {
        guard let i = activeIndex, lines.indices.contains(i) else { return nil }
        let start = lines[i].time
        let nextTime = lines.indices.contains(i + 1) ? (lines[i + 1].time - 0.12) : max(start + 4.0, currentDuration)
        let end = min(nextTime, start + 6.5)
        return (start, max(start + 0.45, end))
    }

    // MARK: - Playback sync

    private func updateTimer(playing: Bool) {
        syncTimer?.invalidate()
        syncTimer = nil
        guard playing, IslandSettings.shared.lyricsMode != .off else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshActiveLine()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        syncTimer = timer
        refreshActiveLine()
    }

    func refreshActiveLine() {
        guard IslandSettings.shared.lyricsMode != .off, !lines.isEmpty else {
            if activeIndex != nil { activeIndex = nil }
            return
        }
        let elapsed = MusicManager.shared.estimatedPlaybackPosition() + 0.06
        var found: Int? = nil
        // Binary search for last line with time <= elapsed
        var lo = 0, hi = lines.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= elapsed {
                found = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        // Gracefully hide during long instrumental interludes
        if let idx = found {
            let start = lines[idx].time
            let nextStart = lines.indices.contains(idx + 1) ? lines[idx + 1].time : (currentDuration > 0 ? currentDuration : start + 8)
            let gap = nextStart - start
            if gap > maxLineHoldDuringGap + 3.0 && (elapsed - start) > maxLineHoldDuringGap {
                found = nil
            }
        }
        if activeIndex != found {
            activeIndex = found
        }
    }

    // MARK: - Track lookup & caching

    private func handleTrackChange(title: String, artist: String, duration: TimeInterval) {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "v2|\(cleanTitle.lowercased())|\(cleanArtist.lowercased())|\(Int(duration.rounded()))"
        guard key != trackKey else { return }

        fetchTask?.cancel()
        trackKey = key
        currentTitle = cleanTitle
        currentArtist = cleanArtist
        currentDuration = duration
        lines = []
        activeIndex = nil

        guard IslandSettings.shared.lyricsMode != .off, !cleanTitle.isEmpty, cleanTitle != "I'm Handsome" else {
            isLoading = false
            return
        }

        isLoading = true
        fetchTask = Task { [weak self] in
            let fetched = await Self.resolveLyrics(title: cleanTitle, artist: cleanArtist, duration: duration, cacheKey: key)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.trackKey == key else { return }
                self.lines = fetched
                self.isLoading = false
                self.refreshActiveLine()
            }
        }
    }

    func reloadIfNeeded() {
        let m = MusicManager.shared
        if IslandSettings.shared.lyricsMode == .off {
            fetchTask?.cancel()
            updateTimer(playing: false)
            lines = []
            activeIndex = nil
            isLoading = false
        } else if lines.isEmpty && !m.songTitle.isEmpty {
            trackKey = ""
            handleTrackChange(title: m.songTitle, artist: m.artistName, duration: m.songDuration)
            updateTimer(playing: m.isPlaying)
        }
    }

    // MARK: - Multi-source fetcher (nonisolated)

    nonisolated private static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("MacIsle/lyrics", isDirectory: true)
    }

    nonisolated private static func cacheURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("\(digest).lrc")
    }

    nonisolated private static func resolveLyrics(title: String, artist: String, duration: TimeInterval, cacheKey: String) async -> [LyricLine] {
        // 1. Local disk cache
        let url = cacheURL(for: cacheKey)
        if let cached = try? String(contentsOf: url, encoding: .utf8), !cached.isEmpty {
            let parsed = parseLRC(cached)
            if !parsed.isEmpty { return parsed }
        }

        // 2. LRCLIB exact match (/api/get)
        if let lrc = await fetchLRCLIBExact(title: title, artist: artist, duration: duration) {
            let parsed = parseLRC(lrc)
            if !parsed.isEmpty {
                saveCache(lrc, to: url)
                return parsed
            }
        }

        // 3. LRCLIB search ranked by duration match
        if let lrc = await fetchLRCLIBSearch(title: title, artist: artist, duration: duration) {
            let parsed = parseLRC(lrc)
            if !parsed.isEmpty {
                saveCache(lrc, to: url)
                return parsed
            }
        }

        // 4. NetEase Cloud Music fallback (excellent for Chinese / Mandarin / Cantonese tracks)
        if let lrc = await fetchNetEaseLyrics(title: title, artist: artist, duration: duration) {
            let parsed = parseLRC(lrc)
            if !parsed.isEmpty {
                saveCache(lrc, to: url)
                return parsed
            }
        }

        return []
    }

    nonisolated private static func saveCache(_ lrc: String, to url: URL) {
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? lrc.write(to: url, atomically: true, encoding: .utf8)
    }

    nonisolated private static func makeRequest(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 6.0)
        req.setValue("MacIsle/1.3 (https://github.com/zio005792-blip/MacIsle)", forHTTPHeaderField: "User-Agent")
        return req
    }

    nonisolated private static func cleanQuery(_ s: String) -> String {
        // Strip common suffixes like "(feat. ...)", "[Remastered]", " - Live" for better matching
        var out = s
        if let range = out.range(of: #"\s*[\(\[（【](feat\.|ft\.|remaster|deluxe|version|explicit).*?[\)\]）】]"#, options: [.regularExpression, .caseInsensitive]) {
            out.removeSubrange(range)
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func fetchLRCLIBExact(title: String, artist: String, duration: TimeInterval) async -> String? {
        guard !artist.isEmpty, duration > 10 else { return nil }
        var comps = URLComponents(string: "https://lrclib.net/api/get")
        comps?.queryItems = [
            URLQueryItem(name: "track_name", value: cleanQuery(title)),
            URLQueryItem(name: "artist_name", value: cleanQuery(artist)),
            URLQueryItem(name: "duration", value: String(Int(duration.rounded())))
        ]
        guard let url = comps?.url else { return nil }
        do {
            let (data, resp) = try await URLSession.shared.data(for: makeRequest(url))
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let synced = obj["syncedLyrics"] as? String, !synced.isEmpty else { return nil }
            return synced
        } catch {
            return nil
        }
    }

    nonisolated private static func fetchLRCLIBSearch(title: String, artist: String, duration: TimeInterval) async -> String? {
        var comps = URLComponents(string: "https://lrclib.net/api/search")
        var items = [URLQueryItem(name: "track_name", value: cleanQuery(title))]
        if !artist.isEmpty { items.append(URLQueryItem(name: "artist_name", value: cleanQuery(artist))) }
        comps?.queryItems = items
        guard let url = comps?.url else { return nil }
        do {
            let (data, resp) = try await URLSession.shared.data(for: makeRequest(url))
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
            let syncedCandidates = list.compactMap { item -> (String, Double)? in
                guard let synced = item["syncedLyrics"] as? String, !synced.isEmpty else { return nil }
                let dur = (item["duration"] as? Double) ?? Double((item["duration"] as? Int) ?? 0)
                let diff = duration > 10 && dur > 0 ? abs(dur - duration) : 0
                return (synced, diff)
            }
            guard let best = syncedCandidates.min(by: { $0.1 < $1.1 }) else { return nil }
            // Reject wildly wrong versions (e.g. > 18s duration mismatch)
            if duration > 10 && best.1 > 18 { return nil }
            return best.0
        } catch {
            return nil
        }
    }

    nonisolated private static func fetchNetEaseLyrics(title: String, artist: String, duration: TimeInterval) async -> String? {
        let query = [cleanQuery(title), cleanQuery(artist)].filter { !$0.isEmpty }.joined(separator: " ")
        var searchComps = URLComponents(string: "https://music.163.com/api/search/get/web")
        searchComps?.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "6")
        ]
        guard let searchURL = searchComps?.url else { return nil }
        var searchReq = URLRequest(url: searchURL, timeoutInterval: 6.0)
        searchReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        searchReq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")

        do {
            let (data, resp) = try await URLSession.shared.data(for: searchReq)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let result = root["result"] as? [String: Any],
                  let songs = result["songs"] as? [[String: Any]], !songs.isEmpty else { return nil }

            // Pick song closest in duration
            let ranked = songs.compactMap { s -> (Int, Double)? in
                guard let id = s["id"] as? Int else { return nil }
                let durSec = Double((s["duration"] as? Int) ?? 0) / 1000.0
                let diff = duration > 10 && durSec > 0 ? abs(durSec - duration) : 0
                return (id, diff)
            }
            guard let best = ranked.min(by: { $0.1 < $1.1 }) else { return nil }
            if duration > 10 && best.1 > 18 { return nil }

            guard let lrcURL = URL(string: "https://music.163.com/api/song/lyric?id=\(best.0)&lv=1") else { return nil }
            var lrcReq = URLRequest(url: lrcURL, timeoutInterval: 6.0)
            lrcReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
            lrcReq.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            let (lrcData, lrcResp) = try await URLSession.shared.data(for: lrcReq)
            guard (lrcResp as? HTTPURLResponse)?.statusCode == 200,
                  let lrcRoot = try JSONSerialization.jsonObject(with: lrcData) as? [String: Any],
                  let lrcObj = lrcRoot["lrc"] as? [String: Any],
                  let lyric = lrcObj["lyric"] as? String, !lyric.isEmpty else { return nil }
            return lyric
        } catch {
            return nil
        }
    }

    // MARK: - LRC Parser

    nonisolated static func parseLRC(_ raw: String) -> [LyricLine] {
        let pattern = #"\[(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let creditPrefixes = ["作词", "作曲", "编曲", "制作人", "混音", "母带", "监制", "录音", "和声", "词：", "曲：", "词:", "曲:"]

        var entries: [(TimeInterval, String)] = []
        for rawLine in raw.components(separatedBy: .newlines) {
            let ns = rawLine as NSString
            let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let lastEnd = matches.last!.range.location + matches.last!.range.length
            let rawText = ns.substring(from: lastEnd).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else { continue }
            // Convert Traditional Chinese lyrics to Simplified Chinese natively via ICU transform
            let text = rawText.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? rawText
            if creditPrefixes.contains(where: { text.hasPrefix($0) }) { continue }

            for m in matches {
                let minStr = ns.substring(with: m.range(at: 1))
                let secStr = ns.substring(with: m.range(at: 2))
                var frac: Double = 0
                if m.range(at: 3).location != NSNotFound {
                    let fStr = ns.substring(with: m.range(at: 3))
                    if let fVal = Double(fStr) {
                        frac = fStr.count == 3 ? fVal / 1000.0 : (fStr.count == 2 ? fVal / 100.0 : fVal / 10.0)
                    }
                }
                if let mm = Double(minStr), let ss = Double(secStr) {
                    entries.append((mm * 60.0 + ss + frac, text))
                }
            }
        }
        entries.sort { $0.0 < $1.0 }
        return entries.enumerated().map { LyricLine(id: $0.offset, time: $0.element.0, text: $0.element.1) }
    }
}
