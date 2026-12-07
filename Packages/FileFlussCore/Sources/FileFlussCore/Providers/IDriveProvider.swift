import Foundation
import os

private let idriveProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "idriveProvider")

/// IDrive (idrive.com) Cloud Drive. Signs in on IDrive's own login page in a
/// FileFluss window and keeps the account token it leaves behind. See
/// `IDriveAPIClient`.
public final class IDriveProvider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .idrive

    private var apiClient: IDriveAPIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = Self.keychainKey(accountId: accountId)
        restoreCredentials()
    }

    public static func keychainKey(accountId: UUID) -> String { "idrive.\(accountId.uuidString)" }

    // MARK: - Authentication

    /// Takes over the sign-in the login page left behind: checks it reaches
    /// the Cloud Drive, then keeps it.
    @discardableResult
    public func connect(accountToken: String) async throws -> IDriveCredentials {
        let credentials = try IDriveAPIClient.credentials(fromAccountToken: accountToken)
        let client = IDriveAPIClient(credentials: credentials)
        _ = try await client.listFolder(path: "/")
        // The checking calls may already have renewed the token.
        let current = await client.credentials
        try KeychainService.save(key: keychainKey, value: current)
        apiClient = client
        persistCredentialChanges(from: client)
        if let expiry = IDriveAPIClient.expiry(ofAccountToken: current.accountToken) {
            idriveProviderLog.info("[IDrive] Connected; account token runs until \(expiry, privacy: .public)")
        } else {
            idriveProviderLog.info("[IDrive] Connected")
        }
        return current
    }

    public func authenticate() async throws {
        throw CloudProviderError.notAuthenticated
    }

    public func disconnect() async throws {
        apiClient = nil
        try KeychainService.delete(key: keychainKey)
    }

    public func userDisplayName() async throws -> String {
        try await client().userDisplayName()
    }

    // MARK: - File operations

    public func listDirectory(at path: String) async throws -> [CloudFileItem] {
        try await client().listFolder(path: path)
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        try await client().downloadFile(remotePath: remotePath, to: localURL, onBytes: onBytes)
    }

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        try await client().uploadFile(from: localURL, to: remotePath, onBytes: onBytes)
    }

    public func deleteItem(at path: String) async throws {
        try await client().deleteItem(at: path)
    }

    public func createDirectory(at path: String) async throws {
        try await client().createFolder(at: path)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        try await client().renameItem(at: path, to: newName)
    }

    public func moveItem(at path: String, toPath newPath: String) async throws {
        try await client().moveItem(at: path, toPath: newPath)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        try await client().copyItem(at: path, toPath: newPath)
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        try await client().getFileMetadata(at: path)
    }

    public func folderSize(at path: String) async throws -> Int64 {
        try await client().folderSize(at: path)
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        guard let apiClient else { return nil }
        return try await apiClient.storageQuota()
    }

    // MARK: - Private

    private func client() throws -> IDriveAPIClient {
        guard let apiClient else { throw CloudProviderError.notAuthenticated }
        return apiClient
    }

    /// IDrive renews the account token in its answers; the new one goes to
    /// the keychain at once, so a restart doesn't fall back to an old one.
    private func persistCredentialChanges(from client: IDriveAPIClient) {
        let key = keychainKey
        Task {
            await client.setCredentialsDidChange { creds in
                try? KeychainService.update(key: key, value: creds)
            }
        }
    }

    private func restoreCredentials() {
        guard let creds = KeychainService.load(key: keychainKey, as: IDriveCredentials.self) else { return }
        let client = IDriveAPIClient(credentials: creds)
        apiClient = client
        persistCredentialChanges(from: client)
    }
}
