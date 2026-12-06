import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import VerodromeKit

/// The picture on the Accounts button: the built-in set, the random first pick, and how a
/// photo of the user's own is cropped and stored.
final class AccountAvatarTests: XCTestCase {
    private let key = AccountInfo.Key(serverHash: "server", userHash: "user")

    // MARK: - Built-in set

    func testThereAreTenBuiltInPhotosOfEachKind() {
        XCTAssertEqual(BuiltInAvatar.all.count, 30)
        for category in BuiltInAvatar.Category.allCases {
            XCTAssertEqual(BuiltInAvatar.all(in: category).count, 10, "\(category)")
        }
        XCTAssertEqual(Set(BuiltInAvatar.all.map(\.id)).count, 30, "ids are what gets stored, so they can't repeat")
        XCTAssertFalse(BuiltInAvatar.all.contains { $0.name.isEmpty }, "the name is the VoiceOver label")
    }

    /// The ids live in the kit and the photos in the app's asset catalog; nothing else
    /// would notice one of them going missing until a blank circle showed up.
    func testEveryBuiltInPhotoIsInTheAssetCatalog() throws {
        let catalog = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Verodrome/Assets.xcassets")
        for avatar in BuiltInAvatar.all {
            let imageSet = catalog.appendingPathComponent(avatar.assetName + ".imageset")
            let contents = try JSONSerialization.jsonObject(
                with: Data(contentsOf: imageSet.appendingPathComponent("Contents.json"))
            ) as? [String: Any]
            let images = try XCTUnwrap(contents?["images"] as? [[String: Any]], avatar.id)
            let filename = try XCTUnwrap(images.compactMap { $0["filename"] as? String }.first, avatar.id)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: imageSet.appendingPathComponent(filename).path),
                "\(avatar.id) has no image file"
            )
        }
    }

    func testStorageIdRoundTrips() {
        for avatar in BuiltInAvatar.all.map(AccountAvatar.builtIn) + [.custom] {
            XCTAssertEqual(AccountAvatar(storageId: avatar.storageId), avatar)
        }
        XCTAssertNil(AccountAvatar(storageId: "landscape-99"), "a photo this build doesn't have")
        XCTAssertNil(AccountAvatar(storageId: ""))
    }

    // MARK: - Stored choice

    func testAccountSettingsKeepThePictureAndReadOlderDataWithoutOne() throws {
        var settings = AccountSettings()
        settings.avatarId = "animal-03"
        let decoded = try JSONDecoder().decode(AccountSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(decoded.avatarId, "animal-03")

        let older = try JSONDecoder().decode(AccountSettings.self, from: Data(#"{"autoCacheNewest":true}"#.utf8))
        XCTAssertNil(older.avatarId)
        XCTAssertTrue(older.autoCacheNewest)
    }

    @MainActor
    func testAnAccountWithoutAPictureIsGivenOneAtRandomAndKeepsIt() throws {
        let store = try makeStore()
        var generator = SeededGenerator(seed: 7)
        let first = store.avatar(for: key, using: &generator)
        guard case .builtIn = first else { return XCTFail("the first picture is a built-in photo") }

        // Asked again with the generator further along: the stored pick answers, not a new draw.
        for _ in 0..<20 {
            XCTAssertEqual(store.avatar(for: key, using: &generator), first)
        }
        XCTAssertEqual(store.loadAccountSettings(for: key).avatarId, first.storageId)
    }

    @MainActor
    func testTheFirstPictureIsDrawnFromTheWholeSet() throws {
        let store = try makeStore()
        var generator = SeededGenerator(seed: 1)
        var categories = Set<BuiltInAvatar.Category>()
        var ids = Set<String>()
        for index in 0..<300 {
            let account = AccountInfo.Key(serverHash: "server", userHash: "user-\(index)")
            guard case .builtIn(let avatar) = store.avatar(for: account, using: &generator) else {
                return XCTFail("expected a built-in photo")
            }
            categories.insert(avatar.category)
            ids.insert(avatar.id)
        }
        XCTAssertEqual(categories, Set(BuiltInAvatar.Category.allCases))
        XCTAssertGreaterThan(ids.count, 20, "300 draws from 30 should reach nearly all of them")
    }

    @MainActor
    func testAnUnknownStoredPictureIsReplacedByANewPick() throws {
        let store = try makeStore()
        var settings = store.loadAccountSettings(for: key)
        settings.avatarId = "landscape-99"
        store.saveAccountSettings(settings, for: key)

        var generator = SeededGenerator(seed: 3)
        let picked = store.avatar(for: key, using: &generator)
        guard case .builtIn = picked else { return XCTFail("expected a built-in photo") }
        XCTAssertEqual(store.loadAccountSettings(for: key).avatarId, picked.storageId)
    }

    @MainActor
    func testChoosingAPictureLeavesTheRestOfTheAccountSettingsAlone() throws {
        let store = try makeStore()
        var settings = store.loadAccountSettings(for: key)
        settings.themeColorHex = "#FF8800"
        settings.autoCacheNewest = true
        store.saveAccountSettings(settings, for: key)

        store.setAvatar(.custom, for: key)

        let saved = store.loadAccountSettings(for: key)
        XCTAssertEqual(saved.avatarId, "custom")
        XCTAssertEqual(saved.themeColorHex, "#FF8800")
        XCTAssertTrue(saved.autoCacheNewest)
        XCTAssertEqual(store.avatar(for: key), .custom)
    }

    /// Another account's picture is set without touching what the running app shows.
    @MainActor
    func testChoosingAPictureForAnotherAccountDoesNotApplyItsSettingsToTheApp() throws {
        let store = try makeStore()
        let other = AccountInfo.Key(serverHash: "server", userHash: "other")
        var otherSettings = store.loadAccountSettings(for: other)
        otherSettings.homeSections = [.recentlyAdded]
        store.saveAccountSettings(otherSettings, for: other)
        store.enabledHomeSections = HomeSection.allCases

        store.setAvatar(.custom, for: other)

        XCTAssertEqual(store.enabledHomeSections, HomeSection.allCases)
        XCTAssertEqual(store.loadAccountSettings(for: other).homeSections, [.recentlyAdded])
    }

    // MARK: - The user's own photo

    func testAPhotoIsCutToItsMiddleSquareAndScaledDown() throws {
        // Three vertical bands; only the middle one should survive the crop.
        let wide = try Self.bandedImage(width: 1800, height: 600, type: .png)
        let jpeg = try XCTUnwrap(AccountAvatarFiles.squareJPEG(from: wide, side: 256))
        let image = try Self.decode(jpeg)
        XCTAssertEqual(image.width, 256)
        XCTAssertEqual(image.height, 256)
        for x in [8, 128, 248] {
            let pixel = try Self.pixel(of: image, x: x, y: 128)
            XCTAssertGreaterThan(pixel.green, 200, "x=\(x)")
            XCTAssertLessThan(pixel.red, 60, "x=\(x)")
            XCTAssertLessThan(pixel.blue, 60, "x=\(x)")
        }
    }

    func testATallPhotoIsCutTheSameWay() throws {
        let tall = try Self.bandedImage(width: 600, height: 1800, type: .jpeg, horizontalBands: true)
        let image = try Self.decode(XCTUnwrap(AccountAvatarFiles.squareJPEG(from: tall, side: 300)))
        XCTAssertEqual(image.width, 300)
        XCTAssertEqual(image.height, 300)
        for y in [10, 150, 290] {
            let pixel = try Self.pixel(of: image, x: 150, y: y)
            XCTAssertGreaterThan(pixel.green, 180, "y=\(y)")
            XCTAssertLessThan(pixel.red, 80, "y=\(y)")
        }
    }

    func testASmallPhotoIsNotEnlarged() throws {
        let small = try Self.bandedImage(width: 300, height: 120, type: .png)
        let image = try Self.decode(XCTUnwrap(AccountAvatarFiles.squareJPEG(from: small, side: 512)))
        XCTAssertEqual(image.width, 120)
        XCTAssertEqual(image.height, 120)
    }

    /// JPEG has no transparency; a cut-out must land on white, not black.
    func testTransparencyIsFilledWithWhite() throws {
        let clear = try Self.encode(Self.context(width: 200, height: 200, opaque: false), type: .png)
        let image = try Self.decode(XCTUnwrap(AccountAvatarFiles.squareJPEG(from: clear, side: 100)))
        let pixel = try Self.pixel(of: image, x: 50, y: 50)
        XCTAssertGreaterThan(pixel.red, 240)
        XCTAssertGreaterThan(pixel.green, 240)
        XCTAssertGreaterThan(pixel.blue, 240)
    }

    func testDataThatIsNotAnImageIsRejected() {
        XCTAssertNil(AccountAvatarFiles.squareJPEG(from: Data("not a picture".utf8)))
        XCTAssertNil(AccountAvatarFiles.squareJPEG(from: Data()))
    }

    func testAPhotoIsSavedReplacedAndRemovedPerAccount() throws {
        let files = try makeFiles()
        XCTAssertFalse(files.hasPhoto(for: key))
        XCTAssertThrowsError(try files.savePhoto(from: Data("nope".utf8), for: key))
        XCTAssertFalse(files.hasPhoto(for: key), "a failed import leaves nothing behind")

        let first = try files.savePhoto(from: Self.bandedImage(width: 900, height: 600, type: .png), for: key)
        XCTAssertEqual(first, files.url(for: key))
        XCTAssertEqual(try Self.decode(Data(contentsOf: first)).width, 512)

        try files.savePhoto(from: Self.bandedImage(width: 200, height: 200, type: .png), for: key)
        XCTAssertEqual(try Self.decode(Data(contentsOf: first)).width, 200, "the new photo replaces the old one")

        files.removePhoto(for: key)
        XCTAssertFalse(files.hasPhoto(for: key))
        files.removePhoto(for: key)
    }

    func testPhotosOfRemovedAccountsAreDeleted() throws {
        let files = try makeFiles()
        let gone = AccountInfo.Key(serverHash: "server", userHash: "gone")
        let photo = try Self.bandedImage(width: 200, height: 200, type: .png)
        try files.savePhoto(from: photo, for: key)
        try files.savePhoto(from: photo, for: gone)

        files.prune(keeping: [key])

        XCTAssertTrue(files.hasPhoto(for: key))
        XCTAssertFalse(files.hasPhoto(for: gone))
        // Nothing stored yet is not an error.
        try makeFiles().prune(keeping: [key])
    }

    // MARK: - Helpers

    @MainActor
    private func makeStore() throws -> SettingsStore {
        let suiteName = "AccountAvatarTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        return SettingsStore(defaults: defaults)
    }

    private func makeFiles() throws -> AccountAvatarFiles {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AccountAvatarTests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return AccountAvatarFiles(directory: directory)
    }

    /// SplitMix64: the same draws on every run.
    private struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static func context(width: Int, height: Int, opaque: Bool) throws -> CGContext {
        let info = opaque ? CGImageAlphaInfo.noneSkipLast : CGImageAlphaInfo.premultipliedLast
        return try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: info.rawValue
        ))
    }

    /// Red, green and blue thirds: side by side, or stacked when `horizontalBands` is set.
    private static func bandedImage(
        width: Int,
        height: Int,
        type: UTType,
        horizontalBands: Bool = false
    ) throws -> Data {
        let canvas = try context(width: width, height: height, opaque: true)
        let colors: [CGColor] = [
            CGColor(red: 1, green: 0, blue: 0, alpha: 1),
            CGColor(red: 0, green: 1, blue: 0, alpha: 1),
            CGColor(red: 0, green: 0, blue: 1, alpha: 1),
        ]
        for (index, color) in colors.enumerated() {
            canvas.setFillColor(color)
            if horizontalBands {
                canvas.fill(CGRect(x: 0, y: index * height / 3, width: width, height: height / 3))
            } else {
                canvas.fill(CGRect(x: index * width / 3, y: 0, width: width / 3, height: height))
            }
        }
        return try encode(canvas, type: type)
    }

    private static func encode(_ canvas: CGContext, type: UTType) throws -> Data {
        let image = try XCTUnwrap(canvas.makeImage())
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private static func decode(_ data: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private static func pixel(of image: CGImage, x: Int, y: Int) throws -> (red: Int, green: Int, blue: Int) {
        let canvas = try context(width: 1, height: 1, opaque: true)
        // Core Graphics counts rows from the bottom.
        canvas.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        let bytes = try XCTUnwrap(canvas.data).assumingMemoryBound(to: UInt8.self)
        return (Int(bytes[0]), Int(bytes[1]), Int(bytes[2]))
    }
}
