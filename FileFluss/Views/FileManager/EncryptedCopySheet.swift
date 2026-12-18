import SwiftUI
import FileFlussCore

/// Presents `EncryptedCopySheet` for `AppState.pendingEncryptedCopy`. A view
/// of its own, like the conflict sheet's host: several sheets on one view
/// don't surface reliably.
struct EncryptedCopySheetHost: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Color.clear.sheet(item: Bindable(appState).pendingEncryptedCopy) { request in
            EncryptedCopySheet(request: request)
                .environment(appState)
        }
    }
}

/// Copies a drop into the Cryptomator vault of the folder it was dropped
/// on: the folder itself when it is a vault, or a vault inside it. With no
/// vault there, it offers to create one.
struct EncryptedCopySheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let request: EncryptedCopyRequest

    private enum Phase: Equatable {
        case searching
        case unlock
        case create
        case failed(String)
    }

    /// Cryptomator's own minimum.
    private static let minimumPasswordLength = 8

    @State private var phase: Phase = .searching
    @State private var vaults: [String] = []
    @State private var selectedVault: String = ""
    @State private var password = ""
    @State private var newVaultName = ""
    @State private var repeatedPassword = ""
    @AppStorage("cryptomatorRememberPassword") private var rememberPassword = false
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(L10n.text("Copy Encrypted"), systemImage: "lock.fill")
                .font(.headline)
            Text(request.itemCount == 1
                 ? L10n.text("The item is encrypted with Cryptomator before it is uploaded. Only someone with the vault's password can open it.")
                 : L10n.format("%d items are encrypted with Cryptomator before they are uploaded. Only someone with the vault's password can open them.", request.itemCount))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            switch phase {
            case .searching:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.format("Looking for a vault in \"%@\"…", request.folderName))
                }
            case .unlock:
                unlockForm
            case .create:
                createForm
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if phase == .unlock {
                    Button(L10n.text("New Vault…")) {
                        errorMessage = nil
                        phase = .create
                    }
                    .disabled(isWorking)
                } else if phase == .create && !vaults.isEmpty {
                    Button(L10n.text("Use Existing Vault")) {
                        errorMessage = nil
                        phase = .unlock
                    }
                    .disabled(isWorking)
                }
                Spacer()
                if isWorking { ProgressView().controlSize(.small) }
                Button(L10n.text("Cancel"), role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(confirmTitle) { confirm() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canConfirm)
            }
        }
        .padding(20)
        .frame(width: 440)
        .task { await findVaults() }
    }

    // MARK: - Forms

    /// The chosen vault, when it is already unlocked.
    private var openVault: CryptomatorVaultSessions.KnownVault? {
        let sessions = appState.cryptomatorVaults
        guard let vault = sessions.vault(accountId: request.accountId, path: selectedVault),
              sessions.isUnlocked(vault) else { return nil }
        return vault
    }

    @ViewBuilder private var unlockForm: some View {
        Form {
            if vaults.count > 1 {
                Picker(L10n.text("Vault:"), selection: $selectedVault) {
                    ForEach(vaults, id: \.self) { path in
                        Text((path as NSString).lastPathComponent).tag(path)
                    }
                }
            } else {
                LabeledContent(L10n.text("Vault:"), value: (selectedVault as NSString).lastPathComponent)
            }
            if openVault != nil {
                LabeledContent(L10n.text("Password:"), value: L10n.text("Unlocked"))
            } else {
                SecureField(L10n.text("Password:"), text: $password)
                    .onSubmit { if canConfirm { confirm() } }
                Toggle(L10n.text("Remember password in Keychain"), isOn: $rememberPassword)
                    .toggleStyle(.checkbox)
            }
        }
        .formStyle(.columns)
    }

    @ViewBuilder private var createForm: some View {
        if vaults.isEmpty {
            Text(L10n.format("There is no vault in \"%@\" yet. FileFluss creates one that Cryptomator can open.", request.folderName))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
        Form {
            TextField(L10n.text("Vault name:"), text: $newVaultName)
            SecureField(L10n.text("Password:"), text: $password)
            SecureField(L10n.text("Repeat password:"), text: $repeatedPassword)
                .onSubmit { if canConfirm { confirm() } }
            Toggle(L10n.text("Remember password in Keychain"), isOn: $rememberPassword)
                .toggleStyle(.checkbox)
        }
        .formStyle(.columns)
        Text(L10n.text("If you forget this password, nobody can recover the files, not even with Cryptomator."))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        // The vault is Cryptomator's own format: other devices open it there.
        HStack(spacing: 4) {
            Text(L10n.text("To open the vault on other devices, use Cryptomator."))
            Link(L10n.text("Get Cryptomator"), destination: URL(string: "https://cryptomator.org/downloads/")!)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private var trimmedVaultName: String {
        newVaultName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var confirmTitle: String {
        phase == .create ? L10n.text("Create Vault and Copy") : L10n.text("Copy")
    }

    private var canConfirm: Bool {
        guard !isWorking else { return false }
        switch phase {
        case .unlock:
            return openVault != nil || !password.isEmpty
        case .create:
            let name = trimmedVaultName
            return !name.isEmpty && !name.contains("/") && name != "." && name != ".."
                && password.count >= Self.minimumPasswordLength
                && password == repeatedPassword
        case .searching, .failed:
            return false
        }
    }

    // MARK: - Actions

    private func findVaults() async {
        do {
            let found = try await CryptomatorVaultSessions.vaults(in: request.folderPath, accountId: request.accountId)
            // A vault whose password is kept opens without asking.
            if found.count == 1 {
                _ = await appState.unlockVaultWithStoredPassword(accountId: request.accountId, path: found[0])
            }
            vaults = found
            selectedVault = found.first ?? ""
            if newVaultName.isEmpty { newVaultName = L10n.text("Vault") }
            phase = found.isEmpty ? .create : .unlock
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func confirm() {
        errorMessage = nil
        if phase == .create, password != repeatedPassword { return }
        isWorking = true
        let phaseAtStart = phase
        let passphrase = password
        Task {
            do {
                let sessions = appState.cryptomatorVaults
                let vault: CryptomatorVaultSessions.KnownVault
                if phaseAtStart == .create {
                    vault = try await sessions.create(
                        accountId: request.accountId, parentPath: request.folderPath,
                        name: trimmedVaultName, passphrase: passphrase, rememberPassword: rememberPassword
                    )
                } else if let open = openVault {
                    vault = open
                } else {
                    vault = try await sessions.unlock(
                        accountId: request.accountId, path: selectedVault,
                        passphrase: passphrase, rememberPassword: rememberPassword
                    )
                }
                // A new vault folder, or an unlocked one, shows in every
                // panel of the account.
                await appState.reloadCloudPanels(for: request.accountId)
                isWorking = false
                dismiss()
                await appState.runEncryptedCopy(request, into: vault)
            } catch {
                isWorking = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
