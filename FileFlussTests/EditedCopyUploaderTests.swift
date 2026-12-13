import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// What the uploader reported, collected for the checks.
@MainActor
private final class Reports {
    var transfers: [TransferProgress] = []
    var folders: [String] = []
}

@MainActor
@Suite("Saves of an opened cloud file go back to the account", .serialized)
struct EditedCopyUploaderTests {

    /// An account with `/Docs/Report.docx`, a downloaded copy of it stamped
    /// with the account's date, and the copy watched.
    private func opened(_ body: (ParallelProbeProvider, URL, CloudFileItem, Reports) async throws -> Void) async throws {
        let uploader = EditedCopyUploader.shared
        uploader.reset()
        // Passes run when the test says so, not on the timer.
        uploader.interval = .seconds(3600)
        defer { uploader.reset(); uploader.interval = .seconds(2); uploader.retryDelay = 60 }

        let provider = ParallelProbeProvider(delay: .zero)
        provider.addFolder("/Docs")
        provider.put("/Docs/Report.docx", "v1")
        let accountId = UUID()
        await SyncEngine.shared.registerProvider(for: accountId, provider: provider)
        defer { Task { await SyncEngine.shared.removeProvider(for: accountId) } }

        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("Report.docx")
        try write("v1", to: copy)
        let opened = Date(timeIntervalSince1970: 1_000)
        try FileManager.default.setAttributes([.modificationDate: opened], ofItemAtPath: copy.path)
        let item = CloudFileItem(id: "/Docs/Report.docx", name: "Report.docx", path: "/Docs/Report.docx",
                                 isDirectory: false, size: 2, modificationDate: opened, checksum: nil)

        let reports = Reports()
        uploader.watch(copy, accountId: accountId, item: item, report: { reports.transfers.append($0) }) { reports.folders.append($0) }
        try await body(provider, copy, item, reports)
    }

