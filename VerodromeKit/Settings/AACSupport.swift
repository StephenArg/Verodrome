import Combine
import Foundation

/// What the servers in use turned out to do with AAC, so a song doesn't have to find out
/// again every time.
///
/// None of them says so up front. A note runs out after a week, in case the server has been
/// updated or set up since; if it hasn't, the next song just takes an extra moment to start.
@MainActor
public final class AACSupport: ObservableObject {
    public enum Finding: String, CaseIterable {
        /// It sends something else, or nothing. MP3 is asked for instead.
        case refuses
        /// It sends nothing playable until the whole song is converted (Ampache). Fine for
        /// songs fetched ahead and downloads, but a song started right now plays as MP3.
        case late
    }

    public static let shared = AACSupport()

    @Published private var findings: [String: Date]
    private let defaults: UserDefaults
    private static let key = "com.verodrome.aacFindings"
    private static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        findings = defaults.dictionary(forKey: Self.key) as? [String: Date] ?? [:]
    }

    /// The signed-in server, to hold on to while a request is under way.
    public var currentServer: String { AccountStore.shared.activeAccountKey()?.serverHash ?? "" }

    public func has(_ finding: Finding, for server: String, now: Date = .now) -> Bool {
        guard let noticed = findings[Self.entry(finding, server)] else { return false }
        return now.timeIntervalSince(noticed) < Self.lifetime
    }

    public func note(_ finding: Finding, for server: String, now: Date = .now) {
        findings[Self.entry(finding, server)] = now
        save()
    }

    /// `quality`, or the MP3 that stands in for it on the signed-in server.
    public func usable(_ quality: AudioTranscodeQuality) -> AudioTranscodeQuality {
        quality.isAAC && has(.refuses, for: currentServer) ? quality.withoutAAC : quality
    }

    /// The same for a song that has to start right now.
    func usableAtOnce(_ quality: AudioTranscodeQuality) -> AudioTranscodeQuality {
        quality.isAAC && has(.late, for: currentServer) ? quality.withoutAAC : usable(quality)
    }

    /// Someone just picked `quality`. If it is AAC, give the server another chance.
    public func askAgain(for quality: AudioTranscodeQuality) {
        guard quality.isAAC else { return }
        let entries = Finding.allCases.map { Self.entry($0, currentServer) }
        guard entries.contains(where: { findings[$0] != nil }) else { return }
        findings = findings.filter { !entries.contains($0.key) }
        save()
    }

    private static func entry(_ finding: Finding, _ server: String) -> String { "\(finding.rawValue)|\(server)" }

    private func save() { defaults.set(findings, forKey: Self.key) }
}

extension SettingsStore {
    /// The streaming quality for the connection in use, as far as the server can make it.
    public var currentStreamingQuality: AudioTranscodeQuality {
        AACSupport.shared.usable(
            NetworkMonitor.shared.usesCellularQuality ? streamingQualityCellular : streamingQualityWifi
        )
    }
}
