//
//  IslandWorkflowPages.swift
//  MacIsle
//
//  AI agent tasks card.
//

import SwiftUI
import UniformTypeIdentifiers

// MARK: - AI tasks

@MainActor
struct IslandAgentsPage: View {
    @ObservedObject private var agents = AgentCenter.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(tr("AI 任务", "AI Tasks"))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
                Spacer()
                if agents.sessions.contains(where: { !$0.isActive }) {
                    Button(tr("清除已完成", "Clear Finished")) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { agents.clearFinished() }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.45))
                }
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 4) {
                    ForEach(agents.sessions) { session in
                        row(session)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .animation(.spring(response: 0.35, dampingFraction: 0.85), value: agents.sessions)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 18)
    }

    private func row(_ s: AgentSession) -> some View {
        Button {
            agents.reveal(s)
            NotificationCenter.default.post(name: .islandRequestClose, object: nil)
        } label: {
            HStack(spacing: 9) {
                AgentGlyph(session: s, size: 24)
                VStack(alignment: .leading, spacing: 0) {
                    Text(s.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(s.detail.isEmpty ? s.tool.name : "\(s.tool.name) · \(s.detail)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.45))
                }
                .lineLimit(1)
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 0) {
                    Text(s.stateText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(stateColor(s))
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(s.elapsed(at: ctx.date).islandClock)
                            .font(.system(size: 10.5, weight: .medium, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white.opacity(0.4))
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 34)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.06)))
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(IslandPressStyle())
        .contextMenu {
            Button(tr("移除", "Remove")) { agents.dismiss(s) }
        }
    }

    private func stateColor(_ s: AgentSession) -> Color {
        switch s.state {
        case .working: return s.tool.tint
        case .attention: return .orange
        case .done: return .green
        case .failed: return .red
        }
    }
}
