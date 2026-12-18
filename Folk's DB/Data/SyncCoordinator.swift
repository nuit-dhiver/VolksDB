//
//  SyncCoordinator.swift
//  Folk's DB
//
//  Applies what iCloud sync brings in. CloudKit writes imported changes straight into the store, past
//  FolkStore, so this reads them from SwiftData history afterwards and does what FolkStore would have:
//  merges duplicates (SyncMerger), keeps Spotlight current and refreshes the Siri phrase parameters.
//  Runs shortly after launch, when the app becomes active, and shortly after the store reports a remote change.
//  The history token only moves past changes that were applied. When anything fails (including a token
//  whose history is gone), the next run checks everything again instead.
//
import CoreData
import Foundation
import SwiftData

@MainActor
final class SyncCoordinator {
    /// Set on the main context, so history tells this app's own writes apart from imported ones
    static let localAuthor = "app"
    private static let tokenKey = "syncHistoryToken"
    private static let checkedAllKey = "syncCheckedAll" // False forces a full pass on the next run

    private let container: ModelContainer
    private let indexesSpotlight: Bool
    private let defaults: UserDefaults
    private var observers: [NSObjectProtocol] = []
    private var pending: Task<Void, Never>?

    init(container: ModelContainer, indexesSpotlight: Bool = true, defaults: UserDefaults = .standard) {
        self.container = container
        self.indexesSpotlight = indexesSpotlight
        self.defaults = defaults
        container.mainContext.author = Self.localAuthor
    }

