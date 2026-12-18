//
//  Persistence.swift
//  Folk's DB
//
//  The single ModelContainer shared by the UI and by App Intents.
//
import CoreData
import Foundation
import SwiftData

enum Persistence {
    static let schema: [any PersistentModel.Type] = [Collection.self, Entry.self, KeyValueData.self, CollectionAlias.self]

    enum SyncState: Equatable {
        case off // Turned off in Settings
        case on // Mirroring to the private CloudKit database
        case unavailable // Turned on, but the CloudKit-backed store couldn't be loaded
    }

    /// Whether this launch syncs. Set when `shared` is created.
    private(set) static var syncState: SyncState = .off

    // Default configuration name and location, the same store version 1.0 used, so existing data is picked up
    static let shared: ModelContainer = {
        let schema = Schema(Self.schema)
        if SyncSettings.isEnabled {
            #if DEBUG
            initializeCloudKitSchemaIfRequested()
            #endif
            do {
                let configuration = ModelConfiguration(schema: schema, cloudKitDatabase: .private(SyncSettings.cloudKitContainerID))
                let container = try ModelContainer(for: schema, configurations: configuration)
                syncState = .on
                return container
            } catch {
                // Never lose access to local data because of iCloud: open the same store without syncing
                print("Opening the iCloud-synced store failed, continuing without sync: \(error)")
                syncState = .unavailable
            }
        }
        do {
            let configuration = ModelConfiguration(schema: schema, cloudKitDatabase: .none)
            return try ModelContainer(for: schema, configurations: configuration)
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }()

    #if DEBUG
    /// Launch argument that creates every record type, with all its fields, in the CloudKit Development environment.
    /// Normal use never saves some models (`CollectionAlias`, `KeyValueData`), so syncing alone leaves them out of the
    /// schema that gets deployed to Production. Run once after each schema change, then deploy in CloudKit Console.
    static let initializeSchemaArgument = "-initializeCloudKitSchema"

    private static func initializeCloudKitSchemaIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains(initializeSchemaArgument) else { return }
        // A throwaway store, so the user's data is never opened through Core Data
        let directory = FileManager.default.temporaryDirectory.appending(path: "CloudKitSchema-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard let model = NSManagedObjectModel.makeManagedObjectModel(for: schema) else {
                print("CloudKit schema: couldn't build the managed object model")
                return
            }
            try autoreleasepool {
                let description = NSPersistentStoreDescription(url: directory.appending(path: "Schema.store"))
                description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: SyncSettings.cloudKitContainerID)
                description.shouldAddStoreAsynchronously = false
                let container = NSPersistentCloudKitContainer(name: "CloudKitSchema", managedObjectModel: model)
                container.persistentStoreDescriptions = [description]
                var loadError: Error?
                container.loadPersistentStores { _, error in loadError = error }
                if let loadError { throw loadError }
                try container.initializeCloudKitSchema()
                for store in container.persistentStoreCoordinator.persistentStores {
                    try container.persistentStoreCoordinator.remove(store)
                }
            }
            print("CloudKit schema: initialized in the Development environment")
        } catch {
            print("CloudKit schema: initialization failed: \(error)")
        }
    }
    #endif

    static func inMemory() -> ModelContainer {
        // `.none`: the default, `.automatic`, would try to sync once the app has iCloud entitlements
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        do {
            return try ModelContainer(for: Schema(schema), configurations: configuration)
        } catch {
            fatalError("Failed to create in-memory ModelContainer: \(error)")
        }
    }
}
