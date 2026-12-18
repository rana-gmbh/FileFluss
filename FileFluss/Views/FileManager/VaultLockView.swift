import SwiftUI
import FileFlussCore

/// Shown in a cloud panel in place of a locked Cryptomator vault's
/// encrypted files: the password field that opens it.
struct VaultLockView: View {
    @Environment(AppState.self) private var appState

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

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.system(size: 40))
                .foregroundStyle(.secondary)
            Text(L10n.format("\"%@\" is a Cryptomator vault.", vaultName))
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(L10n.text("Enter its password to see and change the files in it. They stay encrypted in the cloud."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if triedStoredPassword {
                VStack(alignment: .leading, spacing: 8) {
                    SecureField(L10n.text("Password"), text: $password)
                        .textFieldStyle(.roundedBorder)
                        .focused($passwordFocused)
                        .onSubmit(unlock)
                    Toggle(L10n.text("Remember password in Keychain"), isOn: $rememberPassword)
                        .toggleStyle(.checkbox)
                }
                .frame(width: 280)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    if isUnlocking { ProgressView().controlSize(.small) }
                    Button(L10n.text("Unlock"), action: unlock)
                        .keyboardShortcut(.defaultAction)
                        .disabled(password.isEmpty || isUnlocking)
                }
                Button(L10n.text("Show Encrypted Files"), action: onShowEncrypted)
                    .buttonStyle(.link)
                    .font(.callout)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: vaultPath) {
            // A password kept in the Keychain opens the vault right away.
            if await appState.unlockVaultWithStoredPassword(accountId: accountId, path: vaultPath) { return }
            triedStoredPassword = true
            passwordFocused = true
        }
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

    let accountId: UUID
    let vaultPath: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.open.fill")
                .foregroundStyle(.green)
            Text(L10n.format("Cryptomator vault \"%@\": encrypted in the cloud", (vaultPath as NSString).lastPathComponent))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button(L10n.text("Lock")) {
                guard let vault = appState.cryptomatorVaults.vault(accountId: accountId, path: vaultPath) else { return }
                Task { await appState.lockVault(vault) }
            }
            .controlSize(.small)
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.bar)
    }
}