    /// Watches for imported changes, and applies those since the last run once launch has finished:
    /// a background launch for one Shortcuts action shouldn't wait for it.
    func start() {
        scheduleProcessing()
        let names: [Notification.Name] = [.NSPersistentStoreRemoteChange, NSPersistentCloudKitContainer.eventChangedNotification]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleProcessing() }
            }
        }
    }

    /// Imports arrive in bursts, so wait for a quiet moment.
    func scheduleProcessing() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.processChanges()
        }
    }

    func processChanges() {
        let context = container.mainContext
        let store = FolkStore(context: context, indexesSpotlight: indexesSpotlight)
        do {
            guard defaults.bool(forKey: Self.checkedAllKey) else {
                try fullPass(store: store)
                return
            }
            // Without a token (the store had no history yet), everything recorded since is new
            let descriptor = storedToken.map { token in
                HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate { $0.token > token })
            } ?? HistoryDescriptor<DefaultHistoryTransaction>()
            let transactions = try context.fetchHistory(descriptor)
            guard let latest = transactions.last?.token else { return }
            let changes = Self.importedChanges(in: transactions)
            if !changes.isEmpty {
                try apply(changes, store: store)
            }
            storedToken = latest
        } catch {
            // Nothing was skipped: check everything on the next run, which also recovers from a lost token
            print("Applying iCloud changes failed, checking everything next time: \(error)")
            defaults.set(false, forKey: Self.checkedAllKey)
        }
    }

    /// Checks everything: the first run, and the run after a failure.
    private func fullPass(store: FolkStore) throws {
        let context = container.mainContext
        // Taken before merging, so a change imported while this runs is applied by the next run, not skipped
        let latest = try latestToken()
        let merged = try SyncMerger(context: context).merge()
        store.deindex(lookupKeys: merged.removedLookupKeys, collectionIDs: merged.removedCollectionIDs)
        store.reindexAll()
        FolkShortcuts.updateAppShortcutParameters()
        storedToken = latest
        defaults.set(true, forKey: Self.checkedAllKey)
    }

    private func latestToken() throws -> DefaultHistoryToken? {
        var descriptor = HistoryDescriptor<DefaultHistoryTransaction>()
        descriptor.sortBy = [SortDescriptor(\.token, order: .reverse)]
        descriptor.fetchLimit = 1
        return try container.mainContext.fetchHistory(descriptor).first?.token
    }

    // MARK: - Reading history

    struct ImportedChanges {
        var entryIDs: Set<PersistentIdentifier> = []
        var deletedLookupKeys: Set<String> = []
        var collectionIDs: Set<PersistentIdentifier> = []
        var deletedCollectionIDs: Set<String> = []
        /// Merges another device made: their old collection IDs, whose lookup keys left Spotlight there
        var aliasIDs: Set<PersistentIdentifier> = []

        var isEmpty: Bool {
            entryIDs.isEmpty && deletedLookupKeys.isEmpty && collectionIDs.isEmpty && deletedCollectionIDs.isEmpty && aliasIDs.isEmpty
        }
    }

    static func importedChanges(in transactions: [DefaultHistoryTransaction]) -> ImportedChanges {
        var changes = ImportedChanges()
        for transaction in transactions where transaction.author != localAuthor {
            for change in transaction.changes {
                switch change {
                case .insert(let insert as DefaultHistoryInsert<Entry>):
                    changes.entryIDs.insert(insert.changedPersistentIdentifier)
                case .update(let update as DefaultHistoryUpdate<Entry>):
                    changes.entryIDs.insert(update.changedPersistentIdentifier)
                case .delete(let delete as DefaultHistoryDelete<Entry>):
                    if let lookupKey = delete.tombstone[\.lookupKey] as? String { changes.deletedLookupKeys.insert(lookupKey) }
                case .insert(let insert as DefaultHistoryInsert<Collection>):
                    changes.collectionIDs.insert(insert.changedPersistentIdentifier)
                case .update(let update as DefaultHistoryUpdate<Collection>):
                    changes.collectionIDs.insert(update.changedPersistentIdentifier)
                case .delete(let delete as DefaultHistoryDelete<Collection>):
                    if let id = delete.tombstone[\.id] as? String { changes.deletedCollectionIDs.insert(id) }
                case .insert(let insert as DefaultHistoryInsert<CollectionAlias>):
                    changes.aliasIDs.insert(insert.changedPersistentIdentifier)
                default:
                    break
                }
            }
        }
        return changes
    }

    // MARK: - Applying

    private func apply(_ changes: ImportedChanges, store: FolkStore) throws {
        let context = container.mainContext
        let entryIDs = Array(changes.entryIDs)
        let collectionIDs = Array(changes.collectionIDs)
        let aliasIDs = Array(changes.aliasIDs)
        // Fetched rather than looked up one by one, so rows deleted since then are skipped
        let entries = try context.fetch(FetchDescriptor<Entry>(predicate: #Predicate { entryIDs.contains($0.persistentModelID) }))
        let collections = try context.fetch(FetchDescriptor<Collection>(predicate: #Predicate { collectionIDs.contains($0.persistentModelID) }))
        let aliases = try context.fetch(FetchDescriptor<CollectionAlias>(predicate: #Predicate { aliasIDs.contains($0.persistentModelID) }))

        let merged = try SyncMerger(context: context).merge(lookupKeys: Set(entries.map(\.lookupKey)))
        // The merge has saved, so rows it deleted no longer report isDeleted: skip them by ID
        func alive(_ model: some PersistentModel) -> Bool { !merged.deletedModels.contains(model.persistentModelID) }
        let liveEntries = entries.filter(alive)

        // Spotlight: imported and merged entries, plus every entry of a renamed or new collection
        let date = store.now()
        var toIndex = liveEntries.filter { !$0.isExpired(at: date) }
        toIndex += merged.changedEntries.filter { !$0.isExpired(at: date) }
        let liveCollections = (collections + merged.changedCollections).filter(alive)
        toIndex += liveCollections.flatMap(\.allEntries).filter { !$0.isExpired(at: date) }
        // Collections whose entry count changed
        let collectionsToIndex = liveCollections + liveEntries.compactMap(\.collection).filter(alive)

        var removedLookupKeys = changes.deletedLookupKeys.union(merged.removedLookupKeys)
        // Another device merged a collection away: its entries now sit in the target under the same keys,
        // and their old lookup keys are still indexed here
        for alias in aliases {
            let target = store.collection(id: alias.newID)
            removedLookupKeys.formUnion((target?.allEntries ?? []).map { Entry.lookupKey(collectionID: alias.oldID, key: $0.key) })
        }
        removedLookupKeys.subtract(toIndex.map(\.lookupKey))
        store.deindex(lookupKeys: Array(removedLookupKeys), collectionIDs: Array(changes.deletedCollectionIDs.union(merged.removedCollectionIDs)))
        store.index(entries: Self.unique(toIndex), collections: Self.unique(collectionsToIndex))

        if !changes.collectionIDs.isEmpty || !changes.deletedCollectionIDs.isEmpty || !changes.aliasIDs.isEmpty || !merged.removedCollectionIDs.isEmpty {
            FolkShortcuts.updateAppShortcutParameters()
        }
    }

    private static func unique<T: PersistentModel>(_ models: [T]) -> [T] {
        var seen: Set<PersistentIdentifier> = []
        return models.filter { seen.insert($0.persistentModelID).inserted }
    }

    // MARK: - Token

    private var storedToken: DefaultHistoryToken? {
        get {
            defaults.data(forKey: Self.tokenKey).flatMap { try? JSONDecoder().decode(DefaultHistoryToken.self, from: $0) }
        }
        set {
            defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.tokenKey)
        }
    }
}
