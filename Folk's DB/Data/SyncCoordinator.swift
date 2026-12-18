//
//  SyncCoordinator.swift
//  Folk's DB
//
//  Applies what iCloud sync brings in. CloudKit writes imported changes straight into the store, past
//  FolkStore, so this reads them from SwiftData history afterwards and does what FolkStore would have:
//  merges duplicates (SyncMerger), keeps Spotlight current and refreshes the Siri phrase parameters.
//  Runs at launch, when the app becomes active, and shortly after the store reports a remote change.
//
import CoreData
import Foundation
import SwiftData

@MainActor
final class SyncCoordinator {
    /// Set on the main context, so history tells this app's own writes apart from imported ones
    static let localAuthor = "app"
    private static let tokenKey = "syncHistoryToken"
    private static let checkedAllKey = "syncCheckedAll"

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

    /// Applies changes imported since the last run, then watches for more.
    func start() {
        processChanges()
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
            let token = storedToken
            if token == nil && !defaults.bool(forKey: Self.checkedAllKey) {
                // First run: no record of what's been handled, so check everything once
                try SyncMerger(context: context).merge()
                store.reindexAll()
                FolkShortcuts.updateAppShortcutParameters()
                defaults.set(true, forKey: Self.checkedAllKey)
                storedToken = try context.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>()).last?.token
                return
            }
            // Without a token (the store had no history yet), everything recorded since is new
            let descriptor = token.map { token in
                HistoryDescriptor<DefaultHistoryTransaction>(predicate: #Predicate { $0.token > token })
            } ?? HistoryDescriptor<DefaultHistoryTransaction>()
            let transactions = try context.fetchHistory(descriptor)
            guard let latest = transactions.last?.token else { return }
            let changes = Self.importedChanges(in: transactions)
            if !changes.isEmpty {
                apply(changes, store: store)
            }
            storedToken = latest
        } catch {
            print("Applying iCloud changes failed: \(error)")
        }
    }

    // MARK: - Reading history

    struct ImportedChanges {
        var entryIDs: Set<PersistentIdentifier> = []
        var deletedLookupKeys: Set<String> = []
        var collectionIDs: Set<PersistentIdentifier> = []
        var deletedCollectionIDs: Set<String> = []

        var isEmpty: Bool {
            entryIDs.isEmpty && deletedLookupKeys.isEmpty && collectionIDs.isEmpty && deletedCollectionIDs.isEmpty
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
                default:
                    break
                }
            }
        }
        return changes
    }

    // MARK: - Applying

    private func apply(_ changes: ImportedChanges, store: FolkStore) {
        let context = container.mainContext
        let entryIDs = Array(changes.entryIDs)
        let collectionIDs = Array(changes.collectionIDs)
        // Fetched rather than looked up one by one, so rows deleted since then are skipped
        let entries = (try? context.fetch(FetchDescriptor<Entry>(predicate: #Predicate { entryIDs.contains($0.persistentModelID) }))) ?? []
        let collections = (try? context.fetch(FetchDescriptor<Collection>(predicate: #Predicate { collectionIDs.contains($0.persistentModelID) }))) ?? []

        let merged: SyncMerger.Result
        do {
            merged = try SyncMerger(context: context).merge(lookupKeys: Set(entries.map(\.lookupKey)))
        } catch {
            print("Merging iCloud duplicates failed: \(error)")
            merged = SyncMerger.Result()
        }

        // Spotlight: imported and merged entries, plus every entry of a renamed or new collection
        let date = store.now()
        var toIndex = entries.filter { !$0.isDeleted && !$0.isExpired(at: date) }
        toIndex += merged.changedEntries.filter { !$0.isExpired(at: date) }
        let liveCollections = (collections + merged.changedCollections).filter { !$0.isDeleted }
        toIndex += liveCollections.flatMap(\.allEntries).filter { !$0.isExpired(at: date) }
        // Collections whose entry count changed
        let collectionsToIndex = liveCollections + entries.compactMap(\.collection).filter { !$0.isDeleted }

        var removedLookupKeys = changes.deletedLookupKeys.union(merged.removedLookupKeys)
        removedLookupKeys.subtract(toIndex.map(\.lookupKey))
        store.deindex(lookupKeys: Array(removedLookupKeys), collectionIDs: Array(changes.deletedCollectionIDs.union(merged.removedCollectionIDs)))
        store.index(entries: Self.unique(toIndex), collections: Self.unique(collectionsToIndex))

        if !changes.collectionIDs.isEmpty || !changes.deletedCollectionIDs.isEmpty || !merged.removedCollectionIDs.isEmpty {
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
