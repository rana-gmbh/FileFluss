import Foundation
import Testing
@testable import FileFlussCore

@Suite("GitHub tree")
struct GitHubTreeTests {

    @Test("Listing every folder of a big tree stays linear")
    func bigTreeListing() throws {
        // 2,000 folders of 20 files each, listed folder by folder as a walk does.
        var entries: [GitHubTreeEntry] = []
        for folder in 0..<2_000 {
            entries.append(GitHubTreeEntry(path: "d\(folder)", isDirectory: true, size: 0, sha: "t"))
            for file in 0..<20 {
                entries.append(GitHubTreeEntry(path: "d\(folder)/f\(file).txt", isDirectory: false, size: 1, sha: "b"))
            }
        }
        let tree = GitHubTree(entries: entries, isTruncated: false)

        #expect(try tree.listing(of: "").count == 2_000)
        for folder in 0..<2_000 {
            let listed = try tree.listing(of: "d\(folder)")
            #expect(listed.count == 20)
            #expect(listed.first?.path == "d\(folder)/f0.txt")
        }

        // A file and a folder that isn't there are not listable folders.
        #expect(throws: CloudProviderError.self) { try tree.listing(of: "d0/f0.txt") }
        #expect(throws: CloudProviderError.self) { try tree.listing(of: "missing") }
    }

    @Test("Odd paths are nobody's child, as before")
    func oddPaths() {
        let tree = GitHubTree(entries: [
            GitHubTreeEntry(path: "a", isDirectory: true, size: 0, sha: "t"),
            GitHubTreeEntry(path: "a/", isDirectory: false, size: 1, sha: "b"),
            GitHubTreeEntry(path: "/x", isDirectory: false, size: 1, sha: "b"),
            GitHubTreeEntry(path: "a/b.txt", isDirectory: false, size: 1, sha: "b"),
        ], isTruncated: false)
        #expect(tree.children(of: "").map(\.path) == ["a"])
        #expect(tree.children(of: "a").map(\.path) == ["a/b.txt"])
    }
}
