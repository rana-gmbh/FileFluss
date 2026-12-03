import Foundation
import Network
import os
import Security

private let googleLog = Logger(subsystem: "com.rana.FileFluss", category: "googleDrive")

public struct GoogleDriveCredentials: Codable, Sendable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresAt: Date
    public let userEmail: String
    public let displayName: String
    /// The user's own Google Cloud OAuth client this account signs in with,
    /// or nil for FileFluss's built-in one. Kept with the tokens because a
    /// refresh token only works with the client that issued it. Optional,
    /// so credentials saved before it existed still decode.
    public var oauthClient: GoogleOAuthClientConfig? = nil
}

/// A Google Cloud OAuth client of the user's own, of type "Desktop app".
///
/// FileFluss's own full-access client is unverified and has reached Google's
/// cap of 100 users. A client in the user's own Cloud project has a single
/// user, so it gets the full `drive` scope without an audit and without a
/// cap, and its API quota is the user's alone. Google doesn't treat a Desktop
/// client's secret as confidential (PKCE protects the code exchange), but it
/// is kept in the Keychain with the tokens all the same.
public struct GoogleOAuthClientConfig: Codable, Sendable, Equatable {
    public let clientId: String
    public let clientSecret: String

    public init(clientId: String, clientSecret: String) {
        self.clientId = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        self.clientSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every Google OAuth client ID ends in this.
    public static let clientIdSuffix = ".apps.googleusercontent.com"

    /// Whether `clientId` has the shape of a Google client ID: catches the
    /// project ID, or the secret, pasted into the wrong field before the
    /// browser opens on Google's "invalid_client" page.
    public static func looksLikeClientId(_ clientId: String) -> Bool {
        let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > clientIdSuffix.count
            && trimmed.hasSuffix(clientIdSuffix)
            && !trimmed.contains(where: \.isWhitespace)
    }

    /// Both values are there and the ID looks like one.
    public var isComplete: Bool {
        Self.looksLikeClientId(clientId) && !clientSecret.isEmpty
    }
}

public actor GoogleDriveAPIClient {
    // Google requires a separate OAuth client per platform. The macOS
    // client is a "Desktop application" type which only accepts loopback
    // (`http://127.0.0.1:<port>`) redirects, while the iOS client is an
    // "iOS application" type tied to the bundle ID with a Google-issued
    // reverse-DNS URL scheme. Desktop clients ship with a client secret;
    // iOS clients are public (PKCE-only, no secret).
    #if os(iOS)
    static let clientId = "682536313816-b4u25bsv7mfljajnm9rfg0hju0peai86.apps.googleusercontent.com"
    static let clientSecret: String? = nil
    #else
    static let clientId = "682536313816-j07jrk2kbff3sljb16vfal5soqs8vte9.apps.googleusercontent.com"
    static let clientSecret: String? = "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"
    #endif
    static let scopes = "https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/userinfo.profile https://www.googleapis.com/auth/userinfo.email"

    private(set) var credentials: GoogleDriveCredentials
    private let session: URLSession
    private let apiURL: String
    private let uploadURL: String
    private let tokenURL: URL

    /// When a token refresh is in flight, concurrent callers must await
    /// the same Task rather than firing parallel POSTs. Without this,
    /// two callers can both pass the expiry guard while the other is
    /// suspended in URLSession.data and both fire /token with the same
    /// refresh token — Google may invalidate one of them.
    private var inflightRefresh: Task<GoogleDriveCredentials, Error>?

    // Cache path → (file ID, mimeType) lookups to avoid repeated resolution
    private var pathIdCache: [String: CachedFile] = ["/" : CachedFile(id: "root", mimeType: "application/vnd.google-apps.folder")]

    /// Folder ids `createFolder` has created or confirmed live this session,
    /// so a cached folder is checked against Drive once, not per upload.
    private var confirmedFolderIds: Set<String> = []

    struct CachedFile {
        let id: String
        let mimeType: String
        /// The shared-drive ID this entry lives in, or nil for My Drive.
        /// Threaded through path resolution so listing/search queries scope
        /// to the correct corpus (Drive defaults to My Drive only).
        var driveId: String? = nil
    }

    // MARK: - Shared Drives

    /// Synthetic top-level folder that groups the user's Shared Drives,
    /// mirroring the "Shared drives" entry in Google Drive's own web UI.
    /// My Drive contents stay at the root so existing `/Foo` paths (favorites,
    /// sync rules) keep resolving; Shared Drives live under this reserved name.
    static let sharedDrivesFolderName = "Shared drives"
    /// Sentinel file ID for the synthetic container above. Never sent to the
    /// API — destructive ops on virtual nodes are rejected before any request.
    static let sharedDrivesSentinelId = "filefluss-shared-drives-root"

    struct SharedDrive: Sendable {
        let id: String
        let name: String
    }

    /// In-memory cache of the user's Shared Drives. Drives rarely change, so
    /// the cheap root-folder marker reuses this; the explicit "Shared drives"
    /// listing force-refreshes to stay current.
    private var sharedDrivesCache: [SharedDrive]?

    private static let googleWorkspaceMimeTypes: Set<String> = [
        "application/vnd.google-apps.document",
        "application/vnd.google-apps.spreadsheet",
        "application/vnd.google-apps.presentation",
        "application/vnd.google-apps.drawing",
    ]

    private static let exportMimeTypes: [String: String] = [
        "application/vnd.google-apps.document": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "application/vnd.google-apps.spreadsheet": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "application/vnd.google-apps.presentation": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        "application/vnd.google-apps.drawing": "application/pdf",
    ]

    private static let exportExtensions: [String: String] = [
        "application/vnd.google-apps.document": "docx",
        "application/vnd.google-apps.spreadsheet": "xlsx",
        "application/vnd.google-apps.presentation": "pptx",
        "application/vnd.google-apps.drawing": "pdf",
    ]

    public init(credentials: GoogleDriveCredentials) {
        self.init(credentials: credentials, session: URLSession(configuration: URLSessionConfiguration.fileTransfer()))
    }

    /// The session and hosts are injectable so tests can answer requests
    /// from a script.
    init(
        credentials: GoogleDriveCredentials,
        session: URLSession,
        apiHost: String = "www.googleapis.com",
        tokenHost: String = "oauth2.googleapis.com"
    ) {
        self.credentials = credentials
        self.session = session
        self.apiURL = "https://\(apiHost)/drive/v3"
        self.uploadURL = "https://\(apiHost)/upload/drive/v3"
        self.tokenURL = URL(string: "https://\(tokenHost)/token")!
    }

    // MARK: - OAuth2 (PKCE)

    /// URL scheme the iOS host registers in Info.plist so
    /// ASWebAuthenticationSession's redirect lands back in the app.
    /// Ignored by the macOS loopback authenticator. Google's iOS client
    /// type insists on the reverse-DNS form of the iOS client ID —
    /// arbitrary schemes are rejected at the authorize endpoint.
    #if os(iOS)
    public static let oauthCallbackScheme = "com.googleusercontent.apps.682536313816-b4u25bsv7mfljajnm9rfg0hju0peai86"
    #else
    public static let oauthCallbackScheme = "filefluss-oauth"
    #endif

    /// Signs in through the browser. `client` is the user's own OAuth
    /// client, or nil for FileFluss's. An own client must be a Desktop
    /// client, so it is for the macOS loopback sign-in only.
    public static func startOAuthFlow(client: GoogleOAuthClientConfig? = nil) async throws -> GoogleDriveCredentials {
        let authorizeClientId = client?.clientId ?? clientId
        let codeVerifier = generateCodeVerifier()
        let codeChallenge = generateCodeChallenge(from: codeVerifier)
        let expectedState = generateState()

        let result = try await OAuthSession.authenticate(
            callbackURLScheme: oauthCallbackScheme,
            // Google's iOS OAuth client type insists on a single-slash
            // redirect URI form (`<scheme>:/path`) — `<scheme>://callback`
            // gets rejected at the authorize endpoint with invalid_request.
            // macOS is on a Desktop client and ignores this argument.
            callbackPath: "/oauth2redirect"
        ) { redirectURI in
            var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
            components.queryItems = [
                URLQueryItem(name: "client_id", value: authorizeClientId),
                URLQueryItem(name: "redirect_uri", value: redirectURI),
                URLQueryItem(name: "response_type", value: "code"),
                URLQueryItem(name: "scope", value: scopes),
                URLQueryItem(name: "code_challenge", value: codeChallenge),
                URLQueryItem(name: "code_challenge_method", value: "S256"),
                URLQueryItem(name: "access_type", value: "offline"),
                URLQueryItem(name: "prompt", value: "consent"),
                URLQueryItem(name: "state", value: expectedState),
            ]
            return components.url!
        }

        let callbackParams = URLComponents(url: result.callbackURL, resolvingAgainstBaseURL: false)?.queryItems
        let returnedState = callbackParams?.first(where: { $0.name == "state" })?.value
        guard returnedState == expectedState else {
            googleLog.error("[Google] OAuth state mismatch — rejecting callback")
            throw CloudProviderError.unauthorized
        }
        if let errorParam = callbackParams?.first(where: { $0.name == "error" })?.value {
            googleLog.error("[Google] OAuth error: \(errorParam)")
            throw CloudProviderError.unauthorized
        }
        guard let code = callbackParams?.first(where: { $0.name == "code" })?.value else {
            throw CloudProviderError.invalidResponse
        }
        return try await exchangeCodeForTokens(code: code, codeVerifier: codeVerifier, redirectURI: result.redirectURI, client: client)
    }

    private static func exchangeCodeForTokens(code: String, codeVerifier: String, redirectURI: String, client: GoogleOAuthClientConfig?) async throws -> GoogleDriveCredentials {
        let url = URL(string: "https://oauth2.googleapis.com/token")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        // URL-encode all values to handle special characters (e.g. "/" in
        // auth code). `&`, `=` and `+` too: an own client's values are
        // pasted in by the user, and in a form body those three mean
        // something else.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let encode = { (s: String) -> String in
            s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
        }
        var paramList = [
            "code=\(encode(code))",
            "client_id=\(encode(client?.clientId ?? clientId))",
            "redirect_uri=\(encode(redirectURI))",
            "grant_type=authorization_code",
            "code_verifier=\(encode(codeVerifier))",
        ]
        // iOS clients are public (PKCE-only) and must not send a secret —
        // Google rejects the exchange if one is present on an iOS client.
        if let secret = client?.clientSecret ?? clientSecret {
            paramList.append("client_secret=\(encode(secret))")
        }
        let bodyParams = paramList.joined(separator: "&")
        request.httpBody = bodyParams.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        let bodyStr = String(data: data, encoding: .utf8) ?? ""
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            googleLog.error("[Google] Token exchange failed: HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            // The browser half of the sign-in only checks the client ID, so
            // a secret from another client, or mistyped, fails here.
            if client != nil, oauthErrorCode(in: data) == "invalid_client" {
                throw CloudProviderError.commandFailed(L10n.text("Google didn't accept this Client ID and Client Secret. Copy both again from the same OAuth client of type Desktop app."))
            }
            throw CloudProviderError.invalidCredentials
        }

        // The body of a token exchange IS the access and refresh token;
        // logging any prefix of it puts a live credential in the
        // system log, where a sysdiagnose would collect it.
        googleLog.info("[Google] Token exchange returned HTTP \(http.statusCode)")

        let tokenResponse = try JSONDecoder().decode(GoogleTokenResponse.self, from: data)
        let expiresAt = Date().addingTimeInterval(TimeInterval(tokenResponse.expires_in))

        googleLog.info("[Google] Token expires in \(tokenResponse.expires_in)s, scope: \(tokenResponse.scope ?? "none")")

        // Verify the token works by fetching user info
        let userInfo = try await fetchUserInfo(accessToken: tokenResponse.access_token)

        googleLog.info("[Google] Authenticated as \(userInfo.name ?? userInfo.email)")

        if client != nil {
            try await verifyDriveAccess(accessToken: tokenResponse.access_token, session: URLSession.shared)
        }

        return GoogleDriveCredentials(
            accessToken: tokenResponse.access_token,
            refreshToken: tokenResponse.refresh_token ?? "",
            expiresAt: expiresAt,
            userEmail: userInfo.email,
            displayName: userInfo.name ?? userInfo.email,
            oauthClient: client
        )
    }

