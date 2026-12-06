import PhotosUI
import SwiftUI
import VerodromeKit

/// Chooses the active account's picture: a photo from the user's library, or one of the
/// thirty that ship with the app.
struct AccountAvatarPickerView: View {
    @ObservedObject private var store = AccountAvatarStore.shared
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.dismiss) private var dismiss

    @State private var pickedPhoto: PhotosPickerItem?
    @State private var isImporting = false
    @State private var importFailed = false

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 5)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 28) {
                    header

                    ForEach(BuiltInAvatar.Category.allCases) { category in
                        section(for: category)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .verodromeScreenBackground()
            .navigationTitle("Account Picture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(themeManager.accentColor)
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            Task { await usePhoto(item) }
        }
        .alert("Couldn't Use That Photo", isPresented: $importFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try a different one.")
        }
    }

    // MARK: - Current picture and the user's own

    private var header: some View {
        VStack(spacing: 16) {
            AccountAvatarView(size: 104)
                .overlay {
                    if isImporting {
                        ProgressView()
                            .controlSize(.large)
                            .tint(.white)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(.black.opacity(0.35), in: Circle())
                    }
                }
                .accessibilityLabel(currentLabel)

            PhotosPicker(selection: $pickedPhoto, matching: .images) {
                Label("Choose Photo", systemImage: "photo.on.rectangle")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .disabled(isImporting)
        }
        .frame(maxWidth: .infinity)
    }

    private var currentLabel: String {
        switch store.avatar {
        case .builtIn(let builtIn): "Current picture: \(builtIn.name)"
        case .custom: "Current picture: your photo"
        case nil: "No picture"
        }
    }

    private func usePhoto(_ item: PhotosPickerItem) async {
        isImporting = true
        defer {
            isImporting = false
            // Cleared so picking the same photo again still counts as a change.
            pickedPhoto = nil
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                importFailed = true
                return
            }
            try await store.usePhoto(data)
            Haptics.impact(.light)
        } catch {
            importFailed = true
        }
    }

    // MARK: - Built-in photos

    private func section(for category: BuiltInAvatar.Category) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(category.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            LazyVGrid(columns: Self.columns, spacing: 12) {
                ForEach(BuiltInAvatar.all(in: category)) { builtIn in
                    tile(for: builtIn)
                }
            }
        }
    }

    private func tile(for builtIn: BuiltInAvatar) -> some View {
        let isSelected = store.avatar == .builtIn(builtIn)
        return Button {
            guard !isSelected else { return }
            Haptics.impact(.light)
            store.choose(builtIn)
        } label: {
            Image(builtIn.assetName)
                .resizable()
                .aspectRatio(1, contentMode: .fit)
                .clipShape(Circle())
                // The gap between photo and ring is always there, so choosing a photo
                // doesn't resize it.
                .padding(4)
                .overlay {
                    Circle().strokeBorder(
                        isSelected ? themeManager.accentColor : .clear,
                        lineWidth: 2.5
                    )
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .animation(.snappy(duration: 0.2), value: isSelected)
        .accessibilityLabel(builtIn.name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
