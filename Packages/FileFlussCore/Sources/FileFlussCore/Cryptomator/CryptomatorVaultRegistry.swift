import Foundation
import os

/// Keeps a list of known Cryptomator vaults, and is told when their folders
/// go somewhere else.
@MainActor
public protocol CryptomatorVaultList: AnyObject, Sendable {
    /// `from`, which was or held a vault of the list, is now `to`, on the
    /// same account or another one.
    func vaultFolderMoved(accountId: UUID, from: String, toAccount: UUID, to: String)
    /// `path`, which was or held a vault of the list, was deleted.
    func vaultFolderDeleted(accountId: UUID, path: String)
}

/// Where the vaults of the app's vault lists are.
///
/// An account's provider asks here whether there are any, so that it reports
/// the folders it renames, moves or deletes only when someone wants to know
/// (see `SyncEngine.provider(for:)`).
public enum CryptomatorVaultRegistry {
    private struct Entry: @unchecked Sendable {
        weak var list: (any CryptomatorVaultList)?
        var paths: [UUID: Set<String>]
    }

    private static let entries = OSAllocatedUnfairLock<[ObjectIdentifier: Entry]>(initialState: [:])

    /// Records where the vaults of `list` are now, by account.
    @MainActor
    public static func update(_ list: any CryptomatorVaultList, paths: [UUID: Set<String>]) {
        let entry = Entry(list: list, paths: paths)
        let id = ObjectIdentifier(list)
        entries.withLock { entries in
            entries = entries.filter { $0.value.list != nil }
            entries[id] = entry
        }
    }

    /// The folders of the account that are vaults on a list.
    public static func vaults(accountId: UUID) -> Set<String> {
        entries.withLock { entries in
            entries.values.filter { $0.list != nil }.reduce(into: []) { $0.formUnion($1.paths[accountId] ?? []) }
        }
    }

    static func hasVaults(accountId: UUID) -> Bool {
        entries.withLock { $0.values.contains { $0.list != nil && $0.paths[accountId]?.isEmpty == false } }
    }

    /// The lists with a vault in the folder `path`, or that is this folder.
    static func lists(accountId: UUID, at path: String) -> [any CryptomatorVaultList] {
        entries.withLock { entries in
            entries.values.filter { entry in
                entry.paths[accountId]?.contains { $0.isInFolder(path) } == true
            }
        }.compactMap(\.list)
    }
}

extension String {
    /// Whether this cloud path is `folder` or something in it.
    func isInFolder(_ folder: String) -> Bool {
        self == folder || hasPrefix(folder == "/" ? "/" : folder + "/")
    }

    /// Where this cloud path is after its folder `from`, or it itself, went
    /// to `to`. Nil when it isn't in there.
    public func cloudPath(movedFrom from: String, to: String) -> String? {
        guard isInFolder(from) else { return nil }
        let rest = dropFirst(from == "/" ? 0 : from.count)
        return rest.isEmpty ? to : (to == "/" ? "" : to) + rest
    }
}
