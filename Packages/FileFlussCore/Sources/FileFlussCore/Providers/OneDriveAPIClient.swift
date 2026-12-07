import Foundation
import os
import Security
import CommonCrypto

private let oneDriveLog = Logger(subsystem: "com.rana.FileFluss", category: "oneDrive")

public struct OneDriveCredentials: Codable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date
    public let userEmail: String
}

public actor OneDriveAPIClient {
    // FileFluss app registration in Microsoft Entra ID (Azure AD). Configured
    // as a public/Native client with `http://localhost` registered for the
    // "Mobile and desktop" platform — Microsoft accepts any port on that URI,
    // which is what the loopback PKCE flow below relies on.
    static let clientId = "23eeca59-6b12-4ea7-8999-8d07e2af558e"
    static let scopes = "https://graph.microsoft.com/Files.ReadWrite.All https://graph.microsoft.com/User.Read offline_access"

    private(set) var credentials: OneDriveCredentials
    private let session: URLSession
    private let graphURL: String
    private let authURL = "https://login.microsoftonline.com/common/oauth2/v2.0"

    /// When a token refresh is in flight, concurrent callers must await
    /// the same Task rather than firing parallel POSTs. Actor isolation
    /// alone doesn't fix this because every `await` releases the actor.
    private var inflightRefresh: Task<OneDriveCredentials, Error>?

    public init(credentials: OneDriveCredentials) {
        self.init(credentials: credentials, session: URLSession(configuration: URLSessionConfiguration.fileTransfer()))
    }

    /// The session and Graph host are injectable so tests can answer
    /// requests from a script.
    init(credentials: OneDriveCredentials, session: URLSession, graphHost: String = "graph.microsoft.com") {
        self.credentials = credentials
        self.session = session
        self.graphURL = "https://\(graphHost)/v1.0"
    }

    // MARK: - OAuth2 (Loopback Redirect with PKCE)

    /// URL scheme the iOS host registers in Info.plist so
    /// ASWebAuthenticationSession's redirect lands back in the app.
    /// Ignored by the macOS loopback authenticator.
    public static let oauthCallbackScheme = "filefluss-oauth"

    public static func startOAuthFlow() async throws -> OneDriveCredentials {
        let codeVerifier = generateCodeVerifier()
        let codeChallenge = generateCodeChallenge(from: codeVerifier)
        let expectedState = generateState()

        let result = try await OAuthSession.authenticate(
            callbackURLScheme: oauthCallbackScheme
        ) { redirectURI in
            var components = URLComponents(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
            components.queryItems = [
                URLQueryItem(name: "client_id", value: clientId),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "response_mode", value: "query"),
                URLQueryItem(name: "scope", value: scopes),
                URLQueryItem(name: "code_challenge", value: codeChallenge),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "prompt", value: "select_account"),
                URLQueryItem(name: "state", value: expectedState),
            ]
            return components.url!
        }

        let callbackParams = URLComponents(url: result.callbackURL, resolvingAgainstBaseURL: false)?.queryItems
        let returnedState = callbackParams?.first(where: { $0.name == "state" })?.value
        guard returnedState == expectedState else {
            oneDriveLog.error("[OneDrive] OAuth state mismatch — rejecting callback")
            throw CloudProviderError.unauthorized
        }
        if let errorParam = callbackParams?.first(where: { $0.name == "error" })?.value {
            oneDriveLog.error("[OneDrive] OAuth error: \(errorParam)")
            throw CloudProviderError.unauthorized
        }
        guard let code = callbackParams?.first(where: { $0.name == "code" })?.value else {
            throw CloudProviderError.invalidResponse
        }
        return try await exchangeCodeForTokens(code: code, codeVerifier: codeVerifier, redirectURI: result.redirectURI)
    }

    private static func exchangeCodeForTokens(code: String, codeVerifier: String, redirectURI: String) async throws -> OneDriveCredentials {
        let url = URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let encode = { (s: String) -> String in
            s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
        }
        let bodyParams = [
            "client_id=\(encode(clientId))",
            "scope=\(encode(scopes))",
            "code=\(encode(code))",
            "redirect_uri=\(encode(redirectURI))",
            "grant_type=authorization_code",
            "code_verifier=\(encode(codeVerifier))",
        ].joined(separator: "&")
        request.httpBody = bodyParams.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            oneDriveLog.error("[OneDrive] Token exchange failed: HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            throw CloudProviderError.invalidCredentials
        }

        let tokenResponse = try JSONDecoder().decode(TokenResponse.self, from: data)
        let expiresAt = Date().addingTimeInterval(TimeInterval(tokenResponse.expires_in))

        let email = try await fetchUserEmail(accessToken: tokenResponse.access_token)
        oneDriveLog.info("[OneDrive] Authenticated as \(email, privacy: .public)")

        return OneDriveCredentials(
            accessToken: tokenResponse.access_token,
            refreshToken: tokenResponse.refresh_token ?? "",
            expiresAt: expiresAt,
            userEmail: email
        )
    }

    // MARK: - PKCE

    private static func generateCodeVerifier() -> String {
        let chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
        return String((0..<64).map { _ in chars.randomElement()! })
    }

    private static func generateCodeChallenge(from verifier: String) -> String {
        let data = Data(verifier.utf8)
        var hash = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { buffer in
            _ = CC_SHA256(buffer.baseAddress, CC_LONG(data.count), &hash)
        }
        return Data(hash)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Cryptographically random opaque value for the OAuth `state`
    /// parameter — used to bind the authorize request to its callback and
    /// reject auth codes the user didn't initiate.
    private static func generateState() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func fetchUserEmail(accessToken: String) async throws -> String {
        let url = URL(string: "https://graph.microsoft.com/v1.0/me")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return "Unknown"
        }

        struct UserResponse: Decodable {
            let displayName: String?
            let mail: String?
            let userPrincipalName: String?
        }

        let user = try JSONDecoder().decode(UserResponse.self, from: data)
        return user.displayName ?? user.mail ?? user.userPrincipalName ?? "Unknown"
    }

    public func refreshTokenIfNeeded() async throws -> OneDriveCredentials {
        if let inflight = inflightRefresh {
            return try await inflight.value
        }
        guard Date() >= credentials.expiresAt.addingTimeInterval(-60) else {
            return credentials
        }
        return try await startRefresh()
    }

    /// Force a refresh regardless of the cached `expiresAt`. Used after a
    /// 401 from a Graph call — Microsoft can invalidate access tokens
    /// server-side before our local expiry kicks in.
    private func forceRefresh() async throws -> OneDriveCredentials {
        if let inflight = inflightRefresh {
            return try await inflight.value
        }
        return try await startRefresh()
    }

    private func startRefresh() async throws -> OneDriveCredentials {
        guard !credentials.refreshToken.isEmpty else {
            throw CloudProviderError.notAuthenticated
        }
        let task = Task<OneDriveCredentials, Error> { [self] in
            try await self.performTokenRefresh()
        }
        inflightRefresh = task
        do {
            let creds = try await task.value
            inflightRefresh = nil
            return creds
        } catch {
            inflightRefresh = nil
            throw error
        }
    }

    private func performTokenRefresh() async throws -> OneDriveCredentials {
        let url = URL(string: "\(authURL)/token")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        let body = "client_id=\(Self.clientId)&grant_type=refresh_token&refresh_token=\(credentials.refreshToken)&scope=\(Self.scopes.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? Self.scopes)"
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            oneDriveLog.error("[OneDrive] Token refresh failed: HTTP \(http?.statusCode ?? 0)")
            throw CloudProviderError.notAuthenticated
        }

        let tokenResponse = try JSONDecoder().decode(TokenResponse.self, from: data)
        let newCreds = OneDriveCredentials(
            accessToken: tokenResponse.access_token,
            refreshToken: tokenResponse.refresh_token ?? credentials.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokenResponse.expires_in)),
            userEmail: credentials.userEmail
        )
        credentials = newCreds
        return newCreds
    }

    // MARK: - File Operations

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        let endpoint: String
        if path == "/" || path.isEmpty {
            endpoint = "/me/drive/root/children"
        } else {
            let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            endpoint = "/me/drive/root:\(encodedPath):/children"
        }

        var response: GraphListResponse = try await graphRequest(.get, path: endpoint, queryItems: [
            URLQueryItem(name: "$top", value: "1000"),
            URLQueryItem(name: "$orderby", value: "name asc"),
        ])
        var all = response.value
        while let nextURL = response.nextLink {
            response = try await graphRequestAbsolute(url: nextURL)
            all.append(contentsOf: response.value)
        }

        return all.map { $0.toCloudFileItem(parentPath: path) }
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath
        let endpoint = "/me/drive/root:\(encodedPath):/content"

        let url = URL(string: "\(graphURL)\(endpoint)")!
        var request = URLRequest(url: url)
        let creds = try await refreshTokenIfNeeded()
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")

        let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
        // URLSession follows the redirect to the file itself, so a 3xx here
        // means there's no file, only a page to save in its place.
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            let http = response as? HTTPURLResponse
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }
        try FileSystemService.placeDownload(from: tempURL, at: localURL)
    }

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let fileSize = try FileChunkReader.size(of: localURL)
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let modDate = attrs?[.modificationDate] as? Date
        let createdDate = attrs?[.creationDate] as? Date

        // Files up to 4MB use simple upload; larger files use upload session
        if fileSize <= 4_000_000 {
            let fileData = try Data(contentsOf: localURL)
            try await simpleUpload(data: fileData, remotePath: encodedPath, onBytes: onBytes)
        } else {
            try await largeFileUpload(from: localURL, fileSize: fileSize, remotePath: encodedPath, modDate: modDate, createdDate: createdDate, onBytes: onBytes)
        }

        // OneDrive has no upload-time parameter for simple uploads, so we PATCH
        // the fileSystemInfo afterwards. For large uploads we pass the info via
        // the upload session, but a follow-up PATCH is still a no-op if ignored.
        if modDate != nil || createdDate != nil {
            try? await patchFileSystemInfo(remotePath: encodedPath, modDate: modDate, createdDate: createdDate)
        }
    }

    private func patchFileSystemInfo(remotePath: String, modDate: Date?, createdDate: Date?) async throws {
        let endpoint = "/me/drive/root:\(remotePath):"
        let url = URL(string: "\(graphURL)\(endpoint)")!
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        let creds = try await refreshTokenIfNeeded()
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var info: [String: String] = [:]
        if let modDate { info["lastModifiedDateTime"] = formatter.string(from: modDate) }
        if let createdDate { info["createdDateTime"] = formatter.string(from: createdDate) }
        request.httpBody = try JSONEncoder().encode(["fileSystemInfo": info])

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return }
    }

    private func simpleUpload(data: Data, remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let endpoint = "/me/drive/root:\(remotePath):/content"
        let url = URL(string: "\(graphURL)\(endpoint)")!
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        let creds = try await refreshTokenIfNeeded()
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let (responseData, response) = try await session.uploadReportingProgress(for: request, body: data, onBytes: onBytes)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            let bodyStr = String(data: responseData, encoding: .utf8) ?? ""
            oneDriveLog.error("[OneDrive] Upload failed: HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }
    }

    private func largeFileUpload(from localURL: URL, fileSize: Int, remotePath: String, modDate: Date?, createdDate: Date?, onBytes: ByteProgressHandler?) async throws {
        // The file this upload replaces, if any, so a lost answer to the
        // last chunk can be told from "nothing arrived" afterwards.
        let before = await destinationVersion(at: remotePath)

        // Create upload session
        let endpoint = "/me/drive/root:\(remotePath):/createUploadSession"
        let url = URL(string: "\(graphURL)\(endpoint)")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        let creds = try await refreshTokenIfNeeded()
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Timestamps are applied by the caller via patchFileSystemInfo after
        // upload. Including fileSystemInfo in the session payload caused HTTP
        // 400 on some file types (e.g. large MOV uploads).
        struct SessionItem: Encodable {
            let conflictBehavior: String
            enum CodingKeys: String, CodingKey {
                case conflictBehavior = "@microsoft.graph.conflictBehavior"
            }
        }
        struct SessionBody: Encodable {
            let item: SessionItem
        }
        request.httpBody = try JSONEncoder().encode(SessionBody(item: SessionItem(conflictBehavior: "replace")))

        let (sessionData, sessionResponse) = try await session.data(for: request)
        guard let http = sessionResponse as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = sessionResponse as? HTTPURLResponse
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }

        struct UploadSession: Decodable {
            let uploadUrl: String
        }
        let uploadSession = try JSONDecoder().decode(UploadSession.self, from: sessionData)
        guard let uploadURL = URL(string: uploadSession.uploadUrl) else {
            throw CloudProviderError.invalidResponse
        }

        // Upload in 10MB chunks, read from disk one at a time. Each goes on
        // from the session's nextExpectedRanges; a chunk that fails
        // (dropped connection, 5xx, 429) is resumed from what the session
        // says it still needs.
        let reader = try FileChunkReader(url: localURL)
        try await OneDriveResumableUpload.send(
            session: session,
            to: uploadURL,
            fileSize: fileSize,
            readChunk: { try reader.read(offset: $0, length: $1) },
            onBytes: onBytes,
            mapError: { Self.mapHTTPError(statusCode: $0) },
            sessionGone: {
                // The answer to the last chunk was lost: the upload landed if
                // the destination now holds a file of this size that isn't
                // the one that was there before.
                guard let after = await self.destinationVersion(at: remotePath) else { return false }
                return after.size == Int64(fileSize) && after.eTag != before?.eTag
            }
        )
    }

    /// What's at an (already percent-encoded) path: its eTag, which changes
    /// with every write, and its size. Nil when there's nothing there, or
    /// when asking fails.
    private func destinationVersion(at encodedPath: String) async -> (eTag: String, size: Int64)? {
        struct Version: Decodable {
            let eTag: String
            let size: Int64
        }
        // Asked quietly: a 404 here is the normal case for a new file.
        guard let url = URL(string: "\(graphURL)/me/drive/root:\(encodedPath):?$select=eTag,size"),
              let creds = try? await refreshTokenIfNeeded() else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let version = try? JSONDecoder().decode(Version.self, from: data) else { return nil }
        return (version.eTag, version.size)
    }

    public func deleteItem(at path: String) async throws {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let endpoint = "/me/drive/root:\(encodedPath):"
        try await graphRequestVoid(.delete, path: endpoint)
    }

    public func createFolder(at path: String) async throws {
        if (try? await getFileMetadata(at: path)) != nil { return }

        let parentPath = (path as NSString).deletingLastPathComponent
        let folderName = (path as NSString).lastPathComponent

        let endpoint: String
        if parentPath == "/" || parentPath.isEmpty {
            endpoint = "/me/drive/root/children"
        } else {
            let encodedParent = parentPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? parentPath
            endpoint = "/me/drive/root:\(encodedParent):/children"
        }

        struct CreateFolderBody: Encodable {
            let name: String
            let folder: FolderFacet
            // swiftlint:disable:next nesting
            struct FolderFacet: Encodable {}
            enum CodingKeys: String, CodingKey {
                case name, folder
                case conflictBehavior = "@microsoft.graph.conflictBehavior"
            }
            let conflictBehavior = "fail"
            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(name, forKey: .name)
                try container.encode(folder, forKey: .folder)
                try container.encode(conflictBehavior, forKey: .conflictBehavior)
            }
        }

        let body = CreateFolderBody(name: folderName, folder: .init())
        let _: GraphDriveItem = try await graphRequest(.post, path: endpoint, body: body)
    }

    public func renameItem(at path: String, to newName: String) async throws {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let endpoint = "/me/drive/root:\(encodedPath):"

        struct RenameBody: Encodable {
            let name: String
        }

        let _: GraphDriveItem = try await graphRequest(.patch, path: endpoint, body: RenameBody(name: newName))
    }

    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        // Microsoft Graph stores the client-visible mtime in
        // `fileSystemInfo.lastModifiedDateTime`. PATCHing the drive item
        // updates it without re-uploading content.
        let encodedPath = remotePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? remotePath
        let endpoint = "/me/drive/root:\(encodedPath):"

        struct FsInfo: Encodable { let lastModifiedDateTime: String }
        struct Body: Encodable { let fileSystemInfo: FsInfo }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let body = Body(fileSystemInfo: FsInfo(lastModifiedDateTime: formatter.string(from: date)))

        let _: GraphDriveItem = try await graphRequest(.patch, path: endpoint, body: body)
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let endpoint = "/me/drive/root:\(encodedPath):"
        let item: GraphDriveItem = try await graphRequest(.get, path: endpoint)
        let parentPath = (path as NSString).deletingLastPathComponent
        return item.toCloudFileItem(parentPath: parentPath)
    }

    public func folderSize(at path: String) async throws -> Int64 {
        // Get the folder item which includes a size property for the subtree
        let encodedPath: String
        if path == "/" || path.isEmpty {
            let item: GraphDriveItem = try await graphRequest(.get, path: "/me/drive/root")
            return item.size ?? 0
        } else {
            encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            let item: GraphDriveItem = try await graphRequest(.get, path: "/me/drive/root:\(encodedPath):")
            if let size = item.size, size > 0 {
                return size
            }
        }

        // Fallback: calculate recursively
        return try await calculateFolderSizeRecursively(path: path)
    }

    private func calculateFolderSizeRecursively(path: String) async throws -> Int64 {
        let items = try await listFolder(path: path)
        var total: Int64 = 0
        for item in items {
            if item.isDirectory {
                total += try await calculateFolderSizeRecursively(path: item.path)
            } else {
                total += item.size
            }
        }
        return total
    }

    public func userDisplayName() async throws -> String {
        let creds = try await refreshTokenIfNeeded()
        return creds.userEmail
    }

    /// Microsoft Graph `/me/drive/quota`. The `total` and `used` fields
    /// are documented as Int64 bytes; some tenants return `total == 0`
    /// for unlimited Education / Business plans, which we surface as
    /// `nil` so the status bar shows just the used figure.
    public func storageQuota() async throws -> CloudStorageQuota? {
        struct Drive: Decodable {
            let quota: Quota
            struct Quota: Decodable {
                let total: Int64?
                let used: Int64?
            }
        }
        let creds = try await refreshTokenIfNeeded()
        let url = URL(string: "\(graphURL)/me/drive?$select=quota")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        let drive = try JSONDecoder().decode(Drive.self, from: data)
        let total = (drive.quota.total ?? 0) > 0 ? drive.quota.total : nil
        return CloudStorageQuota(usedBytes: drive.quota.used ?? 0, totalBytes: total)
    }

    // MARK: - Share links

    /// The Permission object Graph answers `createLink` with. We only need
    /// the nested sharing link, plus the two fields that tell us what the
    /// service actually applied.
    private struct GraphPermission: Decodable {
        struct SharingLink: Decodable {
            let webUrl: String?
            let type: String?
            let scope: String?
        }
        /// Opaque permission id — the handle `DELETE .../permissions/{id}`
        /// needs. Present on every permission Graph returns.
        let id: String?
        let link: SharingLink?
        let hasPassword: Bool?
        let expirationDateTime: String?
    }

    /// `GET .../permissions` envelope. An item nobody shared comes back 200
    /// with an empty `value` array.
    private struct GraphPermissionList: Decodable {
        let value: [GraphPermission]
    }

    /// Creates an anonymous view link via `createLink` on the drive item.
    ///
    /// Resolves a remote path to its drive-item id.
    ///
    /// The sharing endpoints are addressed by *id*, not by path. Microsoft
    /// documents `/me/drive/items/{id}/createLink`, and the path-addressed
    /// form answers `accessDenied` on personal accounts even though reading
    /// and writing the same item by path work fine — which is exactly the
    /// failure this fixes.
    private func itemId(at path: String) async throws -> String {
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let item: GraphDriveItem = try await graphRequest(.get, path: "/me/drive/root:\(encodedPath):")
        return item.id
    }

    /// The item is addressed by path (`/me/drive/root:{path}:`) like every
    /// other call in this client, so there's no id round trip.
    ///
    /// Two failures are common and only explicable server-side: a tenant
    /// administrator can forbid anonymous links outright, and on consumer
    /// OneDrive a password or an expiry date needs a Microsoft 365
    /// subscription. Both come back as a Graph error whose `message` we
    /// pass through verbatim.
    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        let endpoint = "/me/drive/items/\(try await itemId(at: path))/createLink"
        guard let url = URL(string: "\(graphURL)\(endpoint)") else {
            throw CloudProviderError.invalidResponse
        }

        struct CreateLinkBody: Encodable {
            let type: String
            /// Omitted on the retry below, which lets the account apply its
            /// own default link type.
            let scope: String?
            let password: String?
            let expirationDateTime: String?
        }

        var expiration: String?
        if let expiry = options.expiry {
            // Graph wants "yyyy-MM-ddTHH:mm:ssZ".
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            expiration = formatter.string(from: expiry)
        }
        let password = (options.password?.isEmpty == false) ? options.password : nil
        // "view" + "anonymous" is the public read-only link. There is no
        // download toggle on a Graph sharing link, so `allowDownload` is
        // not represented here — `shareLinkCapabilities` hides the control.
        let body = CreateLinkBody(type: "view", scope: "anonymous", password: password, expirationDateTime: expiration)
        let encodedBody = try JSONEncoder().encode(body)

        // The body is passed in rather than captured: Swift 6 rejects
        // sending a mutable capture across the actor boundary.
        func send(forceRefreshFirst: Bool, payload: Data) async throws -> (Data, HTTPURLResponse) {
            let creds = forceRefreshFirst ? try await forceRefresh() : try await refreshTokenIfNeeded()
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = payload
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            return (data, http)
        }

        var (data, http) = try await send(forceRefreshFirst: false, payload: encodedBody)
        if http.statusCode == 401 {
            oneDriveLog.info("[OneDrive] POST createLink → 401, force-refreshing and retrying once")
            (data, http) = try await send(forceRefreshFirst: true, payload: encodedBody)
        }
        // Deliberately NO retry without `scope` here. Letting the account
        // pick its default turns a refused public link into a sign-in-only
        // link that looks identical in the UI — the user copies it, sends
        // it, and the recipient hits a Microsoft login. Failing with the
        // account's real objection is the honest outcome; "share with
        // specific people" is a different feature, not a silent substitute.
        // 201 for a newly minted link, 200 when an equivalent link this app
        // created already existed — both hand back the same Permission.
        guard http.statusCode == 200 || http.statusCode == 201 else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            oneDriveLog.error("[OneDrive] createLink → HTTP \(http.statusCode): \(bodyStr.prefix(500))")
            Self.logShareFailure(endpoint: endpoint, statusCode: http.statusCode, data: data)
            throw Self.shareHTTPError(statusCode: http.statusCode, data: data)
        }

        let permission = try JSONDecoder().decode(GraphPermission.self, from: data)
        SupportLogger.shared.log(
            "OneDrive createLink granted type=\(permission.link?.type ?? "?") scope=\(permission.link?.scope ?? "?")",
            category: "sharing"
        )
        guard let link = Self.shareLink(from: permission, requestedPassword: password != nil) else {
            throw CloudProviderError.invalidResponse
        }
        return link
    }

    /// Reads back the sharing link the item already has.
    ///
    /// Graph answers 200 with `{"value": []}` for an item that isn't shared —
    /// that empty collection is the "not shared" signal, and nil is returned.
    /// A 404 (item deleted) or 403 (no permission to read the collection)
    /// stays an error.
    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        do {
            guard let permission = try await sharingPermission(at: path) else { return nil }
            return Self.shareLink(from: permission, requestedPassword: false)
        } catch {
            // Personal accounts refuse to list an item's permissions
            // ("accessDenied") even when creating a link on the same item
            // works. Treat that as "can't tell" rather than an error: the
            // caller then offers to create a link, which succeeds, instead
            // of showing a failure for a lookup the user never asked for.
            if Self.isAccessDenied(error) {
                SupportLogger.shared.log(
                    "OneDrive won't list permissions for this item — treating it as not shared",
                    category: "sharing"
                )
                return nil
            }
            throw Self.shareError(error)
        }
    }

    /// True for Graph's "you may not do this" refusals, whatever wording
    /// they arrive in.
    static func isAccessDenied(_ error: Error) -> Bool {
        if case CloudProviderError.unauthorized = error { return true }
        if case CloudProviderError.commandFailed(let message) = error {
            let text = message.lowercased()
            return text.contains("accessdenied") || text.contains("access denied")
        }
        return false
    }

    /// Changes an existing link's settings.
    ///
    /// Graph has no "edit this link" call: `createLink` with different
    /// settings hands the *existing* permission straight back instead of
    /// applying them. So the only way to change a password or an expiry is to
    /// revoke the permission and mint a new one — which changes the URL, and
    /// the returned link says so.
    ///
    /// The revoke happens first, so a failure in the create step leaves the
    /// item unshared rather than half-updated; the thrown error is Graph's own
    /// message, and the user can share again from scratch.
    public func updateShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        let existing: GraphPermission?
        do {
            existing = try await sharingPermission(at: path)
            if let permissionId = existing?.id {
                try await deleteSharingPermission(at: path, permissionId: permissionId)
            }
        } catch {
            if Self.isAccessDenied(error) {
                throw CloudProviderError.commandFailed(L10n.text("This Microsoft account doesn't allow apps to change a file's existing link. Open the file in OneDrive on the web to change or remove it."))
            }
            throw Self.shareError(error)
        }
        let fresh = try await createShareLink(at: path, options: options)
        // Nothing was revoked, so nothing changed under the recipient's feet.
        guard existing != nil else { return fresh }

        let urlChanged = L10n.text("OneDrive can't change a link's settings in place, so the previous link was revoked and a new one created — the old address no longer works.")
        return CloudShareLink(
            url: fresh.url,
            directDownloadURL: fresh.directDownloadURL,
            expiresAt: fresh.expiresAt,
            hasPassword: fresh.hasPassword,
            note: [fresh.note, urlChanged].compactMap { $0 }.joined(separator: " ")
        )
    }

    /// Withdraws the link by deleting its permission.
    public func removeShareLink(at path: String) async throws {
        let permission: GraphPermission?
        do {
            permission = try await sharingPermission(at: path)
        } catch {
            // Withdrawing needs the permission's id, and the id can only
            // come from the listing this account refuses. Say what the user
            // can actually do about it instead of repeating "access denied".
            if Self.isAccessDenied(error) {
                throw CloudProviderError.commandFailed(L10n.text("This Microsoft account doesn't allow apps to manage a file's existing links. Open the file in OneDrive on the web and remove the link there."))
            }
            throw Self.shareError(error)
        }
        guard let permissionId = permission?.id else {
            throw CloudProviderError.commandFailed(L10n.text("This item doesn't have a public link."))
        }
        do {
            try await deleteSharingPermission(at: path, permissionId: permissionId)
        } catch {
            if Self.isAccessDenied(error) {
                throw CloudProviderError.commandFailed(L10n.text("This Microsoft account doesn't allow apps to remove an existing link. Open the file in OneDrive on the web and remove the link there."))
            }
            throw Self.shareError(error)
        }
    }

    /// The item's anonymous ("anyone with the link") permission, or nil when
    /// it has none.
    ///
    /// Falls back to any permission that carries a `link`, so a link a tenant
    /// policy narrowed to `organization` is still found — the user can see and
    /// withdraw it rather than being told the item isn't shared. Permissions
    /// granted to named people have no `link` and are never touched.
    private func sharingPermission(at path: String) async throws -> GraphPermission? {
        let list: GraphPermissionList = try await graphRequest(
            .get,
            path: "/me/drive/items/\(try await itemId(at: path))/permissions"
        )
        let linkPermissions = list.value.filter { $0.link != nil }
        return linkPermissions.first { $0.link?.scope?.lowercased() == "anonymous" } ?? linkPermissions.first
    }

    private func deleteSharingPermission(at path: String, permissionId: String) async throws {
        let encodedId = permissionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? permissionId
        try await graphRequestVoid(.delete, path: "/me/drive/items/\(try await itemId(at: path))/permissions/\(encodedId)")
    }

    /// Maps a Graph Permission onto our own type. Nil when it carries no
    /// usable link URL, which callers treat as an invalid response.
    private static func shareLink(
        from permission: GraphPermission,
        requestedPassword: Bool
    ) -> CloudShareLink? {
        guard let raw = permission.link?.webUrl, let shareURL = URL(string: raw) else { return nil }

        // A tenant that only allows internal sharing normally rejects the
        // request outright, but if it instead hands back a narrower scope
        // the link isn't public and the user needs to know.
        var note: String?
        let scope = permission.link?.scope?.lowercased()
        let isPublic = (scope == nil) || scope == "anonymous"
        if !isPublic {
            // Name the type Microsoft actually granted: "users" means only
            // named people, "organization" means signed-in colleagues. Both
            // show the recipient a sign-in page.
            let granted = [permission.link?.type, permission.link?.scope]
                .compactMap { $0 }
                .joined(separator: "/")
            note = L10n.format(
                "This link is not public: OneDrive granted it as \"%@\", so opening it asks for a Microsoft sign-in.",
                granted.isEmpty ? "restricted" : granted
            )
        }

        return CloudShareLink(
            url: shareURL,
            // Graph exposes no public direct-download URL for an anonymous
            // link; `/content` needs an access token.
            directDownloadURL: nil,
            expiresAt: parseGraphDate(permission.expirationDateTime),
            hasPassword: permission.hasPassword ?? requestedPassword,
            isPublic: isPublic,
            note: note
        )
    }

    private static func parseGraphDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    // MARK: - Search

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem] {
        let endpoint: String
        if let path, path != "/" {
            let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            endpoint = "/me/drive/root:\(encodedPath):/search(q='\(query)')"
        } else {
            endpoint = "/me/drive/root/search(q='\(query)')"
        }

        let response: GraphListResponse = try await graphRequest(.get, path: endpoint, queryItems: [
            URLQueryItem(name: "$top", value: "100"),
        ])

        return response.value.map { $0.toCloudFileItem(parentPath: "/") }
    }

    // MARK: - HTTP

    private enum HTTPMethod: String {
        case get = "GET"
        case post = "POST"
        case put = "PUT"
        case patch = "PATCH"
        case delete = "DELETE"
    }

    /// Follows an absolute URL (e.g. Graph's `@odata.nextLink`) with auth refresh.
    private func graphRequestAbsolute<T: Decodable>(url absoluteURL: String) async throws -> T {
        guard let url = URL(string: absoluteURL) else {
            throw CloudProviderError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let creds = try await refreshTokenIfNeeded()
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CloudProviderError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            oneDriveLog.error("[OneDrive] GET \(absoluteURL) → HTTP \(http.statusCode): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func graphRequest<T: Decodable>(_ method: HTTPMethod, path: String, queryItems: [URLQueryItem] = [], body: (any Encodable)? = nil) async throws -> T {
        var components = URLComponents(string: "\(graphURL)\(path)")!
        if !queryItems.isEmpty {
            components.queryItems = (components.queryItems ?? []) + queryItems
        }

        guard let url = components.url else {
            throw CloudProviderError.invalidResponse
        }
        let encodedBody: Data?
        if let body {
            encodedBody = try JSONEncoder().encode(body)
        } else {
            encodedBody = nil
        }

        func send(forceRefreshFirst: Bool) async throws -> (Data, HTTPURLResponse) {
            let creds = forceRefreshFirst ? try await forceRefresh() : try await refreshTokenIfNeeded()
            var request = URLRequest(url: url)
            request.httpMethod = method.rawValue
            request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
            if let encodedBody {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = encodedBody
            }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            return (data, http)
        }

        var (data, http) = try await send(forceRefreshFirst: false)
        if http.statusCode == 401 {
            oneDriveLog.info("[OneDrive] \(method.rawValue) \(path) → 401, force-refreshing and retrying once")
            (data, http) = try await send(forceRefreshFirst: true)
        }
        guard (200...299).contains(http.statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            oneDriveLog.error("[OneDrive] \(method.rawValue) \(path) → HTTP \(http.statusCode): \(bodyStr.prefix(500))")
            if path.contains("/permissions") || path.contains("/createLink") {
                Self.logShareFailure(endpoint: "\(method.rawValue) \(path)", statusCode: http.statusCode, data: data)
            }
            if let message = Self.parseGraphErrorMessage(from: data), !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }

        return try JSONDecoder().decode(T.self, from: data)
    }

    private func graphRequestVoid(_ method: HTTPMethod, path: String) async throws {
        let components = URLComponents(string: "\(graphURL)\(path)")!
        guard let url = components.url else {
            throw CloudProviderError.invalidResponse
        }

        func send(forceRefreshFirst: Bool) async throws -> (Data, HTTPURLResponse) {
            let creds = forceRefreshFirst ? try await forceRefresh() : try await refreshTokenIfNeeded()
            var request = URLRequest(url: url)
            request.httpMethod = method.rawValue
            request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            return (data, http)
        }

        var (data, http) = try await send(forceRefreshFirst: false)
        if http.statusCode == 401 {
            oneDriveLog.info("[OneDrive] \(method.rawValue) \(path) → 401, force-refreshing and retrying once")
            (data, http) = try await send(forceRefreshFirst: true)
        }
        // 204 No Content is expected for DELETE
        guard (200...299).contains(http.statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            oneDriveLog.error("[OneDrive] \(method.rawValue) \(path) → HTTP \(http.statusCode): \(bodyStr.prefix(500))")
            if path.contains("/permissions") || path.contains("/createLink") {
                Self.logShareFailure(endpoint: "\(method.rawValue) \(path)", statusCode: http.statusCode, data: data)
            }
            if let message = Self.parseGraphErrorMessage(from: data), !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
    }

    /// Decodes Graph's error envelope: `{ "error": { "code": …, "message": … } }`.
    /// The message is the only place the real cause shows up (tenant sharing
    /// policy, plan requirements), so callers that can surface it should.
    private static func parseGraphErrorMessage(from data: Data?) -> String? {
        // "Access denied" on its own is unactionable; Graph's `code` and
        // innerError say which rule was hit.
        struct DetailedGraphError: Decodable {
            struct Inner: Decodable {
                let code: String?
                let message: String?
            }
            struct Payload: Decodable {
                let code: String?
                let message: String?
                let innerError: Inner?
            }
            let error: Payload
        }
        if let data,
           let detailed = try? JSONDecoder().decode(DetailedGraphError.self, from: data) {
            var parts: [String] = []
            if let message = detailed.error.message, !message.isEmpty { parts.append(message) }
            let codes = [detailed.error.code, detailed.error.innerError?.code]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
            if !codes.isEmpty { parts.append("(\(codes.joined(separator: " / ")))") }
            if let innerMessage = detailed.error.innerError?.message,
               !innerMessage.isEmpty,
               innerMessage != detailed.error.message {
                parts.append(innerMessage)
            }
            if !parts.isEmpty { return parts.joined(separator: " ") }
        }
        return legacyGraphErrorMessage(from: data)
    }

    private static func legacyGraphErrorMessage(from data: Data?) -> String? {
        guard let data else { return nil }
        struct GraphError: Decodable {
            struct Detail: Decodable {
                let code: String?
                let message: String?
            }
            let error: Detail?
        }
        guard let parsed = try? JSONDecoder().decode(GraphError.self, from: data) else { return nil }
        if let message = parsed.error?.message, !message.isEmpty { return message }
        return parsed.error?.code
    }

    /// Error mapping for the sharing calls. Graph answers "you may not
    /// create this link" with 403, which the generic mapping turns into
    /// `.unauthorized` — i.e. "sign in again", which is both wrong and
    /// useless when reading and downloading plainly still work. Anonymous
    /// links are commonly switched off by an administrator, and some
    /// business tenants only allow links for people inside the organisation.
    /// Records a rejected sharing call in the support log: endpoint, status
    /// and Graph's whole response. "Access denied" alone doesn't say whether
    /// the account, the item or the request is at fault.
    static func logShareFailure(endpoint: String, statusCode: Int, data: Data?) {
        let body = data.flatMap { String(data: $0.prefix(1500), encoding: .utf8) } ?? "<no body>"
        SupportLogger.shared.log(
            "OneDrive sharing refused — \(endpoint) → HTTP \(statusCode): \(body)",
            category: "sharing",
            level: .error
        )
    }

    static func shareHTTPError(statusCode: Int, data: Data?) -> CloudProviderError {
        if let message = parseGraphErrorMessage(from: data), !message.isEmpty {
            return .commandFailed(message)
        }
        switch statusCode {
        case 401: return .notAuthenticated
        case 403:
            return .commandFailed(L10n.text("OneDrive refused to create a public link for this file. Sharing by link can be switched off for an account, and business accounts often allow links only for people inside the organisation."))
        default: return mapHTTPError(statusCode: statusCode)
        }
    }

    /// Re-maps an error thrown by the generic helpers for a sharing call.
    static func shareError(_ error: Error) -> Error {
        switch error {
        case CloudProviderError.unauthorized:
            return shareHTTPError(statusCode: 403, data: nil)
        default:
            return error
        }
    }

    private static func mapHTTPError(statusCode: Int) -> CloudProviderError {
        switch statusCode {
        case 401: return .notAuthenticated
        case 403: return .unauthorized
        case 404: return .notFound(L10n.text("Resource not found"))
        case 429: return .rateLimited
        case 507: return .quotaExceeded
        default: return .serverError(statusCode)
        }
    }
}

// MARK: - Thumbnails

extension OneDriveAPIClient {
    /// The service's preview of a file, or nil when OneDrive has none.
    /// Graph answers `…/thumbnails/0/{size}/content` with a redirect to the
    /// image, which URLSession follows, as it does for downloads.
    public func thumbnail(itemId: String, path: String, maxPixelSize: Int) async throws -> Data? {
        let item: String
        if let id = Self.graphItemId(fromItemId: itemId),
           let encodedId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
            item = "/me/drive/items/\(encodedId)"
        } else {
            let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
            item = "/me/drive/root:\(encodedPath):"
        }

        let size = Self.thumbnailSize(forMaxPixelSize: maxPixelSize)
        switch try await thumbnailContent(at: "\(item)/thumbnails/0/\(size)/content") {
        case .image(let data):
            return data
        case .none:
            return nil
        case .refused:
            // Custom sizes are made on request; should one be turned down,
            // the standard size Graph keeps ready is asked for once.
            let fallback = Self.standardThumbnailSize(forMaxPixelSize: maxPixelSize)
            if case .image(let data) = try await thumbnailContent(at: "\(item)/thumbnails/0/\(fallback)/content") {
                return data
            }
            return nil
        }
    }

    /// The listed item's Graph id. Listings build ids as "f" plus the item
    /// id for files ("d" for folders), and the id works even where the path
    /// doesn't, as for search results, which carry no real parent path.
    static func graphItemId(fromItemId itemId: String) -> String? {
        guard itemId.hasPrefix("f"), itemId.count > 1 else { return nil }
        return String(itemId.dropFirst())
    }

    /// A custom size bounded by a square box, `c{n}x{n}`: Graph fits the
    /// preview inside it and keeps the aspect ratio, so the longer edge is
    /// about the tile's size. Kept between Graph's small (96) and large
    /// (800) standard sizes.
    static func thumbnailSize(forMaxPixelSize maxPixelSize: Int) -> String {
        let edge = min(max(maxPixelSize, 96), 800)
        return "c\(edge)x\(edge)"
    }

    /// The smallest of Graph's standard sizes (longer edge 96, 176 or 800)
    /// that still covers the tile, so the caller only ever scales down.
    static func standardThumbnailSize(forMaxPixelSize maxPixelSize: Int) -> String {
        switch maxPixelSize {
        case ...96: return "small"
        case ...176: return "medium"
        default: return "large"
        }
    }

    private enum ThumbnailContent {
        case image(Data)
        /// The item has no preview, or what came back wasn't one.
        case none
        /// A 400 or 404, which says either that the item has no preview or
        /// that this size can't be made; worth one try at another size.
        case refused
    }

    private func thumbnailContent(at path: String) async throws -> ThumbnailContent {
        guard let url = URL(string: "\(graphURL)\(path)") else { throw CloudProviderError.invalidResponse }

        func send(forceRefreshFirst: Bool) async throws -> (Data, HTTPURLResponse) {
            let creds = forceRefreshFirst ? try await forceRefresh() : try await refreshTokenIfNeeded()
            var request = URLRequest(url: url)
            request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            return (data, http)
        }

        var (data, http) = try await send(forceRefreshFirst: false)
        if http.statusCode == 401 {
            (data, http) = try await send(forceRefreshFirst: true)
        }
        switch http.statusCode {
        case 200...299:
            let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            guard !data.isEmpty, type.isEmpty || type.hasPrefix("image/") else { return .none }
            return .image(data)
        case 400, 404:
            return .refused
        default:
            throw Self.mapHTTPError(statusCode: http.statusCode)
        }
    }
}

// MARK: - Thread-safe continuation wrapper

// MARK: - Microsoft Graph API Response Types

private struct TokenResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Int
    let token_type: String
}

