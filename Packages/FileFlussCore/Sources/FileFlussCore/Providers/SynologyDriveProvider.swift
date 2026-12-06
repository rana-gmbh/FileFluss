import Foundation
import os

private let synologyDriveProviderLog = Logger(subsystem: "com.rana.FileFluss", category: "synologyDriveProvider")

public final class SynologyDriveProvider: CloudProvider, @unchecked Sendable {
    public let providerType: CloudProviderType = .synologyDrive

    private var apiClient: SynologyDriveAPIClient?
    private let keychainKey: String

    public var isAuthenticated: Bool {
        get async { apiClient != nil }
    }

    /// Synology DSM accepts a single uploaded file in one POST. There's
    /// no documented hard cap, but the form-data path streams from disk
    /// so we don't need to pre-flight a size check.
    public var maxUploadFileSize: Int64? {
        get async { nil }
    }

    public init(accountId: UUID = UUID()) {
        self.keychainKey = "synologyDrive.\(accountId.uuidString)"
        restoreCredentials()
    }

    /// Tests hand in a client talking to a stubbed NAS; nothing is read
    /// from or written to the keychain.
    init(client: SynologyDriveAPIClient) {
        self.keychainKey = "synologyDrive.test.\(UUID().uuidString)"
        self.apiClient = client
    }

    // MARK: - Authentication

    public func authenticate(
        serverURL: String,
        username: String,
        password: String,
        otp: String? = nil,
        allowSelfSignedCertificate: Bool,
        confirmCertificateChange: @escaping @Sendable (CertificateChange) async -> Bool = { _ in false }
    ) async throws {
        // Carry a device token this account already has into the new login,
        // so editing a 2FA account — a changed password, a toggled
        // certificate setting — doesn't demand a fresh OTP or throw the
        // token away. Only when the server and user are unchanged: a token
        // belongs to one DSM account, and must not be sent to another host.
        let stored = KeychainService.load(key: keychainKey, as: SynologyDriveCredentials.self)
        let reusableDeviceId = stored.flatMap { existing -> String? in
            guard existing.username == username,
                  existing.serverURL == SynologyDriveAPIClient.normalizeServerURL(serverURL)
            else { return nil }
            return existing.deviceId
        }

        let client = try await CertificatePins.connect(
            credentialKey: keychainKey,
            host: SynologyDriveAPIClient.host(from: SynologyDriveAPIClient.normalizeServerURL(serverURL)),
            allowSelfSigned: allowSelfSignedCertificate,
            confirmChange: confirmCertificateChange
        ) { trust in
            try await SynologyDriveAPIClient.authenticatedClient(
                serverURL: serverURL,
                username: username,
                password: password,
                otp: otp,
                allowSelfSignedCertificate: allowSelfSignedCertificate,
                trust: trust,
                deviceId: reusableDeviceId
            )
        }
        let credentials = await client.credentials
        // Keep the client that logged in: it already holds the session, so the
        // first folder listing doesn't trigger a second login without an OTP.
        self.apiClient = client
        try KeychainService.save(key: keychainKey, value: credentials)
        synologyDriveProviderLog.info("[Synology] Authenticated as \(credentials.displayName)")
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
        try await copyMove(client, from: path, to: newPath, removeSource: true)
    }

    public func copyItem(at path: String, toPath newPath: String) async throws {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        try await copyMove(client, from: path, to: newPath, removeSource: false)
    }

