//
//  ScreenshotShelf.swift
//  MacIsle
//
//  截图板: every new screenshot lands on the island and stays there until you drag it
//  where it's needed — no more racing the floating thumbnail in the bottom-right corner.
//
//  • watches the macOS screenshot folder (default Desktop, via security-scoped bookmark)
//  • recognises screenshots by the kMDItemIsScreenCapture xattr screencapture writes
//  • keeps references to the original files (nothing is copied), last N items
//

import AppKit
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct ScreenshotItem: Identifiable, Equatable {
    let url: URL
    let date: Date
    let thumbnail: NSImage

    var id: String { url.path }
    static func == (a: ScreenshotItem, b: ScreenshotItem) -> Bool { a.url == b.url }

    func dragProvider() -> NSItemProvider {
        let provider = NSItemProvider(object: url as NSURL)
        provider.suggestedName = url.lastPathComponent
        return provider
    }

    var dragPreview: some View {
        Image(nsImage: thumbnail)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: 140)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

@MainActor
final class ScreenshotShelf: ObservableObject {
    static let shared = ScreenshotShelf()

    @Published private(set) var items: [ScreenshotItem] = []
    @Published private(set) var folder: URL
    @Published private(set) var hasFolderAccess: Bool = false

    @AppStorage("island.shots.enabled") var isEnabled: Bool = true {
        didSet { isEnabled ? start() : stop(); objectWillChange.send() }
    }
    @AppStorage("island.shots.limit") var limit: Int = 12 {
        didSet { trim(); objectWillChange.send() }
    }
    @AppStorage("island.shots.saved") private var savedRaw: String = ""

    private let bookmarkKey = "island.shots.folderBookmark"
    private var scopedFolder: URL?
    private var source: DispatchSourceFileSystemObject?
    private var fd: Int32 = -1
    private var scanTask: Task<Void, Never>?
    private var known: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []

    private static let domain = "com.apple.screencapture" as CFString

    private init() {
        folder = Self.systemScreenshotFolder()
        restoreBookmark()
        hasFolderAccess = folderReadable
        restore()
        if isEnabled && hasFolderAccess {
            start()
            importRecentIfEmpty()
        }
    }

    // MARK: Folder & sandbox access

    /// The real home folder (NSHomeDirectory() points into the sandbox container).
    static var realHome: URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func systemScreenshotFolder() -> URL {
        CFPreferencesAppSynchronize(domain)
        if let raw = CFPreferencesCopyAppValue("location" as CFString, domain) as? String, !raw.isEmpty {
            let path = raw.hasPrefix("~") ? realHome.path + raw.dropFirst() : raw
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return realHome.appendingPathComponent("Desktop", isDirectory: true)
    }

    var folderReadable: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) != nil
    }

    private func restoreBookmark() {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) else {
            return
        }
        if url.startAccessingSecurityScopedResource() {
            scopedFolder = url
            folder = url
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: bookmarkKey)
            }
        }
    }

    /// Ask the user once to grant read/write access to their screenshot folder (usually Desktop).
    func chooseFolder() {
        NotificationCenter.default.post(name: .islandRequestClose, object: nil)
        let panel = NSOpenPanel()
        panel.title = tr("选择截图保存文件夹", "Choose Screenshot Folder")
        panel.message = tr("授权后，系统截屏（⌘⇧3 / ⌘⇧4）会自动收进灵动岛截图板。", "MacIsle will watch this folder so new screenshots land on the island automatically.")
        panel.prompt = tr("授权此文件夹", "Authorize Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = folder

        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            Task { @MainActor in
                NSApp.setActivationPolicy(.accessory)
                guard let self, response == .OK, let url = panel.url else { return }
                self.scopedFolder?.stopAccessingSecurityScopedResource()
                _ = url.startAccessingSecurityScopedResource()
                self.scopedFolder = url
                self.folder = url
                if let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
                    UserDefaults.standard.set(data, forKey: self.bookmarkKey)
                }
                self.hasFolderAccess = self.folderReadable
                self.stop()
                if self.isEnabled && self.hasFolderAccess {
                    self.start()
                    self.importRecentIfEmpty()
                }
            }
        }
    }

    /// Where island-initiated captures go: the watched folder if accessible, otherwise tmp.
    func newCaptureURL() -> URL {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = tr("截屏 \(f.string(from: .now)).png", "Screenshot \(f.string(from: .now)).png")
        let dir = folderReadable ? folder : FileManager.default.temporaryDirectory
        return dir.appendingPathComponent(name)
    }

    // MARK: Watching

    private func start() {
        guard source == nil, folderReadable else { return }
        known = Set(currentPaths())
        fd = Darwin.open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .link], queue: .main)
        src.setEventHandler { [weak self] in
            Task { @MainActor in self?.scheduleScan() }
        }
        src.setCancelHandler { [fd] in close(fd) }
        src.resume()
        source = src
    }

    private func stop() {
        source?.cancel()
        source = nil
        fd = -1
        scanTask?.cancel()
    }

    private func scheduleScan() {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            // screencapture writes a hidden temp file, then renames it: give it a moment.
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.scan()
        }
    }

    private func currentPaths() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { !$0.hasPrefix(".") }.map { folder.appendingPathComponent($0).path }
    }

    private func scan() {
        let paths = currentPaths()
        let fresh = paths.filter { !known.contains($0) }
        known = Set(paths)
        let new = fresh.filter { Self.isScreenshot(path: $0) }
        guard !new.isEmpty else { return }
        for path in new { add(URL(fileURLWithPath: path), announce: true) }
    }

    /// Pre-populate with recent screenshots from the folder when the shelf is empty.
    private func importRecentIfEmpty() {
        guard items.isEmpty, folderReadable else { return }
        let paths = currentPaths().filter { Self.isScreenshot(path: $0) }
        let cap = min(max(3, limit), 6)
        Task.detached(priority: .utility) {
            let ranked = paths.compactMap { path -> (URL, Date)? in
                let url = URL(fileURLWithPath: path)
                let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return (url, date)
            }
            .sorted { $0.1 > $1.1 }
            .prefix(cap)

            let loaded = ranked.compactMap { url, date -> ScreenshotItem? in
                guard let thumb = ScreenshotShelf.makeThumbnail(url) else { return nil }
                return ScreenshotItem(url: url, date: date, thumbnail: thumb)
            }
            await MainActor.run {
                let shelf = ScreenshotShelf.shared
                guard shelf.items.isEmpty, !loaded.isEmpty else { return }
                shelf.items = loaded
                shelf.persist()
            }
        }
    }

    static func isScreenshot(path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        guard ["png", "jpg", "jpeg", "heic", "tiff", "pdf", "gif"].contains(ext) else { return false }
        let size = getxattr(path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0)
        if size > 0 { return true }
        let name = (path as NSString).lastPathComponent
        return ["截屏", "屏幕快照", "Screenshot", "Screen Shot", "スクリーンショット"].contains { name.hasPrefix($0) }
    }

    /// Adds a file to the shelf (newest first). Also used for captures started from the island.
    func add(_ url: URL, announce: Bool) {
        guard !items.contains(where: { $0.url == url }) else { return }
        Task.detached(priority: .userInitiated) {
            guard let thumb = Self.makeThumbnail(url) else { return }
            await MainActor.run {
                let shelf = ScreenshotShelf.shared
                guard !shelf.items.contains(where: { $0.url == url }) else { return }
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    shelf.items.insert(ScreenshotItem(url: url, date: .now, thumbnail: thumb), at: 0)
                }
                shelf.trim()
                shelf.persist()
                if announce { IslandUIState.shared.flash(.screenshot, duration: 5) }
            }
        }
    }

    nonisolated static func makeThumbnail(_ url: URL) -> NSImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 480,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    // MARK: Actions

    func copy(_ item: ScreenshotItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let image = NSImage(contentsOf: item.url) {
            pb.writeObjects([item.url as NSURL, image])
        } else {
            pb.writeObjects([item.url as NSURL])
        }
        IslandUIState.shared.flash(.copied(tr("截图", "Screenshot")), duration: 1.6)
    }

    func reveal(_ item: ScreenshotItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func open(_ item: ScreenshotItem) {
        NSWorkspace.shared.open(item.url)
    }

    func remove(_ item: ScreenshotItem) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { items.removeAll { $0 == item } }
        persist()
    }

    func trash(_ item: ScreenshotItem) {
        NSWorkspace.shared.recycle([item.url]) { _, _ in }
        remove(item)
    }

    func clear() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { items.removeAll() }
        persist()
    }

    // MARK: Persistence (paths only)

    private func trim() {
        let n = max(3, limit)
        if items.count > n { items.removeLast(items.count - n) }
    }

    private func persist() {
        savedRaw = items.map(\.url.path).joined(separator: "\n")
    }

    private func restore() {
        let paths = savedRaw.split(separator: "\n").map(String.init).filter { FileManager.default.fileExists(atPath: $0) }
        let urls = paths.prefix(max(3, limit)).map { URL(fileURLWithPath: $0) }
        Task.detached(priority: .utility) {
            let loaded = urls.compactMap { url -> ScreenshotItem? in
                guard let thumb = ScreenshotShelf.makeThumbnail(url) else { return nil }
                let date = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
                return ScreenshotItem(url: url, date: date, thumbnail: thumb)
            }
            await MainActor.run {
                let shelf = ScreenshotShelf.shared
                let existing = Set(shelf.items.map(\.url))
                shelf.items += loaded.filter { !existing.contains($0.url) }
            }
        }
    }
}
