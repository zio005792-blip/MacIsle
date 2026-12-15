//
//  IslandShotsPage.swift
//  MacIsle
//
//  Expanded card & settings section for the Screenshot Shelf (截图板).
//

import SwiftUI

@MainActor
struct IslandShotsPage: View {
    @ObservedObject private var shots = ScreenshotShelf.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            if shots.items.isEmpty {
                emptyState
            } else {
                grid
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 18)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(tr("截图板", "Screenshots"))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            if !shots.items.isEmpty {
                Text("\(shots.items.count)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.white.opacity(0.1)))
            }
            Spacer()
            if !shots.hasFolderAccess {
                Button {
                    shots.chooseFolder()
                } label: {
                    Label(tr("授权目录", "Authorize"), systemImage: "folder.badge.plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.orange)
                }
                .buttonStyle(.plain)
            }
            Button {
                IslandActions.screenshot()
            } label: {
                Label(tr("截图", "Capture"), systemImage: "camera.viewfinder")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .buttonStyle(.plain)
            if !shots.items.isEmpty {
                Button(tr("清空", "Clear")) { shots.clear() }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
            }
        }
    }

    private var grid: some View {
        let columns = [
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
            GridItem(.flexible(), spacing: 8),
        ]
        return ScrollView(.vertical, showsIndicators: false) {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(shots.items) { item in
                    ShotTile(item: item)
                        .transition(.opacity.combined(with: .scale(scale: 0.92)))
                }
            }
            .padding(.bottom, 4)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !shots.hasFolderAccess {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(Color.orange.opacity(0.9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("授权截图文件夹（默认桌面）", "Authorize your screenshot folder"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(tr("授权后，⌘⇧3 / ⌘⇧4 截完图会自动收进这里，随时拖进任意窗口。", "New ⌘⇧3 / ⌘⇧4 screenshots will appear here ready to drag anywhere."))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button(tr("授权", "Allow")) { shots.chooseFolder() }
                    .buttonStyle(IslandPillButtonStyle(tint: .white))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 10)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.white.opacity(0.05)))
        } else {
            VStack(spacing: 5) {
                Image(systemName: "camera.viewfinder")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white.opacity(0.35))
                Text(tr("截完图会自动收进这里，直接拖出到任意窗口", "New screenshots appear here — drag them into any window"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.45))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

@MainActor
private struct ShotTile: View {
    let item: ScreenshotItem

    @ObservedObject private var shots = ScreenshotShelf.shared
    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: item.thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(height: 82)
                .frame(maxWidth: .infinity)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(hovering ? 0.35 : 0.14), lineWidth: 0.75)
                )
                .overlay(alignment: .bottomLeading) {
                    if hovering {
                        Text(tr("拖动或点按复制", "Drag or click to copy"))
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.black.opacity(0.72)))
                            .padding(5)
                            .transition(.opacity)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onTapGesture { shots.copy(item) }
                .onDrag { item.dragProvider() } preview: { item.dragPreview }

            if hovering {
                Button {
                    shots.remove(item)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Circle().fill(Color.black.opacity(0.72)))
                }
                .buttonStyle(.plain)
                .padding(5)
                .transition(.opacity)
            }
        }
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        .contextMenu {
            Button(tr("复制", "Copy")) { shots.copy(item) }
            Button(tr("打开", "Open")) { shots.open(item) }
            Button(tr("在访达中显示", "Reveal in Finder")) { shots.reveal(item) }
            Divider()
            Button(tr("从截图板移除", "Remove from Shelf")) { shots.remove(item) }
            Button(tr("移到废纸篓", "Move to Trash"), role: .destructive) { shots.trash(item) }
        }
        .help(item.url.lastPathComponent)
    }
}

// MARK: - Settings section

struct IslandShotsSettingsSection: View {
    @ObservedObject private var shots = ScreenshotShelf.shared

    var body: some View {
        Section {
            Toggle(tr("启用截图板", "Enable Screenshot Shelf"), isOn: $shots.isEnabled)
            if shots.isEnabled {
                LabeledContent(tr("监控文件夹", "Watched folder")) {
                    HStack(spacing: 8) {
                        Text(shots.folder.lastPathComponent)
                            .foregroundStyle(.secondary)
                        Text(shots.hasFolderAccess ? tr("已授权", "Authorized") : tr("未授权", "Not authorized"))
                            .font(.caption)
                            .foregroundStyle(shots.hasFolderAccess ? .green : .orange)
                        Button(tr("选择…", "Choose…")) { shots.chooseFolder() }
                    }
                }
                Stepper(value: $shots.limit, in: 6...30, step: 3) {
                    LabeledContent(tr("最多保留", "Keep up to"), value: tr("\(shots.limit) 张", "\(shots.limit) shots"))
                }
            }
        } header: {
            Text(tr("截图板", "Screenshot Shelf"))
        } footer: {
            Text(tr("新截屏会自动收进灵动岛，可直接拖进任意窗口；仅保留原文件引用，不重复占用磁盘。", "New screenshots land on the island ready to drag into any window. Keeps file references only.")).font(.caption).foregroundStyle(.secondary)
        }
    }
}
