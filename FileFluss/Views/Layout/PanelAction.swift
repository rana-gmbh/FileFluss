import SwiftUI
import FileFlussCore

/// The actions the Bridge and Command layouts offer as buttons. Each is the
/// menu command of the same name: same shortcut, same rule for when it is
/// available, same code behind it.
enum PanelAction: CaseIterable, Identifiable {
    case rename, copy, move, newFolder, trash, sync, compare, swap

    var id: Self { self }

    var command: KeyboardCommand {
        switch self {
        case .rename: return .rename
        case .copy: return .copyToOtherPanel
        case .move: return .moveToOtherPanel
        case .newFolder: return .newFolder
        case .trash: return .deleteToTrash
        case .sync: return .syncPanels
        case .compare: return .compareFolders
        case .swap: return .swapPanels
        }
    }

    /// English key of the short name on the button.
    var title: String {
        switch self {
        case .rename: return "Rename"
        case .copy: return "Copy"
        case .move: return "Move"
        case .newFolder: return "New Folder"
        case .trash: return "Trash"
        case .sync: return "Sync"
        case .compare: return "Compare"
        case .swap: return "Swap"
        }
    }

    var systemImage: String {
        switch self {
        case .rename: return "pencil"
        case .copy: return "rectangle.portrait.and.arrow.right"
        case .move: return "arrow.right"
        case .newFolder: return "folder.badge.plus"
        case .trash: return "trash"
        case .sync: return "arrow.triangle.2.circlepath"
        case .compare: return "arrow.left.arrow.right.square"
        case .swap: return "arrow.left.arrow.right"
        }
    }

    /// Whether the picture points at the other panel, and so has to turn
    /// round when the right panel is the active one.
    var pointsAtOtherPanel: Bool { self == .copy || self == .move }

    /// English key of the tooltip.
    var help: String {
        switch self {
        case .rename: return "Rename"
        case .copy: return "Copy to Other Panel"
        case .move: return "Move to Other Panel"
        case .newFolder: return "New Folder"
        case .trash: return "Move to Trash"
        case .sync: return "Sync left and right panels"
        case .compare: return "Compare the two folders side by side"
        case .swap: return "Swap Panels"
        }
    }

    @MainActor
    func isEnabled(in appState: AppState) -> Bool {
        switch self {
        case .rename: return appState.hasSingleSelection && !appState.activePanelIsReadOnly
        case .copy, .move: return appState.hasSelection && !appState.singlePaneMode
        case .trash: return appState.hasSelection
        case .newFolder: return appState.canCreateFolderInActivePanel
        case .sync: return !appState.hasOfflineSelection && !appState.singlePaneMode
        case .compare, .swap: return !appState.singlePaneMode
        }
    }

    @MainActor
    func perform(in appState: AppState) {
        if self == .sync {
            appState.showSyncSheet = true
        } else {
            NotificationCenter.default.post(name: command.notification, object: nil)
        }
    }

    /// The tooltip, with the shortcut where one is set.
    @MainActor
    func helpText(in appState: AppState) -> String {
        if self == .sync, appState.hasOfflineSelection {
            return L10n.text("It's not possible to sync with an offline folder.")
        }
        guard let binding = KeyboardShortcutManager.shared.binding(for: command) else { return L10n.text(help) }
        return "\(L10n.text(help)) (\(binding.displayString))"
    }
}

// MARK: - Bridge

/// The column between the panels in the Bridge layout.
struct BridgeColumn: View {
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 6) {
            button(.copy)
            button(.move)
            Spacer().frame(height: 16)
            button(.sync)
            button(.compare)
            button(.swap)
            Spacer(minLength: 12)
            OnDropSwitch(selection: Bindable(appState).dragDropMode, axis: .vertical)
        }
        // As wide as the longest label: "Synchronisieren" has to fit as well.
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 7)
        .padding(.top, 68)
        .padding(.bottom, 16)
        .frame(maxHeight: .infinity)
    }

    private func button(_ action: PanelAction) -> some View {
        Button {
            action.perform(in: appState)
        } label: {
            VStack(spacing: 5) {
                Image(systemName: action.systemImage)
                    .font(.system(size: 15, weight: .regular))
                    .frame(height: 18)
                    .scaleEffect(x: action.pointsAtOtherPanel && appState.activePanel == .right ? -1 : 1)
                Text(L10n.text(action.title))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 6)
            }
        }
        .buttonStyle(BridgeButtonStyle(prominent: action == .copy))
        .disabled(!action.isEnabled(in: appState))
        .help(action.helpText(in: appState))
    }
}

private struct BridgeButtonStyle: ButtonStyle {
    let prominent: Bool
    @Environment(\.palette) private var palette
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        configuration.label
            .foregroundStyle(prominent ? palette.onButton.ui : palette.ink.ui)
            .frame(minWidth: 74, maxWidth: .infinity)
            .frame(height: 54)
            .background(prominent ? palette.button.ui : palette.panel.ui, in: shape)
            .overlay { shape.strokeBorder(prominent ? .clear : palette.line.ui) }
            .overlay { if configuration.isPressed { shape.fill(.black.opacity(0.1)) } }
            .opacity(isEnabled ? 1 : 0.5)
            .contentShape(shape)
    }
}

// MARK: - Command

/// The row of actions at the foot of the Command layout, each with its
/// shortcut.
struct CommandBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            ForEach([PanelAction.rename, .copy, .move, .newFolder, .trash], content: button)
            Spacer().frame(width: 10)
            ForEach([PanelAction.sync, .compare, .swap], content: button)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(palette.window.ui)
    }

    private func button(_ action: PanelAction) -> some View {
        Button {
            action.perform(in: appState)
        } label: {
            ViewThatFits(in: .horizontal) {
                label(action, showsShortcut: true)
                label(action, showsShortcut: false)
            }
        }
        .buttonStyle(LayoutButtonStyle(prominent: action == .copy, height: 30, fills: true))
        .disabled(!action.isEnabled(in: appState))
        .help(action.helpText(in: appState))
    }

    private func label(_ action: PanelAction, showsShortcut: Bool) -> some View {
        HStack(spacing: 8) {
            if showsShortcut, let binding = KeyboardShortcutManager.shared.binding(for: action.command) {
                Text(binding.displayString)
                    .font(.system(size: 11, design: .monospaced))
                    .opacity(0.75)
            }
            Text(L10n.text(action.title))
        }
        .lineLimit(1)
    }
}
