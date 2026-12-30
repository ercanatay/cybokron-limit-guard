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
                    Text(DesktopChatsPresentation.sends(mode: model.desktopMode, isSupported: engine.desktopQueueSupport)
                        ? L10n.Popover.Desktop.guardHelp : L10n.Popover.Desktop.notifyOnly)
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
            if noteText != nil || action != nil {
                HStack(spacing: PanelMetrics.s) {
                    if let noteText {
                        Text(noteText)
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: PanelMetrics.xs)
                    if let action { button(action) }
                }
                .padding(.leading, 22)
            }
        }
        .contentShape(Rectangle())
        .contextMenu {
            if let open = model.actions.openDesktopChat {
                Button(L10n.Popover.Desktop.open) { open(row.threadId) }
            }
        }
    }

    @ViewBuilder private func button(_ action: DesktopChatsPresentation.Action) -> some View {
        if model.continuing.contains(row.threadId) {
            ProgressView().controlSize(.small)
        } else {
            let title = switch action {
            case .continueNow: L10n.Popover.Sessions.continueNow
            case .sendAgain: L10n.Popover.Sessions.sendAgain
            case .cancel: L10n.Common.cancel
            }
            let enabled = action == .cancel || (limitIsBack && !isReadOnly)
            Button(title) {
                if action == .cancel {
                    engine.cancelContinue(threadId: row.threadId)
                } else {
                    model.continueNow(threadId: row.threadId)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .lineLimit(1)
            .fixedSize()
            .disabled(!enabled)
            .help(enabled ? "" : L10n.Popover.Sessions.continueNeedsLimit)
            .accessibilityLabel("\(title): \(row.name)")
        }
    }

    private var limitIsBack: Bool { engine.snapshot?.ordinaryUsageAllowed == true }

    private var isReadOnly: Bool {
        if case .readOnly = engine.health { return true }
        return false
    }

    private var action: DesktopChatsPresentation.Action? {
        DesktopChatsPresentation.action(
            state: row.state, mode: model.desktopMode, isSupported: engine.desktopQueueSupport, limitIsBack: limitIsBack)
    }

    private var folder: String { row.folder ?? L10n.Popover.Desktop.noProject }
    private var activity: String { PopoverFormat.relative(row.lastActivityAt, now: Date()) }

    private var pill: (text: String, tint: Color)? {
        switch row.state {
        case .idle: row.isGuarded ? (L10n.Popover.Sessions.pillGuarded, .green) : nil
        case .waitingGuarded: (L10n.Popover.Sessions.pillGuarded, .green)
        case .waitingNotGuarded, .settled, .waitingForFolder: (L10n.Popover.Sessions.pillWaiting, .orange)
        case .queued, .confirming: (L10n.Popover.Sessions.pillSending, .gray)
        case .unconfirmed: (L10n.Popover.Sessions.pillNotSent, .orange)
        case .manualOnly: nil
        }
    }

    private var noteText: String? {
        let note = DesktopChatsPresentation.note(
            state: row.state, mode: model.desktopMode, isSupported: engine.desktopQueueSupport, limitIsBack: limitIsBack,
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
        case .queued: L10n.Popover.Desktop.queued
        case .waitingForFolder: L10n.Popover.Desktop.waitingForFolder
        case .confirming: L10n.Popover.Sessions.confirming
        case .unconfirmed: L10n.Popover.Sessions.unconfirmed
        case .settled: L10n.Popover.Sessions.settled
        }
    }
}
