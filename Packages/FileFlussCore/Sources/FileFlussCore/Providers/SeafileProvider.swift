import Foundation
import os

private let seafileProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "seafileProvider")

public final class SeafileProvider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .seafile

    private var apiClient: SeafileAPIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = "seafile.\(accountId.uuidString)"
        restoreCredentials()
    }

    public init(credentials: SeafileCredentials) {
        self.keychainKey = "seafile.\(credentials.username)@\(credentials.serverURL)"
        self.apiClient = SeafileAPIClient(credentials: credentials)
    }

    // MARK: - Authentication

    /// Exchange the user's email + password (+ optional 2FA OTP) for a
    /// long-lived Seafile API token, then persist the token in the keychain.
    /// The password is discarded after this call.
    public func authenticate(
        serverURL: String,
        username: String,
        password: String,
        otp: String?,
        allowSelfSignedCertificate: Bool,
        confirmCertificateChange: @escaping @Sendable (CertificateChange) async -> Bool = { _ in false }
    ) async throws -> SeafileCredentials {
        let (credentials, client) = try await CertificatePins.connect(
            credentialKey: keychainKey,
            host: URL(string: SeafileAPIClient.normalizeServerURL(serverURL))?.host,
            allowSelfSigned: allowSelfSignedCertificate,
            confirmChange: confirmCertificateChange
        ) { trust in
            let credentials = try await SeafileAPIClient.obtainToken(
                serverURL: serverURL,
                username: username,
                password: password,
                otp: otp,
                allowSelfSignedCertificate: allowSelfSignedCertificate,
                trust: trust
            )
            return (credentials, SeafileAPIClient(credentials: credentials, trust: trust))
        }
        self.apiClient = client
        try KeychainService.save(key: keychainKey, value: credentials)
        seafileProviderLog.info("[Seafile] Authenticated as \(credentials.username, privacy: .public)")
        return credentials
    }

    public func authenticate() async throws {
        throw CloudProviderError.notAuthenticated
    }

    public func disconnect() async throws {
        apiClient = nil
        CertificatePins.forget(credentialKey: keychainKey)
        try KeychainService.delete(key: keychainKey)
    }

    public func userDisplayName() async throws -> String {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return await client.userDisplayName()
    }

    // MARK: - File operations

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

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.getFileMetadata(at: path)
    }

    public func folderSize(at path: String) async throws -> Int64 {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.folderSize(at: path)
    }

    public func storageQuota() async throws -> CloudStorageQuota? {
        guard let client = apiClient else { return nil }
        return try await client.storageQuota()
    }

    /// Seahub makes thumbnails of images and PDFs; the client turns "no
    /// thumbnail for this file" into nil.
    public func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data? {
        guard !item.isDirectory else { return nil }
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.thumbnail(path: item.path, maxPixelSize: maxPixelSize)
    }

    // MARK: - Share links

    /// Seafile supports the full set. As with Nextcloud these are the
    /// server's *capabilities* only: an admin can disable share links, or
    /// force a password or an expiry, in which case creation fails with the
    /// server's own message.
    public var shareLinkCapabilities: ShareLinkCapabilities {
        ShareLinkCapabilities(
            canCreate: true,
            canQueryExisting: true,
            canUpdate: true,
            canRemove: true,
            supportsPassword: true,
            supportsExpiry: true,
            supportsDownloadToggle: true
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

    /// Seafile can't edit a live link, so this replaces it — the returned
    /// link's `note` tells the user the URL changed.
    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.updateShareLink(at: path, options: options)
    }

    public func removeShareLink(at path: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await client.removeShareLink(at: path)
    }

    // MARK: - Private

    private func restoreCredentials() {
        if let creds = KeychainService.load(key: keychainKey, as: SeafileCredentials.self) {
            apiClient = SeafileAPIClient(credentials: creds, trust: CertificatePins.trust(
                credentialKey: keychainKey,
                host: URL(string: creds.serverURL)?.host,
                allowSelfSigned: creds.allowSelfSignedCertificate
            ))
        }
    }
}
