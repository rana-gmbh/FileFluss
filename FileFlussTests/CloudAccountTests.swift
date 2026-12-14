import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

@Suite("CloudAccount Tests")
struct CloudAccountTests {

    @Test("All provider types have display names")
    func providerDisplayNames() {
        for type in CloudProviderType.allCases {
            #expect(!type.displayName.isEmpty)
            #expect(!type.icon.isEmpty)
            #expect(!type.id.isEmpty)
        }
    }

    @Test("CloudAccount initializes with defaults")
    func accountDefaults() {
        let account = CloudAccount(providerType: .pCloud)

        #expect(account.displayName == "pCloud")
        #expect(!account.isConnected)
        #expect(account.rootPath == "/")
        #expect(account.lastSyncDate == nil)
    }

    @Test("CloudAccount custom display name overrides default")
    func customDisplayName() {
        let account = CloudAccount(providerType: .oneDrive, displayName: "Work OneDrive")
        #expect(account.displayName == "Work OneDrive")
    }

    @Test("CloudAccount is Codable")
    func codable() throws {
        let original = CloudAccount(
            providerType: .googleDrive,
            displayName: "My Drive",
            isConnected: true,
            rootPath: "/Documents"
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CloudAccount.self, from: data)

        #expect(decoded.id == original.id)
        #expect(decoded.providerType == original.providerType)
        #expect(decoded.displayName == original.displayName)
        #expect(decoded.isConnected == original.isConnected)
        #expect(decoded.rootPath == original.rootPath)
        #expect(decoded.connection == nil)
    }

    /// Reconnecting shows the server and user name from here when the saved
    /// credentials can't be read any more.
    @Test("An account keeps what it connects to, without the password")
    func keepsItsConnection() throws {
        var original = CloudAccount(providerType: .webDAV, displayName: "WebDAV (u410798-sub1)")
        original.connection = CloudAccountConnection(serverURL: "https://u410798.example.com", username: "u410798-sub1")

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(CloudAccount.self, from: data)
        #expect(decoded.connection == original.connection)
        #expect(!String(decoding: data, as: UTF8.self).contains("password"))

        // An account saved before it was kept still loads.
        let older = #"{"id":"\#(original.id.uuidString)","providerType":"webDAV","displayName":"WebDAV","isConnected":true,"rootPath":"/"}"#
        let loaded = try JSONDecoder().decode(CloudAccount.self, from: Data(older.utf8))
        #expect(loaded.connection == nil)
    }

    @Test("The details kept with an account fill the form again")
    func connectionFillsTheForm() {
        var sftp = CloudAccountEditSnapshot()
        sftp.host = "files.example.com"
        sftp.port = 2222
        sftp.username = "robert"
        sftp.remotePath = "/home/robert"
        sftp.password = "secret"
        let kept = sftp.connection
        #expect(kept == CloudAccountConnection(username: "robert", host: "files.example.com", port: 2222, remotePath: "/home/robert"))

        let refilled = CloudAccountEditSnapshot(connection: kept)
        #expect(refilled.host == "files.example.com")
        #expect(refilled.port == 2222)
        #expect(refilled.username == "robert")
        #expect(refilled.remotePath == "/home/robert")
        #expect(refilled.password.isEmpty)

        var webDAV = CloudAccountEditSnapshot()
        webDAV.serverURL = "https://dav.example.com"
        webDAV.username = "robert"
        #expect(webDAV.connection == CloudAccountConnection(serverURL: "https://dav.example.com", username: "robert"))
        #expect(CloudAccountEditSnapshot().connection.isEmpty)
    }
}
