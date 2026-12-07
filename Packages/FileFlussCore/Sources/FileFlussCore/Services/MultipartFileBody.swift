import Foundation

/// Builds a `multipart/form-data` upload body in a staging file, so it can be
/// sent with `uploadReportingProgress(for:fromFile:onBytes:)`.
///
/// Building the body in a `Data` meant a 4 GB upload allocated 4 GB (and
/// URLSession could copy it again) before a byte went out. Here the file is
/// copied through a 1 MiB buffer, so memory stays flat however large it is.
/// The staging file lives under `StagingLocation`, the folder the user picked
/// for FileFluss's cache, not necessarily the internal disk.
public enum MultipartFileBody {
    public struct Field: Sendable {
        public let name: String
        public let value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    /// Writes the body and returns the staging file. The caller removes it
    /// once the upload is done (`defer { try? FileManager.default.removeItem(at: body) }`).
    ///
    /// Layout: one part per field, in order, then the file part, then the
    /// closing boundary. `fileName` goes into the header as given, so the
    /// caller escapes it the way its service expects. Stops with
    /// `CancellationError` if the task is cancelled while copying.
    public static func write(
        boundary: String,
        fields: [Field] = [],
        fileFieldName: String = "file",
        fileName: String,
        contentType: String = "application/octet-stream",
        from fileURL: URL
    ) throws -> URL {
        let bodyURL = StagingLocation.base().appendingPathComponent("ul-\(UUID().uuidString).multipart")
        guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: bodyURL.path])
        }
        do {
            let output = try FileHandle(forWritingTo: bodyURL)
            defer { try? output.close() }

            var header = ""
            for field in fields {
                header += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field.name)\"\r\n\r\n\(field.value)\r\n"
            }
            header += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(fileFieldName)\"; filename=\"\(fileName)\"\r\n"
            header += "Content-Type: \(contentType)\r\n\r\n"
            try output.write(contentsOf: Data(header.utf8))

            let input = try FileHandle(forReadingFrom: fileURL)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try Task.checkCancellation()
                try output.write(contentsOf: chunk)
            }

            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            return bodyURL
        } catch {
            try? FileManager.default.removeItem(at: bodyURL)
            throw error
        }
    }
}