    /// `error` of an OAuth error body (`{"error":"invalid_client",…}`).
    static func oauthErrorCode(in data: Data) -> String? {
        struct OAuthError: Decodable { let error: String? }
        return (try? JSONDecoder().decode(OAuthError.self, from: data))?.error
    }

    /// Asks Drive itself once, right after a sign-in with the user's own
    /// client. That sign-in succeeds even when their Cloud project doesn't
    /// have the Drive API turned on, or when they unticked Drive on Google's
    /// consent page, and the account would then fail on its first listing
    /// with a message nobody could act on. Here it fails with one they can.
    static func verifyDriveAccess(accessToken: String, session: URLSession, apiHost: String = "www.googleapis.com") async throws {
        var request = URLRequest(url: URL(string: "https://\(apiHost)/drive/v3/about?fields=user")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard !(200...299).contains(status) else { return }

        // An error body carries no token, so it is safe to log.
        let body = String(data: data, encoding: .utf8) ?? ""
        googleLog.error("[Google] Drive access check failed: HTTP \(status): \(body.prefix(500))")
        if body.contains("accessNotConfigured") || body.contains("SERVICE_DISABLED") {
            throw CloudProviderError.commandFailed(L10n.text("The Google Drive API isn't enabled in your Google Cloud project. Enable it, wait a minute, then connect again."))
        }
        if body.contains("insufficientPermissions") || body.contains("ACCESS_TOKEN_SCOPE_INSUFFICIENT") {
            throw CloudProviderError.commandFailed(L10n.text("FileFluss wasn't given access to your Google Drive. Connect again and allow access to Drive on Google's page."))
        }
        throw CloudProviderError.serverError(status)
    }

    private static func fetchUserInfo(accessToken: String) async throws -> GoogleUserInfo {
        let url = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return GoogleUserInfo(email: "Unknown", name: nil)
        }

        return try JSONDecoder().decode(GoogleUserInfo.self, from: data)
    }

    // MARK: - Token Refresh

    public func refreshTokenIfNeeded() async throws -> GoogleDriveCredentials {
        if let inflight = inflightRefresh {
            return try await inflight.value
        }
        guard Date() >= credentials.expiresAt.addingTimeInterval(-60) else {
            return credentials
        }
        return try await startRefresh()
    }

    /// Force a refresh regardless of the cached `expiresAt`. Used after a
    /// 401 from an API call — Google can invalidate access tokens server-side
    /// before our local expiry kicks in.
    private func forceRefresh() async throws -> GoogleDriveCredentials {
        if let inflight = inflightRefresh {
            return try await inflight.value
        }
        return try await startRefresh()
    }

    private func startRefresh() async throws -> GoogleDriveCredentials {
        guard !credentials.refreshToken.isEmpty else {
            throw CloudProviderError.notAuthenticated
        }
        let task = Task<GoogleDriveCredentials, Error> { [self] in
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

    private func performTokenRefresh() async throws -> GoogleDriveCredentials {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        // Form-encode: an own client's values are pasted in by the user.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+")
        let encode = { (s: String) -> String in s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s }
        // A refresh token only works with the client that issued it.
        let client = credentials.oauthClient
        var bodyParts = [
            "client_id=\(encode(client?.clientId ?? Self.clientId))",
            "refresh_token=\(encode(credentials.refreshToken))",
            "grant_type=refresh_token",
        ]
        // Public iOS clients have no secret — see startOAuthFlow's note.
        if let secret = client?.clientSecret ?? Self.clientSecret {
            bodyParts.append("client_secret=\(encode(secret))")
        }
        let body = bodyParts.joined(separator: "&")
        request.httpBody = body.data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            googleLog.error("[Google] Token refresh failed: HTTP \(http?.statusCode ?? 0)")
            throw CloudProviderError.notAuthenticated
        }

        let tokenResponse = try JSONDecoder().decode(GoogleTokenResponse.self, from: data)
        let newCreds = GoogleDriveCredentials(
            accessToken: tokenResponse.access_token,
            refreshToken: tokenResponse.refresh_token ?? credentials.refreshToken,
            expiresAt: Date().addingTimeInterval(TimeInterval(tokenResponse.expires_in)),
            userEmail: credentials.userEmail,
            displayName: credentials.displayName,
            oauthClient: credentials.oauthClient
        )
        credentials = newCreds
        return newCreds
    }

    public func userDisplayName() async throws -> String {
        credentials.displayName
    }

    /// Google Drive `about.get` with the `storageQuota` field. The
    /// returned `limit` is the total bytes allotted across Drive + Gmail
    /// + Photos; `usage` is the combined consumption. Workspace
    /// accounts with admin-set unlimited storage return no `limit`, in
    /// which case we surface usage only.
    public func storageQuota() async throws -> CloudStorageQuota? {
        struct About: Decodable {
            let storageQuota: Quota
            struct Quota: Decodable {
                let limit: String?
                let usage: String?
            }
        }
        let creds = try await refreshTokenIfNeeded()
        let url = URL(string: "\(apiURL)/about?fields=storageQuota")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }
        let about = try JSONDecoder().decode(About.self, from: data)
        // Limits/usage come back as strings to safely carry int64 values
        // beyond JS-safe-integer range (>2^53).
        let used = Int64(about.storageQuota.usage ?? "0") ?? 0
        let total = about.storageQuota.limit.flatMap(Int64.init)
        return CloudStorageQuota(usedBytes: used, totalBytes: total)
    }

    // MARK: - Shared Drives

    /// Lists the Shared Drives the authenticated user is a member of. Cached
    /// in memory; pass `forceRefresh: true` to bypass the cache.
    func listSharedDrives(forceRefresh: Bool = false) async throws -> [SharedDrive] {
        if !forceRefresh, let cached = sharedDrivesCache {
            return cached
        }

        struct DriveListResponse: Decodable {
            struct Drive: Decodable { let id: String; let name: String }
            let drives: [Drive]?
            let nextPageToken: String?
        }

        var result: [SharedDrive] = []
        var pageToken: String?
        repeat {
            var queryItems = [URLQueryItem(name: "pageSize", value: "100")]
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let response: DriveListResponse = try await apiRequest(.get, path: "/drives", queryItems: queryItems)
            result.append(contentsOf: (response.drives ?? []).map { SharedDrive(id: $0.id, name: $0.name) })
            pageToken = response.nextPageToken
        } while pageToken != nil

        sharedDrivesCache = result
        return result
    }

