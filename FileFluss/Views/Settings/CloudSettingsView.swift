import SwiftUI
import AppKit
import FileFlussCore

/// Settings → Cloud Accounts.
struct CloudSettingsView: View {
    @Environment(AppState.self) private var appState

    /// Settings owns its own add-account sheet rather than sharing the
    /// global `appState.syncManager.isAddingAccount` flag. The same flag
    /// is bound to a sheet on `ContentView`, so flipping it from here
    /// would present two sheets at once — one anchored to the Settings
    /// window, one to the main window.
    @State private var showAddAccount = false
    @State private var editingAccount: CloudAccount?
    @State private var renamingAccount: CloudAccount?
    @State private var pendingRemoveAccount: CloudAccount?
    @State private var renameText: String = ""
    @AppStorage("allowSidebarRemoveAccount") private var allowSidebarRemoveAccount = false

    var body: some View {
        SettingsPage(title: L10n.text("Cloud Accounts")) {
            Button {
                showAddAccount = true
            } label: {
                Label(L10n.text("Add Account…"), systemImage: "plus")
            }
            .buttonStyle(LayoutButtonStyle(prominent: true))
        } content: {
            if appState.syncManager.accounts.isEmpty {
                ContentUnavailableView {
                    Label(L10n.text("No Cloud Accounts"), systemImage: "cloud")
                } description: {
                    LText("Add a cloud account to get started.")
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            } else {
                SettingsCard {
                    ForEach(appState.syncManager.accounts) { account in
                        CloudAccountSettingsRow(
                            account: account,
                            edit: { editingAccount = account },
                            rename: {
                                renameText = account.displayName
                                renamingAccount = account
                            },
                            remove: { pendingRemoveAccount = account }
                        )
                    }
                }
            }
            SettingsCard {
                SettingsToggle(
                    title: L10n.text("Allow removing cloud accounts from sidebar context menu"),
                    isOn: $allowSidebarRemoveAccount
                )
            }
        }
        .sheet(isPresented: $showAddAccount) {
            AddCloudAccountView()
        }
        .confirmationDialog(
            pendingRemoveAccount.map { L10n.format("Remove %@?", $0.displayName) } ?? L10n.text("Remove Cloud Account?"),
            isPresented: Binding(
                get: { pendingRemoveAccount != nil },
                set: { if !$0 { pendingRemoveAccount = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRemoveAccount
        ) { account in
            Button(L10n.text("Remove"), role: .destructive) {
                appState.cryptomatorVaults.forgetVaults(ofAccount: account.id)
                Task { await appState.syncManager.removeAccount(account) }
                pendingRemoveAccount = nil
            }
            Button(L10n.text("Cancel"), role: .cancel) {
                pendingRemoveAccount = nil
            }
        } message: { account in
            Text(L10n.format("This disconnects %@ from FileFluss. Files in the cloud aren't deleted.", account.displayName))
        }
        .sheet(item: $editingAccount) { account in
            EditCloudAccountView(account: account)
                .environment(appState)
        }
        .alert(L10n.text("Rename Account"), isPresented: Binding(
            get: { renamingAccount != nil },
            set: { if !$0 { renamingAccount = nil } }
        )) {
            TextField(L10n.text("Name"), text: $renameText)
            Button(L10n.text("Rename")) {
                if let account = renamingAccount {
                    let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !newName.isEmpty {
                        appState.syncManager.renameAccount(id: account.id, to: newName)
                    }
                }
                renamingAccount = nil
            }
            Button(L10n.text("Cancel"), role: .cancel) { renamingAccount = nil }
        }
    }
}

/// One account: its state, the button used most for it, and the rest in a
/// menu.
private struct CloudAccountSettingsRow: View {
    let account: CloudAccount
    let edit: () -> Void
    let rename: () -> Void
    let remove: () -> Void
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    var body: some View {
        let isSignedIn = appState.syncManager.isSignedIn(account)
        // iCloud uses the OS-level sign-in, so nothing about it is editable
        // from inside FileFluss, and it already lives in Finder.
        let isICloud = account.providerType == .iCloud
        HStack(spacing: 12) {
            CloudProviderIcon(providerType: account.providerType, size: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(account.displayName)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(status(isSignedIn: isSignedIn))
                    .font(.system(size: 12))
                    .foregroundStyle(isSignedIn || account.isOfflineMode ? palette.muted.ui : palette.warning.ui)
            }
            Spacer(minLength: 8)
            if !isICloud {
                if account.isConnected {
                    MountToggleButton(account: account)
                }
                if !isSignedIn {
                    Button(L10n.text("Edit…"), action: edit).buttonStyle(LayoutButtonStyle())
                }
            }
            Menu {
                if !isICloud {
                    Button(L10n.text("Edit…"), action: edit)
                }
                Button(L10n.text("Rename…"), action: rename)
                Divider()
                Button(L10n.text("Remove"), role: .destructive, action: remove)
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(palette.muted.ui)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(account.displayName)
        }
        .settingsRow(minHeight: 54)
    }

    private func status(isSignedIn: Bool) -> String {
        if account.isOfflineMode { return L10n.text("Offline") }
        guard isSignedIn else { return L10n.text("Not connected") }
        return appState.mountService.mount(for: account.id) == nil
            ? L10n.text("Connected")
            : L10n.text("Connected, mounted in Finder")
    }
}

/// Per-account "Mount in Finder" toggle. Wraps the lifecycle of one entry in
/// `LoopbackMountService` — starts the WebDAV server + `mount_webdav` on
/// click, and tears them down on click again. Surfaces success and failure
/// inline so the user doesn't have to look at the log.
private struct MountToggleButton: View {
    let account: CloudAccount
    @Environment(AppState.self) private var appState
    @State private var isWorking = false
    @State private var mountError: String?
    @State private var showError = false

    var body: some View {
        let activeMount = appState.mountService.mount(for: account.id)
        let mountedNow = activeMount != nil
        HStack(spacing: 6) {
            // When mounted, a "Reveal" button next to the toggle opens the
            // mount point in Finder so the user doesn't have to hunt for it.
            if let mount = activeMount {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([mount.mountPoint])
                } label: {
                    Label(L10n.format("Reveal “%@” in Finder", mount.displayName), systemImage: "arrow.up.right.square")
                }
                .buttonStyle(LayoutIconButtonStyle(size: CGSize(width: 28, height: 28)))
                .help(L10n.format("Reveal “%@” in Finder", mount.displayName))
            }
            Button {
                Task { await toggle(currentlyMounted: mountedNow) }
            } label: {
                HStack(spacing: 4) {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    }
                    Text(mountedNow ? L10n.text("Unmount") : L10n.text("Mount in Finder"))
                }
            }
            .buttonStyle(LayoutButtonStyle())
            .disabled(isWorking)
            .help(mountedNow ? L10n.text("Eject this drive from Finder") : L10n.text("Open this account as a drive in Finder"))
        }
        .alert(L10n.text("Could not mount in Finder"), isPresented: $showError, presenting: mountError) { _ in
            Button(L10n.text("OK"), role: .cancel) {}
        } message: { error in
            Text(error)
        }
    }

    private func toggle(currentlyMounted: Bool) async {
        isWorking = true
        defer { isWorking = false }
        mountError = nil
        do {
            if currentlyMounted, let mount = appState.mountService.mount(for: account.id) {
                _ = await appState.mountService.unmount(mount)
                return
            }
            guard let provider = await appState.syncManager.providerFor(accountId: account.id) else {
                mountError = L10n.text("The account isn't connected — sign in first.")
                showError = true
                return
            }
            _ = try await appState.mountService.mount(
                provider: provider,
                accountId: account.id,
                displayName: account.displayName
            )
        } catch {
            mountError = error.localizedDescription
            showError = true
        }
    }
}
