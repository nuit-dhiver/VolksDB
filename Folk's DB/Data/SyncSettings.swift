//
//  SyncSettings.swift
//  Folk's DB
//
//  The iCloud Sync switch. It's read once, when the ModelContainer is created,
//  so a change takes effect the next time the app launches.
//
import Foundation

enum SyncSettings {
    static let enabledKey = "iCloudSyncEnabled"
    static let cloudKitContainerID = "iCloud.Mohammad-Hossein-Emami.Folk-s-DB"

    /// On unless the user turned it off.
    static var isEnabled: Bool {
        #if DEBUG && targetEnvironment(simulator)
        // Seeding demo data deletes everything, which must never reach the iCloud account the simulator uses
        if ProcessInfo.processInfo.arguments.contains(DemoData.launchArgument) { return false }
        #endif
        return UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }
}
