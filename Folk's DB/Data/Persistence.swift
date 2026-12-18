//
//  Persistence.swift
//  Folk's DB
//
//  The single ModelContainer shared by the UI and by App Intents.
//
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
