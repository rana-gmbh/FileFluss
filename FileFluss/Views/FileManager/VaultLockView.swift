import SwiftUI
import FileFlussCore

/// Shown in a cloud panel in place of a locked Cryptomator vault's
/// encrypted files: the password field that opens it.
struct VaultLockView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.palette) private var palette

    let accountId: UUID
    let vaultPath: String
    let onShowEncrypted: () -> Void

    @State private var password = ""
    @AppStorage("cryptomatorRememberPassword") private var rememberPassword = false
    @State private var isUnlocking = false
    @State private var triedStoredPassword = false
    @State private var errorMessage: String?
    @FocusState private var passwordFocused: Bool

    private var vaultName: String {
        let name = (vaultPath as NSString).lastPathComponent
        return name.isEmpty ? vaultPath : name
    }

    private var layout: MainWindowLayout { appState.mainWindowLayout }

    var body: some View {
        content
            .foregroundStyle(palette.ink.ui)
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: vaultPath) {
                // A password kept in the Keychain opens the vault right away.
                if await appState.unlockVaultWithStoredPassword(accountId: accountId, path: vaultPath) { return }
                triedStoredPassword = true
                passwordFocused = true
            }
    }

    /// The same parts in every layout, arranged to match it.
    @ViewBuilder
    private var content: some View {
        switch layout {
        case .traditional:
            VStack(spacing: 14) {
                Image(systemName: "lock")
                    .font(.system(size: 19, weight: .medium))
                    .frame(width: 56, height: 56)
                    .background(palette.sidebar.ui, in: Circle())
                title.font(.system(size: 15, weight: .semibold)).multilineTextAlignment(.center)
                explanation.multilineTextAlignment(.center)
                if triedStoredPassword {
                    VStack(alignment: .leading, spacing: 10) {
                        passwordField
                        rememberToggle
                        error
                        unlockButton(fills: true)
                    }
                    showEncryptedButton
                } else {
                    waiting
                }
            }
            .frame(maxWidth: 320)
        case .bridge:
            VStack(alignment: .leading, spacing: 14) {
                Image(systemName: "lock")
                    .font(.system(size: 30))
                    .foregroundStyle(palette.accent.ui)
                title.font(.system(size: 19, weight: .semibold))
                explanation
                if triedStoredPassword {
                    HStack(alignment: .bottom, spacing: 8) {
                        passwordField
                        unlockButton()
                    }
                    rememberToggle
                    error
                    showEncryptedButton
                } else {
                    waiting
                }
            }
            .frame(maxWidth: 340, alignment: .leading)
        case .command:
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "lock").foregroundStyle(palette.accent.ui)
                    title
                }
                .font(.system(size: 15, weight: .semibold))
                explanation
                if triedStoredPassword {
                    passwordField
                    rememberToggle
                    error
                    HStack {
                        showEncryptedButton
                        Spacer(minLength: 8)
                        unlockButton()
                    }
                } else {
                    waiting
                }
            }
            .padding(22)
            .frame(maxWidth: 390, alignment: .leading)
            .background(palette.sidebar.ui, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.line.ui) }
        }
    }

    private var title: some View {
        Text(L10n.format("\"%@\" is a Cryptomator vault.", vaultName))
            .fixedSize(horizontal: false, vertical: true)
    }

    private var explanation: some View {
        Text(L10n.text("Enter its password to see and change the files in it. They stay encrypted in the cloud."))
            .font(.system(size: 13))
            .foregroundStyle(palette.muted.ui)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var waiting: some View {
        ProgressView().controlSize(.small)
    }

    private var passwordField: some View {
        VStack(alignment: .leading, spacing: 5) {
            LText("Password")
                .font(.system(size: 12))
                .foregroundStyle(palette.muted.ui)
                .accessibilityHidden(true)
            SecureField(L10n.text("Password"), text: $password, prompt: Text(verbatim: ""))
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($passwordFocused)
                .onSubmit(unlock)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(palette.panel.ui, in: fieldShape)
                .overlay { fieldShape.strokeBorder(passwordFocused ? palette.accent.ui : palette.line.ui) }
        }
    }

    private var fieldShape: RoundedRectangle { RoundedRectangle(cornerRadius: 7, style: .continuous) }

    private var rememberToggle: some View {
        Toggle(L10n.text("Remember password in Keychain"), isOn: $rememberPassword)
            .toggleStyle(.checkbox)
            .font(.system(size: 13))
    }

    @ViewBuilder
    private var error: some View {
        if let errorMessage {
            Text(errorMessage)
                .font(.system(size: 12.5))
                .foregroundStyle(LayoutPalette.danger.ui)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func unlockButton(fills: Bool = false) -> some View {
        Button(action: unlock) {
            HStack(spacing: 7) {
                if isUnlocking { ProgressView().controlSize(.mini) }
                Text(L10n.text("Unlock"))
            }
        }
        .buttonStyle(LayoutButtonStyle(prominent: true, height: 32, fills: fills))
        .keyboardShortcut(.defaultAction)
        .disabled(password.isEmpty || isUnlocking)
    }

    private var showEncryptedButton: some View {
        Button(action: onShowEncrypted) {
            Text(L10n.text("Show Encrypted Files"))
                .font(.system(size: 13))
                .underline()
                .foregroundStyle(palette.accent.ui)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func unlock() {
        guard !password.isEmpty, !isUnlocking else { return }
        isUnlocking = true
        errorMessage = nil
        let passphrase = password
        Task {
            do {
                try await appState.unlockVault(accountId: accountId, path: vaultPath, passphrase: passphrase, rememberPassword: rememberPassword)
                password = ""
            } catch {
                errorMessage = error.localizedDescription
            }
            isUnlocking = false
        }
    }
}

/// A slim bar over the files of an unlocked vault: says where the panel is
/// and locks the vault again.
struct UnlockedVaultBar: View {
    @Environment(AppState.self) private var appState

    @Environment(\.palette) private var palette
    let accountId: UUID
    let vaultPath: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "lock.open")
                .foregroundStyle(palette.good.ui)
            Text(L10n.format("Cryptomator vault \"%@\": encrypted in the cloud", (vaultPath as NSString).lastPathComponent))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(L10n.text("Lock")) {
                guard let vault = appState.cryptomatorVaults.vault(accountId: accountId, path: vaultPath) else { return }
                Task { await appState.lockVault(vault) }
            }
            .buttonStyle(LayoutButtonStyle(height: 22))
        }
        .font(.system(size: 12))
        .foregroundStyle(palette.ink.ui)
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(palette.sidebar.ui)
    }
}
