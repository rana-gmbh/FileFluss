import Testing
import Foundation
import FileFlussCore

/// The package's own tests run in a different process than the app's, and
/// it has to be recognised too.
@Suite("Test runs keep to their own folders")
struct AppFoldersTests {

    @Test("Nothing points at the user's real folders")
    func ownFolders() {
        #expect(AppFolders.isTestProcess)
        for folder in [AppFolders.applicationSupport, AppFolders.caches, AppFolders.temporary, StagingLocation.base()] {
            #expect(folder.path.contains("/FileFluss-Tests/"), "\(folder.path)")
            var isFolder: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder) && isFolder.boolValue)
        }
    }
}
