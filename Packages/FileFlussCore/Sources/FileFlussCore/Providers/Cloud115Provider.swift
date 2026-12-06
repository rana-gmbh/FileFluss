import Foundation
import os

private let cloud115ProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "cloud115Provider")

/// 115 (115.com). Signs in with a QR code scanned in the 115 app — through
/// the Open Platform when the user enters an AppID, otherwise the way 115's
/// own apps do. See `Cloud115APIClient`.
public final class Cloud115Provider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .cloud115

    private var apiClient: Cloud115APIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = Self.keychainKey(accountId: accountId)
        restoreCredentials()
    }

    public static func keychainKey(accountId: UUID) -> String { "cloud115.\(accountId.uuidString)" }

    /// The AppID an account signed in with, for filling in its edit sheet.
    public static func savedAppID(accountId: UUID) -> String? {
        guard let creds = KeychainService.load(key: keychainKey(accountId: accountId), as: Cloud115Credentials.self),
              creds.kind == .openPlatform else { return nil }
        return creds.appID
    }

    // MARK: - Authentication

    /// Step 1: a QR code for the user to scan in the 115 app.
    public func beginQRLogin(appID: String?) async throws -> Cloud115QRCode {
        try await Cloud115APIClient.beginQRLogin(appID: appID)
    }

    /// Step 2: wait for the 115 app to confirm, then keep the sign-in.
    @discardableResult
    public func completeQRLogin(_ qr: Cloud115QRCode) async throws -> Cloud115Credentials {
        let credentials = try await Cloud115APIClient.completeQRLogin(qr)
        try KeychainService.save(key: keychainKey, value: credentials)
        let client = Cloud115APIClient(credentials: credentials)
        apiClient = client
        persistCredentialChanges(from: client)
        cloud115ProviderLog.info("[115] Connected (\(credentials.kind.rawValue))")
        return credentials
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

    private func client() throws -> Cloud115APIClient {
        guard let apiClient else { throw CloudProviderError.notAuthenticated }
        return apiClient
    }

    /// Each Open Platform refresh spends the old refresh token, so the new
    /// one goes to the keychain the moment it exists.
    private func persistCredentialChanges(from client: Cloud115APIClient) {
        let key = keychainKey
        Task {
            await client.setCredentialsDidChange { creds in
                try? KeychainService.update(key: key, value: creds)
            }
        }
    }

    private func restoreCredentials() {
        guard let creds = KeychainService.load(key: keychainKey, as: Cloud115Credentials.self) else { return }
        let client = Cloud115APIClient(credentials: creds)
        apiClient = client
        persistCredentialChanges(from: client)
    }
}
