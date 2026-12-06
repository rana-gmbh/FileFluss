import Testing
import Foundation
@testable import FileFlussCore

/// S3's CopyObject can fail after it has already answered 200, with an
/// `<Error>` document as the body. A rename or move that took that for
/// success would delete its only source.
@Suite("S3 copy results")
struct S3CopyResultTests {

    @Test("An <Error> body is an error, even after the whitespace a long copy sends first")
    func errorBodyIsRecognised() {
        let body = Data("  \n\n<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error><Code>InternalError</Code><Message>We encountered an internal error.</Message></Error>".utf8)
        #expect(S3ErrorParser.isErrorDocument(body))
        #expect(S3ErrorParser.parse(data: body) == "InternalError: We encountered an internal error.")
    }

    @Test("A CopyObjectResult is not an error")
    func copyResultIsNotAnError() {
        let body = Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<CopyObjectResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\"><LastModified>2026-12-06T12:00:00.000Z</LastModified><ETag>\"abc\"</ETag></CopyObjectResult>".utf8)
        #expect(!S3ErrorParser.isErrorDocument(body))
    }

    @Test("An empty body is not an error")
    func emptyBodyIsNotAnError() {
        #expect(!S3ErrorParser.isErrorDocument(Data()))
    }
}
