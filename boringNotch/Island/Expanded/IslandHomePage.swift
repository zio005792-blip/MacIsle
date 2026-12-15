//
//  IslandHomePage.swift
//  MacIsle
//
//  Shared button style and lightweight system actions (screenshot, dark mode).
//

import AppKit
import SwiftUI

struct IslandPillButtonStyle: ButtonStyle {
    var tint: Color = .white

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint == .white ? Color.white : Color.black)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(Capsule().fill(tint == .white ? Color.white.opacity(0.14) : tint))
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

@MainActor
enum IslandActions {
    /// Interactive screenshot saved to the screenshot folder, so it lands on the screenshot shelf.
    static func screenshot() {
        BoringViewCoordinator.shared.toggleExpandingView(status: false, type: .battery)
        NotificationCenter.default.post(name: .islandRequestClose, object: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            let url = ScreenshotShelf.shared.newCaptureURL()
            p.arguments = ["-i", url.path]
            p.terminationHandler = { _ in
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                DispatchQueue.main.async { ScreenshotShelf.shared.add(url, announce: true) }
            }
            try? p.run()
        }
    }

    static var isDarkMode: Bool {
        UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    }

    static func toggleDarkMode() {
        let source = "tell application \"System Events\" to tell appearance preferences to set dark mode to not dark mode"
        DispatchQueue.global(qos: .userInitiated).async {
            var error: NSDictionary?
            NSAppleScript(source: source)?.executeAndReturnError(&error)
        }
    }
}

extension Notification.Name {
    static let islandRequestClose = Notification.Name("island.requestClose")
}
