import SwiftUI
import AppKit
import FileFlussCore

/// Telegram's sign-in, shared by the Add and Edit account sheets: api_id,
/// api_hash and phone number first, then the login code Telegram sends and,
/// for accounts with two-step verification, the cloud password.
struct TelegramSignInFields: View {
    @Environment(AppState.self) private var appState
    @Binding var apiID: String
    @Binding var apiHash: String
    @Binding var phoneNumber: String
    @Binding var code: String
    @Binding var password: String
    let isBusy: Bool
    let onSubmit: () -> Void

    private var stage: TelegramSignInStage { appState.syncManager.telegramSignInStage }

    var body: some View {
        VStack(spacing: 12) {
            switch stage {
            case .idle:
                credentialFields
            case .code(let delivery):
                Text(delivery == .app
                     ? L10n.format("Telegram sent a login code to your Telegram app for %@.", phoneNumber)
                     : L10n.format("Telegram sent a login code to %@.", phoneNumber))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                TextField(L10n.text("Login code"), text: $code)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.oneTimeCode)
                    .disabled(isBusy)
                    .onSubmit(onSubmit)
            case .password(let hint):
                LText("This Telegram account has two-step verification. Enter its password.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField(L10n.text("Telegram password"), text: $password)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.password)
                    .disabled(isBusy)
                    .onSubmit(onSubmit)
                if let hint {
                    Text(L10n.format("Hint: %@", hint))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var credentialFields: some View {
        VStack(spacing: 12) {
            LText("Telegram needs an api_id and api_hash of your own: sign in at my.telegram.org, open “API development tools”, create an app and copy both values here.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                NSWorkspace.shared.open(TelegramProvider.apiDevelopmentURL)
            } label: {
                Label(L10n.text("Open my.telegram.org"), systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.link)
            .font(.caption)
            HStack(spacing: 8) {
                TextField(L10n.text("api_id"), text: $apiID)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 110)
                    .disabled(isBusy)
                SecureField(L10n.text("api_hash"), text: $apiHash)
                    .textFieldStyle(.roundedBorder)
                    .disabled(isBusy)
            }
            TextField(L10n.text("Phone number (e.g. +49 170 1234567)"), text: $phoneNumber)
                .textFieldStyle(.roundedBorder)
                .textContentType(.telephoneNumber)
                .disabled(isBusy)
                .onSubmit(onSubmit)
            LText("Files are kept in Saved Messages and in channels you create. Up to 2 GB per file, 4 GB with Telegram Premium.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Whether the current step has what it needs.
    static func isComplete(stage: TelegramSignInStage, apiID: String, apiHash: String, phoneNumber: String,
                           code: String, password: String) -> Bool {
        switch stage {
        case .idle:
            return TelegramProvider.validateAPICredentials(apiID: apiID, apiHash: apiHash) != nil
                && TelegramProvider.normalizedPhoneNumber(phoneNumber).count >= 5
        case .code: return !code.filter(\.isNumber).isEmpty
        case .password: return !password.isEmpty
        }
    }

    /// Runs the current step. Returns true once the sign-in is finished (or
    /// failed), false when the sheet has to stay open for the next step.
    @MainActor
    static func runStep(_ sync: SyncViewModel, apiID: String, apiHash: String, phoneNumber: String,
                        code: String, password: String, accountId: UUID?) async -> Bool {
        switch sync.telegramSignInStage {
        case .idle:
            await sync.telegramBeginSignIn(apiID: apiID, apiHash: apiHash, phoneNumber: phoneNumber, accountId: accountId)
        case .code:
            await sync.telegramSubmitCode(code)
        case .password:
            await sync.telegramSubmitPassword(password)
        }
        return sync.telegramSignInStage == .idle
    }
}
