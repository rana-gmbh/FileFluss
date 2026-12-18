import Foundation
import FileFlussCore

/// The Cryptomator vaults unlocked while FileFluss runs.
///
/// Each unlocked vault is served to the rest of the app as an account of its
/// own: its `CryptomatorVaultProvider` is registered with `SyncEngine` under
/// a fresh id, so a transfer into it — with its conflict checks, progress and
/// move rules — is the same transfer as into any cloud folder, and what
/// arrives is encrypted on the way. The keys live in memory only and are
/// gone when FileFluss quits.
@MainActor
@Observable
final class CryptomatorVaultSessions {
    struct Session: Identifiable, Hashable, Sendable {
        /// The id the vault is registered under, as if it were an account.
        let id: UUID
        /// The account the vault is stored on.
        let accountId: UUID
        let vaultPath: String

        var name: String { (vaultPath as NSString).lastPathComponent }
    }

    private(set) var sessions: [Session] = []

    func session(accountId: UUID, vaultPath: String) -> Session? {
        sessions.first { $0.accountId == accountId && $0.vaultPath == vaultPath }
    }

    func unlock(accountId: UUID, vaultPath: String, passphrase: String) async throws -> Session {
        if let open = session(accountId: accountId, vaultPath: vaultPath) { return open }
        let inner = try await Self.provider(for: accountId)
        let vault = try await CryptomatorVaultProvider.unlock(inner: inner, vaultPath: vaultPath, passphrase: passphrase)
        return await register(vault, accountId: accountId)
    }

    /// Creates a vault named `name` in `parentPath` and keeps it unlocked.
    func create(accountId: UUID, parentPath: String, name: String, passphrase: String) async throws -> Session {
        let inner = try await Self.provider(for: accountId)
        let path = parentPath == "/" ? "/" + name : parentPath + "/" + name
        let vault = try await CryptomatorVaultProvider.create(inner: inner, vaultPath: path, passphrase: passphrase)
        return await register(vault, accountId: accountId)
    }

    private func register(_ vault: CryptomatorVaultProvider, accountId: UUID) async -> Session {
        let session = Session(id: UUID(), accountId: accountId, vaultPath: vault.vaultPath)
        await SyncEngine.shared.registerProvider(for: session.id, provider: vault)
        sessions.append(session)
        SupportLogger.shared.log("Cryptomator vault unlocked on an account", category: "cryptomator")
        return session
    }

    private static func provider(for accountId: UUID) async throws -> any CloudProvider {
        guard let provider = await SyncEngine.shared.provider(for: accountId) else {
            throw CloudProviderError.notAuthenticated
        }
        return provider
    }

    // MARK: - Finding vaults

    /// How many subfolders are looked into for a vault. A vault is a folder
    /// like any other, so finding one inside a folder means listing its
    /// subfolders; past this many, the folder is taken to hold none.
    nonisolated static let subfolderLimit = 50

    /// The vaults a drop into `folderPath` means: the folder itself when it
    /// is one, otherwise the vaults directly inside it.
    nonisolated static func vaults(in folderPath: String, accountId: UUID) async throws -> [String] {
        let provider = try await provider(for: accountId)
        let items = try await provider.listDirectory(at: folderPath)
        if CryptomatorVaultProvider.looksLikeVault(items) { return [folderPath] }

        let folders = items.filter { $0.isDirectory && $0.role == .normal }
        guard folders.count <= subfolderLimit else { return [] }
        var found: [String] = []
        // A few at a time: each is a request to the service.
        for batch in stride(from: 0, to: folders.count, by: 8).map({ Array(folders[$0..<min($0 + 8, folders.count)]) }) {
            let paths = await withTaskGroup(of: String?.self) { group in
                for folder in batch {
                    group.addTask {
                        let listing = try? await provider.listDirectory(at: folder.path)
                        let isVault = listing.map(CryptomatorVaultProvider.looksLikeVault) ?? false
                        return isVault ? folder.path : nil
                    }
                }
                var paths: [String] = []
                for await path in group {
                    if let path { paths.append(path) }
                }
                return paths
            }
            found += paths
        }
        return found.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
