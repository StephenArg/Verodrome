import SwiftUI
import VerodromeKit

/// The active account's picture, for the Accounts button and the picture picker.
@MainActor
final class AccountAvatarStore: ObservableObject {
    static let shared = AccountAvatarStore()

    /// Which picture the active account uses. Nil while signed out.
    @Published private(set) var avatar: AccountAvatar?
    /// That picture, ready to draw. Nil while signed out.
    @Published private(set) var image: UIImage?

    private let settings = SettingsStore.shared
    private let files = AccountAvatarFiles.shared

    private init() {
        NotificationCenter.default.addObserver(forName: .accountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.accountsChanged() }
        }
        reload()
    }

    /// Uses one of the photos that ship with the app.
    func choose(_ builtIn: BuiltInAvatar) {
        guard let key = AccountStore.shared.activeAccountKey() else { return }
        settings.setAvatar(.builtIn(builtIn), for: key)
        // The user's own photo isn't kept around once it is no longer in use.
        files.removePhoto(for: key)
        reload()
    }

    /// Uses a photo of the user's own, cropped to its middle square.
    ///
    /// - Throws: when the data isn't an image, or it can't be saved.
    func usePhoto(_ imageData: Data) async throws {
        guard let key = AccountStore.shared.activeAccountKey() else { return }
        let files = files
        // Decoding and re-encoding a full-size photo is too slow for the main thread.
        try await Task.detached(priority: .userInitiated) {
            _ = try files.savePhoto(from: imageData, for: key)
        }.value
        settings.setAvatar(.custom, for: key)
        reload()
    }

    private func accountsChanged() {
        files.prune(keeping: AccountStore.shared.allAccounts().map(\.info.key))
        reload()
    }

    private func reload() {
        guard let key = AccountStore.shared.activeAccountKey() else {
            avatar = nil
            image = nil
            return
        }
        var current = settings.avatar(for: key)
        var picture = picture(for: current, key: key)
        if picture == nil {
            // The photo it points at is gone or unreadable (the user's file was lost,
            // say). Start over with a built-in one rather than showing an empty circle.
            files.removePhoto(for: key)
            var generator = SystemRandomNumberGenerator()
            current = settings.assignRandomAvatar(for: key, using: &generator)
            picture = self.picture(for: current, key: key)
        }
        avatar = current
        image = picture
    }

    private func picture(for avatar: AccountAvatar, key: AccountInfo.Key) -> UIImage? {
        switch avatar {
        case .builtIn(let builtIn):
            UIImage(named: builtIn.assetName)
        case .custom:
            // Read through `Data` so replacing the file is never masked by a cached image.
            (try? Data(contentsOf: files.url(for: key))).flatMap(UIImage.init(data:))
        }
    }
}

/// The active account's picture in a circle. While signed out it is the plain person mark.
struct AccountAvatarView: View {
    let size: CGFloat

    @ObservedObject private var store = AccountAvatarStore.shared
    @EnvironmentObject private var themeManager: ThemeManager

    var body: some View {
        Group {
            if let image = store.image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(themeManager.accentColor)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .secondarySystemFill))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        }
    }
}