    /// Files-API query parameters that scope a request to the right corpus.
    /// `supportsAllDrives` declares the client understands shared drives (so
    /// shared-drive items aren't rejected). When `driveId` is set we also ask
    /// the API to include and scope to that drive's corpus; for My Drive
    /// (`nil`) we leave the corpus at its default so shared-drive items don't
    /// leak into the My Drive listing.
    private static func driveQueryItems(driveId: String?) -> [URLQueryItem] {
        var items = [URLQueryItem(name: "supportsAllDrives", value: "true")]
        if let driveId {
            items.append(URLQueryItem(name: "includeItemsFromAllDrives", value: "true"))
            items.append(URLQueryItem(name: "corpora", value: "drive"))
            items.append(URLQueryItem(name: "driveId", value: driveId))
        }
        return items
    }

    // MARK: - File Operations

    public func listFolder(path: String) async throws -> [CloudFileItem] {
        // Virtual "Shared drives" container: list the user's shared drives as
        // top-level folders rather than querying the files API.
        if path == "/\(Self.sharedDrivesFolderName)" {
            return try await listSharedDrivesAsFolders()
        }

        let wasCached = path != "/" && pathIdCache[path] != nil
        var cached = try await resolvePathToCachedFile(path)
        var allItems = try await listChildren(of: cached)

        // "'<id>' in parents" for a folder that no longer exists, or sits in
        // the trash, isn't an error — it is an empty result. A stale cached
        // id (the folder was deleted or recreated on the web) would make the
        // folder look empty and a Mirror from it delete the destination. So
        // an empty listing of a cached folder is confirmed before it counts.
        if allItems.isEmpty, wasCached {
            let live = try await liveFile(id: cached.id)
            if live == nil || live?.trashed == true {
                evictCacheSubtree(path)
                cached = try await resolvePathToCachedFile(path)
                allItems = try await listChildren(of: cached)
            }
        }
        let driveId = cached.driveId

        // Cache IDs and mimeTypes for resolved items, inheriting the drive scope.
        for file in allItems {
            let itemPath = path == "/" ? "/\(file.name)" : "\(path)/\(file.name)"
            pathIdCache[itemPath] = CachedFile(id: file.id, mimeType: file.mimeType, driveId: driveId)
        }

        var result = allItems.map { $0.toCloudFileItem(parentPath: path) }

        // Surface the synthetic "Shared drives" folder at the My Drive root,
        // but only when the user actually belongs to one or more shared drives.
        if path == "/" {
            let drives = (try? await listSharedDrives()) ?? []
            if !drives.isEmpty {
                result.append(Self.sharedDrivesContainerItem())
            }
        }

        return result
    }

    /// Every listed child of a folder, page by page.
    private func listChildren(of folder: CachedFile) async throws -> [GoogleDriveFile] {
        let folderId = folder.id
        let driveId = folder.driveId

        var allItems: [GoogleDriveFile] = []
        var pageToken: String?

        repeat {
            var queryItems = [
                URLQueryItem(name: "q", value: "'\(folderId)' in parents and trashed = false"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum)"),
                URLQueryItem(name: "pageSize", value: "1000"),
                URLQueryItem(name: "orderBy", value: "folder,name"),
            ]
            queryItems.append(contentsOf: Self.driveQueryItems(driveId: driveId))
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }

            let response: GoogleFileListResponse = try await apiRequest(.get, path: "/files", queryItems: queryItems)
            // Workspace documents under their exported names; Google types
            // that can't be downloaded are left out (see GoogleWorkspaceNaming).
            allItems.append(contentsOf: response.files.compactMap { $0.listed(exportExtensions: Self.exportExtensions) })
            pageToken = response.nextPageToken
        } while pageToken != nil

