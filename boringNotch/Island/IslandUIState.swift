//
//  IslandUIState.swift
//  MacIsle
//
//  UI-only state shared by all island windows: selected page, transient alerts.
//

import Combine
import Defaults
import SwiftUI

enum IslandTab: String, CaseIterable, Identifiable {
    case media, agents, shots, system, clipboard, shelf

    var id: String { rawValue }

    /// Cards in swipe order. Music / AI cards only exist while they have something to show.
    @MainActor
    static func available(musicActive: Bool) -> [IslandTab] {
        let settings = IslandSettings.shared
        let hidden = settings.hiddenTabs
        let list = settings.order.filter { tab in
            guard !hidden.contains(tab) else { return false }
            switch tab {
            case .media: return musicActive
            case .agents: return !AgentCenter.shared.sessions.isEmpty
            case .shots: return ScreenshotShelf.shared.isEnabled
            case .shelf: return Defaults[.boringShelf]
            default: return true
            }
        }
        return list.isEmpty ? [.shots] : list
    }

    var symbol: String {
        switch self {
        case .agents: return "sparkle"
        case .shots: return "camera.viewfinder"
        case .media: return "music.note"
        case .system: return "gauge.with.dots.needle.67percent"
        case .clipboard: return "doc.on.clipboard.fill"
        case .shelf: return "tray.full.fill"
        }
    }

    var title: String {
        switch self {
        case .agents: return tr("AI 任务", "AI Tasks")
        case .shots: return tr("截图板", "Screenshots")
        case .media: return tr("音乐", "Music")
        case .system: return tr("系统", "System")
        case .clipboard: return tr("剪贴板", "Clipboard")
        case .shelf: return tr("文件", "Files")
        }
    }
}

@MainActor
final class IslandUIState: ObservableObject {
    static let shared = IslandUIState()

    @Published var tab: IslandTab = .shots
    @Published private(set) var alert: IslandAlert?
    @Published private(set) var copiedPreview: String = ""
    /// "猜你想用" reason chip shown briefly when the island opens on a predicted card.
    @Published private(set) var hint: String?
    private var hintTask: Task<Void, Never>?

    func showHint(_ text: String?) {
        hintTask?.cancel()
        hint = text
        guard text != nil else { return }
        hintTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.8))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) { self?.hint = nil }
        }
    }

    @AppStorage("island.idleStyle") var showIdlePill: Bool = true
    /// Draws a virtual camera lens like the MacBook Pro's hole-punch.
    @AppStorage("island.showCamera") var showCamera: Bool = true
    /// The island was opened from the keyboard and owns key focus (arrows / numbers / Esc).
    @Published var keyboardFocus = false

    private var alertTask: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []

    private init() {
        let music = MusicManager.shared
        // Track-change banner: only when the title really changes during playback.
        music.$songTitle
            .removeDuplicates()
            .dropFirst()
            .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
            .sink { [weak self] title in
                Task { @MainActor in
                    guard let self, !title.isEmpty, music.isPlaying else { return }
                    self.flash(.track, duration: 3)
                }
            }
            .store(in: &cancellables)
    }

    /// Shows a transient alert, replacing any current one.
    func flash(_ alert: IslandAlert, duration: TimeInterval) {
        alertTask?.cancel()
        if case .copied(let text) = alert { copiedPreview = text }
        self.alert = alert
        alertTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.alert = nil
        }
    }

    func dismissAlert() {
        alertTask?.cancel()
        alert = nil
    }

}
