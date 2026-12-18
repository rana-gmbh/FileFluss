import Foundation
import FileFlussCore

/// A drop the user chose to copy encrypted: the items, and the cloud folder
/// whose Cryptomator vault they go into.
struct EncryptedCopyRequest: Identifiable {
    let id = UUID()
    let localURLs: [URL]
    /// `filefluss-cloud://<accountId>/<path>`, as the clipboard speaks it.
    let cloudURLs: [URL]
    let accountId: UUID
    let folderPath: String
    let folderName: String
    let panel: PanelSide

    var itemCount: Int { localURLs.count + cloudURLs.count }
}

extension AppState {
    /// Copies the request's items into the vault's root folder.
    ///
    /// The vault is an account of its own here (see
    /// `CryptomatorVaultSessions`), so this is the app's one transfer
    /// routine, with its conflict questions, space check and progress;
    /// only the destination encrypts what it receives.
    func runEncryptedCopy(_ request: EncryptedCopyRequest, into session: CryptomatorVaultSessions.Session) async {
        await performTransfer(
            localURLs: request.localURLs,
            cloudURLs: request.cloudURLs,
            to: .cloud(accountId: session.id, path: "/", panel: request.panel),
            isMove: false
        )
    }
}