        return allItems
    }

    /// The shared drives the user belongs to, presented as folder items under
    /// "/Shared drives". Also primes the path cache so descending is one hop.
    private func listSharedDrivesAsFolders() async throws -> [CloudFileItem] {
        let drives = try await listSharedDrives(forceRefresh: true)
        var items: [CloudFileItem] = []
        for drive in drives {
            let drivePath = "/\(Self.sharedDrivesFolderName)/\(drive.name)"
            pathIdCache[drivePath] = CachedFile(id: drive.id, mimeType: "application/vnd.google-apps.folder", driveId: drive.id)
            items.append(CloudFileItem(
                id: "d\(drive.id)",
                name: drive.name,
                path: drivePath,
                isDirectory: true,
                size: 0,
                modificationDate: .distantPast,
                checksum: nil,
                symbolIconOverride: "externaldrive.fill",
                role: .driveRoot
            ))
        }
        return items
    }

    /// The synthetic top-level "Shared drives" folder item.
    private static func sharedDrivesContainerItem() -> CloudFileItem {
        CloudFileItem(
            id: "d\(sharedDrivesSentinelId)",
            name: sharedDrivesFolderName,
            path: "/\(sharedDrivesFolderName)",
            isDirectory: true,
            size: 0,
            modificationDate: .distantPast,
            checksum: nil,
            symbolIconOverride: "externaldrive.fill",
            role: .virtualContainer
        )
    }

    /// True for the synthetic "Shared drives" container and for a shared drive's
    /// own root. Neither can be created, renamed, or deleted through the file
    /// API — guarding here turns those into a clear error instead of an attempt
    /// to operate on (or destroy) an entire shared drive.
    private func isVirtualSharedDriveNode(_ path: String) -> Bool {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard components.first == Self.sharedDrivesFolderName else { return false }
        return components.count <= 2
    }

    public func downloadFile(remotePath: String, to localURL: URL) async throws {
        try await downloadFile(remotePath: remotePath, to: localURL, onBytes: nil)
    }

    public func downloadFile(remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        try await withResolved(remotePath) { cached in
            try await self.download(cached, remotePath: remotePath, to: localURL, onBytes: onBytes)
        }
    }

    private func download(_ cached: CachedFile, remotePath: String, to localURL: URL, onBytes: ByteProgressHandler?) async throws {
        let creds = try await refreshTokenIfNeeded()

        let url: URL
        var actualLocalURL = localURL
        if let exportMime = Self.exportMimeTypes[cached.mimeType] {
            // Google Workspace file — use export endpoint
            let encodedMime = exportMime.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? exportMime
            url = URL(string: "\(apiURL)/files/\(cached.id)/export?mimeType=\(encodedMime)&supportsAllDrives=true")!
            // A path that already carries the export extension (the name a
            // listing gives the document) is written exactly where asked;
            // only a bare document name gets the extension appended.
            if let ext = Self.exportExtensions[cached.mimeType],
               GoogleWorkspaceNaming.needsExtensionAppended(remotePath: remotePath, ext: ext) {
                actualLocalURL = localURL.appendingPathExtension(ext)
            }
            googleLog.debug("[Google] Exporting workspace file as \(exportMime) → .\(Self.exportExtensions[cached.mimeType] ?? "?")")
        } else {
            // Regular file — use alt=media
            url = URL(string: "\(apiURL)/files/\(cached.id)?alt=media&supportsAllDrives=true")!
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")

        let (tempURL, response) = try await session.downloadReportingProgress(for: request, onBytes: onBytes)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            let errorData = (try? Data(contentsOf: tempURL)) ?? Data()
            let bodyStr = String(data: errorData, encoding: .utf8) ?? ""
            googleLog.error("[Google] Download failed: HTTP \(http?.statusCode ?? 0): \(bodyStr.prefix(500))")
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0, responseBody: errorData)
        }
        try? FileManager.default.removeItem(at: actualLocalURL)
        try FileManager.default.moveItem(at: tempURL, to: actualLocalURL)
    }

    public func uploadFile(from localURL: URL, to remotePath: String) async throws {
        try await uploadFile(from: localURL, to: remotePath, onBytes: nil)
    }

    /// Builds a Drive v3 metadata JSON body, preserving modified/created times
    /// when available. Google accepts modifiedTime/createdTime in RFC3339
    /// format; omit fields whose value is nil.
    private static func buildMetadata(name: String?, parentId: String?, modDate: Date?, createdDate: Date?) -> String {
        var obj: [String: Any] = [:]
        if let name { obj["name"] = name }
        if let parentId { obj["parents"] = [parentId] }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if let modDate { obj["modifiedTime"] = formatter.string(from: modDate) }
        if let createdDate { obj["createdTime"] = formatter.string(from: createdDate) }
        if let data = try? JSONSerialization.data(withJSONObject: obj),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    public func uploadFile(from localURL: URL, to remotePath: String, onBytes: ByteProgressHandler?) async throws {
        let parentPath = (remotePath as NSString).deletingLastPathComponent
        let fileName = (remotePath as NSString).lastPathComponent
        // Can't drop files straight into the synthetic "Shared drives" node;
        // they belong inside a specific drive.
        guard parentPath != "/\(Self.sharedDrivesFolderName)" else { throw CloudProviderError.notImplemented }
        let parentWasCached = pathIdCache[parentPath] != nil
        var parentCached = try await resolvePathToCachedFile(parentPath)

        var existingId = try await existingFileId(for: remotePath, name: fileName, parent: parentCached)

        let fileSize = try FileChunkReader.size(of: localURL)
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let modDate = attrs?[.modificationDate] as? Date
        let createdDate = attrs?[.creationDate] as? Date

        func send(parentId: String, existingId: String?) async throws -> GoogleDriveFile {
            if fileSize <= 5_000_000 {
                let fileData = try Data(contentsOf: localURL)
                return try await simpleUpload(data: fileData, fileName: fileName, parentId: parentId, existingId: existingId, modDate: modDate, createdDate: createdDate, onBytes: onBytes)
            } else {
                return try await resumableUpload(from: localURL, fileSize: fileSize, fileName: fileName, parentId: parentId, existingId: existingId, modDate: modDate, createdDate: createdDate, onBytes: onBytes)
            }
        }

        let uploaded: GoogleDriveFile
        do {
            uploaded = try await send(parentId: parentCached.id, existingId: existingId)
        } catch CloudProviderError.notFound {
            // A replaced file's id or a cached parent's id went stale (the
            // item was deleted on the web). Before this, every later upload
            // to the path failed the same way until the app restarted.
            // Forget both, look again, and upload once more — as a new file
            // if nothing is there now.
            googleLog.info("[Google] upload target or parent id is gone; looking them up again")
            evictCacheSubtree(remotePath)
            if parentWasCached {
                evictCacheSubtree(parentPath)
                parentCached = try await resolvePathToCachedFile(parentPath)
            }
            existingId = try? await findFileId(parentId: parentCached.id, name: fileName, driveId: parentCached.driveId)
            uploaded = try await send(parentId: parentCached.id, existingId: existingId)
        }

        // Cache the uploaded file's ID so subsequent replace/delete don't need
        // to re-query Drive (avoiding index-lag races). Inherit the parent's
        // drive scope so a shared-drive file stays corpus-scoped.
        pathIdCache[remotePath] = CachedFile(id: uploaded.id, mimeType: uploaded.mimeType, driveId: parentCached.driveId)

        // When replacing an existing file, Drive's upload endpoint rejects
        // PATCH bodies that include modifiedTime/createdTime (HTTP 403). Apply
        // timestamps via a separate metadata-only PATCH instead.
        if existingId != nil, (modDate != nil || createdDate != nil) {
            try? await patchFileTimestamps(fileId: uploaded.id, modDate: modDate, createdDate: createdDate)
        }
    }

    /// Public path-keyed wrapper around `patchFileTimestamps` so callers
    /// outside the upload path (clipboard paste, drag-drop) can preserve
    /// the source's mtime on a cross-source copy.
    public func setModificationDate(at remotePath: String, to date: Date) async throws {
        try await withResolved(remotePath) { cached in
            try await self.patchFileTimestamps(fileId: cached.id, modDate: date, createdDate: nil)
        }
    }

    private func patchFileTimestamps(fileId: String, modDate: Date?, createdDate: Date?) async throws {
        let creds = try await refreshTokenIfNeeded()
        guard let url = URL(string: "\(apiURL)/files/\(fileId)?supportsAllDrives=true") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "PATCH"
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var obj: [String: Any] = [:]
        if let modDate { obj["modifiedTime"] = formatter.string(from: modDate) }
        if let createdDate { obj["createdTime"] = formatter.string(from: createdDate) }
        request.httpBody = try JSONSerialization.data(withJSONObject: obj)

        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            googleLog.debug("[Google] Timestamp PATCH ignored: HTTP \(http?.statusCode ?? 0)")
            return
        }
    }

    /// The id an upload to `remotePath` replaces, or nil to create a file.
    ///
    /// A cached id is preferred — a Drive query for a just-uploaded file can
    /// miss through index lag and the next replace would POST a duplicate —
    /// but it is checked first. Listings only ever add to the cache, so the
    /// id may be of a file since deleted on the web (every PATCH would fail),
    /// trashed (the PATCH would succeed *into the trash* and the sync never
    /// converge) or moved to another folder (the PATCH would overwrite it
    /// there). Any of those makes the cached id absent. A Google document is
    /// never overwritten with bytes either.
    private func existingFileId(for remotePath: String, name: String, parent: CachedFile) async throws -> String? {
        if let cached = pathIdCache[remotePath], !GoogleWorkspaceNaming.isGoogleNative(cached.mimeType) {
            if let live = try await liveFile(id: cached.id),
               live.trashed != true,
               parent.id == "root" || (live.parents?.contains(parent.id) ?? true) {
                return cached.id
            }
            evictCacheSubtree(remotePath)
        }
        return try? await findFileId(parentId: parent.id, name: name, driveId: parent.driveId)
    }

    /// The file's current state, or nil when Drive no longer knows the id.
    private func liveFile(id: String) async throws -> GoogleDriveFile? {
        do {
            let file: GoogleDriveFile = try await apiRequest(.get, path: "/files/\(id)", queryItems: [
                URLQueryItem(name: "fields", value: "id,name,mimeType,trashed,parents"),
            ])
            return file
        } catch CloudProviderError.notFound {
            return nil
        }
    }

    /// Look up a file's ID by name within a parent folder, without populating
    /// the full-folder cache. Returns nil when the file doesn't exist. A
    /// Google document of that name doesn't count: its content can't be
    /// replaced by an upload.
    private func findFileId(parentId: String, name: String, driveId: String? = nil) async throws -> String? {
        let escaped = name.replacingOccurrences(of: "'", with: "\\'")
        let query = "'\(parentId)' in parents and name = '\(escaped)' and trashed = false"
        var queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType)"),
            URLQueryItem(name: "pageSize", value: "10"),
        ]
        queryItems.append(contentsOf: Self.driveQueryItems(driveId: driveId))
        let response: GoogleFileListResponse = try await apiRequest(.get, path: "/files", queryItems: queryItems)
        return response.files.first { !GoogleWorkspaceNaming.isGoogleNative($0.mimeType) }?.id
    }

    private func simpleUpload(data: Data, fileName: String, parentId: String, existingId: String?, modDate: Date?, createdDate: Date?, onBytes: ByteProgressHandler?) async throws -> GoogleDriveFile {
        let creds = try await refreshTokenIfNeeded()
        let boundary = UUID().uuidString

        // POST creates a new file; PATCH replaces the content of an existing one.
        // fields= ensures the response contains id/name/mimeType for decoding.
        let urlString: String
        let method: String
        let metadata: String
        if let existingId {
            urlString = "\(uploadURL)/files/\(existingId)?uploadType=multipart&fields=id,name,mimeType&supportsAllDrives=true"
            method = "PATCH"
            // Drive rejects modifiedTime/createdTime on upload-endpoint PATCH
            // with HTTP 403. Apply timestamps via a separate metadata PATCH
            // after the upload completes (see patchFileTimestamps).
            metadata = Self.buildMetadata(name: nil, parentId: nil, modDate: nil, createdDate: nil)
        } else {
            urlString = "\(uploadURL)/files?uploadType=multipart&fields=id,name,mimeType&supportsAllDrives=true"
            method = "POST"
            metadata = Self.buildMetadata(name: fileName, parentId: parentId, modDate: modDate, createdDate: createdDate)
        }

        guard let url = URL(string: urlString) else {
            throw CloudProviderError.invalidResponse
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/json; charset=UTF-8\r\n\r\n".data(using: .utf8)!)
        body.append(metadata.data(using: .utf8)!)
        body.append("\r\n--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        // Retry on 404 — Drive's upload service occasionally doesn't yet see a
        // just-created parent folder (see createFolder's propagation-poll).
        var attempt = 0
        while true {
            let (responseData, response) = try await session.uploadReportingProgress(for: request, body: body, onBytes: onBytes)
            guard let http = response as? HTTPURLResponse else {
                throw CloudProviderError.invalidResponse
            }
            if (200...299).contains(http.statusCode) {
                return try JSONDecoder().decode(GoogleDriveFile.self, from: responseData)
            }
            let bodyStr = String(data: responseData, encoding: .utf8) ?? ""
            googleLog.error("[Google] Upload failed: HTTP \(http.statusCode) (parentId=\(parentId), existingId=\(existingId ?? "none"), attempt=\(attempt + 1)): \(bodyStr.prefix(500))")
            if http.statusCode == 404 && attempt < 3 {
                attempt += 1
                try? await Task.sleep(nanoseconds: UInt64(attempt * 500_000_000))
                continue
            }
            throw Self.mapHTTPError(statusCode: http.statusCode, responseBody: responseData)
        }
    }

    private func resumableUpload(from localURL: URL, fileSize: Int, fileName: String, parentId: String, existingId: String?, modDate: Date?, createdDate: Date?, onBytes: ByteProgressHandler?) async throws -> GoogleDriveFile {
        let creds = try await refreshTokenIfNeeded()

        // POST to create a new file; PATCH to replace an existing file's content.
        // fields= ensures the final chunk's response contains id/name/mimeType.
        let initURLString: String
        let initMethod: String
        let metadata: String
        if let existingId {
            initURLString = "\(uploadURL)/files/\(existingId)?uploadType=resumable&fields=id,name,mimeType&supportsAllDrives=true"
            initMethod = "PATCH"
            // See simpleUpload: timestamps applied via separate PATCH after upload.
            metadata = Self.buildMetadata(name: nil, parentId: nil, modDate: nil, createdDate: nil)
        } else {
            initURLString = "\(uploadURL)/files?uploadType=resumable&fields=id,name,mimeType&supportsAllDrives=true"
            initMethod = "POST"
            metadata = Self.buildMetadata(name: fileName, parentId: parentId, modDate: modDate, createdDate: createdDate)
        }

        guard let initURL = URL(string: initURLString) else {
            throw CloudProviderError.invalidResponse
        }

        var initRequest = URLRequest(url: initURL)
        initRequest.httpMethod = initMethod
        initRequest.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")
        initRequest.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        initRequest.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
        initRequest.setValue("\(fileSize)", forHTTPHeaderField: "X-Upload-Content-Length")

        initRequest.httpBody = metadata.data(using: .utf8)

        let (_, initResponse) = try await session.data(for: initRequest)
        guard let initHttp = initResponse as? HTTPURLResponse, (200...299).contains(initHttp.statusCode),
              let uploadURLString = initHttp.value(forHTTPHeaderField: "Location"),
              let uploadURL = URL(string: uploadURLString) else {
            let initHttp = initResponse as? HTTPURLResponse
            throw Self.mapHTTPError(statusCode: initHttp?.statusCode ?? 0)
        }

        // Step 2: Upload in 10MB chunks. The final chunk's 200/201 response
        // contains the file JSON; earlier chunks return 308 Resume Incomplete.
        let chunkSize = 10 * 1024 * 1024
        let reader = try FileChunkReader(url: localURL)
        var offset = 0
        var finalResponseData: Data?

        while offset < fileSize {
            let end = min(offset + chunkSize, fileSize)
            let chunk = try reader.read(offset: offset, length: end - offset)

            var chunkRequest = URLRequest(url: uploadURL)
            chunkRequest.httpMethod = "PUT"
            chunkRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            chunkRequest.setValue("bytes \(offset)-\(end - 1)/\(fileSize)", forHTTPHeaderField: "Content-Range")
            chunkRequest.setValue("\(chunk.count)", forHTTPHeaderField: "Content-Length")

            let (chunkData, chunkResponse) = try await session.uploadReportingProgress(for: chunkRequest, body: chunk, onBytes: onBytes)
            guard let chunkHttp = chunkResponse as? HTTPURLResponse,
                  (200...299).contains(chunkHttp.statusCode) || chunkHttp.statusCode == 308 else {
                let chunkHttp = chunkResponse as? HTTPURLResponse
                throw Self.mapHTTPError(statusCode: chunkHttp?.statusCode ?? 0)
            }

            if (200...299).contains(chunkHttp.statusCode) {
                finalResponseData = chunkData
            }

            offset = end
        }

        guard let finalResponseData else {
            throw CloudProviderError.invalidResponse
        }
        return try JSONDecoder().decode(GoogleDriveFile.self, from: finalResponseData)
    }

    public func deleteItem(at path: String) async throws {
        guard !isVirtualSharedDriveNode(path) else { throw CloudProviderError.notImplemented }
        let cached = try await resolvePathToCachedFile(path)
        do {
            try await apiRequestVoid(.delete, path: "/files/\(cached.id)")
        } catch CloudProviderError.notFound {
            // The id is gone (deleted on the web). Don't keep resolving the
            // path to it — and don't delete whatever now has that name
            // either: a delete only ever touches the item that was meant.
            evictCacheSubtree(path)
            throw CloudProviderError.notFound(path)
        }
        evictCacheSubtree(path)
    }

    /// Remove `path` and every cached descendant from the path→ID cache. A
    /// folder delete (or move/rename) invalidates its whole subtree: the
    /// children's Drive IDs are gone, but evicting only the exact key leaves
    /// them cached. A later op at a recreated same-named path would then reuse
    /// a dead ID and Drive answers `File not found: <id>`. Evicting the subtree
    /// forces those paths to re-resolve against the live tree.
    private func evictCacheSubtree(_ path: String) {
        pathIdCache.removePathSubtree(path)
    }

    public func createFolder(at path: String) async throws {
        // The synthetic "Shared drives" tree isn't a real folder — creating a
        // new shared drive is out of scope for a folder-create.
        guard !isVirtualSharedDriveNode(path),
              (path as NSString).deletingLastPathComponent != "/\(Self.sharedDrivesFolderName)"
        else { throw CloudProviderError.notImplemented }
        // Idempotent: Google Drive allows duplicate folder names under the same
        // parent, so a naive create multiplies folders on each retry. Short-
        // circuit when the folder already exists at this path.
        //
        // A cached id may be stale, though (the folder was deleted or trashed
        // on the web): short-circuiting on it created nothing, and every
        // upload into the folder then failed. A cached hit is confirmed once
        // per session — this runs before every file a sync uploads, so it
        // must stay cheap.
        if let cached = pathIdCache[path], !confirmedFolderIds.contains(cached.id) {
            if let live = try await liveFile(id: cached.id), live.trashed != true {
                confirmedFolderIds.insert(cached.id)
            } else {
                evictCacheSubtree(path)
            }
        }
        if (try? await resolvePathToCachedFile(path)) != nil { return }

        let parentPath = (path as NSString).deletingLastPathComponent
        let folderName = (path as NSString).lastPathComponent
        let parentCached = try await resolvePathToCachedFile(parentPath)
        let parentId = parentCached.id

        struct CreateFolderBody: Encodable {
            let name: String
            let mimeType: String
            let parents: [String]
        }

        let body = CreateFolderBody(
            name: folderName,
            mimeType: "application/vnd.google-apps.folder",
            parents: [parentId]
        )

        let created: GoogleDriveFile = try await apiRequest(.post, path: "/files", body: body)
        // Keep the parent's drive scope: without it, a folder created on a
        // shared drive later lists without the shared-drive corpus and comes
        // back empty — and a Mirror from it would delete the destination.
        pathIdCache[path] = CachedFile(id: created.id, mimeType: created.mimeType, driveId: parentCached.driveId)
        confirmedFolderIds.insert(created.id)

        // Drive occasionally hands back a folder ID that isn't yet usable as
        // an upload parent — subsequent POST /upload returns 404 "File not
        // found: <id>". Poll the get endpoint until the new folder is
        // queryable (or we've waited ~1.5s total).
        for attempt in 0..<4 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: UInt64(attempt * 400_000_000))
            }
            do {
                let _: GoogleDriveFile = try await apiRequest(.get, path: "/files/\(created.id)", queryItems: [
                    URLQueryItem(name: "fields", value: "id,name,mimeType"),
                ])
                return
            } catch CloudProviderError.notFound {
                continue
            }
        }
    }

    public func renameItem(at path: String, to newName: String) async throws {
        guard !isVirtualSharedDriveNode(path) else { throw CloudProviderError.notImplemented }
        let cached = try await resolvePathToCachedFile(path)
        let fileId = cached.id

        struct RenameBody: Encodable {
            let name: String
        }

        // A Google document lists under its exported name ("Report.docx");
        // renaming it to "Notes.docx" means the document is called "Notes".
        var driveName = newName
        if let ext = Self.exportExtensions[cached.mimeType],
           !GoogleWorkspaceNaming.needsExtensionAppended(remotePath: newName, ext: ext) {
            let stem = (newName as NSString).deletingPathExtension
            if !stem.isEmpty { driveName = stem }
        }

        do {
            let _: GoogleDriveFile = try await apiRequest(.patch, path: "/files/\(fileId)", body: RenameBody(name: driveName))
        } catch CloudProviderError.notFound {
            evictCacheSubtree(path)
            throw CloudProviderError.notFound(path)
        }

        // Update cache. Evict the whole old subtree — for a folder rename the
        // descendants' paths all changed, so their old keys are now stale.
        // The renamed item keeps its own ID, so re-key just that one entry;
        // descendants re-resolve lazily under the new parent path.
        evictCacheSubtree(path)
        let parentPath = (path as NSString).deletingLastPathComponent
        let listedName = GoogleWorkspaceNaming.listedName(
            name: driveName, mimeType: cached.mimeType, exportExtensions: Self.exportExtensions
        ) ?? newName
        let newPath = parentPath == "/" ? "/\(listedName)" : "\(parentPath)/\(listedName)"
        // Keep the drive scope (see createFolder): a renamed shared-drive
        // folder must not start listing as empty.
        pathIdCache[newPath] = CachedFile(id: fileId, mimeType: cached.mimeType, driveId: cached.driveId)
    }

    public func getFileMetadata(at path: String) async throws -> CloudFileItem {
        try await withResolved(path) { cached in
            try await self.fileMetadata(fileId: cached.id, path: path)
        }
    }

    private func fileMetadata(fileId: String, path: String) async throws -> CloudFileItem {
        var components = URLComponents(string: "\(apiURL)/files/\(fileId)")!
        components.queryItems = [
            URLQueryItem(name: "fields", value: "id,name,mimeType,size,modifiedTime,md5Checksum"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
        ]

        guard let url = components.url else {
            throw CloudProviderError.invalidResponse
        }

        let creds = try await refreshTokenIfNeeded()
        var request = URLRequest(url: url)
        request.setValue("Bearer \(creds.accessToken)", forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let http = response as? HTTPURLResponse
            throw Self.mapHTTPError(statusCode: http?.statusCode ?? 0)
        }

        let file = try JSONDecoder().decode(GoogleDriveFile.self, from: data)
        let parentPath = (path as NSString).deletingLastPathComponent
        // Under the name its listing gives it, so the path round-trips.
        return (file.listed(exportExtensions: Self.exportExtensions) ?? file).toCloudFileItem(parentPath: parentPath)
    }

    public func folderSize(at path: String) async throws -> Int64 {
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

    // MARK: - Path Resolution

    /// Google Drive uses file IDs, not paths. This resolves a POSIX-style path to a cached file entry
    /// by walking each path component and querying for it by name within the parent.
    ///
    /// Two virtual nodes sit above the real tree: `/Shared drives` (a synthetic
    /// container) and `/Shared drives/<DriveName>` (whose ID is the shared
    /// drive's ID, which doubles as its root folder). Anything below the latter
    /// carries that `driveId` so queries scope to the drive's corpus.
    /// Runs `operation` with the entry for `path`. An id from the cache can
    /// be stale — the file was deleted or replaced on the web, and listings
    /// only ever add to the cache — and Drive then answers 404 for it on
    /// every attempt until the app restarts. When that happens the entry is
    /// evicted and the path looked up afresh, once.
    private func withResolved<T>(_ path: String, _ operation: (CachedFile) async throws -> T) async throws -> T {
        let wasCached = pathIdCache[path] != nil
        let cached = try await resolvePathToCachedFile(path)
        do {
            return try await operation(cached)
        } catch CloudProviderError.notFound where wasCached {
            googleLog.info("[Google] cached id for a path is gone; looking it up again")
            evictCacheSubtree(path)
            return try await operation(try await resolvePathToCachedFile(path))
        }
    }

    private func resolvePathToCachedFile(_ path: String) async throws -> CachedFile {
        if let cached = pathIdCache[path] {
            return cached
        }

        let components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let rootCached = pathIdCache["/"] else {
            throw CloudProviderError.notAuthenticated
        }
        if components.isEmpty {
            return rootCached
        }

        if components[0] == Self.sharedDrivesFolderName {
            return try await resolveSharedDrivePath(components: components)
        }

        return try await walkPath(components: components[...], from: rootCached, basePath: "")
    }

    /// Resolves a path that begins with the synthetic "Shared drives" segment.
    private func resolveSharedDrivePath(components: [String]) async throws -> CachedFile {
        // "/Shared drives" — the synthetic container itself.
        if components.count == 1 {
            return CachedFile(id: Self.sharedDrivesSentinelId, mimeType: "application/vnd.google-apps.folder")
        }

        // "/Shared drives/<DriveName>" — resolve the drive name to its ID.
        let driveName = components[1]
        let drivePath = "/\(Self.sharedDrivesFolderName)/\(driveName)"
        let driveCached: CachedFile
        if let cached = pathIdCache[drivePath] {
            driveCached = cached
        } else {
            var drive = (try await listSharedDrives()).first { $0.name == driveName }
            if drive == nil {
                // Cache may be stale (drive added since last fetch).
                drive = (try await listSharedDrives(forceRefresh: true)).first { $0.name == driveName }
            }
            guard let drive else { throw CloudProviderError.notFound(drivePath) }
            // A shared drive's ID is also its root-folder ID for `in parents`.
            driveCached = CachedFile(id: drive.id, mimeType: "application/vnd.google-apps.folder", driveId: drive.id)
            pathIdCache[drivePath] = driveCached
        }
        if components.count == 2 {
            return driveCached
        }

        // Deeper: walk the remaining components inside the shared drive.
        return try await walkPath(components: components[2...], from: driveCached, basePath: drivePath)
    }

    /// Walks `components` from `parent`, querying each name within its parent and
    /// caching results. Inherits `parent.driveId` so children stay corpus-scoped.
    private func walkPath(components: ArraySlice<String>, from parent: CachedFile, basePath: String) async throws -> CachedFile {
        var currentCached = parent
        var currentPath = basePath

        for name in components {
            currentPath += "/\(name)"

            if let cached = pathIdCache[currentPath] {
                currentCached = cached
                continue
            }

            let escapedName = name.replacingOccurrences(of: "'", with: "\\'")
            let query = "'\(currentCached.id)' in parents and name = '\(escapedName)' and trashed = false"

            var queryItems = [
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "fields", value: "files(id,name,mimeType)"),
                URLQueryItem(name: "pageSize", value: "1"),
            ]
            queryItems.append(contentsOf: Self.driveQueryItems(driveId: currentCached.driveId))

            let response: GoogleFileListResponse = try await apiRequest(.get, path: "/files", queryItems: queryItems)

            var found = response.files.first
            if found == nil,
               let origin = GoogleWorkspaceNaming.exportedOrigin(of: name, exportExtensions: Self.exportExtensions) {
                // A Google document lists under its exported name
                // ("Report.docx" for the Doc "Report"); look it up by its
                // Drive name and type.
                let stem = origin.name.replacingOccurrences(of: "'", with: "\\'")
                let types = origin.mimeTypes.map { "mimeType = '\($0)'" }.joined(separator: " or ")
                var docQuery = [
                    URLQueryItem(name: "q", value: "'\(currentCached.id)' in parents and name = '\(stem)' and (\(types)) and trashed = false"),
                    URLQueryItem(name: "fields", value: "files(id,name,mimeType)"),
                    URLQueryItem(name: "pageSize", value: "1"),
                ]
                docQuery.append(contentsOf: Self.driveQueryItems(driveId: currentCached.driveId))
                let docs: GoogleFileListResponse = try await apiRequest(.get, path: "/files", queryItems: docQuery)
                found = docs.files.first
            }
            guard let file = found else {
                throw CloudProviderError.notFound(currentPath)
            }

            let cached = CachedFile(id: file.id, mimeType: file.mimeType, driveId: currentCached.driveId)
            pathIdCache[currentPath] = cached
            currentCached = cached
        }

        return currentCached
    }

    // MARK: - Search

    public func searchFiles(query: String, path: String?) async throws -> [CloudFileItem] {
        let escapedQuery = query.replacingOccurrences(of: "'", with: "\\'")
        var q = "name contains '\(escapedQuery)' and trashed = false"
        var driveId: String? = nil

        // Scope to a specific folder if path is provided
        if let path, path != "/" {
            // The synthetic container has nothing searchable of its own.
            if path == "/\(Self.sharedDrivesFolderName)" { return [] }
            let cached = try await resolvePathToCachedFile(path)
            driveId = cached.driveId
            q = "'\(cached.id)' in parents and name contains '\(escapedQuery)' and trashed = false"
        }

        var allItems: [GoogleDriveFile] = []
        var pageToken: String?

        repeat {
            var queryItems = [
                URLQueryItem(name: "q", value: q),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,mimeType,size,modifiedTime,md5Checksum,parents)"),
                URLQueryItem(name: "pageSize", value: "100"),
            ]
            queryItems.append(contentsOf: Self.driveQueryItems(driveId: driveId))
            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            let response: GoogleFileListResponse = try await apiRequest(.get, path: "/files", queryItems: queryItems)
            allItems.append(contentsOf: response.files)
            pageToken = response.nextPageToken
        } while pageToken != nil && allItems.count < 500

        return allItems
            .compactMap { $0.listed(exportExtensions: Self.exportExtensions) }
            .map { $0.toCloudFileItem(parentPath: "/") }
    }

    // MARK: - Share links

    /// Grants the `anyone` reader permission and reads back Drive's two link
    /// forms.
    ///
    /// Google offers neither a password nor an expiry on an "anyone" link
    /// (expiration exists only for a *named* member's permission), so
    /// `options` is accepted and ignored — `shareLinkCapabilities` advertises
    /// only `canCreate`, so the UI never offers those fields in the first
    /// place.
    ///
    /// A Workspace admin can forbid sharing outside the domain, in which case
    /// the permission POST fails with Google's own explanation; the requests
    /// pass `surfaceServerMessage` so that text reaches the user verbatim
    /// instead of a bare "Server error (HTTP 403)".
    public func createShareLink(at path: String, options: ShareLinkOptions) async throws -> CloudShareLink {
        // The synthetic "Shared drives" nodes have no file ID to share.
        guard !isVirtualSharedDriveNode(path) else { throw CloudProviderError.notImplemented }
        let fileId = (try await resolvePathToCachedFile(path)).id

        // Single-file endpoints take `supportsAllDrives` only — the corpus
        // params in `driveQueryItems` are files.list-specific. Without the
        // flag, an item that lives on a shared drive is rejected outright.
        let driveParams = [URLQueryItem(name: "supportsAllDrives", value: "true")]

        struct PermissionBody: Encodable {
            let role: String
            let type: String
        }
        struct Permission: Decodable {
            let id: String?
        }

        // Drive's docs state that concurrent permission changes on one file
        // aren't supported, so these two calls stay strictly sequential — the
        // metadata read only starts once the permission write has returned.
        let _: Permission = try await apiRequest(
            .post,
            path: "/files/\(fileId)/permissions",
            queryItems: driveParams,
            body: PermissionBody(role: "reader", type: "anyone"),
            surfaceServerMessage: true
        )

        return try await shareLink(fileId: fileId)
    }

    /// Reads back whether the file carries the public `anyone` permission.
    ///
    /// The permissions collection is the only place this shows up:
    /// `webViewLink` exists whether or not a file is shared, so it can't
    /// answer the question. An empty result (no `anyone` entry) is the "not
    /// shared" signal and returns nil; a 403 (link sharing forbidden, or the
    /// user can't read the permissions of a file they don't own) and a 404
    /// (file gone) stay errors, carrying Google's own message.
    public func existingShareLink(at path: String) async throws -> CloudShareLink? {
        guard !isVirtualSharedDriveNode(path) else { throw CloudProviderError.notImplemented }
        let fileId = (try await resolvePathToCachedFile(path)).id
        guard try await anyonePermissionId(fileId: fileId) != nil else { return nil }
        return try await shareLink(fileId: fileId)
    }

    /// Revokes the `anyone` permission, making the file private again.
    ///
    /// Permissions granted to named people are left alone — only the public
    /// one is deleted.
    public func removeShareLink(at path: String) async throws {
        guard !isVirtualSharedDriveNode(path) else { throw CloudProviderError.notImplemented }
        let fileId = (try await resolvePathToCachedFile(path)).id
        guard let permissionId = try await anyonePermissionId(fileId: fileId) else {
            throw CloudProviderError.commandFailed(L10n.text("This file isn't shared with anyone who has the link."))
        }
        try await apiRequestVoid(.delete, path: "/files/\(fileId)/permissions/\(permissionId)")
    }

    /// The id of the file's `type: "anyone"` permission, or nil when it has
    /// none. `fields` keeps the response to the three values we look at.
    private func anyonePermissionId(fileId: String) async throws -> String? {
        struct PermissionList: Decodable {
            struct Permission: Decodable {
                let id: String?
                let type: String?
                let role: String?
            }
            /// Absent rather than empty on some responses, so optional.
            let permissions: [Permission]?
        }

        let list: PermissionList = try await apiRequest(
            .get,
            path: "/files/\(fileId)/permissions",
            queryItems: [
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "fields", value: "permissions(id,type,role)"),
            ],
            surfaceServerMessage: true
        )
        return (list.permissions ?? []).first { $0.type?.lowercased() == "anyone" }?.id
    }

    /// Drive's two link forms for a file that is (already) publicly shared.
    private func shareLink(fileId: String) async throws -> CloudShareLink {
        struct FileLinks: Decodable {
            let webViewLink: String?
            let webContentLink: String?
        }

        let links: FileLinks = try await apiRequest(
            .get,
            path: "/files/\(fileId)",
            queryItems: [
                URLQueryItem(name: "supportsAllDrives", value: "true"),
                URLQueryItem(name: "fields", value: "webViewLink,webContentLink"),
            ],
            surfaceServerMessage: true
        )

        guard let view = links.webViewLink, let shareURL = URL(string: view) else {
            throw CloudProviderError.invalidResponse
        }

        // `webContentLink` only exists for files with real bytes behind them.
        // Google Docs/Sheets/Slides have no stored content to stream, so they
        // come back with the landing page alone.
        return CloudShareLink(
            url: shareURL,
            directDownloadURL: links.webContentLink.flatMap { URL(string: $0) }
        )
    }

    // MARK: - HTTP Helpers

    private enum HTTPMethod: String {
        case get = "GET"
        case post = "POST"
        case patch = "PATCH"
        case delete = "DELETE"
    }

    /// - Parameter surfaceServerMessage: when true, a failure that carries a
    ///   `{"error":{"message":…}}` body throws `.commandFailed` with that
    ///   message instead of the coarse mapping below. Used by the sharing path,
    ///   where the only useful explanation ("admin has disabled link sharing")
    ///   is server-side. Off by default so existing callers keep their
    ///   established error semantics.
    private func apiRequest<T: Decodable>(_ method: HTTPMethod, path: String, queryItems: [URLQueryItem] = [], body: (any Encodable)? = nil, surfaceServerMessage: Bool = false) async throws -> T {
        var components = URLComponents(string: "\(apiURL)\(path)")!
        var queryItems = queryItems
        // Every /files call must declare shared-drive support, or the API
        // rejects requests that touch a shared-drive item. Callers that list
        // within a shared drive already pass the corpus params via
        // driveQueryItems; only add the flag here when it isn't present.
        if path.hasPrefix("/files"), !queryItems.contains(where: { $0.name == "supportsAllDrives" }) {
            queryItems.append(URLQueryItem(name: "supportsAllDrives", value: "true"))
        }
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
            googleLog.info("[Google] \(method.rawValue) \(path) → 401, force-refreshing and retrying once")
            (data, http) = try await send(forceRefreshFirst: true)
        }
        guard (200...299).contains(http.statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            googleLog.error("[Google] \(method.rawValue) \(path) → HTTP \(http.statusCode): \(bodyStr.prefix(1000))")
            if surfaceServerMessage,
               let message = Self.parseGoogleErrorMessage(from: data),
               !message.isEmpty {
                throw CloudProviderError.commandFailed(message)
            }
            throw Self.mapHTTPError(statusCode: http.statusCode, responseBody: data)
        }

        return try JSONDecoder().decode(T.self, from: data)
    }

    private func apiRequestVoid(_ method: HTTPMethod, path: String) async throws {
        var urlString = "\(apiURL)\(path)"
        // Shared-drive items can't be deleted/modified without this flag.
        if path.hasPrefix("/files") {
            urlString += (path.contains("?") ? "&" : "?") + "supportsAllDrives=true"
        }
        guard let url = URL(string: urlString) else {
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
            googleLog.info("[Google] \(method.rawValue) \(path) → 401, force-refreshing and retrying once")
            (data, http) = try await send(forceRefreshFirst: true)
        }
        guard (200...299).contains(http.statusCode) || http.statusCode == 204 else {
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            googleLog.error("[Google] \(method.rawValue) \(path) → HTTP \(http.statusCode): \(bodyStr.prefix(1000))")
            throw Self.mapHTTPError(statusCode: http.statusCode, responseBody: data)
        }
    }

    private static func mapHTTPError(statusCode: Int, responseBody: Data? = nil) -> CloudProviderError {
        // Try to extract Google's error message for better diagnostics
        let googleMessage = parseGoogleErrorMessage(from: responseBody)

        switch statusCode {
        case 401: return .notAuthenticated
        case 403:
            // Pass through Google's actual error (e.g. "Drive API not enabled", "Insufficient permissions")
            if googleMessage != nil {
                return .serverError(403)
            }
            return .unauthorized
        case 404: return .notFound(googleMessage ?? L10n.text("Resource not found"))
        case 429: return .rateLimited
        case 507: return .quotaExceeded
        default: return .serverError(statusCode)
        }
    }

    private static func parseGoogleErrorMessage(from data: Data?) -> String? {
        guard let data else { return nil }
        struct GoogleError: Decodable {
            struct ErrorDetail: Decodable {
                let message: String
                let status: String?
                let code: Int?
            }
            let error: ErrorDetail
        }
        guard let parsed = try? JSONDecoder().decode(GoogleError.self, from: data) else { return nil }
        return parsed.error.message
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
}

