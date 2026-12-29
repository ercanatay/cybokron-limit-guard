import LimitGuardCore
import SwiftUI

/// "ChatGPT desktop" under "Codex sessions": the guarded, waiting and latest chats of the ChatGPT app,
/// each with a checkbox, and the way to all of them.
struct DesktopChatsSection: View {
    @ObservedObject var engine: Engine
    @ObservedObject var model: PopoverModel
    let palette: PanelPalette
    let closePopover: () -> Void

    var body: some View {
        let rows = DesktopChatsPresentation.popoverRows(threads: engine.desktopThreads)
        PanelCard(palette: palette) {
            if rows.isEmpty {
                Text(L10n.Popover.Desktop.empty)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: PanelMetrics.m) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index > 0 { Divider().overlay(palette.hairline) }
                        DesktopChatRowView(row: row, engine: engine, model: model, palette: palette)
                    }
                    Text(model.desktopMode == .automatic ? L10n.Popover.Desktop.guardHelp : L10n.Popover.Desktop.notifyOnly)
                        .font(.caption2)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(L10n.Popover.Desktop.showAll) {
                        closePopover()
                        model.actions.showDesktopChats()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }
}

/// One chat, in the popover and in the All Chats window.
struct DesktopChatRowView: View {
    let row: DesktopChatRow
    @ObservedObject var engine: Engine
    @ObservedObject var model: PopoverModel
    let palette: PanelPalette

    var body: some View {
        VStack(alignment: .leading, spacing: PanelMetrics.xs) {
            HStack(alignment: .top, spacing: PanelMetrics.s) {
                Toggle(isOn: Binding(get: { row.isGuarded }, set: { engine.setDesktopGuarded(row.threadId, $0) })) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(row.name)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(palette.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        HStack(spacing: 0) {
                            Text(folder)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(" · \(activity)")
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.secondaryText)
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel(DesktopChatsPresentation.accessibilityLabel(
                    name: row.name, details: [folder, activity, noteText ?? pill?.text ?? ""]))
                .help(row.name)
                Spacer(minLength: PanelMetrics.xs)
                // The checkbox's label says what the pill and the note say.
                if let pill { Pill(text: pill.text, tint: pill.tint).accessibilityHidden(true) }
            }
            if let noteText {
                Text(noteText)
                    .font(.caption)
                    .foregroundStyle(palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 22)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if let open = model.actions.openDesktopChat {
                Button(L10n.Popover.Desktop.open) { open(row.threadId) }
            }
        }
    }

    private var folder: String { row.folder ?? L10n.Popover.Desktop.noProject }
    private var activity: String { PopoverFormat.relative(row.lastActivityAt, now: Date()) }

    private var pill: (text: String, tint: Color)? {
        switch row.state {
        case .idle: row.isGuarded ? (L10n.Popover.Sessions.pillGuarded, .green) : nil
        case .waitingGuarded: (L10n.Popover.Sessions.pillGuarded, .green)
        case .waitingNotGuarded: (L10n.Popover.Sessions.pillWaiting, .orange)
        case .manualOnly: nil
        }
    }

    private var noteText: String? {
        let note = DesktopChatsPresentation.note(
            state: row.state, mode: model.desktopMode, limitIsBack: engine.snapshot?.ordinaryUsageAllowed == true,
            appIsRunning: engine.desktopAppIsRunning, paused: engine.isPaused, autoContinue: model.autoContinue)
        return switch note {
        case .none: nil
        case .continuesAutomatically: L10n.Popover.Sessions.waitingGuarded
        case .pausedResumeContinues: L10n.Popover.Sessions.pausedResume
        case .autoContinueOff: L10n.Popover.Sessions.autoContinueOff
        case .appClosed: L10n.Popover.Desktop.appClosed
        case .notifyOnly: L10n.Popover.Desktop.notifyOnly
        case .manualOnly: L10n.Popover.Desktop.manualOnly
        case .waitingNotGuarded: L10n.Popover.Sessions.waitingNotGuarded
        }
    }
}
