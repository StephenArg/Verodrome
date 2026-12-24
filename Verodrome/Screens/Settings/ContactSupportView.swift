import SwiftUI

/// The ways to get help: the private chat, and the two public places.
struct ContactSupportView: View {
    var body: some View {
        Form {
            Section {
                NavigationLink { MaintainerChatView(title: "Chat with Maintainer") } label: {
                    SupportRowLabel(title: "Chat with Maintainer", systemImage: "text.bubble")
                }
            } footer: {
                Text("Private, and anonymous unless you give a name. No account needed.")
            }
            SupportLinksSection()
        }
        .verodromePlainList()
        .navigationTitle("Contact Support")
    }
}

struct SupportLinksSection: View {
    var body: some View {
        Section {
            row("Discord", systemImage: "bubble.left.and.bubble.right", url: Support.discord)
            row("GitHub Issues", systemImage: "ladybug", url: Support.issues)
        } footer: {
            Text("Anyone can read what you post there. Both need an account.")
        }
    }

    private func row(_ title: String, systemImage: String, url: URL) -> some View {
        Link(destination: url) {
            HStack {
                SupportRowLabel(title: title, systemImage: systemImage)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}

private struct SupportRowLabel: View {
    @EnvironmentObject private var themeManager: ThemeManager
    let title: String
    let systemImage: String

    var body: some View {
        Label {
            Text(title).foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(themeManager.accentColor)
        }
    }
}