// MARK: - Thumbnails

extension GoogleDriveAPIClient {
    /// The service's preview of a file, or nil when Drive has none for it.
    public func thumbnail(itemId: String, path: String, maxPixelSize: Int) async throws -> Data? {
        let fileId: String
        if let id = Self.driveFileId(fromItemId: itemId) {
            fileId = id
        } else {
            let cached = try await resolvePathToCachedFile(path)
            guard cached.mimeType != "application/vnd.google-apps.folder",
                  cached.id != Self.sharedDrivesSentinelId else { return nil }
            fileId = cached.id
        }
        return try await Self.fetchThumbnail(
            fileId: fileId,
            maxPixelSize: maxPixelSize,
            apiURL: apiURL,
            session: session,
            accessToken: { [self] forceRefresh in
                forceRefresh ? try await self.forceRefresh().accessToken : try await self.refreshTokenIfNeeded().accessToken
            }
        )
    }

    /// The Drive file id inside a listed item's id. Listings and searches
    /// build ids as "f" plus the file id (and "d" plus the id for folders),
    /// so a file's own id saves walking its path. Anything else is nil.
    static func driveFileId(fromItemId itemId: String) -> String? {
        guard itemId.hasPrefix("f"), itemId.count > 1 else { return nil }
        return String(itemId.dropFirst())
    }

