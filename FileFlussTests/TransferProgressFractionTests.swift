import Testing
import Foundation
import FileFlussCore
@testable import FileFluss

/// What the progress bar reads, especially where the counters can't say.
@Suite("Transfer progress fraction")
@MainActor
struct TransferProgressFractionTests {

    /// The reported bug: an empty folder copied from one cloud account to
    /// another arrived intact and the bar stopped at 50%, because a folder
    /// with nothing in it moves no bytes and no files, leaving the
    /// cloud-to-cloud fallback parked between its two phases.
    @Test("An empty folder copied cloud-to-cloud finishes at 100%")
    func emptyFolderCloudToCloud() {
        let transfer = TransferProgress(operation: "Copying", totalItems: 1)
        transfer.isCloudToCloud = true
        transfer.currentPhase = .uploading
        transfer.recordSuccess("Empty Folder")

        // Mid-flight it still reads as halfway — the phases are all there is
        // to go on until something has a size.
        #expect(abs(transfer.fraction - 0.5) < 0.0001)

        transfer.isComplete = true
        transfer.endTime = Date()

        #expect(transfer.fraction == 1)
        #expect(transfer.percentText == "100%")
        #expect(transfer.completedCleanly)
    }

    @Test("An empty folder uploaded to a cloud account finishes at 100%")
    func emptyFolderSinglePhase() {
        let transfer = TransferProgress(operation: "Uploading", totalItems: 1)
        transfer.isCloudUpload = true
        transfer.recordSuccess("Empty Folder")
        transfer.isComplete = true

        #expect(transfer.fraction == 1)
    }

    @Test("A cancelled transfer keeps the progress it reached")
    func cancelledKeepsItsProgress() {
        let transfer = TransferProgress(operation: "Copying", totalItems: 4)
        transfer.totalFiles = 4
        transfer.completedItems = 1
        transfer.cancel()
        transfer.isComplete = true

        #expect(abs(transfer.fraction - 0.25) < 0.0001)
    }

    @Test("A part-failed transfer still fills — the colour carries the outcome")
    func partialFailureFills() {
        let transfer = TransferProgress(operation: "Copying", totalItems: 2)
        transfer.totalFiles = 2
        transfer.recordSuccess("a.txt")
        transfer.recordFailure("b.txt", error: "Forbidden")
        transfer.isComplete = true

        #expect(transfer.fraction == 1)
        #expect(transfer.hasErrors)
    }

    /// The reported bug: a folder of 30 files copied from a network drive to
    /// OneDrive read 100% after its first file, while most of it was still to
    /// come. The files that had arrived were taken for all there are.
    @Test("A folder upload doesn't read 100% after its first file")
    func folderUploadBeforeItsFilesAreCounted() {
        let transfer = TransferProgress(operation: "Copying", totalItems: 1)
        transfer.isCloudUpload = true
        transfer.transferredFileNames = ["Musik"]
        let run = TransferRun()
        run.fileDone(transfer)

        // Not counted yet: the folder isn't through, so nothing is done.
        #expect(transfer.fraction == 0)
        #expect(transfer.statusText == L10n.format("%@ %@ — %d of %d files", L10n.text("Copying"), "Musik", 0, 1))

        // Counted: one file of thirty.
        transfer.expectedFiles = 30
        #expect(abs(transfer.fraction - 1.0 / 30) < 0.0001)
        #expect(transfer.statusText == L10n.format("%@ %@ — %d of %d files", L10n.text("Copying"), "Musik", 1, 30))

        // The sizes, once known, take over as before.
        transfer.expectedBytesSingle = 300
        transfer.uploadBytes = 150
        #expect(abs(transfer.fraction - 0.5) < 0.0001)

        // And a finished folder reads 100% however its counts stand.
        transfer.recordSuccess("Musik")
        transfer.isComplete = true
        #expect(transfer.fraction == 1)
    }

    @Test("A running transfer is still measured by its bytes")
    func runningUsesBytes() {
        let transfer = TransferProgress(operation: "Downloading", totalItems: 1)
        transfer.isCloudDownload = true
        transfer.expectedBytesSingle = 200
        transfer.downloadBytes = 50

        #expect(abs(transfer.fraction - 0.25) < 0.0001)
    }
}
