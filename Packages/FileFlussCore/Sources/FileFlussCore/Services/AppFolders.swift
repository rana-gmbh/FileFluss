import Foundation

/// The base folders for what FileFluss keeps on disk by itself: the search
/// index, tags, thumbnails and download caches.
///
/// In the app these are the system's folders. The Mac tests run *inside the
/// app*, though, so its launch code runs with them: with the test process's
/// empty account list, every cloud index in the user's real search index
/// counted as left over from a removed account and was deleted, and the
/// cache maintenance tidied the user's real cache. A test process therefore
/// gets a folder of its own, new for every run.
///
/// A Debug build on the Mac keeps its data apart from the installed app's in
/// the same places, as on Windows (`SettingsStore.DataFolderName`). It has its
/// own account list, so each build's launch cleanup deleted the index of the
/// accounts only the other one knew.
public enum AppFolders {

    /// What FileFluss's own folder is called inside the system's folders.
    #if DEBUG && os(macOS)
    public static let folderName = "FileFluss-Debug"
    #else
    public static let folderName = "FileFluss"
    #endif

    /// `~/Library/Application Support/FileFluss`: the search index, the tags
    /// and what Finder keeps about mounted accounts.
    public static var data: URL {
        applicationSupport.appendingPathComponent(folderName, isDirectory: true)
    }

    /// True in a process that runs unit tests: the app as test host, or the
    /// package's own test runner.
    public static let isTestProcess: Bool = {
        // Set by Xcode before the app starts. XCTest itself is loaded into
        // the app only a moment later, so the class alone isn't enough.
        let environment = ProcessInfo.processInfo.environment
        return ["XCTestConfigurationFilePath", "XCTestSessionIdentifier", "XCTestBundlePath"]
            .contains { environment[$0] != nil }
            || NSClassFromString("XCTestCase") != nil
    }()

    /// `~/Library/Application Support`
    public static var applicationSupport: URL {
        testRoot?.appendingPathComponent("Application Support", isDirectory: true)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// `~/Library/Caches`
    public static var caches: URL {
        testRoot?.appendingPathComponent("Caches", isDirectory: true)
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    }

    /// The system's folder for temporary files, or a Debug build's part of it:
    /// at launch and when a mount starts, leftovers in there are deleted.
    public static var temporary: URL {
        testRoot?.appendingPathComponent("Temporary", isDirectory: true) ?? appTemporary
    }

    private static let appTemporary: URL = {
        #if DEBUG && os(macOS)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
        #else
        return FileManager.default.temporaryDirectory
        #endif
    }()

    /// This test run's folder. Nil outside tests.
    private static let testRoot: URL? = {
        guard isTestProcess else { return nil }
        let fm = FileManager.default
        let runs = fm.temporaryDirectory.appendingPathComponent("FileFluss-Tests", isDirectory: true)
        // Earlier runs' folders. A day old, so not one that is still running.
        let old = (try? fm.contentsOfDirectory(at: runs, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for run in old {
            let created = (try? run.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            if let created, created < Date().addingTimeInterval(-86_400) { try? fm.removeItem(at: run) }
        }
        let root = runs.appendingPathComponent(UUID().uuidString, isDirectory: true)
        for folder in ["Application Support", "Caches", "Temporary"] {
            try? fm.createDirectory(at: root.appendingPathComponent(folder, isDirectory: true), withIntermediateDirectories: true)
        }
        return root
    }()
}