    /// The longer edge to ask Drive for. The tile's own size, within bounds
    /// that keep a mistaken caller from asking for a tiny or a huge image.
    static func thumbnailEdge(forMaxPixelSize maxPixelSize: Int) -> Int {
        min(max(maxPixelSize, 32), 1600)
    }

    /// `thumbnailLink` carries its size in the URL: a trailing `=s220` on
    /// googleusercontent links, or an `sz=s220` query item on older ones.
    /// Google doesn't document changing it, so only those exact forms are
    /// rewritten; any other link is used as it came, at Drive's default
    /// size, which the caller scales anyway.
    static func thumbnailURL(from link: String, edge: Int) -> URL? {
        guard var components = URLComponents(string: link) else { return nil }
        if let range = components.percentEncodedPath.range(of: #"=s\d+$"#, options: .regularExpression) {
            components.percentEncodedPath.replaceSubrange(range, with: "=s\(edge)")
        } else if var items = components.percentEncodedQueryItems,
                  let index = items.firstIndex(where: { item in
                      item.name == "sz" && item.value?.range(of: #"^s\d+$"#, options: .regularExpression) != nil
                  }) {
            items[index].value = "s\(edge)"
            components.percentEncodedQueryItems = items
        }
        return components.url
    }

    /// Whether a thumbnail URL may be sent the account's token. Drive's
    /// thumbnails are fetched with credentials, so the link has to be an
    /// HTTPS address of Google's own; anything else is never fetched.
    static func mayCarryGoogleToken(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return ["googleusercontent.com", "google.com", "googleapis.com"].contains { domain in
            host == domain || host.hasSuffix("." + domain)
        }
    }

    /// Asks Drive for the file's `thumbnailLink` and fetches the image
    /// behind it. The link is short-lived, so it is looked up fresh each
    /// time rather than kept; the caller keeps the image instead. Both
    /// requests carry the token, because Drive serves a private file's
    /// thumbnail only to a credentialed request.
    ///
    /// Shared by both Drive accounts: the full-Drive client passes a token
    /// source that can force a refresh after a 401, the selected-folders
    /// one a source that just returns its current token.
    static func fetchThumbnail(
        fileId: String,
        maxPixelSize: Int,
        apiURL: String = "https://www.googleapis.com/drive/v3",
        session: URLSession,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String
    ) async throws -> Data? {
        guard var components = URLComponents(string: "\(apiURL)/files/\(fileId)") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "fields", value: "hasThumbnail,thumbnailLink"),
            URLQueryItem(name: "supportsAllDrives", value: "true"),
        ]
        guard let metadataURL = components.url else { return nil }

