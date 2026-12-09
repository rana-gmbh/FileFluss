import Foundation
import Observation

/// The user's sync exclusions (Settings → Sync, and "Exclude from Sync" in a
/// file list's context menu), kept in UserDefaults.
@Observable @MainActor
final class SyncExclusionStore {
    static let shared = SyncExclusionStore()

    static let storageKey = "syncExclusionPatterns"

    /// What every sync and comparison started from now on leaves out.
    private(set) var exclusions: SyncExclusions

    var patterns: [String] { exclusions.patterns }

    @ObservationIgnored private let defaults: UserDefaults

    /// A missing key means no one has changed the list yet, so it holds the
    /// defaults. An empty one means someone removed them all.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.stringArray(forKey: Self.storageKey)
        exclusions = SyncExclusions(patterns: stored ?? SyncExclusions.defaultPatterns)
    }

    /// Adds `pattern`. False when it's blank, has a "/" or is there already.
    @discardableResult
    func add(_ pattern: String) -> Bool {
        let before = exclusions.patterns.count
        save(exclusions.patterns + [pattern])
        return exclusions.patterns.count > before
    }

    func remove(_ pattern: String) {
        save(exclusions.patterns.filter { $0 != pattern })
    }

    func restoreDefaults() {
        save(SyncExclusions.defaultPatterns)
    }

    // MARK: - Context menu

    /// What the context menu offers for items with these names.
    enum MenuState: Equatable {
        /// Some aren't excluded yet: adding their names excludes them.
        case canExclude
        /// All are excluded by their exact names, which can be removed.
        case canInclude
        /// All are excluded, some by a wildcard pattern that also covers
        /// other names, so the menu can't lift it for these alone.
        case excludedByPattern
    }

    func menuState(for names: [String]) -> MenuState {
        if names.contains(where: { !exclusions.excludes(name: $0) }) { return .canExclude }
        let liftable = names.allSatisfy { name in
            exclusions.patterns(excluding: name).allSatisfy { Self.isExactName($0, of: name) }
        }
        return liftable ? .canInclude : .excludedByPattern
    }

    /// Excludes every name that isn't excluded already, by its exact name.
    func exclude(names: [String]) {
        let missing = names.filter { !exclusions.excludes(name: $0) }
        guard !missing.isEmpty else { return }
        save(exclusions.patterns + missing)
    }

    /// Removes the exact-name patterns that exclude these names.
    func include(names: [String]) {
        save(exclusions.patterns.filter { pattern in
            !names.contains { Self.isExactName(pattern, of: $0) }
        })
    }

    /// A pattern without wildcards that is `name`, case aside.
    private static func isExactName(_ pattern: String, of name: String) -> Bool {
        !pattern.contains("*") && !pattern.contains("?")
            && SyncExclusions(patterns: [pattern]).excludes(name: name)
    }

    private func save(_ patterns: [String]) {
        exclusions = SyncExclusions(patterns: patterns)
        defaults.set(exclusions.patterns, forKey: Self.storageKey)
    }
}
