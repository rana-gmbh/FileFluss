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

    private var openSession: CryptomatorVaultSessions.Session? {
        appState.cryptomatorVaults.session(accountId: request.accountId, vaultPath: selectedVault)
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
            if openSession != nil {
                LabeledContent(L10n.text("Password:"), value: L10n.text("Unlocked"))
            } else {
                SecureField(L10n.text("Password:"), text: $password)
                    .onSubmit { if canConfirm { confirm() } }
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
        }
        .formStyle(.columns)
        Text(L10n.text("If you forget this password, nobody can recover the files, not even with Cryptomator."))
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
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
            return openSession != nil || !password.isEmpty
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
                let session: CryptomatorVaultSessions.Session
                if phaseAtStart == .create {
                    session = try await sessions.create(
                        accountId: request.accountId, parentPath: request.folderPath,
                        name: trimmedVaultName, passphrase: passphrase
                    )
                    // The new vault folder shows in any panel listing the folder.
                    await appState.reloadCloudPanels(for: request.accountId)
                } else if let open = openSession {
                    session = open
                } else {
                    session = try await sessions.unlock(
                        accountId: request.accountId, vaultPath: selectedVault, passphrase: passphrase
                    )
                }
                isWorking = false
                dismiss()
                await appState.runEncryptedCopy(request, into: session)
            } catch {
                isWorking = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