        let (data, http) = try await sendWithToken(metadataURL, session: session, accessToken: accessToken)
        switch http.statusCode {
        case 200...299:
            break
        case 404:
            // Gone since the listing: nothing to preview.
            return nil
        default:
            throw mapHTTPError(statusCode: http.statusCode, responseBody: data)
        }

        struct ThumbnailInfo: Decodable {
            let hasThumbnail: Bool?
            let thumbnailLink: String?
        }
        // The link is only there when this app may read the file's content
        // and Drive has made a preview, so its absence is the "no preview"
        // answer.
        let info = try JSONDecoder().decode(ThumbnailInfo.self, from: data)
        guard info.hasThumbnail != false, let link = info.thumbnailLink, !link.isEmpty else { return nil }

        let sized = thumbnailURL(from: link, edge: thumbnailEdge(forMaxPixelSize: maxPixelSize))
        if let sized, mayCarryGoogleToken(sized),
           let image = try await fetchThumbnailImage(sized, session: session, accessToken: accessToken) {
            return image
        }
        // The size rewrite isn't documented, so a refusal of the resized
        // link gets one more try with the link exactly as Drive gave it.
        guard let original = URL(string: link), original != sized, mayCarryGoogleToken(original) else { return nil }
        return try await fetchThumbnailImage(original, session: session, accessToken: accessToken)
    }

    /// The image behind a thumbnail link. Nil when the link is refused or
    /// what comes back isn't an image, as when an expired link lands on a
    /// sign-in page.
    private static func fetchThumbnailImage(
        _ url: URL,
        session: URLSession,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String
    ) async throws -> Data? {
        let (data, http) = try await sendWithToken(url, session: session, accessToken: accessToken)
        switch http.statusCode {
        case 200...299:
            let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            guard !data.isEmpty, type.isEmpty || type.hasPrefix("image/") else { return nil }
            return data
        case 400, 403, 404, 410:
            return nil
        default:
            throw mapHTTPError(statusCode: http.statusCode, responseBody: data)
        }
    }

    /// A GET with the account's token, sent once more with a refreshed
    /// token after a 401, as the other requests here do.
    private static func sendWithToken(
        _ url: URL,
        session: URLSession,
        accessToken: @escaping @Sendable (_ forceRefresh: Bool) async throws -> String
    ) async throws -> (Data, HTTPURLResponse) {
        func send(forceRefresh: Bool) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: url)
            request.setValue("Bearer \(try await accessToken(forceRefresh))", forHTTPHeaderField: "Authorization")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw CloudProviderError.invalidResponse }
            return (data, http)
        }
        var (data, http) = try await send(forceRefresh: false)
        if http.statusCode == 401 {
            (data, http) = try await send(forceRefresh: true)
        }
        return (data, http)
    }
}

