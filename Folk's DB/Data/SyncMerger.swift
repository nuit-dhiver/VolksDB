//
//  SyncMerger.swift
//  Folk's DB
//
//  CloudKit allows no unique attributes, so iCloud sync can bring in duplicates:
//  - the same collection name created on two devices: the collection with the smallest ID keeps its
//    entries and takes the other's, and a CollectionAlias points the old ID to it
//  - the same key written on two devices: the most recently updated value wins
//  Every choice depends only on data that is identical on every device, so each device makes the same one
//  and they converge. When two rows can't be told apart, both are kept: if two devices each deleted a
//  different one, nothing would be left. Timestamps are compared in whole milliseconds, the precision
//  CloudKit keeps, so a row's own device and the others see the same order.
//  Safe to run any time: with no duplicates there's nothing to do. Everything is saved at once.
//
import Foundation
import SwiftData

@MainActor
struct SyncMerger {
    struct Result {
        /// Entries that moved or won a conflict, to index in Spotlight
        var changedEntries: [Entry] = []
        /// Lookup keys that no longer exist, to remove from Spotlight
        var removedLookupKeys: [String] = []
        /// Collections that took another collection's entries
        var changedCollections: [Collection] = []
        /// IDs of collections that were merged away
        var removedCollectionIDs: [String] = []
        /// Every entry and collection this pass deleted. After the save, SwiftData no longer reports
        /// `isDeleted` for them, so callers filter on this before touching models they fetched earlier.
        var deletedModels: Set<PersistentIdentifier> = []

        var isEmpty: Bool {
            changedEntries.isEmpty && removedLookupKeys.isEmpty && changedCollections.isEmpty && removedCollectionIDs.isEmpty && deletedModels.isEmpty
        }
    }

    let context: ModelContext
    let now: Date

    init(context: ModelContext, now: Date = .now) {
        self.context = context
        self.now = now
    }

    /// Merges duplicates. `lookupKeys` limits the entry check to those keys (plus any that a collection
    /// merge touches); nil checks every entry.
    @discardableResult
    func merge(lookupKeys: Set<String>? = nil) throws -> Result {
        var result = Result()
        var touched = lookupKeys ?? []
        try mergeCollections(into: &result, touched: &touched)
        try mergeEntries(lookupKeys: lookupKeys == nil ? nil : touched, into: &result)
        try removeDuplicateAliases()
        if context.hasChanges { try context.save() }
        return result
    }

    // MARK: - Collections

    private func mergeCollections(into result: inout Result, touched: inout Set<String>) throws {
        var collections = try context.fetch(FetchDescriptor<Collection>())
        // Same ID first (one record synced in twice), then same name
        for groupKey in [{ (c: Collection) in c.id }, { (c: Collection) in FolkStore.nameKey(c.name) }] {
            var survivors: [Collection] = []
            for group in Dictionary(grouping: collections, by: groupKey).values {
                let ordered = group.sorted(by: Self.collectionOrder)
                let winner = ordered[0]
                survivors.append(winner)
                var merged = false
                for loser in ordered.dropFirst() {
                    guard !Self.indistinguishable(loser, winner) else {
                        survivors.append(loser) // Same ID and name: no order every device agrees on, so keep both
                        continue
                    }
                    try move(loser, into: winner, result: &result, touched: &touched)
                    merged = true
                }
                if merged, !result.changedCollections.contains(where: { $0 === winner }) {
                    result.changedCollections.append(winner)
                }
            }
            collections = survivors
        }
    }

    /// The collection that survives a merge comes first: the smallest ID, then the smallest name.
    private static func collectionOrder(_ lhs: Collection, _ rhs: Collection) -> Bool {
        lhs.id != rhs.id ? lhs.id < rhs.id : lhs.name < rhs.name
    }

    private static func indistinguishable(_ lhs: Collection, _ rhs: Collection) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }

    private func move(_ loser: Collection, into winner: Collection, result: inout Result, touched: inout Set<String>) throws {
        for entry in loser.allEntries {
            let newLookupKey = Entry.lookupKey(collectionID: winner.id, key: entry.key)
            if entry.lookupKey != newLookupKey {
                result.removedLookupKeys.append(entry.lookupKey)
                entry.lookupKey = newLookupKey
            }
            entry.collection = winner
            touched.insert(newLookupKey)
            result.changedEntries.append(entry)
        }
        for record in loser.keyValueData ?? [] {
            record.collection = winner // Version 1.0 records LegacyMigrator hasn't converted yet
        }
        if loser.id != winner.id {
            context.insert(CollectionAlias(oldID: loser.id, newID: winner.id, createdAt: now))
            result.removedCollectionIDs.append(loser.id)
        }
        result.deletedModels.insert(loser.persistentModelID)
        context.delete(loser)
    }

    // MARK: - Entries

    private func mergeEntries(lookupKeys: Set<String>?, into result: inout Result) throws {
        let entries: [Entry]
        if let lookupKeys {
            guard !lookupKeys.isEmpty else { return }
            let keys = Array(lookupKeys)
            entries = try context.fetch(FetchDescriptor<Entry>(predicate: #Predicate { keys.contains($0.lookupKey) }))
        } else {
            entries = try context.fetch(FetchDescriptor<Entry>())
        }
        var deleted: Set<PersistentIdentifier> = []
        for group in Dictionary(grouping: entries, by: \.lookupKey).values where group.count > 1 {
            let ordered = group.sorted(by: Entry.isPreferred)
            var changed = false
            // A loser that ties with the winner on every compared value is the same content: keep it,
            // since devices could disagree on which copy to delete. A later write to the key breaks the tie.
            for loser in ordered.dropFirst() where Entry.isPreferred(ordered[0], over: loser) {
                deleted.insert(loser.persistentModelID)
                context.delete(loser)
                changed = true
            }
            if changed { result.changedEntries.append(ordered[0]) }
        }
        // The winner keeps the lookup key, so Spotlight keeps its item; drop deleted losers from the list
        result.changedEntries.removeAll { deleted.contains($0.persistentModelID) }
        result.deletedModels.formUnion(deleted)
    }

    // MARK: - Aliases

    /// Removes only aliases that point to themselves, which every device removes alike. Identical aliases
    /// (each device that ran the same merge adds one) are kept: if two devices each deleted the other's,
    /// none would be left. Aliases with different targets are resolved in `FolkStore.resolvedCollectionID`.
    private func removeDuplicateAliases() throws {
        let aliases = try context.fetch(FetchDescriptor<CollectionAlias>())
        for alias in aliases where alias.oldID == alias.newID {
            context.delete(alias)
        }
    }
}
