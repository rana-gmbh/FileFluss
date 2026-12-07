import Foundation
import os

private let oneDriveProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "oneDriveProvider")

public final class OneDriveProvider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .oneDrive

    private var apiClient: OneDriveAPIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = "onedrive.\(accountId.uuidString)"
        restoreCredentials()
    }

    public init(credentials: OneDriveCredentials) {
        self.keychainKey = "onedrive.\(credentials.userEmail)"
        self.apiClient = OneDriveAPIClient(credentials: credentials)
    }

    // MARK: - Authentication (Loopback OAuth + PKCE)

    /// Runs Microsoft's loopback OAuth flow and persists the resulting
    /// credentials under this account's keychain slot. Matches the pattern
    /// used by Google Drive, Dropbox, and Box so `SyncViewModel.reauthenticate`
    /// can drive all four through a single switch.
    public func startOAuthFlow() async throws -> OneDriveCredentials {
        let credentials = try await OneDriveAPIClient.startOAuthFlow()
        self.apiClient = OneDriveAPIClient(credentials: credentials)
        try KeychainService.save(key: keychainKey, value: credentials)
        oneDriveProviderLog.info("[OneDrive] Authenticated as \(credentials.userEmail, privacy: .public)")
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
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.userDisplayName()
    }

    // MARK: - File Operations

    public func listDirectory(at path: String) async throws -> [CloudFileItem] {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.listFolder(path: path)
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.downloadFile(remotePath: remotePath, to: localURL, onBytes: onBytes)
    }

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.uploadFile(from: localURL, to: remotePath, onBytes: onBytes)
    }

    public func deleteItem(at path: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.deleteItem(at: path)
    }

    public func createDirectory(at path: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.createFolder(at: path)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.renameItem(at: path, to: newName)
    }

    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.setModificationDate(at: remotePath, to: date)
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.getFileMetadata(at: path)
    }

    public func folderSize(at path: String) async throws -> Int64 {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.folderSize(at: path)
    }

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem]? {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.searchFiles(query: query, path: path)
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        guard let client = apiClient else { return nil }
        return try await client.storageQuota()
    }

    /// OneDrive makes previews of images, videos and PDFs itself.
    public func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data? {
        guard !item.isDirectory, item.role == .normal else { return nil }
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.thumbnail(itemId: item.id, path: item.path, maxPixelSize: maxPixelSize)
    }

    // MARK: - Share links

    /// Microsoft Graph's `createLink` takes a password and an expiry, but
    /// has no download toggle for a sharing link. As everywhere else these
    /// are only the API's capabilities: a tenant administrator can forbid
    /// anonymous links, and on consumer OneDrive password and expiry need a
    /// Microsoft 365 subscription — creation then fails with Graph's own
    /// message.
    public var shareLinkCapabilities: ShareLinkCapabilities {
        ShareLinkCapabilities(
            canCreate: true,
            canQueryExisting: true,
            canUpdate: true,
            canRemove: true,
            supportsPassword: true,
            supportsExpiry: true,
            supportsDownloadToggle: false,
            passwordRequiresPaidPlan: true,
            expiryRequiresPaidPlan: true
        )
    }

    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.createShareLink(at: path, options: options)
    }

    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.existingShareLink(at: path)
    }

    /// Graph can't edit a sharing link in place, so this revokes the old
    /// permission and creates a new one — the URL changes, and the returned
    /// link's `note` says so.
    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.updateShareLink(at: path, options: options)
    }

    public func removeShareLink(at path: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.removeShareLink(at: path)
    }

    // MARK: - Token Refresh

    /// Refreshes credentials if expired and persists the updated tokens.
    public func refreshIfNeeded() async throws {
        guard let client = apiClient else { return }
        let newCreds = try await client.refreshTokenIfNeeded()
        try? KeychainService.update(key: keychainKey, value: newCreds)
    }

    // MARK: - Private

    private func restoreCredentials() {
        if let creds = KeychainService.load(key: keychainKey, as: OneDriveCredentials.self) {
            apiClient = OneDriveAPIClient(credentials: creds)
            // Refresh token in background if needed
            Task {
                try? await refreshIfNeeded()
            }
        }
    }
}
