import SwiftUI
import VerodromeKit

struct LibrarySettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var librarySync: LibrarySyncCoordinator
    @State private var isSyncing = false
    @State private var duplicateMessage: String?
    @State private var syncError: String?
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        Form {
            Section("Sync") {
                LabeledContent("Library Synced") {
                    Text(settings.isLibrarySynced ? "Yes" : "No").foregroundStyle(.secondary)
                }
                Button(isSyncing ? "Syncing…" : "Sync Now") { syncNow() }
                    .disabled(isSyncing || librarySync.isSyncing)
                Toggle("Show Sync Progress on Home", isOn: $settings.showLibrarySyncProgressOnHome)
                    .onChange(of: settings.showLibrarySyncProgressOnHome) { _, _ in
                        settings.save()
                    }
                if let syncError, !librarySync.isSyncing {
                    Text("Sync failed: \(syncError)").font(.caption).foregroundStyle(.red)
                }
                // Covers the background sync too, which holds the same lock and is what
                // disables the button — without this it looked like nothing was happening.
                if librarySync.isSyncing {
                    LibrarySyncStatusView(
                        progressText: librarySync.syncProgressText,
                        fraction: librarySync.syncFraction
                    )
                }
            }

            if account.allAccounts().count > 1 {
                Section {
                    Toggle("Merge Libraries", isOn: Binding(
                        get: { settings.mergesAccounts },
                        set: { merges in Task { await VerodromeKit.shared.setMergesAccounts(merges) } }
                    ))
                } header: {
                    Text("Accounts")
                } footer: {
                    Text("Shows the songs, albums, artists and playlists of all your accounts together. When this is off, you see only the library of the account you've switched to.")
                }
            }

            Section {
                Button("Resolve Duplicates") {
                    let count = (try? VerodromeKit.shared.resolveDuplicates()) ?? 0
                    duplicateMessage = count == 0 ? "No duplicates found." : "Merged \(count) duplicates."
                }
                if let duplicateMessage {
                    Text(duplicateMessage).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Maintenance")
            } footer: {
                Text("Merges songs, albums, and artists the server returned more than once.")
            }
        }
        .verodromePlainList()
        .navigationTitle("Library")
    }

    private func syncNow() {
        isSyncing = true
        syncError = nil
        Task {
            do {
                try await librarySync.syncLibrary()
            } catch is CancellationError {
                // The account was switched meanwhile.
            } catch {
                syncError = error.localizedDescription
            }
            isSyncing = false
        }
    }
}