struct GraphListResponse: Decodable {
    let value: [GraphDriveItem]
    let nextLink: String?

    private enum CodingKeys: String, CodingKey {
        case value
        case nextLink = "@odata.nextLink"
    }
}

struct GraphDriveItem: Decodable {
    let id: String
    let name: String
    let size: Int64?
    let lastModifiedDateTime: String?
    let folder: GraphFolder?
    let file: GraphFile?

    struct GraphFolder: Decodable {
        let childCount: Int?
    }

    struct GraphFile: Decodable {
        let mimeType: String?
        let hashes: GraphHashes?
    }

    struct GraphHashes: Decodable {
        let sha1Hash: String?
        let quickXorHash: String?
    }

    var isDirectory: Bool { folder != nil }

    public func toCloudFileItem(parentPath: String) -> CloudFileItem {
        let itemPath: String
        if parentPath == "/" {
            itemPath = "/\(name)"
        } else {
            itemPath = "\(parentPath)/\(name)"
        }

        let modDate: Date
        if let dateStr = lastModifiedDateTime {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            modDate = formatter.date(from: dateStr) ?? (ISO8601DateFormatter().date(from: dateStr) ?? Date.distantPast)
        } else {
            modDate = Date.distantPast
        }

        return CloudFileItem(
            id: isDirectory ? "d\(id)" : "f\(id)",
            name: name,
            path: itemPath,
            isDirectory: isDirectory,
            size: size ?? 0,
            modificationDate: modDate,
            checksum: file?.hashes?.sha1Hash ?? file?.hashes?.quickXorHash
        )
    }
}
