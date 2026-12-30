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

/// Presents the password sheet for `AppState.pendingVaultUnlock`.
struct VaultUnlockSheetHost: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Color.clear.sheet(item: Bindable(appState).pendingVaultUnlock) { request in
            VaultChooserSheet(
                accountId: request.accountId, folderPath: request.path, folderName: request.name, purpose: .unlock
            ) { _ in }
            .environment(appState)
        }
    }
}

/// Copies a drop into the Cryptomator vault of the folder it was dropped
/// on: the folder itself when it is a vault, or a vault inside it. With no
/// vault there, it offers to create one.
struct EncryptedCopySheet: View {
    @Environment(AppState.self) private var appState

    let request: EncryptedCopyRequest

    var body: some View {
        VaultChooserSheet(
            accountId: request.accountId,
            folderPath: request.folderPath,
            folderName: request.folderName,
            purpose: .copy(itemCount: request.itemCount)
        ) { vault in
            await appState.runEncryptedCopy(request, into: vault)
        }
    }
}

/// Finds the Cryptomator vault of a cloud folder (the folder itself, or one
/// inside it), unlocks it, or creates one there, and hands it on.
struct VaultChooserSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    /// What the vault is wanted for.
    enum Purpose: Equatable {
        /// Items dropped with "Copy Encrypted…".
        case copy(itemCount: Int)
        /// The destination of a sync, from the Sync window's option.
        case sync
        /// Only unlocking a vault: a sync endpoint, or "Unlock Vault…".
        case unlock
    }

    let accountId: UUID
    let folderPath: String
    let folderName: String
    let purpose: Purpose
    /// Runs once the sheet is gone, with the unlocked or new vault.
    let onChosen: (CryptomatorVaultSessions.KnownVault) async -> Void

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
            Label(title, systemImage: "lock.fill")
                .font(.headline)
            Text(explanation)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            switch phase {
            case .searching:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.format("Looking for a vault in \"%@\"…", folderName))
                }
            case .unlock:
                unlockForm
            case .create:
                createForm
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if phase == .unlock && purpose != .unlock && refusal == nil {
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
        guard let vault = sessions.vault(accountId: accountId, path: selectedVault),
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
            Text(L10n.format("There is no vault in \"%@\" yet. FileFluss creates one that Cryptomator can open.", folderName))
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

    private var title: String {
        switch purpose {
        case .copy: return L10n.text("Copy Encrypted")
        case .sync: return L10n.text("Encrypt with Cryptomator")
        case .unlock: return L10n.format("\"%@\" is a Cryptomator vault.", folderName)
        }
    }

    private var explanation: String {
        switch purpose {
        case .copy(let count):
            return count == 1
                ? L10n.text("The item is encrypted with Cryptomator before it is uploaded. Only someone with the vault's password can open it.")
                : L10n.format("%d items are encrypted with Cryptomator before they are uploaded. Only someone with the vault's password can open them.", count)
        case .sync:
            return L10n.text("The sync puts the files into a Cryptomator vault, encrypted before they are uploaded. Only someone with the vault's password can open them.")
        case .unlock:
            return L10n.text("Enter its password to see and change the files in it. They stay encrypted in the cloud.")
        }
    }

    private var confirmTitle: String {
        switch (purpose, phase) {
        case (.copy, .create): return L10n.text("Create Vault and Copy")
        case (.copy, _): return L10n.text("Copy")
        case (.sync, .create): return L10n.text("Create Vault")
        case (.sync, _): return L10n.text("Use Vault")
        case (.unlock, _): return L10n.text("Unlock")
        }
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

    /// Why no vault can be created on this account; nil when one can. A
    /// vault that is there all the same can still be used.
    private var refusal: CryptomatorVaultError? {
        guard let service = appState.syncManager.accountFor(id: accountId)?.providerType, !service.canHoldVaults else { return nil }
        return .serviceCannotHoldVaults(service.displayName)
    }

    // MARK: - Actions

    private func findVaults() async {
        do {
            let found = try await CryptomatorVaultSessions.vaults(in: folderPath, accountId: accountId)
            // A vault whose password is kept opens without asking.
            if found.count == 1 {
                _ = await appState.unlockVaultWithStoredPassword(accountId: accountId, path: found[0])
            }
            vaults = found
            selectedVault = found.first ?? ""
            if newVaultName.isEmpty { newVaultName = L10n.text("Vault") }
            if purpose == .unlock, found.isEmpty {
                phase = .failed(L10n.text("This folder is not a Cryptomator vault."))
            } else if found.isEmpty, let refusal {
                phase = .failed(refusal.localizedDescription)
            } else {
                phase = found.isEmpty ? .create : .unlock
            }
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
                        accountId: accountId, parentPath: folderPath,
                        name: trimmedVaultName, passphrase: passphrase, rememberPassword: rememberPassword
                    )
                } else if let open = openVault {
                    vault = open
                } else {
                    vault = try await sessions.unlock(
                        accountId: accountId, path: selectedVault,
                        passphrase: passphrase, rememberPassword: rememberPassword
                    )
                }
                // A new vault folder, or an unlocked one, shows in every
                // panel of the account.
                await appState.reloadCloudPanels(for: accountId)
                isWorking = false
                dismiss()
                await onChosen(vault)
            } catch {
                isWorking = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