    /// Saves `text` into the copy, as an app would, with a date after the open.
    private func save(_ text: String, to copy: URL, at seconds: TimeInterval = 5_000) throws {
        try write(text, to: copy)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: copy.path)
    }

    @Test("A finished save replaces the file on the account, once, and the panel is told")
    func uploadsASave() async throws {
        try await opened { provider, copy, item, reports in
            let uploader = EditedCopyUploader.shared
            await uploader.check()
            #expect(reports.transfers.isEmpty)

            try save("v2 edited", to: copy)
            #expect(uploader.hasPendingEdit(copy))
            // The first pass sees the save, the second finds it finished.
            await uploader.check()
            #expect(reports.transfers.isEmpty)
            await uploader.check()

            #expect(provider.text("/Docs/Report.docx") == "v2 edited")
            #expect(reports.transfers.count == 1)
            #expect(reports.transfers.first?.successCount == 1)
            #expect(reports.transfers.first?.isComplete == true)
            #expect(reports.folders == ["/Docs"])
            #expect(!uploader.hasPendingEdit(copy))
            // Only the file itself: no temporary name left behind.
            #expect(provider.filePaths == ["/Docs/Report.docx"])

            // Nothing new, nothing sent.
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.count == 1)

            // Opening it again reuses the copy rather than setting it aside.
            let listed = try #require(try await provider.listDirectory(at: "/Docs").first)
            #expect(uploader.isUploadedCopy(copy, of: listed))
            #expect(!uploader.isUploadedCopy(copy, of: item))

            // A second save goes up too.
            try save("v3", to: copy, at: 6_000)
            await uploader.check()
            await uploader.check()
            #expect(provider.text("/Docs/Report.docx") == "v3")
            #expect(reports.transfers.count == 2)
        }
    }

    @Test("A file changed on the account since it was opened is never written over")
    func changedOnTheAccount() async throws {
        try await opened { provider, copy, _, reports in
            let uploader = EditedCopyUploader.shared
            provider.put("/Docs/Report.docx", "someone else's version")
            try save("mine", to: copy)
            await uploader.check()
            await uploader.check()

            #expect(provider.text("/Docs/Report.docx") == "someone else's version")
            let beside = CachedCopyDecision.preservedName("Report.docx", edited: Date(timeIntervalSince1970: 5_000))
            #expect(provider.text("/Docs/\(beside)") == "mine")
            let transfer = try #require(reports.transfers.first)
            #expect(transfer.successCount == 1)
            #expect(transfer.notes == [L10n.format(
                "“%@” was changed on the account after you opened it, so your changes were uploaded beside it as “%@”.",
                "Report.docx", beside
            )])

            // Later saves go to the copy beside it, not over the other version.
            try save("mine, again", to: copy, at: 6_000)
            await uploader.check()
            await uploader.check()
            #expect(provider.text("/Docs/\(beside)") == "mine, again")
            #expect(provider.text("/Docs/Report.docx") == "someone else's version")
        }
    }

    @Test("A copy FileFluss downloads again is a new starting point, not an edit")
    func downloadIsNoEdit() async throws {
        try await opened { provider, copy, _, reports in
            let uploader = EditedCopyUploader.shared
            provider.put("/Docs/Report.docx", "newer on the account")
            let newer = Date(timeIntervalSince1970: 2_000)
            try write("newer on the account", to: copy)
            try FileManager.default.setAttributes([.modificationDate: newer], ofItemAtPath: copy.path)
            uploader.didDownload(copy, item: CloudFileItem(
                id: "/Docs/Report.docx", name: "Report.docx", path: "/Docs/Report.docx",
                isDirectory: false, size: 20, modificationDate: newer, checksum: nil
            ))
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.isEmpty)
            #expect(!uploader.hasPendingEdit(copy))
        }
    }

    @Test("A failed upload keeps the edit pending and is tried again later, not on every pass")
    func failureStaysPending() async throws {
        try await opened { provider, copy, _, reports in
            let uploader = EditedCopyUploader.shared
            provider.failEnding(".docx")
            try save("offline edit", to: copy)
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.count == 1)
            #expect(reports.transfers.first?.failureCount == 1)
            #expect(uploader.hasPendingEdit(copy))
            #expect(provider.text("/Docs/Report.docx") == "v1")

            // Waits rather than filling the transfer list.
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.count == 1)

            // Once the wait is over, it goes up.
            provider.stopFailing()
            uploader.retryDelay = 0
            try #require(uploader.watched.count == 1)
            await uploader.check()
            #expect(reports.transfers.count == 1, "the first wait was a minute")
        }
    }

    @Test("A new save after a failed upload goes up as soon as it's finished")
    func newSaveAfterFailure() async throws {
        try await opened { provider, copy, _, reports in
            let uploader = EditedCopyUploader.shared
            provider.failEnding(".docx")
            try save("offline edit", to: copy)
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.count == 1)

            provider.stopFailing()
            try save("edited again", to: copy, at: 6_000)
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.count == 2)
            #expect(reports.transfers.last?.successCount == 1)
            #expect(provider.text("/Docs/Report.docx") == "edited again")
            #expect(!uploader.hasPendingEdit(copy))
        }
    }

    @Test("A failed upload is retried once its wait is over")
    func retryAfterWait() async throws {
        try await opened { provider, copy, _, reports in
            let uploader = EditedCopyUploader.shared
            uploader.retryDelay = 0
            provider.failEnding(".docx")
            try save("offline edit", to: copy)
            await uploader.check()
            await uploader.check()
            #expect(reports.transfers.first?.failureCount == 1)

            provider.stopFailing()
            await uploader.check()
            #expect(reports.transfers.count == 2)
            #expect(provider.text("/Docs/Report.docx") == "offline edit")
        }
    }

    @Test("A deleted copy is no longer watched")
    func deletedCopy() async throws {
        try await opened { _, copy, _, _ in
            let uploader = EditedCopyUploader.shared
            try FileManager.default.removeItem(at: copy)
            await uploader.check()
            #expect(uploader.watched.isEmpty)
        }
    }
}
