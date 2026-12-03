import SwiftUI
import FileFlussCore

/// Which Google OAuth client a full-access "Google Drive" account signs in
/// with. FileFluss's own client is unverified and has reached Google's cap
/// of 100 users; a client in the user's own Google Cloud project has no
/// such limit.
enum GoogleDriveClientChoice: Hashable, Identifiable {
    /// Edit only: sign in again with the client the account already uses.
    case signInAgain
    /// The user's own Google Cloud OAuth client.
    case own
    /// FileFluss's built-in client.
    case fileFluss

    var id: Self { self }

    var title: String {
        switch self {
        case .signInAgain: return L10n.text("Sign In Again")
        case .own: return L10n.text("Own Google Client")
        case .fileFluss: return L10n.text("FileFluss Client")
        }
    }

    /// What the sheet offers. A new account, or one whose saved sign-in is
    /// gone, chooses a client; an account that has one signs in again with
    /// it or switches to an own client.
    static func choices(hasSavedSignIn: Bool) -> [GoogleDriveClientChoice] {
        hasSavedSignIn ? [.signInAgain, .own] : [.own, .fileFluss]
    }
}

/// The steps in Google Cloud Console that give an own OAuth client. Shared
/// by the Add and Edit sheets; the Windows form shows the same steps.
enum GoogleOAuthClientSetup {
    struct Step: Identifiable, Sendable {
        /// Localization key, as on Windows.
        let text: String
        let url: URL
        var id: String { text }
    }

    static let steps: [Step] = [
        Step(text: "1. Create a project in Google Cloud Console.",
         url: URL(string: "https://console.cloud.google.com/projectcreate")!),
        Step(text: "2. Enable the Google Drive API for it.",
         url: URL(string: "https://console.cloud.google.com/apis/library/drive.googleapis.com")!),
        Step(text: "3. Set up Google Auth Platform and choose External as the audience.",
         url: URL(string: "https://console.cloud.google.com/auth/overview")!),
        Step(text: "4. Under Audience, publish the app so its status is In production. In Testing, Google ends the sign-in after 7 days.",
         url: audienceURL),
        Step(text: "5. Create an OAuth client of type Desktop app and copy its Client ID and Client Secret here.",
         url: URL(string: "https://console.cloud.google.com/apis/credentials")!),
    ]

    /// Where an app's publishing status is changed from Testing.
    static let audienceURL = URL(string: "https://console.cloud.google.com/auth/audience")!
}

/// Client ID and Client Secret of the user's own Google OAuth client, with
/// the steps to get them.
struct GoogleOAuthClientFields: View {
    @Binding var clientId: String
    @Binding var clientSecret: String
    var isDisabled: Bool
    /// The account the values were copied from, while they still are its.
    var filledInFrom: String?
    var onSubmit: () -> Void

    @State private var showsSteps = false

    var body: some View {
        VStack(spacing: 12) {
            LText("Full access to your whole Drive needs your own Google OAuth client. It's free, takes about five minutes to set up, and has no user limit.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            TextField(L10n.text("Client ID"), text: $clientId)
                .textFieldStyle(.roundedBorder)
                .disabled(isDisabled)

            SecureField(L10n.text("Client Secret"), text: $clientSecret)
                .textFieldStyle(.roundedBorder)
                .disabled(isDisabled)
                .onSubmit(onSubmit)

            if showsClientIdHint {
                Label(L10n.text("A Client ID ends in .apps.googleusercontent.com."), systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let filledInFrom {
                Text(L10n.format("Filled in from %@.", filledInFrom))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            DisclosureGroup(isExpanded: $showsSteps) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(GoogleOAuthClientSetup.steps) { step in
                        Link(destination: step.url) {
                            Text(L10n.text(step.text))
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    LText("When you sign in, Google warns that it hasn't verified the app. That's expected for your own client: choose Advanced and continue to your app.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                LText("How do I get a Client ID and Secret?")
                    .font(.caption.weight(.semibold))
            }
        }
    }

    private var showsClientIdHint: Bool {
        let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !GoogleOAuthClientConfig.looksLikeClientId(trimmed)
    }
}

/// What FileFluss's own client means for a new account.
struct GoogleFileFlussClientNotice: View {
    /// The Add sheet's "Click Connect" line; the Edit sheet has its own.
    var includesConnectHint = true

    var body: some View {
        VStack(spacing: 12) {
            if includesConnectHint {
                LText("Click Connect to sign in with your Google account. Your browser will open for authentication.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LText("FileFluss's own Google client has reached Google's limit of 100 users. It only works for Google accounts that were connected with it before.")
                .font(.caption)
                .foregroundStyle(.orange)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