    /// Synology's CopyMove always lands the item in the destination folder
    /// under its *source* name; a different target name is a rename after.
    private func copyMove(_ client: SynologyDriveAPIClient, from path: String, to newPath: String, removeSource: Bool) async throws {
        let destFolder = (newPath as NSString).deletingLastPathComponent
        let destName = (newPath as NSString).lastPathComponent
        let sourceName = (path as NSString).lastPathComponent
        let landed = destFolder.hasSuffix("/") ? destFolder + sourceName : "\(destFolder)/\(sourceName)"

        if destName != sourceName, try await Self.landingSpotTaken(client, source: path, landed: landed, destFolder: destFolder) {
            // CopyMove runs with overwrite on and lands under the source
            // name, so a renamed copy ("Keep both", "a (2).txt") would first
            // overwrite the very file the user chose to keep — or the source
            // itself, copying within its folder. Let the caller copy the
            // bytes instead.
            throw CloudProviderError.notImplemented
        }

        try await client.copyMove(path: path, toFolderPath: destFolder, removeSrc: removeSource)
        guard destName != sourceName else { return }
        do {
            try await client.renameItem(at: landed, to: destName)
        } catch {
            // A failed rename is reported: the item isn't where it was asked
            // to go, and calling that a success had sync believe a file was
            // there that wasn't. A copy's stray item is removed first (the
            // spot was checked to be free); a moved item stays where it
            // landed, since it's the only one left.
            synologyDriveProviderLog.error("[Synology] Rename after copy/move failed: \(error.localizedDescription, privacy: .public)")
            if !removeSource {
                do {
                    try await client.deleteItem(at: landed)
                } catch let cleanup {
                    synologyDriveProviderLog.error("[Synology] Removing the copy left at \(landed, privacy: .public) failed: \(cleanup.localizedDescription, privacy: .public)")
                }
            }
            throw error
        }
    }

    /// Whether something already sits where CopyMove would land the item:
    /// always when it stays in its own folder, otherwise when the source
    /// name exists in the destination folder.
    private static func landingSpotTaken(_ client: SynologyDriveAPIClient, source: String, landed: String, destFolder: String) async throws -> Bool {
        if (source as NSString).deletingLastPathComponent == destFolder { return true }
        do {
            _ = try await client.getFileInfo(at: landed)
            return true
        } catch CloudProviderError.notFound {
            return false
        }
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.getFileInfo(at: path)
    }

    public func folderSize(at path: String) async throws -> Int64 {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.folderSize(path: path)
    }

    /// DSM keeps thumbnails of images, and of videos in its indexed
    /// folders; the client turns "no thumbnail for this file" into nil.
    public func thumbnail(for item: CloudFileItem, maxPixelSize: Int) async throws -> Data? {
        guard !item.isDirectory else { return nil }
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.thumbnail(path: item.path, maxPixelSize: maxPixelSize)
    }

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem]? {
        guard let client = apiClient else { throw CloudProviderError.notAuthenticated }
        return try await client.searchFiles(query: query, path: path)
    }

    // MARK: - Share links

    /// File Station's sharing API takes a password and an expiry date. It
    /// has no view-only mode — a sharing link is a download link.
    ///
    /// `list` enumerates the links this account owns (so an existing one can
    /// be found by path), and `edit` / `delete` change and withdraw a link by
    /// id, keeping its URL. Links other DSM users own aren't visible.
    public var shareLinkCapabilities: ShareLinkCapabilities {
        ShareLinkCapabilities(
            canCreate: true,
            canQueryExisting: true,
            canUpdate: true,
            canRemove: true,
            supportsPassword: true,
            supportsExpiry: true,
            supportsDownloadToggle: false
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

    // No storageQuota override: the DSM `SYNO.Core.Quota` API requires
    // admin permissions or DSM-version-specific endpoints that vary
    // across appliances. Falling through to the default nil impl keeps
    // the status bar quota segment hidden for this provider until we
    // can write a probe that works across DSM 6/7 with both
    // admin and standard accounts.

    // MARK: - Private

    private func restoreCredentials() {
        if let creds = KeychainService.load(key: keychainKey, as: SynologyDriveCredentials.self) {
            apiClient = SynologyDriveAPIClient(credentials: creds, trust: CertificatePins.trust(
                credentialKey: keychainKey,
                host: SynologyDriveAPIClient.host(from: creds.serverURL),
                allowSelfSigned: creds.allowSelfSignedCertificate
            ))
        }
    }
}
