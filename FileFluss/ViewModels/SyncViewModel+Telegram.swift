import Foundation
import FileFlussCore

/// Where Telegram's sign-in stands in the account sheet.
enum TelegramSignInStage: Equatable {
    /// Entering api_id, api_hash and phone number.
    case idle
    /// Telegram sent a login code.
    case code(TelegramCodeDelivery)
    /// The account has two-step verification; its password comes next.
    case password(hint: String?)
}

/// A Telegram sign-in between its steps.
struct TelegramPendingSignIn {
    let provider: TelegramProvider
    let accountId: UUID
    /// Signing an existing account in again rather than adding one.
    let isUpdate: Bool
}

extension SyncViewModel {
    /// Step 1: checks the api_id/api_hash and asks Telegram for a login code.
    /// `accountId` is the account being signed in again, nil for a new one.
    func telegramBeginSignIn(apiID: String, apiHash: String, phoneNumber: String, accountId: UUID?) async {
        authError = nil
        guard let apiIDNumber = TelegramProvider.validateAPICredentials(apiID: apiID, apiHash: apiHash) else {
            authError = L10n.text("Enter the api_id (a number) and the api_hash (32 characters) from my.telegram.org.")
            return
        }
        await telegramDiscardPending()
        let id = accountId ?? UUID()
        let signIn = TelegramPendingSignIn(provider: TelegramProvider(accountId: id), accountId: id, isUpdate: accountId != nil)
        isAuthenticatingTelegram = true
        defer { isAuthenticatingTelegram = false }
        do {
            let delivery = try await signIn.provider.beginSignIn(apiID: apiIDNumber, apiHash: apiHash, phoneNumber: phoneNumber)
            telegramPendingSignIn = signIn
            if delivery == .signedIn {
                await telegramFinishSignIn()
            } else {
                telegramSignInStage = .code(delivery)
            }
        } catch is CancellationError {
        } catch {
            authError = error.localizedDescription
        }
    }

    /// Step 2: the login code.
    func telegramSubmitCode(_ code: String) async {
        authError = nil
        guard let pending = telegramPendingSignIn else { telegramSignInStage = .idle; return }
        isAuthenticatingTelegram = true
        defer { isAuthenticatingTelegram = false }
        do {
            switch try await pending.provider.submitCode(code) {
            case .done: await telegramFinishSignIn()
            case .passwordRequired(let hint): telegramSignInStage = .password(hint: hint)
            }
        } catch is CancellationError {
        } catch {
            authError = error.localizedDescription
        }
    }

    /// Step 3: the cloud password.
    func telegramSubmitPassword(_ password: String) async {
        authError = nil
        guard let pending = telegramPendingSignIn else { telegramSignInStage = .idle; return }
        isAuthenticatingTelegram = true
        defer { isAuthenticatingTelegram = false }
        do {
            try await pending.provider.submitPassword(password)
            await telegramFinishSignIn()
        } catch is CancellationError {
        } catch {
            authError = error.localizedDescription
        }
    }

    /// Back, Cancel or a closed sheet: forget the sign-in in progress.
    func telegramCancelSignIn() {
        let pending = telegramPendingSignIn
        telegramPendingSignIn = nil
        telegramSignInStage = .idle
        isAuthenticatingTelegram = false
        if let provider = pending?.provider {
            Task { await provider.cancelSignIn() }
        }
    }

    private func telegramDiscardPending() async {
        if let provider = telegramPendingSignIn?.provider { await provider.cancelSignIn() }
        telegramPendingSignIn = nil
        telegramSignInStage = .idle
    }

    private func telegramFinishSignIn() async {
        guard let pending = telegramPendingSignIn else { return }
        telegramPendingSignIn = nil
        telegramSignInStage = .idle
        let name = await pending.provider.accountName()
        if pending.isUpdate {
            await finalizeUpdate(accountId: pending.accountId, provider: pending.provider)
            return
        }
        var account = CloudAccount(id: pending.accountId, providerType: .telegram)
        if !name.isEmpty { account.displayName = "Telegram (\(name))" }
        account.isConnected = true
        accounts.append(account)
        await syncEngine.registerProvider(for: account.id, provider: pending.provider)
        saveAccounts()
    }
}
