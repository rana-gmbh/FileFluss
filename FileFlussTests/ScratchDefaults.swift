import Foundation
import FileFlussCore

extension UserDefaults {
    /// Settings for one test, empty and shared with nobody. They live in a file
    /// in the test run's temporary folder: under a name, macOS would keep a file
    /// in ~/Library/Preferences for every one ever used.
    static func scratch() -> UserDefaults {
        let file = AppFolders.temporary.appendingPathComponent("settings-\(UUID().uuidString).plist")
        return UserDefaults(suiteName: file.path)!
    }
}
