import Testing
import Foundation

/// Swift 6.3 and 6.4 miscompile one shape of task: a task-group child (or a
/// `Task`) that returns a tuple from inside a `do`/`catch`,
///
///     group.addTask {
///         do { return (name, .success(try await upload(name))) }
///         catch { return (name, .failure(error)) }
///     }
///
/// With optimization on (every Release build) the tuple's first element is
/// lost, the `for await` over the group can end while children still run,
/// and a child finishing after that crashes the app in
/// `swift::TaskGroup::offer` (swiftlang/swift#92698, #93208, #94708; the
/// fix is in Swift 6.5). Debug builds are fine, so no ordinary test sees it:
/// FileFluss 1.8.1 shipped it in folder uploads, which left a file or more
/// behind in each subfolder and then crashed.
///
/// This looks through the sources for that shape. Build the result after
/// the `do`/`catch` and return it from one place, as a struct:
///
///     let result: Result<Int, any Error>
///     do { result = .success(try await upload(name)) } catch { result = .failure(error) }
///     return Outcome(name: name, result: result)
@Suite("Tasks don't return tuples from a do/catch")
struct TaskResultShapeTests {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Each closure that starts a task, with where it starts.
    private static func taskClosures(in source: String) -> [(line: Int, body: Substring)] {
        let opener = try! NSRegularExpression(pattern: #"(addTask(UnlessCancelled)?|Task(\.detached)?)\s*(\([^()]*\))?\s*\{"#)
        let text = source as NSString
        var found: [(Int, Substring)] = []
        for match in opener.matches(in: source, range: NSRange(location: 0, length: text.length)) {
            guard let start = Range(match.range, in: source)?.upperBound else { continue }
            var depth = 1
            var index = start
            while index < source.endIndex, depth > 0 {
                switch source[index] {
                case "{": depth += 1
                case "}": depth -= 1
                default: break
                }
                index = source.index(after: index)
            }
            let line = source[..<start].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            found.append((line, source[start..<index]))
        }
        return found
    }

    /// True for a closure that returns a tuple and catches: the shape above.
    static func hasHazard(_ body: Substring) -> Bool {
        body.range(of: #"\bcatch\b"#, options: .regularExpression) != nil
            && body.range(of: #"\breturn\s*\("#, options: .regularExpression) != nil
    }

    @Test("The check knows the shape, and the way around it")
    func recognizes() {
        let hazard = """
        group.addTask {
            do { return (name, .success(try await upload(name))) } catch { return (name, .failure(error)) }
        }
        """
        let safe = """
        group.addTask {
            let result: Result<Int, any Error>
            do { result = .success(try await upload(name)) } catch { result = .failure(error) }
            return Outcome(name: name, result: result)
        }
        """
        #expect(Self.taskClosures(in: hazard).contains { Self.hasHazard($0.body) })
        #expect(!Self.taskClosures(in: safe).contains { Self.hasHazard($0.body) })
    }

    @Test("No task in the app or its package has the shape")
    func noneInTheSources() throws {
        let roots = ["FileFluss", "Packages/FileFlussCore/Sources"].map { Self.repository.appendingPathComponent($0) }
        var checked = 0
        var offenders: [String] = []
        for root in roots {
            let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let url as URL in files where url.pathExtension == "swift" {
                let source = try String(contentsOf: url, encoding: .utf8)
                checked += 1
                for closure in Self.taskClosures(in: source) where Self.hasHazard(closure.body) {
                    offenders.append("\(url.path.dropFirst(Self.repository.path.count + 1)):\(closure.line)")
                }
            }
        }
        #expect(checked > 100, "the sources weren't found at \(Self.repository.path)")
        #expect(offenders.isEmpty, "A task returns a tuple from a do/catch, which Release builds miscompile: \(offenders)")
    }
}
