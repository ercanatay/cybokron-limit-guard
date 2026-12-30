import AppKit
import LimitGuardCore
import SwiftUI

/// Every ChatGPT desktop chat the Engine lists (the last 8 days and older guarded ones), with a search
/// field. Follows the popover's model, so both show the same ticks.
@MainActor
final class DesktopChatsWindowController: NSWindowController {
    init(model: PopoverModel) {
        let hostingController = NSHostingController(rootView: DesktopChatsWindowView(model: model))
        let window = NSWindow(contentViewController: hostingController)
        window.title = L10n.Popover.Sessions.desktopSection
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 460, height: 520))
        window.contentMinSize = NSSize(width: 360, height: 300)
        super.init(window: window)
        shouldCascadeWindows = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show() {
        if let window, !window.isVisible { window.center() }
        bringToFront()
    }
}

private struct DesktopChatsWindowView: View {
    @ObservedObject var model: PopoverModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = PanelPalette.forScheme(scheme)
        Group {
            if let engine = model.engine {
                DesktopChatsList(engine: engine, model: model, palette: palette)
            } else {
                Text(L10n.EngineStatus.starting).foregroundStyle(palette.secondaryText)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.solidBackground)
    }
}

private struct DesktopChatsList: View {
    @ObservedObject var engine: Engine
    @ObservedObject var model: PopoverModel
    let palette: PanelPalette
    @State private var query = ""
    @FocusState private var searchIsFocused: Bool

    var body: some View {
        let all = DesktopChatsPresentation.rows(threads: engine.desktopThreads)
        let rows = DesktopChatsPresentation.search(all, query: query)
        VStack(spacing: 0) {
            HStack(spacing: PanelMetrics.s) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(palette.secondaryText)
                    .accessibilityHidden(true)
                TextField(L10n.Popover.Desktop.search, text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchIsFocused)
            }
            .padding(PanelMetrics.m)
            Divider()
            if all.isEmpty {
                message { Text(L10n.Popover.Desktop.empty).foregroundStyle(palette.secondaryText) }
            } else if rows.isEmpty {
                // The system's own "no results" text, in the app's language.
                message { ContentUnavailableView.search(text: query) }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: PanelMetrics.m) {
                        ForEach(rows) { row in
                            DesktopChatRowView(row: row, engine: engine, model: model, palette: palette)
                            Divider().overlay(palette.hairline)
                        }
                    }
                    .padding(PanelMetrics.l)
                }
            }
        }
        .onAppear { searchIsFocused = true }
    }

    private func message(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .multilineTextAlignment(.center)
            .padding(PanelMetrics.l)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