// Use CommonCrypto for SHA256
import CommonCrypto

// MARK: - Thread-safe continuation wrapper

private final class ContinuationGuard<T: Sendable>: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var continuation: CheckedContinuation<T, Error>?
        var resumed = false
    }

    public func setContinuation(_ continuation: CheckedContinuation<T, Error>) {
        state.withLock { $0.continuation = continuation }
    }

    public func resume(returning value: T) {
        state.withLock { state in
            guard !state.resumed, let cont = state.continuation else { return }
            state.resumed = true
            state.continuation = nil
            cont.resume(returning: value)
        }
    }

    public func resume(throwing error: Error) {
        state.withLock { state in
            guard !state.resumed, let cont = state.continuation else { return }
            state.resumed = true
            state.continuation = nil
            cont.resume(throwing: error)
        }
    }
}

// MARK: - Google API Response Types

private struct GoogleTokenResponse: Decodable {
    let access_token: String
    let refresh_token: String?
    let expires_in: Int
    let token_type: String
    let scope: String?
}

private struct GoogleUserInfo: Decodable {
    let email: String
    let name: String?
}

/// How Google's own document types appear in a listing.
///
/// A Doc, Sheet, Slides deck or Drawing has no bytes of its own: a download
/// exports it (`Report` arrives as `Report.docx`). Listed under its bare name
/// it could never match what a download writes, so a sync re-downloaded it
/// on every run and a Mirror deleted the `.docx` as "extra" every other run —
/// and a cloud-to-cloud copy failed outright because the staged file wasn't
/// where it was asked for. Listed under the exported name, the listing, the
/// download and the destination all agree.
///
/// Google types that can't be exported at all (Forms, Sites, My Maps,
/// shortcuts, Apps Script…) are left out: every attempt to download one fails
/// with a 403, so a sync would fail on it every run, and there is nothing
/// FileFluss could do with one anyway.
enum GoogleWorkspaceNaming {
    static let googleTypePrefix = "application/vnd.google-apps."
    static let folderMimeType = "application/vnd.google-apps.folder"

    static func isGoogleNative(_ mimeType: String) -> Bool {
        mimeType.hasPrefix(googleTypePrefix) && mimeType != folderMimeType
    }

    /// The name an item lists under, or nil when it is left out of listings.
    static func listedName(name: String, mimeType: String, exportExtensions: [String: String]) -> String? {
        guard isGoogleNative(mimeType) else { return name }
        guard let ext = exportExtensions[mimeType] else { return nil }
        return name.lowercased().hasSuffix("." + ext) ? name : "\(name).\(ext)"
    }

    /// For a listed name that ends in an export extension: the Drive name it
    /// stands for and the Google types that export to that extension. Used
    /// to find a Workspace document by its listed name when it isn't cached.
    static func exportedOrigin(of listedName: String, exportExtensions: [String: String]) -> (name: String, mimeTypes: [String])? {
        let ext = (listedName as NSString).pathExtension.lowercased()
        let stem = (listedName as NSString).deletingPathExtension
        guard !ext.isEmpty, !stem.isEmpty else { return nil }
        let types = exportExtensions.filter { $0.value == ext }.map(\.key).sorted()
        return types.isEmpty ? nil : (stem, types)
    }

    /// Whether a download of `remotePath` must still get the export
    /// extension appended: only when the path names the document by its
    /// bare Drive name (an older path, e.g. from a favourite) rather than by
    /// the exported name a listing gives it.
    static func needsExtensionAppended(remotePath: String, ext: String) -> Bool {
        !(remotePath as NSString).lastPathComponent.lowercased().hasSuffix("." + ext)
    }
}

struct GoogleFileListResponse: Decodable {
    let files: [GoogleDriveFile]
    let nextPageToken: String?
}

struct GoogleDriveFile: Decodable {
    let id: String
    let name: String
    let mimeType: String
    let size: String?
    let modifiedTime: String?
    let md5Checksum: String?
    /// Only present when a request asks for it (`fields=…trashed,parents`).
    var trashed: Bool? = nil
    var parents: [String]? = nil

    var isDirectory: Bool {
        mimeType == "application/vnd.google-apps.folder"
    }

    /// The same item under the name a listing shows for it (see
    /// `GoogleWorkspaceNaming`), or nil when it is left out of listings.
    func listed(exportExtensions: [String: String]) -> GoogleDriveFile? {
        guard let listedName = GoogleWorkspaceNaming.listedName(
            name: name, mimeType: mimeType, exportExtensions: exportExtensions
        ) else { return nil }
        if listedName == name { return self }
        return GoogleDriveFile(id: id, name: listedName, mimeType: mimeType, size: size,
                               modifiedTime: modifiedTime, md5Checksum: md5Checksum,
                               trashed: trashed, parents: parents)
    }

    public func toCloudFileItem(parentPath: String) -> CloudFileItem {
        let itemPath: String
        if parentPath == "/" {
            itemPath = "/\(name)"
        } else {
            itemPath = "\(parentPath)/\(name)"
        }

        let modDate: Date
        if let dateStr = modifiedTime {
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
            size: Int64(size ?? "0") ?? 0,
            modificationDate: modDate,
            checksum: md5Checksum
        )
    }
}
