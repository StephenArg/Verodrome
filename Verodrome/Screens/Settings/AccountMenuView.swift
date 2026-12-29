import SwiftUI
import VerodromeKit

/// Compact account switcher shown from Home's person button.
struct AccountMenuView: View {
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var themeManager: ThemeManager

    @State private var showLogoutConfirm = false
    @State private var accountPendingRemoval: StoredAccount?
    @State private var showAddAccount = false
    @State private var showAvatarPicker = false
    @State private var isSwitching = false

    private var accounts: [StoredAccount] { account.allAccounts() }
    private var activeKey: AccountInfo.Key? { account.activeAccountKey() }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Accounts")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 8)

            ForEach(accounts, id: \.info.id) { stored in
                accountRow(stored)
            }

            menuButton("Add Account", systemImage: "plus.circle") {
                showAddAccount = true
            }

            if accounts.count > 1 {
                Toggle(isOn: mergeBinding) {
                    Label("Merge Libraries", systemImage: "square.stack.3d.up")
                        .font(.body)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }

            Divider().padding(.vertical, 6)

            if activeKey != nil {
                Toggle(isOn: autoCacheBinding) {
                    Label("Auto-download Newest", systemImage: "arrow.down.circle")
                        .font(.body)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Button {
                    showAvatarPicker = true
                } label: {
                    HStack {
                        Label("Account Picture", systemImage: "person.crop.circle")
                            .font(.body)
                        Spacer(minLength: 12)
                        AccountAvatarView(size: 28)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack {
                    Label("Accent Color", systemImage: "paintpalette")
                        .font(.body)
                    Spacer(minLength: 12)
                    ColorPicker(
                        "",
                        selection: accentColorBinding,
                        supportsOpacity: false
                    )
                    .labelsHidden()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                menuButton("Reset Accent Color", systemImage: "arrow.uturn.backward") {
                    themeManager.setAccountThemeColor(nil)
                }

                Divider().padding(.vertical, 6)
            }

            Button(role: .destructive) {
                showLogoutConfirm = true
            } label: {
                Label("Log Out", systemImage: "rectangle.portrait.and.arrow.right")
                    .font(.body)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 8)
        }
        // Wide enough for the longest row, "Auto-download Newest" and its switch, to
        // stay on one line.
        .frame(minWidth: 300, idealWidth: 340)
        .disabled(isSwitching)
        .confirmationDialog("Log out of Verodrome?", isPresented: $showLogoutConfirm) {
            Button("Log Out", role: .destructive) {
                account.logout()
            }
        }
        .confirmationDialog(
            "Remove this account?",
            isPresented: Binding(
                get: { accountPendingRemoval != nil },
                set: { if !$0 { accountPendingRemoval = nil } }
            )
        ) {
            Button("Remove", role: .destructive) {
                if let pending = accountPendingRemoval {
                    Task { await VerodromeKit.shared.removeAccount(pending.info) }
                }
                accountPendingRemoval = nil
            }
        }
        .sheet(isPresented: $showAddAccount) {
            NavigationStack {
                LoginView(onSuccess: { showAddAccount = false })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { showAddAccount = false }
                        }
                    }
            }
        }
        .sheet(isPresented: $showAvatarPicker) {
            AccountAvatarPickerView()
        }
    }

    @ViewBuilder
    private func accountRow(_ stored: StoredAccount) -> some View {
        let isActive = stored.info.key == activeKey
        Button {
            guard !isActive else { return }
            Task { await switchAccount(stored.info) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(stored.info.username)
                        .font(.body.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                    Text(stored.info.serverURL)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !isActive {
                Button("Remove", role: .destructive) {
                    accountPendingRemoval = stored
                }
            }
        }
    }

    private func menuButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var mergeBinding: Binding<Bool> {
        Binding(
            get: { settings.mergesAccounts },
            set: { merges in Task { await VerodromeKit.shared.setMergesAccounts(merges) } }
        )
    }

    private var autoCacheBinding: Binding<Bool> {
        Binding(
            get: {
                guard let key = activeKey else { return false }
                return settings.loadAccountSettings(for: key).autoCacheNewest
            },
            set: { newValue in
                guard let key = activeKey else { return }
                var accountSettings = settings.loadAccountSettings(for: key)
                accountSettings.autoCacheNewest = newValue
                settings.saveAccountSettings(accountSettings, for: key)
                VerodromeKit.shared.observableSettings.reload(accountKey: key)
            }
        )
    }

    private var accentColorBinding: Binding<Color> {
        Binding(
            get: {
                if let key = activeKey,
                   let hex = settings.loadAccountSettings(for: key).themeColorHex,
                   let color = Color(hex: hex) {
                    return color
                }
                return themeManager.accentColor
            },
            set: { themeManager.setAccountThemeColor($0) }
        )
    }

    @MainActor
    private func switchAccount(_ info: AccountInfo) async {
        isSwitching = true
        defer { isSwitching = false }
        do {
            try await VerodromeKit.shared.switchToAccount(info)
        } catch {
            ActionAlert.show(
                title: "Couldn't Sign In",
                message: "\(info.username)'s library on this iPhone is shown, but the server didn't accept the sign-in: \(error.localizedDescription)"
            )
        }
    }
}

/// Leading Home control — the active account's picture in a circle; opens the account menu.
struct HomeAccountButton: View {
    @State private var showMenu = false

    var body: some View {
        Button {
            showMenu = true
        } label: {
            // Large enough to nearly fill the toolbar's own button shape, so the picture
            // isn't a small dot inside a wide ring.
            AccountAvatarView(size: 36)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Accounts")
        .popover(isPresented: $showMenu, arrowEdge: .top) {
            AccountMenuView()
                .presentationCompactAdaptation(.popover)
        }
    }
}
