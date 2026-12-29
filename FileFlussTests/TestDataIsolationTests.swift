import Testing
import Foundation
import Darwin
import FileFlussCore
@testable import FileFluss

/// The tests run inside the app, launch code included. They used to work on
/// the user's real search index and cache: one run deleted the index of every
/// cloud account, because the test process has an account list of its own and
/// it is empty.
@Suite("Test runs keep to their own data")
@MainActor
struct TestDataIsolationTests {

    /// Asked of the system rather than of `AppFolders`, which is under test.
    private static func realFolder(_ directory: FileManager.SearchPathDirectory) -> String {
        FileManager.default.urls(for: directory, in: .userDomainMask)[0].path + "/"
    }

    /// The path of every file this process has open.
    private static func openFiles() -> [String] {
        (0..<getdtablesize()).compactMap { descriptor in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { return nil }
            return buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        }
    }

    @Test("The search index is the test run's own")
    func searchIndex() async throws {
        #expect(AppFolders.isTestProcess)
        try await SearchIndex.shared.open()

        let indexes = Self.openFiles().filter { $0.hasSuffix("/search_index.db") }
        #expect(!indexes.isEmpty)
        #expect(indexes.allSatisfy { $0.contains("/FileFluss-Tests/") }, "\(indexes)")
    }

    @Test("Caches and tags are the test run's own")
    func caches() {
        let folders = [
            AppFolders.applicationSupport, AppFolders.caches, AppFolders.temporary,
            StagingLocation.base(), CloudThumbnailLoader.defaultDirectory, LoopbackMountService.readCacheBaseURL,
        ] + StagingLocation.cacheScanRoots()

        for folder in folders {
            #expect(folder.path.contains("/FileFluss-Tests/"), "\(folder.path)")
            #expect(!folder.path.hasPrefix(Self.realFolder(.applicationSupportDirectory)))
            #expect(!folder.path.hasPrefix(Self.realFolder(.cachesDirectory)))
        }
        #expect(StagingLocation.customFolder == nil, "the folder set in Settings is the user's real cache")
    }

    /// macOS keeps an app's settings under its ID. The tests are built with
    /// the `DebugTests` configuration, which has another one.
    @Test("Settings are the test host's own")
    func settings() {
        #expect(Bundle.main.bundleIdentifier != "com.rana-gmbh.FileFluss")
        #expect(SyncViewModel.defaults !== UserDefaults.standard)
    }

    /// The installed app has another account list. With one index for both,
    /// each deleted what only the other one knew.
    @Test("A Debug build keeps its data apart from the installed app's")
    func debugData() {
        for folder in [AppFolders.data, StagingLocation.base(), LoopbackMountService.readCacheBaseURL] {
            #expect(folder.path.contains("/FileFluss-Debug"), "\(folder.path)")
        }
    }
}
