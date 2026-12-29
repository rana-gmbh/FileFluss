import SwiftUI
import AppKit
import FileFlussCore

/// Adds `.resizable` to the underlying NSWindow's style mask (sheets on
/// macOS are non-resizable by default).
private struct SheetWindowConfigurator: NSViewRepresentable {
    @Binding var didConfigure: Bool

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard !didConfigure, let window = view.window else { return }
            didConfigure = true
            window.styleMask.insert(.resizable)
        }
    }
}

struct AddCloudAccountView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var selectedProvider: CloudProviderType?
    @State private var email = ""
    @State private var password = ""
    @State private var apiToken = ""
    @State private var serverURL = ""
    @State private var username = ""
    @State private var port = "22"
    @State private var s3AccessKeyId = ""
    @State private var s3SecretAccessKey = ""
    @State private var s3Region = "us-east-1"
    @State private var s3Path = ""

    enum SFTPAuthMethod: String, CaseIterable, Hashable, Identifiable {
        case password = "Password"
        case privateKey = "SSH Key"
        var id: String { rawValue }
    }
    @State private var sftpAuthMethod: SFTPAuthMethod = .password
    @State private var sftpRemotePath = "/"
    @State private var sftpPassphrase = ""
    @State private var sftpPrivateKeyContents: String = ""
    @State private var sftpPrivateKeyFilename: String = ""
    @State private var sftpKeyImporterPresented = false
    @State private var sftpKeyImportError: String?

    // GoPro: either auto-discover (USB / Wi-Fi AP) or connect to a
    // home-network camera (COHN) with manually entered credentials.
    enum GoProAddMode: String, CaseIterable, Hashable, Identifiable {
        case scan
        case cohn
        var id: String { rawValue }
    }
    @State private var goProMode: GoProAddMode = .scan
    @State private var goProCameras: [GoProCamera] = []
    @State private var goProSelectedCameraID: String?
    @State private var goProScanning = false
    @State private var goProDidScan = false

    @State private var synologyOTP = ""
    @State private var synologyAllowSelfSigned = true

    @State private var seafileOTP = ""
    @State private var seafileAllowSelfSigned = false

    @State private var filenTwoFactor = ""
    @State private var internxtTwoFactor = ""
    @State private var ftpPort = "21"
    @State private var ftpRemotePath = "/"
    @State private var ftpUseTLS = false
    @State private var ftpAllowSelfSigned = false

    @State private var megaOTP = ""
    /// MEGA's login hits an anti-abuse proof-of-work (hashcash) that can
    /// take 10s–60s of SHA-256 churn before a Login response comes back.
    /// We surface a hint after 3s so the spinner doesn't look frozen.
    @State private var megaSlowLoginVisible = false
    @State private var megaSlowLoginTask: Task<Void, Never>?

    /// kDrive multi-drive picker state. After the user pastes a token and
    /// clicks Connect, we probe the token to enumerate the drives they have
    /// access to (organisation accounts have a personal drive + shared
    /// workspaces). If only one drive comes back we finalize immediately;
    /// otherwise we surface a picker so the user adds the specific workspace.
    @State private var kDriveDiscovery: KDriveProvider.Discovery?
    @State private var kDriveSelectedDriveId: Int?
    @State private var kDriveIsDiscovering = false

    enum NextCloudAuthMode: String, CaseIterable, Hashable, Identifiable {
        case browser = "Browser Login"
        case appPassword = "App Password"
        var id: String { rawValue }
    }
    @State private var nextCloudMode: NextCloudAuthMode = .browser

    enum DrimeAuthMode: String, CaseIterable, Hashable, Identifiable {
        case browser = "Browser Login"
        case token = "Access Token"
        var id: String { rawValue }
    }
    @State private var drimeMode: DrimeAuthMode = DrimeAPIClient.isOAuthAvailable ? .browser : .token

    /// Browser sign-in exists only once FileFluss has a Drime client ID;
    /// until then the token is the only way in.
    private var effectiveDrimeMode: DrimeAuthMode {
        DrimeAPIClient.isOAuthAvailable ? drimeMode : .token
    }

    @State private var synologyC2AccessKeyId = ""
    @State private var synologyC2SecretAccessKey = ""
    @State private var synologyC2Region = ""

    /// Google Drive (full access): the user's own Google OAuth client, or
    /// FileFluss's, which is at Google's cap of 100 users.
    @State private var googleClientChoice: GoogleDriveClientChoice = .own
    @State private var googleClientId = ""
    @State private var googleClientSecret = ""
    /// The own client of an existing account, offered to a new one.
    @State private var googleReusedClient: (client: GoogleOAuthClientConfig, accountName: String)?

    private var googleOwnClient: GoogleOAuthClientConfig {
        GoogleOAuthClientConfig(clientId: googleClientId, clientSecret: googleClientSecret)
    }

    @State private var s3CompatibleAccessKeyId = ""
    @State private var s3CompatibleSecretAccessKey = ""
    @State private var s3CompatibleEndpoint = ""
    @State private var s3CompatibleRegion = ""
    @State private var s3CompatibleDisplayName = ""
    @State private var s3CompatiblePath = ""

    @State private var telegramAPIID = ""
    @State private var telegramAPIHash = ""
    @State private var telegramPhone = ""
    @State private var telegramCode = ""
    @State private var telegramPassword = ""

    @State private var isAuthenticating = false
    @State private var didConfigureWindow = false
    @State private var loginTask: Task<Void, Never>?

    /// True iff the currently selected provider has an in-flight browser
    /// OAuth round-trip. Used to swap the bottom action button between
    /// Connect and Cancel Sign-In.
    private var isPendingBrowserAuth: Bool {
        switch selectedProvider {
        case .googleDrive: return appState.syncManager.isAuthenticatingGoogleDrive
        case .dropbox: return appState.syncManager.isAuthenticatingDropbox
        case .oneDrive: return appState.syncManager.isAuthenticatingOneDrive
        case .nextCloud: return appState.syncManager.isAuthenticatingNextCloud
        case .box: return appState.syncManager.isAuthenticatingBox
        case .pCloud: return appState.syncManager.isAuthenticatingPCloud
        case .drime: return appState.syncManager.isAuthenticatingDrime
        default: return false
        }
    }

    private func cancelPendingBrowserAuth() {
        loginTask?.cancel()
        loginTask = nil
        appState.syncManager.cancelPendingBrowserAuth()
        appState.syncManager.telegramCancelSignIn()
        isAuthenticating = false
    }

    /// Shows every cloud storage service without scrolling, and is no wider
    /// than the Settings window it can be opened from. On a small display it
    /// leaves ~80pt of breathing room, so that the sheet never pins flush to
    /// the menu bar / dock.
    fileprivate static var openingSize: NSSize {
        let visible = NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        return NSSize(width: min(940, max(760, visible.width - 80)),
                      height: min(580, max(420, visible.height - 80)))
    }

    /// Also the smallest size: a sheet opens in that one, whatever its ideal
    /// size is, and goes back to it when it shows something else.
    @State private var smallestSize = Self.openingSize

    private let palette = LayoutPalette.traditional

    @State private var section = ProviderSection.cloudStorage
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    private var searchResults: [CloudProviderType] { CloudProviderType.matching(searchText) }
    private var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var isSigningIn: Bool { isPendingBrowserAuth || isAuthenticating }

    var body: some View {
        HStack(spacing: 0) {
            ProviderSectionList(
                selection: isSearching ? nil : section,
                searchText: $searchText,
                isSearchFocused: $isSearchFocused,
                select: { chosen in
                    leaveForm()
                    searchText = ""
                    section = chosen
                },
                submitSearch: { if let first = searchResults.first { choose(first) } }
            )
            // Leaving the form would drop what the sign-in under way needs.
            .disabled(isSigningIn)
            LayoutDivider(axis: .vertical)
            VStack(spacing: 0) {
                Group {
                    if let selectedProvider {
                        loginForm(for: selectedProvider)
                    } else {
                        providerPicker
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                LayoutDivider()
                footer
            }
            .background(palette.panel.ui)
        }
        .frame(minWidth: smallestSize.width, idealWidth: smallestSize.width, maxWidth: .infinity,
               minHeight: smallestSize.height, idealHeight: smallestSize.height, maxHeight: .infinity)
        // The Settings window's colours, whatever layout the window behind
        // this one has.
        .environment(\.palette, palette)
        .environment(\.signInFieldsAreRows, true)
        .tint(palette.accent.ui)
        .background(SheetWindowConfigurator(didConfigure: $didConfigureWindow))
        .onChange(of: searchText) { _, _ in
            if isSearching { leaveForm() }
        }
        .onDisappear {
            // Safety net for Esc / parent-window close: if the user
            // dismisses while a browser OAuth was pending, the flags
            // would otherwise stick for the rest of the session and
            // hide Connect the next time this sheet opens. See #24.
            loginTask?.cancel()
            loginTask = nil
            appState.syncManager.cancelPendingBrowserAuth()
            appState.syncManager.telegramCancelSignIn()
        }
    }

    // MARK: - Choosing a service

    @ViewBuilder
    private var providerPicker: some View {
        let connected = Set(appState.syncManager.accounts.map(\.providerType))
        if !isSearching {
            ProviderList(title: section.title, providers: section.providers,
                         describesProviders: section != .cloudStorage, connected: connected, choose: choose)
                // Another section starts at its top.
                .id(section)
        } else if searchResults.isEmpty {
            Text(L10n.format("No service matches “%@”. Many others can be connected with WebDAV, SFTP or S3.", searchText))
                .font(.system(size: 13))
                .foregroundStyle(palette.muted.ui)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        } else {
            ProviderList(title: L10n.text("Search"), providers: searchResults,
                         describesProviders: false, connected: connected, choose: choose)
        }
    }

    private func choose(_ provider: CloudProviderType) {
        isSearchFocused = false
        section = ProviderSection(of: provider)
        // What went wrong when the window was last open has no place here.
        appState.syncManager.authError = nil
        selectedProvider = provider
        searchText = ""
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if selectedProvider != nil {
                Button(action: leaveForm) {
                    Label(L10n.text("Back"), systemImage: "chevron.left")
                }
                .disabled(isSigningIn)
            }
            Spacer(minLength: 0)
            // Any sign-in can be stopped: one aimed at a wrong or unreachable
            // server would otherwise hold the sheet until it timed out.
            if isSigningIn {
                ProgressView()
                    .controlSize(.small)
                Button(L10n.text("Cancel Sign-In")) { cancelPendingBrowserAuth() }
                    .buttonStyle(LayoutButtonStyle(destructive: true))
                    .keyboardShortcut(.cancelAction)
            } else {
                Button(L10n.text("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if selectedProvider != nil {
                    Button(L10n.text("Connect")) { login() }
                        .buttonStyle(LayoutButtonStyle(prominent: true))
                        .keyboardShortcut(.defaultAction)
                        .disabled(isLoginDisabled)
                }
            }
        }
        .buttonStyle(LayoutButtonStyle())
        .padding(.horizontal, 24)
        .frame(height: 56)
    }

    // MARK: - Signing in

    private func loginForm(for provider: CloudProviderType) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                VStack(spacing: 14) {
                    ProviderLogo(provider: provider, height: 60, scale: 1.45)
                    Text(L10n.format("Sign in to %@", provider.displayName))
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(palette.ink.ui)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                }
                VStack(spacing: 14) { fields(for: provider) }
                    .disabled(isSigningIn)

                if CredentialScope.exposesPassword(address: serverURL) {
                    Label(L10n.text("This address uses plain HTTP, so your password would cross the network unencrypted. Use https:// unless you trust every network in between."),
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.warning.ui)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let authError = appState.syncManager.authError {
                    Text(authError)
                        .font(.system(size: 13))
                        .foregroundStyle(LayoutPalette.danger.ui)
                        .multilineTextAlignment(.center)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: 560)
            .padding(.horizontal, 24)
            .padding(.top, 28)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private func fields(for provider: CloudProviderType) -> some View {
        switch provider {
        case .pCloud:
            pCloudFields
        case .kDrive:
            kDriveFields
        case .oneDrive:
            oneDriveFields
        case .googleDrive:
            googleDriveFields
        case .googleDrivePicker:
            googleDrivePickerFields
        case .dropbox:
            dropboxFields
        case .gmxCloud:
            gmxCloudFields
        case .nextCloud:
            nextCloudFields
        case .koofr:
            koofrFields
        case .mega:
            megaFields
        case .webDAV:
            webDAVFields
        case .sftp:
            sftpFields
        case .wordpress:
            wordPressFields
        case .s3:
            s3Fields
        case .synologyDrive:
            synologyDriveFields
        case .qnap, .ugreen, .asustor:
            nasFields(for: provider)
        case .synologyC2:
            synologyC2Fields
        case .s3Compatible:
            s3CompatibleFields
        case .iCloud:
            iCloudFields
        case .box:
            boxFields
        case .seafile:
            seafileFields
        case .filen:
            filenFields
        case .internxt:
            internxtFields
        case .jottacloud:
            jottacloudFields
        case .terabox:
            teraboxFields
        case .ftp:
            ftpFields
        case .gopro:
            goProFields
        case .github:
            gitHubFields
        case .drime:
            drimeFields
        case .cloud115:
            cloud115Fields
        case .idrive:
            idriveFields
        case .telegram:
            TelegramSignInFields(apiID: $telegramAPIID, apiHash: $telegramAPIHash, phoneNumber: $telegramPhone,
                                 code: $telegramCode, password: $telegramPassword,
                                 isBusy: isAuthenticating, onSubmit: submit)
        }
    }

    /// Back to the services. Nothing typed for one is kept for the next.
    private func leaveForm() {
        guard selectedProvider != nil else { return }
        selectedProvider = nil
        appState.syncManager.authError = nil
        email = ""
        password = ""
        apiToken = ""
        serverURL = ""
        username = ""
        port = "22"
        s3AccessKeyId = ""
        s3SecretAccessKey = ""
        s3Region = "us-east-1"
        s3Path = ""
        sftpAuthMethod = .password
        sftpRemotePath = "/"
        sftpPassphrase = ""
        sftpPrivateKeyContents = ""
        sftpPrivateKeyFilename = ""
        sftpKeyImportError = nil
        goProMode = .scan
        goProCameras = []
        goProSelectedCameraID = nil
        goProScanning = false
        goProDidScan = false
        synologyOTP = ""
        synologyAllowSelfSigned = true
        seafileOTP = ""
        seafileAllowSelfSigned = false
        filenTwoFactor = ""
        internxtTwoFactor = ""
        megaOTP = ""
        kDriveDiscovery = nil
        kDriveSelectedDriveId = nil
        kDriveIsDiscovering = false
        synologyC2AccessKeyId = ""
        synologyC2SecretAccessKey = ""
        synologyC2Region = ""
        s3CompatibleAccessKeyId = ""
        s3CompatibleSecretAccessKey = ""
        s3CompatibleEndpoint = ""
        s3CompatibleRegion = ""
        s3CompatibleDisplayName = ""
        s3CompatiblePath = ""
        ftpPort = "21"
        ftpRemotePath = "/"
        ftpUseTLS = false
        ftpAllowSelfSigned = false
        googleClientChoice = .own
        googleClientId = ""
        googleClientSecret = ""
        googleReusedClient = nil
        telegramAPIID = ""
        telegramAPIHash = ""
        telegramPhone = ""
        telegramCode = ""
        telegramPassword = ""
        appState.syncManager.telegramCancelSignIn()
    }

    private var pCloudFields: some View {
        SignInElsewhere(
            isWaiting: appState.syncManager.isAuthenticatingPCloud,
            explanation: L10n.text("Click Connect to sign in with your pCloud account. Your browser will open for authentication.")
        )
    }

    @ViewBuilder
    private var kDriveFields: some View {
        SignInNote(L10n.text("Create an API token in your Infomaniak account, then paste it below."))
        // Free-account managers don't expose the token UI in the sidebar;
        // the direct URL works for every plan, so we surface it here.
        SignInLink(L10n.text("Open Infomaniak token page"),
                   URL(string: "https://manager.infomaniak.com/v3/ng/profile/user/token/list")!)

        SignInCard {
            SignInField(L10n.text("API Token"), text: $apiToken, isSecure: true, isFirst: true)
                .disabled(kDriveDiscovery != nil)
            if let discovery = kDriveDiscovery, discovery.drives.count > 1 {
                SettingsRow(title: L10n.text("Choose a drive to add")) {
                    Picker(L10n.text("Drive"), selection: $kDriveSelectedDriveId) {
                        ForEach(discovery.drives, id: \.id) { drive in
                            Text(drive.name).tag(drive.id as Int?)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                }
            }
        }
        .onSubmit(submit)

        if kDriveIsDiscovering {
            SignInNote(L10n.text("Looking up your drives…"))
        }
        if let discovery = kDriveDiscovery, discovery.drives.count > 1 {
            SignInFootnote(L10n.text("To use more than one drive, add the kDrive account again with the same token and pick a different drive."))
        }
    }

    private var oneDriveFields: some View {
        SignInElsewhere(
            isWaiting: appState.syncManager.isAuthenticatingOneDrive,
            explanation: L10n.text("Click Connect to sign in with your Microsoft account. Your browser will open for authentication.")
        )
    }

    private var googleDriveFields: some View {
        VStack(spacing: 14) {
            if appState.syncManager.isAuthenticatingGoogleDrive {
                SignInElsewhere(isWaiting: true, explanation: "")
            } else {
                SegmentedSwitch(
                    options: GoogleDriveClientChoice.choices(hasSavedSignIn: false).map { .init(value: $0, title: $0.title) },
                    selection: $googleClientChoice
                )
                switch googleClientChoice {
                case .own, .signInAgain:
                    GoogleOAuthClientFields(
                        clientId: $googleClientId,
                        clientSecret: $googleClientSecret,
                        isDisabled: isAuthenticating,
                        filledInFrom: googleReusedClient.flatMap { $0.client == googleOwnClient ? $0.accountName : nil },
                        onSubmit: submit
                    )
                case .fileFluss:
                    GoogleFileFlussClientNotice()
                }
            }
        }
        .task {
            // A second account usually signs in with the same client.
            guard googleClientId.isEmpty, googleClientSecret.isEmpty,
                  let reusable = await appState.syncManager.reusableGoogleOAuthClient(),
                  googleClientId.isEmpty, googleClientSecret.isEmpty else { return }
            googleReusedClient = reusable
            googleClientId = reusable.client.clientId
            googleClientSecret = reusable.client.clientSecret
        }
    }

    @ViewBuilder
    private var googleDrivePickerFields: some View {
        Label(L10n.text("No setup needed — no user limit"), systemImage: "checkmark.seal.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(palette.good.ui)
        SignInNote(L10n.text("Sign in with Google and select the folders FileFluss may use. You can add and manage files in those folders. Files already in them aren't listed — this access mode only exposes what FileFluss adds or you pick."))
        SignInNote(L10n.text("For access to your whole Drive, use “Google Drive” with your own Google client."))
    }

    @ViewBuilder
    private var gmxCloudFields: some View {
        SignInNote(L10n.text("Sign in with your GMX email and password. GMX Cloud is accessed over WebDAV; this may not work with GMX accounts that have two-factor authentication enabled."))
        SignInCard {
            SignInField(L10n.text("GMX Email"), text: $email, isFirst: true)
                .textContentType(.emailAddress)
            passwordField
        }
        .onSubmit(submit)
    }

    private var dropboxFields: some View {
        SignInElsewhere(
            isWaiting: appState.syncManager.isAuthenticatingDropbox,
            explanation: L10n.text("Click Connect to sign in with your Dropbox account. Your browser will open for authentication.")
        )
    }

    private var boxFields: some View {
        SignInElsewhere(
            isWaiting: appState.syncManager.isAuthenticatingBox,
            explanation: L10n.text("Click Connect to sign in with your Box account. Your browser will open for authentication. Uploads are capped at 50 MB per file in this version.")
        )
    }

    // MARK: Fields several services ask for

    private var emailField: some View {
        SignInField(L10n.text("Email"), text: $email, isFirst: true)
            .textContentType(.emailAddress)
    }

    private var usernameField: some View {
        SignInField(L10n.text("Username"), text: $username)
            .textContentType(.username)
    }

    private var passwordField: some View {
        SignInField(L10n.text("Password"), text: $password, isSecure: true)
            .textContentType(.password)
    }

    private func addressField(_ title: String) -> some View {
        SignInField(title, text: $serverURL, isFirst: true)
            .textContentType(.URL)
    }

    // MARK: Services with a form of their own

    @ViewBuilder
    private var seafileFields: some View {
        SignInCard {
            addressField(L10n.text("Server URL (e.g. https://seafile.example.com)"))
            SignInField(L10n.text("Email"), text: $email)
                .textContentType(.username)
            passwordField
            SignInField(L10n.text("Two-factor code (only if enabled)"), text: $seafileOTP)
            SignInToggle(title: L10n.text("Allow self-signed certificate"), isOn: $seafileAllowSelfSigned)
                .help(L10n.text("Enable when the server presents a self-signed or LAN-only TLS certificate. Trust is scoped to the host you entered."))
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Seafile doesn't support browser OAuth — the password is exchanged once for a long-lived API token, then discarded. Self-hosted servers work too."))
    }

    @ViewBuilder
    private var nextCloudFields: some View {
        SegmentedSwitch(
            options: NextCloudAuthMode.allCases.map { .init(value: $0, title: L10n.text($0.rawValue)) },
            selection: $nextCloudMode
        )
        switch nextCloudMode {
        case .browser:
            SignInElsewhere(
                isWaiting: appState.syncManager.isAuthenticatingNextCloud,
                explanation: L10n.text("Click Connect to open your Nextcloud server's login page in the browser. Sign in there with your normal username and password (2FA supported); FileFluss receives an app-specific password back automatically.")
            )
        case .appPassword:
            SignInNote(L10n.text("Or enter your username and an app-specific password manually. Create one at Settings → Security → Devices & sessions."))
        }
        SignInCard {
            addressField(L10n.text("Server URL (e.g. https://cloud.example.com)"))
            if nextCloudMode == .appPassword {
                usernameField
                SignInField(L10n.text("App Password"), text: $password, isSecure: true)
            }
        }
        .onSubmit(submit)
    }

    @ViewBuilder
    private var koofrFields: some View {
        SignInNote(L10n.text("Create an app password at koofr.net → Preferences → Password, then enter your credentials below."))
        SignInCard {
            emailField
            SignInField(L10n.text("App Password"), text: $password, isSecure: true)
        }
        .onSubmit(submit)
    }

    @ViewBuilder
    private var sftpFields: some View {
        SignInNote(L10n.text("Enter your SFTP server details. You can authenticate with either a password or a private SSH key, and pin the panel to a specific remote folder on first open."))
        SignInCard {
            SignInField(L10n.text("Hostname (e.g. server.example.com)"), text: $serverURL, isFirst: true)
            SignInField(L10n.text("Port"), text: $port)
            usernameField
            SignInField(L10n.text("Remote Path (e.g. /home/me or leave as /)"), text: $sftpRemotePath)
            SettingsRow(title: L10n.text("Authentication")) {
                SegmentedSwitch(
                    options: SFTPAuthMethod.allCases.map { .init(value: $0, title: L10n.text($0.rawValue)) },
                    selection: $sftpAuthMethod
                )
            }
            switch sftpAuthMethod {
            case .password:
                passwordField
            case .privateKey:
                sftpKeyRow
                SignInField(L10n.text("Passphrase (leave empty if key has none)"), text: $sftpPassphrase, isSecure: true)
            }
        }
        .onSubmit(submit)
        if sftpAuthMethod == .privateKey {
            if let sftpKeyImportError {
                Text(sftpKeyImportError)
                    .font(.system(size: 12))
                    .foregroundStyle(LayoutPalette.danger.ui)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SignInFootnote(L10n.text("FileFluss reads the key file once and stores its contents in the macOS Keychain — moving or deleting the original file later won't affect this account."))
        }
    }

    private var sftpKeyRow: some View {
        SettingsRow(title: L10n.text("SSH Key"), detail: sftpPrivateKeyFilename.isEmpty ? nil : sftpPrivateKeyFilename) {
            HStack(spacing: 8) {
                Button(sftpPrivateKeyFilename.isEmpty ? L10n.text("Choose Private Key…") : L10n.text("Replace Private Key…")) {
                    sftpKeyImportError = nil
                    sftpKeyImporterPresented = true
                }
                if !sftpPrivateKeyFilename.isEmpty {
                    Button(L10n.text("Remove")) {
                        sftpPrivateKeyContents = ""
                        sftpPrivateKeyFilename = ""
                    }
                }
            }
            .buttonStyle(LayoutButtonStyle())
        }
        .fileImporter(
            isPresented: $sftpKeyImporterPresented,
            allowedContentTypes: [.data, .text, .plainText],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let didStart = url.startAccessingSecurityScopedResource()
                defer { if didStart { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    guard let text = String(data: data, encoding: .utf8) else {
                        sftpKeyImportError = L10n.text("Key file is not a UTF-8 text PEM.")
                        return
                    }
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("-----BEGIN") else {
                        sftpKeyImportError = L10n.text("That doesn't look like a PEM private key. Expected file to start with -----BEGIN.")
                        return
                    }
                    sftpPrivateKeyContents = text
                    sftpPrivateKeyFilename = url.lastPathComponent
                    sftpKeyImportError = nil
                } catch {
                    sftpKeyImportError = L10n.format("Could not read key file: %@", error.localizedDescription)
                }
            case .failure(let error):
                sftpKeyImportError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var webDAVFields: some View {
        SignInNote(L10n.text("Enter your WebDAV server URL, username, and password."))
        SignInCard {
            addressField(L10n.text("Server URL (e.g. https://dav.example.com/files)"))
            usernameField
            passwordField
        }
        .onSubmit(submit)
    }

    @ViewBuilder
    private var filenFields: some View {
        SignInCard {
            emailField
            passwordField
            SignInField(L10n.text("Two-factor code (only if enabled)"), text: $filenTwoFactor)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Filen is end-to-end encrypted, so there's no browser OAuth — the password is used locally to derive your master key, then discarded. Only v2 accounts are supported in this release; new Filen accounts default to v2."))
    }

    @ViewBuilder
    private var internxtFields: some View {
        SignInCard {
            emailField
            passwordField
            SignInField(L10n.text("Two-factor code (only if enabled)"), text: $internxtTwoFactor)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Internxt is end-to-end encrypted — there's no browser OAuth. Your password is used locally to unlock your account mnemonic and derive per-file keys, then discarded."))
    }

    @ViewBuilder
    private var jottacloudFields: some View {
        SignInNote(L10n.text("Generate a Personal Login Token in your Jottacloud account, then paste it below."))
        SignInLink(L10n.text("Open Jottacloud token page"), URL(string: "https://www.jottacloud.com/web/secure")!)
        SignInCard {
            SignInField(L10n.text("Personal Login Token"), text: $apiToken, isSecure: true, isFirst: true)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Jottacloud has no public API, so FileFluss uses the same interface as the official command-line tool. The token is exchanged for a login that's stored in your keychain."))
    }

    @ViewBuilder
    private var drimeFields: some View {
        if DrimeAPIClient.isOAuthAvailable {
            SegmentedSwitch(
                options: DrimeAuthMode.allCases.map { .init(value: $0, title: L10n.text($0.rawValue)) },
                selection: $drimeMode
            )
        }
        switch effectiveDrimeMode {
        case .browser:
            SignInElsewhere(
                isWaiting: appState.syncManager.isAuthenticatingDrime,
                explanation: L10n.text("Click Connect to sign in with your Drime account. Your browser will open for authentication.")
            )
        case .token:
            SignInNote(L10n.text("Create a personal access token in your Drime account under Settings → Developers, then paste it below."))
            SignInLink(L10n.text("Open Drime token settings"), DrimeAPIClient.tokenSettingsURL)
            SignInCard {
                SignInField(L10n.text("Personal Access Token"), text: $apiToken, isSecure: true, isFirst: true)
            }
            .onSubmit(submit)
            SignInFootnote(L10n.text("Give the token the “All” permission, or write access to Files, Folders and Sharing. It is stored in your keychain."))
        }
    }

    @ViewBuilder
    private var gitHubFields: some View {
        SignInNote(L10n.text("Create a personal access token on GitHub, then paste it below. A fine-grained token needs read access to Contents and Metadata; a classic token needs the repo scope to see private repositories."))
        SignInLink(L10n.text("Open GitHub token settings"), URL(string: "https://github.com/settings/tokens")!)
        SignInCard {
            SignInField(L10n.text("Personal Access Token"), text: $apiToken, isSecure: true, isFirst: true)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("FileFluss only reads from GitHub. Repositories can be browsed, single files pulled out, and each repository offers a snapshot archive of its default branch to copy to another account."))
    }

    @ViewBuilder
    private var goProFields: some View {
        SegmentedSwitch(
            options: [
                .init(value: GoProAddMode.scan, title: L10n.text("USB or Wi-Fi")),
                .init(value: GoProAddMode.cohn, title: L10n.text("Home Wi-Fi (COHN)")),
            ],
            selection: $goProMode
        )
        switch goProMode {
        case .scan: goProScanFields
        case .cohn: goProCOHNFields
        }
    }

    @ViewBuilder
    private var goProScanFields: some View {
        SignInNote(L10n.text("Turn the camera on, then either connect it by USB or join its Wi-Fi network. Scan to find it."))
        Button {
            scanForGoPro()
        } label: {
            Label(goProScanning ? L10n.text("Scanning…") : L10n.text("Scan for Cameras"),
                  systemImage: "antenna.radiowaves.left.and.right")
        }
        .buttonStyle(LayoutButtonStyle())
        .disabled(goProScanning)

        if goProScanning {
            ProgressView().controlSize(.small)
        }
        if !goProCameras.isEmpty {
            SettingsCard {
                ForEach(goProCameras) { camera in
                    let isSelected = goProSelectedCameraID == camera.id
                    Button {
                        goProSelectedCameraID = camera.id
                    } label: {
                        SettingsRow(title: camera.name, detail: camera.ipAddress) {
                            HStack(spacing: 10) {
                                Image(systemName: camera.mode == .wifiAP ? "wifi" : "cable.connector")
                                    .foregroundStyle(palette.muted.ui)
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? palette.accent.ui : palette.muted.ui)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
        if goProDidScan && goProCameras.isEmpty && !goProScanning {
            Text(L10n.text("No camera found. Make sure it's on and connected by USB or Wi-Fi, then scan again."))
                .font(.system(size: 13))
                .foregroundStyle(LayoutPalette.danger.ui)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var goProCOHNFields: some View {
        SignInNote(L10n.text("Set up \"Camera on Home Network\" in the GoPro Quik app, then enter the camera's IP address and the COHN username and password it shows."))
        SignInCard {
            SignInField(L10n.text("Camera IP address"), text: $serverURL, isFirst: true)
            SignInField(L10n.text("COHN Username"), text: $username)
            SignInField(L10n.text("COHN Password"), text: $password, isSecure: true)
        }
        .onSubmit(submit)
    }

    private func scanForGoPro() {
        goProScanning = true
        goProDidScan = false
        Task {
            let found = await appState.syncManager.scanForGoProCameras()
            goProCameras = found
            if goProSelectedCameraID == nil || !found.contains(where: { $0.id == goProSelectedCameraID }) {
                goProSelectedCameraID = found.first?.id
            }
            goProScanning = false
            goProDidScan = true
        }
    }

    private var teraboxFields: some View {
        SignInElsewhere(
            isWaiting: appState.syncManager.isAuthenticatingTeraBox,
            waiting: L10n.text("Sign in to TeraBox in the window that opened. FileFluss continues once you're signed in."),
            explanation: L10n.text("TeraBox signs in on its own website: click Connect, then sign in to TeraBox in the window that opens. FileFluss reaches your whole TeraBox drive through TeraBox's website, which isn't an official interface, so it may stop working when TeraBox changes its website.")
        )
    }

    private var idriveFields: some View {
        SignInElsewhere(
            isWaiting: appState.syncManager.isAuthenticatingIDrive,
            waiting: L10n.text("Sign in to IDrive in the window that opened. FileFluss continues once you're signed in."),
            explanation: L10n.text("IDrive signs in on its own website: click Connect, then sign in to IDrive in the window that opens. FileFluss works with your IDrive Cloud Drive.")
        )
    }

    @ViewBuilder
    private var cloud115Fields: some View {
        if let qrData = appState.syncManager.cloud115QRImageData, let image = NSImage(data: qrData) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.none)
                .frame(width: 200, height: 200)
            SignInNote(L10n.text("Open the 115 app, scan this QR code and confirm the sign-in there."))
        } else {
            SignInNote(L10n.text("115 signs in with a QR code: click Connect, then scan the code with the 115 app on your phone and confirm."))
            SignInCard {
                SignInField(L10n.text("Open Platform AppID (optional)"), text: $apiToken)
            }
            .onSubmit(submit)
            SignInFootnote(L10n.text("With an AppID from 115's Open Platform, FileFluss uses 115's official interface. Leave it empty to sign in the way 115's own apps do."))
            SignInLink(L10n.text("Open 115 Open Platform"), Cloud115APIClient.openPlatformURL)
        }
    }

    @ViewBuilder
    private var ftpFields: some View {
        SignInCard {
            SignInField(L10n.text("Server (e.g. ftp.example.com)"), text: $serverURL, isFirst: true)
            SignInField(L10n.text("Port"), text: $ftpPort)
            usernameField
            passwordField
            SignInField(L10n.text("Initial path (optional)"), text: $ftpRemotePath)
            SignInToggle(title: L10n.text("Use FTPS (TLS)"), isOn: $ftpUseTLS)
            if ftpUseTLS {
                SignInToggle(title: L10n.text("Allow self-signed certificate"), isOn: $ftpAllowSelfSigned)
            }
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Plain FTP sends credentials and data unencrypted. Enable FTPS when the server supports it."))
    }

    @ViewBuilder
    private var megaFields: some View {
        SignInNote(L10n.text("Sign in with your Mega email and password."))
        SignInCard {
            emailField
            passwordField
            SignInField(L10n.text("Two-factor code (only if enabled)"), text: $megaOTP)
                .textContentType(.oneTimeCode)
        }
        .onSubmit(submit)
        if megaSlowLoginVisible {
            SignInNote(L10n.text("Solving security challenge — may take a moment…"))
        }
    }

    @ViewBuilder
    private var iCloudFields: some View {
        SignInNote(L10n.text("FileFluss uses your Mac's existing iCloud sign-in — no password needed here. iCloud Drive must be turned on in System Settings → Apple Account → iCloud → iCloud Drive."))
        SignInNote(L10n.text("Files that aren't currently downloaded show a small iCloud badge in the file list. Copying or syncing them triggers a transparent download first."))
    }

    @ViewBuilder
    private var s3CompatibleFields: some View {
        SignInNote(L10n.text("Generic S3-compatible storage — Hetzner Object Storage, MinIO, Wasabi, Backblaze B2, Cloudflare R2, DigitalOcean Spaces, Linode, and the like. Paste the endpoint URL from your provider's console along with the access key it issued."))
        SignInCard {
            SignInField(L10n.text("Access Key ID"), text: $s3CompatibleAccessKeyId, isFirst: true)
            SignInField(L10n.text("Secret Access Key"), text: $s3CompatibleSecretAccessKey, isSecure: true)
            SignInField(L10n.text("Endpoint URL (e.g. https://fsn1.your-objectstorage.com)"), text: $s3CompatibleEndpoint)
            SignInField(L10n.text("Region (leave empty to auto-detect, e.g. fsn1, us-east-1, auto)"), text: $s3CompatibleRegion)
            SignInField(L10n.text("Display name (optional, e.g. \"Hetzner FSN1\")"), text: $s3CompatibleDisplayName)
            SignInField(L10n.text("Path (optional, e.g. my-bucket or my-bucket/my-folder)"), text: $s3CompatiblePath)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Leave blank to see all buckets. Otherwise the panel opens directly at this bucket or sub-folder."))
        SignInFootnote(L10n.text("Region tips: Hetzner uses the location code (fsn1, nbg1, hel1). Cloudflare R2 expects \"auto\". MinIO and most Backblaze B2 setups want \"us-east-1\"."))
    }

    @ViewBuilder
    private var synologyC2Fields: some View {
        SignInNote(L10n.text("Synology C2 Object Storage is S3-compatible. Generate an access key in the C2 console (Storage Account → Access Keys), then paste it below along with the endpoint URL the console shows for your storage."))
        SignInCard {
            SignInField(L10n.text("Access Key ID"), text: $synologyC2AccessKeyId, isFirst: true)
            SignInField(L10n.text("Secret Access Key"), text: $synologyC2SecretAccessKey, isSecure: true)
            SignInField(L10n.text("Endpoint URL (e.g. https://eu-005.s3.synologyc2.net)"), text: $synologyC2Region)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Find the exact endpoint in your C2 console on the bucket detail page. Pasting the full URL is fine; FileFluss extracts the hostname and region automatically."))
    }

    @ViewBuilder
    private var synologyDriveFields: some View {
        SignInNote(L10n.text("Enter your NAS hostname (or QuickConnect URL) and DSM credentials. The default port is 5001 for HTTPS."))
        SignInCard {
            addressField(L10n.text("Server URL (e.g. https://my-nas.local:5001)"))
            usernameField
            passwordField
            SignInField(L10n.text("OTP Code (only if 2-factor auth is on)"), text: $synologyOTP)
            SignInToggle(title: L10n.text("Allow self-signed certificate"), isOn: $synologyAllowSelfSigned)
                .help(L10n.text("Most home Synology NAS units use a self-signed certificate. Turn this off only if you've installed a real CA-signed cert (e.g. Let's Encrypt)."))
        }
        .onSubmit(submit)
    }

    /// QNAP, UGREEN and ASUSTOR. QNAP signs in to File Station itself and
    /// can ask for a 2-step code; UGREEN and ASUSTOR go through the box's
    /// WebDAV service, which has to be switched on first. The OTP and
    /// certificate state is shared with the Synology form — only one
    /// provider's form is ever on screen.
    @ViewBuilder
    private func nasFields(for provider: CloudProviderType) -> some View {
        switch provider {
        case .qnap:
            SignInNote(L10n.text("Enter your NAS address and QTS account. HTTPS uses port 443 unless you add another one; plain HTTP uses 8080."))
        case .ugreen:
            SignInNote(L10n.text("Turn on WebDAV on the NAS first (Control Panel → File Service → WebDAV), then enter its address and your UGOS account. The default port is 5006 for HTTPS."))
        default:
            SignInNote(L10n.text("Turn on WebDAV on the NAS first (Services → WebDAV in ADM), then enter its address and your ADM account. The default port is 9802 for HTTPS."))
        }
        SignInCard {
            addressField(nasServerPlaceholder(for: provider))
            usernameField
            passwordField
            if provider == .qnap {
                SignInField(L10n.text("2-step verification code (only if it's on)"), text: $synologyOTP)
            }
            SignInToggle(title: L10n.text("Allow self-signed certificate"), isOn: $synologyAllowSelfSigned)
                .help(L10n.text("Most home NAS units use a self-signed certificate. Turn this off only if you've installed a real CA-signed cert (e.g. Let's Encrypt)."))
        }
        .onSubmit(submit)
    }

    private func nasServerPlaceholder(for provider: CloudProviderType) -> String {
        switch provider {
        case .qnap: return L10n.text("Server URL (e.g. https://my-nas.local)")
        case .ugreen: return L10n.text("Server URL (e.g. https://my-nas.local:5006)")
        default: return L10n.text("Server URL (e.g. https://my-nas.local:9802)")
        }
    }

    @ViewBuilder
    private var s3Fields: some View {
        SignInNote(L10n.text("Enter an AWS access key with S3 permissions and the region your buckets live in. You can create a key under IAM → Users → Security credentials → Access keys."))
        SignInCard {
            SignInField(L10n.text("Access Key ID (e.g. AKIA…)"), text: $s3AccessKeyId, isFirst: true)
            SignInField(L10n.text("Secret Access Key"), text: $s3SecretAccessKey, isSecure: true)
            SettingsRow(title: L10n.text("Region")) {
                Picker(L10n.text("Region"), selection: $s3Region) {
                    ForEach(S3RegionList.allRegions, id: \.code) { region in
                        Text("\(region.displayName) (\(region.code))").tag(region.code)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            SignInField(L10n.text("Or type a custom region code"), text: $s3Region)
            SignInField(L10n.text("Path (optional, e.g. my-bucket or my-bucket/my-folder)"), text: $s3Path)
        }
        .onSubmit(submit)
        SignInFootnote(L10n.text("Tip: paste the exact region code (e.g. eu-central-1) from the AWS console URL if you don't see your region listed."))
        SignInFootnote(L10n.text("Leave blank to see all buckets. Otherwise the panel opens directly at this bucket or sub-folder."))
    }

    @ViewBuilder
    private var wordPressFields: some View {
        SignInNote(L10n.text("Enter your WordPress site URL and an Application Password. Create one in WordPress under Users → Profile → Application Passwords."))
        SignInCard {
            addressField(L10n.text("Site URL (e.g. https://example.com)"))
            usernameField
            SignInField(L10n.text("Application Password"), text: $password, isSecure: true)
        }
        .onSubmit(submit)
    }

    private var isLoginDisabled: Bool {
        if isAuthenticating { return true }
        switch selectedProvider {
        case .pCloud: return false
        case .kDrive: return apiToken.isEmpty
        case .oneDrive: return false
        case .googleDrive: return googleClientChoice == .own && !googleOwnClient.isComplete
        case .googleDrivePicker: return false
        case .dropbox: return false
        case .nextCloud:
            switch nextCloudMode {
            case .browser: return serverURL.isEmpty
            case .appPassword: return serverURL.isEmpty || username.isEmpty || password.isEmpty
            }
        case .webDAV: return serverURL.isEmpty || username.isEmpty || password.isEmpty
        case .sftp:
            if serverURL.isEmpty || username.isEmpty { return true }
            switch sftpAuthMethod {
            case .password: return password.isEmpty
            case .privateKey: return sftpPrivateKeyContents.isEmpty
            }
        case .wordpress: return serverURL.isEmpty || username.isEmpty || password.isEmpty
        case .koofr: return email.isEmpty || password.isEmpty
        case .mega: return email.isEmpty || password.isEmpty
        case .gmxCloud: return email.isEmpty || password.isEmpty
        case .s3: return s3AccessKeyId.isEmpty || s3SecretAccessKey.isEmpty || s3Region.isEmpty
        case .synologyDrive, .qnap, .ugreen, .asustor: return serverURL.isEmpty || username.isEmpty || password.isEmpty
        case .synologyC2: return synologyC2AccessKeyId.isEmpty || synologyC2SecretAccessKey.isEmpty || synologyC2Region.isEmpty
        case .s3Compatible: return s3CompatibleAccessKeyId.isEmpty || s3CompatibleSecretAccessKey.isEmpty || s3CompatibleEndpoint.isEmpty
        case .iCloud: return false
        case .box: return false
        case .seafile: return serverURL.isEmpty || email.isEmpty || password.isEmpty
        case .filen: return email.isEmpty || password.isEmpty
        case .jottacloud: return apiToken.isEmpty
        case .github: return apiToken.isEmpty
        case .drime: return effectiveDrimeMode == .token && apiToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .terabox: return false  // TeraBox's own website, in a window
        case .cloud115: return false  // QR sign-in; the AppID is optional
        case .idrive: return false  // IDrive's own login page, in a window
        case .telegram:
            return !TelegramSignInFields.isComplete(
                stage: appState.syncManager.telegramSignInStage, apiID: telegramAPIID, apiHash: telegramAPIHash,
                phoneNumber: telegramPhone, code: telegramCode, password: telegramPassword)
        case .ftp: return serverURL.isEmpty || username.isEmpty || password.isEmpty
        case .gopro:
            switch goProMode {
            case .scan: return goProSelectedCameraID == nil
            case .cohn: return serverURL.isEmpty || username.isEmpty || password.isEmpty
            }
        default: return email.isEmpty || password.isEmpty
        }
    }

    /// Return in a field: signs in once everything needed is there.
    private func submit() {
        if !isLoginDisabled { login() }
    }

    private func login() {
        guard !isAuthenticating else { return }
        isAuthenticating = true

        // MEGA only: show a "Solving security challenge…" hint after 3s
        // so the user knows the spinner isn't frozen during hashcash PoW.
        if selectedProvider == .mega {
            megaSlowLoginVisible = false
            megaSlowLoginTask?.cancel()
            megaSlowLoginTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled {
                    megaSlowLoginVisible = true
                }
            }
        }

        loginTask = Task {
            switch selectedProvider {
            case .kDrive:
                let token = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
                if let discovery = kDriveDiscovery {
                    // Second click — finalize with the chosen drive.
                    let chosenId = kDriveSelectedDriveId ?? discovery.drives.first?.id
                    let chosenName = discovery.drives.first(where: { $0.id == chosenId })?.name
                    await appState.syncManager.addKDriveAccount(
                        apiToken: token,
                        driveId: chosenId,
                        driveName: chosenName
                    )
                } else {
                    // First click — discover drives and decide whether to prompt.
                    do {
                        kDriveIsDiscovering = true
                        let discovery = try await appState.syncManager.discoverKDriveDrives(apiToken: token)
                        kDriveIsDiscovering = false
                        if discovery.drives.count <= 1 {
                            // One drive (or none) — finalize directly, no extra click.
                            let only = discovery.drives.first
                            await appState.syncManager.addKDriveAccount(
                                apiToken: token,
                                driveId: only?.id,
                                driveName: only?.name
                            )
                        } else {
                            kDriveDiscovery = discovery
                            kDriveSelectedDriveId = discovery.drives.first?.id
                            // Keep the sheet open so the user can pick.
                            appState.syncManager.authError = nil
                            isAuthenticating = false
                            return
                        }
                    } catch {
                        kDriveIsDiscovering = false
                        appState.syncManager.authError = error.localizedDescription
                    }
                }
            case .oneDrive:
                await appState.syncManager.addOneDriveAccount()
            case .googleDrive:
                await appState.syncManager.addGoogleDriveAccount(
                    client: googleClientChoice == .fileFluss ? nil : googleOwnClient
                )
            case .dropbox:
                await appState.syncManager.addDropboxAccount()
            case .gmxCloud:
                await appState.syncManager.addGMXCloudAccount(email: email, password: password)
            case .nextCloud:
                switch nextCloudMode {
                case .browser:
                    await appState.syncManager.addNextCloudAccountViaBrowser(serverURL: serverURL)
                case .appPassword:
                    await appState.syncManager.addNextCloudAccount(serverURL: serverURL, username: username, appPassword: password)
                }
            case .koofr:
                await appState.syncManager.addKoofrAccount(email: email, appPassword: password)
            case .mega:
                let otp = megaOTP.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addMegaAccount(
                    email: email,
                    password: password,
                    mfaCode: otp.isEmpty ? nil : otp
                )
            case .webDAV:
                await appState.syncManager.addWebDAVAccount(serverURL: serverURL, username: username, password: password)
            case .sftp:
                let trimmedRemote = sftpRemotePath.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedRemote = trimmedRemote.isEmpty ? "/" : trimmedRemote
                let parsedPort = Int(port) ?? 22
                switch sftpAuthMethod {
                case .password:
                    await appState.syncManager.addSFTPAccount(
                        host: serverURL,
                        port: parsedPort,
                        username: username,
                        password: password,
                        remotePath: resolvedRemote
                    )
                case .privateKey:
                    let pass = sftpPassphrase.isEmpty ? nil : sftpPassphrase
                    await appState.syncManager.addSFTPAccount(
                        host: serverURL,
                        port: parsedPort,
                        username: username,
                        privateKey: sftpPrivateKeyContents,
                        passphrase: pass,
                        remotePath: resolvedRemote
                    )
                }
            case .ftp:
                let trimmedRemote = ftpRemotePath.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addFTPAccount(
                    host: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    port: Int(ftpPort) ?? 21,
                    username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    remotePath: trimmedRemote.isEmpty ? "/" : trimmedRemote,
                    useTLS: ftpUseTLS,
                    allowInvalidCertificate: ftpAllowSelfSigned
                )
            case .wordpress:
                await appState.syncManager.addWordPressAccount(siteURL: serverURL, username: username, appPassword: password)
            case .s3:
                let trimmedRegion = s3Region.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addS3Account(
                    accessKeyId: s3AccessKeyId.trimmingCharacters(in: .whitespacesAndNewlines),
                    secretAccessKey: s3SecretAccessKey,
                    region: trimmedRegion.isEmpty ? "us-east-1" : trimmedRegion,
                    rootPath: s3Path
                )
            case .synologyDrive:
                let otp = String(synologyOTP.filter { !$0.isWhitespace })
                await appState.syncManager.addSynologyDriveAccount(
                    serverURL: serverURL,
                    username: username,
                    password: password,
                    otp: otp.isEmpty ? nil : otp,
                    allowSelfSignedCertificate: synologyAllowSelfSigned
                )
            case .qnap:
                let code = String(synologyOTP.filter { !$0.isWhitespace })
                await appState.syncManager.addQNAPAccount(
                    serverURL: serverURL,
                    username: username,
                    password: password,
                    securityCode: code.isEmpty ? nil : code,
                    allowSelfSignedCertificate: synologyAllowSelfSigned
                )
            case .ugreen, .asustor:
                await appState.syncManager.addNASWebDAVAccount(
                    brand: selectedProvider == .ugreen ? .ugreen : .asustor,
                    serverURL: serverURL,
                    username: username,
                    password: password,
                    allowSelfSignedCertificate: synologyAllowSelfSigned
                )
            case .synologyC2:
                let trimmedEndpoint = synologyC2Region.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addSynologyC2Account(
                    accessKeyId: synologyC2AccessKeyId.trimmingCharacters(in: .whitespacesAndNewlines),
                    secretAccessKey: synologyC2SecretAccessKey,
                    region: trimmedEndpoint
                )
            case .s3Compatible:
                let displayName = s3CompatibleDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addS3CompatibleAccount(
                    accessKeyId: s3CompatibleAccessKeyId.trimmingCharacters(in: .whitespacesAndNewlines),
                    secretAccessKey: s3CompatibleSecretAccessKey,
                    endpoint: s3CompatibleEndpoint.trimmingCharacters(in: .whitespacesAndNewlines),
                    region: s3CompatibleRegion.trimmingCharacters(in: .whitespacesAndNewlines),
                    displayName: displayName.isEmpty ? nil : displayName,
                    rootPath: s3CompatiblePath
                )
            case .iCloud:
                await appState.syncManager.addICloudAccount()
            case .box:
                await appState.syncManager.addBoxAccount()
            case .seafile:
                let otp = seafileOTP.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addSeafileAccount(
                    serverURL: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
                    username: email.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    otp: otp.isEmpty ? nil : otp,
                    allowSelfSignedCertificate: seafileAllowSelfSigned
                )
            case .filen:
                let code = filenTwoFactor.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addFilenAccount(
                    email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    twoFactorCode: code
                )
            case .internxt:
                let code = internxtTwoFactor.trimmingCharacters(in: .whitespacesAndNewlines)
                await appState.syncManager.addInternxtAccount(
                    email: email.trimmingCharacters(in: .whitespacesAndNewlines),
                    password: password,
                    twoFactorCode: code
                )
            case .terabox:
                await appState.syncManager.connectTeraBox()
            case .cloud115:
                await appState.syncManager.connectCloud115(appID: apiToken.trimmingCharacters(in: .whitespacesAndNewlines))
            case .idrive:
                await appState.syncManager.connectIDrive()
            case .telegram:
                let finished = await TelegramSignInFields.runStep(
                    appState.syncManager, apiID: telegramAPIID, apiHash: telegramAPIHash, phoneNumber: telegramPhone,
                    code: telegramCode, password: telegramPassword, accountId: nil)
                if !finished {
                    // The next step (code or password) needs the sheet.
                    isAuthenticating = false
                    loginTask = nil
                    return
                }
            case .jottacloud:
                await appState.syncManager.addJottacloudAccount(
                    personalToken: apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            case .github:
                await appState.syncManager.addGitHubAccount(
                    token: apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
                )
            case .drime:
                switch effectiveDrimeMode {
                case .browser:
                    await appState.syncManager.addDrimeAccountViaBrowser()
                case .token:
                    await appState.syncManager.addDrimeAccount(
                        personalToken: apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                }
            case .googleDrivePicker:
                // Step 1: OAuth (system browser). Step 2: the Google Picker,
                // also in the system browser (it needs the user's signed-in
                // Google session), which hands back the chosen folders.
                do {
                    let creds = try await GoogleDrivePickerProvider.startOAuth()
                    let roots = try await GoogleDrivePickerServer().pickFolders(accessToken: creds.accessToken)
                    guard !roots.isEmpty else {
                        // Cancelled in the browser — stay on the form.
                        isAuthenticating = false
                        loginTask = nil
                        return
                    }
                    await appState.syncManager.addGoogleDrivePickerAccount(credentials: creds, roots: roots)
                } catch {
                    appState.syncManager.authError = error.localizedDescription
                }
            case .pCloud:
                await appState.syncManager.addPCloudAccount()
            case .gopro:
                switch goProMode {
                case .scan:
                    if let camera = goProCameras.first(where: { $0.id == goProSelectedCameraID }) {
                        await appState.syncManager.addGoProAccount(camera: camera)
                    }
                case .cohn:
                    await appState.syncManager.addGoProCOHNAccount(
                        ipAddress: serverURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                        password: password
                    )
                }
            default:
                break
            }
            megaSlowLoginTask?.cancel()
            megaSlowLoginTask = nil
            megaSlowLoginVisible = false
            if appState.syncManager.authError == nil {
                dismiss()
            }
            isAuthenticating = false
            loginTask = nil
        }
    }
}
