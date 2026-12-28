import SwiftUI
import VerodromeKit

/// What Verodrome is for, and the versions of everything involved.
struct AboutSettingsView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var accountStore: AccountStore

    var body: some View {
        Form {
            Section {
                header
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            Section("Mission") {
                Text("Verodrome’s mission is to give Navidrome, Ampache and other Subsonic servers a first-class app on iOS.\n\nI want it to be completely free, with all the features that others try to gatekeep behind subscriptions. There are no ads, no tracking and nothing to unlock, and it’s open source. Be sure to let me know how I can improve it for you!")
                    .listRowSeparator(.hidden)
            }

            Section {
                LabeledContent("Version", value: AppVersions.app)
                LabeledContent("Build", value: AppVersions.build)
                if let server = AppVersions.server(accountStore: accountStore, settings: settings) {
                    // Without the commit that Navidrome adds in parentheses.
                    LabeledContent(server.name, value: server.version?.split(separator: " ").first.map(String.init) ?? "Unknown")
                }
                LabeledContent(UIDevice.current.systemName, value: UIDevice.current.systemVersion)
            } header: {
                Text("Versions")
            } footer: {
                Text("© 2026 Vero Fide LLC. Licensed under the Apache License 2.0.")
            }
        }
        .verodromePlainList()
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var header: some View {
        VStack(spacing: 4) {
            Image(AppIconOption.current.previewAssetName)
                .resizable()
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            Text("Verodrome")
                .font(.title2.bold())
            Text("Music from your own server")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}
