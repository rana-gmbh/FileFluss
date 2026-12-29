import Testing
import Foundation
@testable import FileFlussCore
@testable import FileFluss

/// At launch FileFluss forces off the Finder drives a crashed run left behind.
/// It used to take every drive that looked like one of its own, also those of
/// another FileFluss that was running.
@Suite("Leftover Finder drives")
struct OrphanMountTests {

    private func mount(_ source: String, at mountPoint: String) -> LoopbackMountService.WebDAVMount {
        .init(source: source, mountPoint: mountPoint)
    }

    @Test("Only our drives whose server is gone are leftovers")
    func onlyDeadOnes() {
        let mounts = [
            mount("http://Dropbox.localhost:50001/FileFluss-0a1b/Dropbox.localhost/", at: "/Volumes/Dropbox.localhost"),
            mount("http://Box.localhost:50002/FileFluss-2c3d/Box.localhost/", at: "/Volumes/Box.localhost"),
            mount("http://Mega.localhost:50003/", at: "/Volumes/Mega.localhost"),
        ]
        let gone = LoopbackMountService.orphanMountPoints(among: mounts) { $0 == 50001 }
        #expect(gone == ["/Volumes/Box.localhost", "/Volumes/Mega.localhost"])
    }

    @Test("Other WebDAV drives are never leftovers", arguments: [
        "https://cloud.example.com/remote.php/dav/",
        "https://cloud.example.com:8443/backup.localhost:50001/",
        "http://localhost:8080/",
        "http://nas.localhost/dav/",
    ])
    func othersLeftAlone(source: String) {
        #expect(LoopbackMountService.orphanMountPoints(among: [mount(source, at: "/Volumes/x")]) { _ in false }.isEmpty)
    }

    @Test("A running mount server answers")
    func runningServer() async throws {
        let server = WebDAVServer(provider: FakeProvider())
        let port = try await server.start()
        #expect(LoopbackMountService.isAnswering(port: port))
        await server.stop()
    }

    @Test("A port nobody listens on doesn't answer")
    func deadPort() {
        // Port 1 needs root and belongs to a service macOS doesn't have.
        #expect(!LoopbackMountService.isAnswering(port: 1))
    }
}
