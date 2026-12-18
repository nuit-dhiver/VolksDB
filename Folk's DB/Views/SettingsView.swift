//
//  SettingsView.swift
//  Folk's DB
//
//  The iCloud Sync switch and its status.
//
import CloudKit
import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SyncSettings.enabledKey) private var syncEnabled = true
    @State private var accountStatus: CKAccountStatus?

    /// Whether this launch syncs; the switch applies from the next launch
    private let runningState = Persistence.syncState

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("iCloud Sync", systemImage: "icloud", isOn: $syncEnabled)
                    if let status = statusText {
                        LabeledContent("Status", value: status)
                    }
                } footer: {
                    Text(footerText)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                accountStatus = try? await CKContainer(identifier: SyncSettings.cloudKitContainerID).accountStatus()
            }
        }
    }

    private var statusText: String? {
        if syncEnabled != (runningState != .off) {
            return syncEnabled ? "Starts next launch" : "Stops next launch"
        }
        guard syncEnabled else { return nil }
        if runningState == .unavailable { return "Unavailable" }
        switch accountStatus {
        case .available?: return "On"
        case .noAccount?: return "Not signed in to iCloud"
        case .restricted?, .temporarilyUnavailable?: return "iCloud unavailable"
        default: return nil
        }
    }

    private var footerText: String {
        var text = "Keeps your collections and entries the same on every iPhone and iPad signed in to your iCloud account. Data is stored in your private iCloud database, which only you can access."
        if syncEnabled != (runningState != .off) {
            text += "\n\nThe change takes effect the next time you open VolksDB."
        }
        return text
    }
}

#Preview {
    SettingsView()
}
