import Foundation
import os

private let dropboxProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "dropboxProvider")

public final class DropboxProvider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .dropbox

    private var apiClient: DropboxAPIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = "dropbox.\(accountId.uuidString)"
        restoreCredentials()
    }

    public init(credentials: DropboxCredentials) {
        self.keychainKey = "dropbox.\(credentials.accountId)"
        self.apiClient = DropboxAPIClient(credentials: credentials)
    }

    // MARK: - Authentication (OAuth2 PKCE Loopback)

    public func startOAuthFlow() async throws -> DropboxCredentials {
        let credentials = try await DropboxAPIClient.startOAuthFlow()
        self.apiClient = DropboxAPIClient(credentials: credentials)
        try KeychainService.save(key: keychainKey, value: credentials)
        dropboxProviderLog.info("[Dropbox] Authenticated as \(credentials.displayName)")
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

    /// Re-fetches the live Dropbox account name, persists the updated
    /// credentials, and returns the fresh name — or nil if nothing changed
    /// or the lookup failed. Called at launch so accounts linked before the
    /// Content-Type fix recover from a stuck "Unknown" name without a
    /// manual re-link.
    public func refreshDisplayName() async -> String? {
        guard let client = apiClient else { return nil }
        guard let updated = try? await client.refreshDisplayName() else { return nil }
        try? KeychainService.update(key: keychainKey, value: updated)
        return updated.displayName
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

    public func moveItem(at path: String, toPath newPath: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.moveItem(at: path, toPath: newPath)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.copyItem(at: path, toPath: newPath)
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

    // MARK: - Thumbnails

    /// Dropbox draws previews of pictures, and in practice of many videos
    /// and PDFs too; it says so per file, so nothing is filtered here.
    public func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data? {
        guard !item.isDirectory else { return nil }
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.thumbnail(path: item.path, fileName: item.name, maxPixelSize: maxPixelSize)
    }

    // MARK: - Share links

    /// Dropbox's link settings cover the full set. Password and expiry are
    /// Professional/Business features though, so a free account's request for
    /// either comes back as an error — creation can fail even where these
    /// capabilities say yes.
    public var shareLinkCapabilities: ShareLinkCapabilities {
        ShareLinkCapabilities(
            canCreate: true,
            canQueryExisting: true,
            canUpdate: true,
            canRemove: true,
            supportsPassword: true,
            supportsExpiry: true,
            supportsDownloadToggle: true,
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

    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.updateShareLink(at: path, options: options)
    }

    public func removeShareLink(at path: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.removeShareLink(at: path)
    }

    // MARK: - Token Refresh

    public func refreshIfNeeded() async throws {
        guard let client = apiClient else { return }
        let newCreds = try await client.refreshTokenIfNeeded()
        try? KeychainService.update(key: keychainKey, value: newCreds)
    }

    // MARK: - Private

    private func restoreCredentials() {
        if let creds = KeychainService.load(key: keychainKey, as: DropboxCredentials.self) {
            apiClient = DropboxAPIClient(credentials: creds)
            Task {
                try? await refreshIfNeeded()
            }
        }
    }
}
