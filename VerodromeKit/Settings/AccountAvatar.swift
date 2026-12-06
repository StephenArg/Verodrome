import Foundation

/// The picture on the Accounts button: one of the photos that ship with the app, or one
/// the user picked from their own library.
public enum AccountAvatar: Hashable, Sendable {
    case builtIn(BuiltInAvatar)
    /// The user's own photo, kept by `AccountAvatarFiles`.
    case custom

    private static let customId = "custom"

    /// What `AccountSettings.avatarId` holds.
    public var storageId: String {
        switch self {
        case .builtIn(let avatar): avatar.id
        case .custom: Self.customId
        }
    }

    /// Nil for an id this build doesn't have a photo for.
    public init?(storageId: String) {
        if storageId == Self.customId {
            self = .custom
        } else if let avatar = BuiltInAvatar.all.first(where: { $0.id == storageId }) {
            self = .builtIn(avatar)
        } else {
            return nil
        }
    }
}

/// One of the photos that ship with the app. The images themselves are in the app's
/// asset catalog under `Avatars/`, and `NOTICE` lists where each one came from.
public struct BuiltInAvatar: Identifiable, Hashable, Sendable {
    public enum Category: String, CaseIterable, Identifiable, Sendable {
        case landscapes
        case animals
        case cities

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .landscapes: "Landscapes"
            case .animals: "Animals"
            case .cities: "Cities"
            }
        }

        fileprivate var idPrefix: String {
            switch self {
            case .landscapes: "landscape"
            case .animals: "animal"
            case .cities: "city"
            }
        }
    }

    /// Stored in the account's settings, so an id is never reused for a different photo.
    public let id: String
    public let category: Category
    /// What the photo shows. Read out by VoiceOver in place of the image.
    public let name: String

    /// The image's name in the app's asset catalog.
    public var assetName: String { "Avatars/\(id)" }

    public static let all: [BuiltInAvatar] =
        photos(.landscapes, [
            "Northern lights over Lofoten",
            "Snowy peaks of the Marmolada",
            "Palm trees in a green valley",
            "Sunset over the sea",
            "Spruce forest",
            "River rapids below forested hills",
            "Green coast with a lone tree",
            "Orange cliff above a blue sea",
            "Abandoned bus in the desert",
            "Mountain ridges in haze",
        ])
        + photos(.animals, [
            "Kingfisher",
            "Red panda",
            "Arctic fox",
            "Flamingo",
            "Lynx",
            "Green frog",
            "Peacock",
            "Capybara",
            "Butterfly on a flower",
            "Iguana",
        ])
        + photos(.cities, [
            "Hong Kong at night",
            "Shanghai skyline",
            "Musée d'Orsay, Paris",
            "Tokyo Skytree",
            "Chain Bridge, Budapest, at night",
            "Rio de Janeiro at sunset",
            "Supertree Grove, Singapore",
            "Château Frontenac, Quebec City, at night",
            "Athens",
            "Granada",
        ])

    public static func all(in category: Category) -> [BuiltInAvatar] {
        all.filter { $0.category == category }
    }

    public static func random<Generator: RandomNumberGenerator>(using generator: inout Generator) -> BuiltInAvatar {
        // `all` is a fixed, non-empty list.
        all.randomElement(using: &generator)!
    }

    /// Numbers a category's photos in order: `landscape-01`, `landscape-02`, …
    private static func photos(_ category: Category, _ names: [String]) -> [BuiltInAvatar] {
        names.enumerated().map { index, name in
            BuiltInAvatar(
                id: String(format: "%@-%02d", category.idPrefix, index + 1),
                category: category,
                name: name
            )
        }
    }
}
