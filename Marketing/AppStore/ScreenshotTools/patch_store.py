"""Patches a scratch copy of the repo for store screenshots against the mock server."""
import sys, os
root = sys.argv[1]
def edit(rel, pairs):
    p = os.path.join(root, rel); s = open(p).read()
    for a, b in pairs:
        if s.count(a) != 1: raise SystemExit(f"{rel}: expected one match for {a[:70]!r}, found {s.count(a)}")
        s = s.replace(a, b)
    open(p, 'w').write(s)

edit('Verodrome.xcodeproj/project.pbxproj', [])
p = os.path.join(root, 'Verodrome.xcodeproj/project.pbxproj'); s = open(p).read()
s = s.replace("PRODUCT_BUNDLE_IDENTIFIER = com.verodrome.app;", "PRODUCT_BUNDLE_IDENTIFIER = com.verodrome.app.shot;")
s = s.replace("PRODUCT_BUNDLE_IDENTIFIER = com.verodrome.app.watchkitapp;", "PRODUCT_BUNDLE_IDENTIFIER = com.verodrome.app.shot.watchkitapp;")
open(p, 'w').write(s)
edit('VerodromeWatch/Info.plist', [("<string>com.verodrome.app</string>", "<string>com.verodrome.app.shot</string>")])
edit('Verodrome/App/AppDelegate.swift', [("        requestSiriAuthorization()\n", "")])
edit('VerodromeKit/Settings/SettingsStore.swift', [
    ("@Published public var lrcLibLyricsEnabled: Bool = true", "@Published public var lrcLibLyricsEnabled: Bool = false"),
    ("@Published public var showSongInfo: Bool = false", "@Published public var showSongInfo: Bool = true"),
    ("lrcLibLyricsEnabled = try c.decodeIfPresent(Bool.self, forKey: .lrcLibLyricsEnabled) ?? true", "lrcLibLyricsEnabled = try c.decodeIfPresent(Bool.self, forKey: .lrcLibLyricsEnabled) ?? false"),
    ("showSongInfo = try c.decodeIfPresent(Bool.self, forKey: .showSongInfo) ?? false", "showSongInfo = try c.decodeIfPresent(Bool.self, forKey: .showSongInfo) ?? true"),
])
edit('Verodrome/App/RootLaunchView.swift', [("""        .animation(.easeInOut(duration: 0.25), value: router.launchPhase)
""", """        .animation(.easeInOut(duration: 0.25), value: router.launchPhase)
        .task { await runShotScript() }
""")])
p = os.path.join(root, 'Verodrome/App/RootLaunchView.swift')
open(p, 'a').write('''
extension RootLaunchView {
    /// Screenshot harness only: log in, play an album and open the player, from env.
    @MainActor
    func runShotScript() async {
        let env = ProcessInfo.processInfo.environment
        if let login = env["VERODROME_SHOT_LOGIN"], !account.isLoggedIn {
            let parts = login.components(separatedBy: "|")
            try? await account.login(serverURL: parts[0], username: parts[1], password: parts[2])
        }
        settings.lrcLibLyricsEnabled = false
        settings.showSongInfo = true
        settings.showLyricsInPlayer = env["VERODROME_SHOT_LYRICS"] == "1"
        if let tabs = env["VERODROME_SHOT_TABS"] { settings.enabledRootTabs = tabs.split(separator: ",").compactMap { RootTabItem(rawValue: String($0)) } }
        if let history = env["VERODROME_SHOT_HISTORY"] {
            for name in history.split(separator: "|").map(String.init) {
                for _ in 0..<300 {
                    if let found = try? modelContext.fetch(FetchDescriptor<Album>(predicate: #Predicate { $0.title == name })).first {
                        RecentQueueStore.shared.record(album: found)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        }
        guard let title = env["VERODROME_SHOT_PLAY"] else { return }
        var album: Album?
        for _ in 0..<900 {
            album = try? modelContext.fetch(FetchDescriptor<Album>(predicate: #Predicate { $0.title == title })).first
            if let album, !album.songs.isEmpty { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let album else { return }
        try? await Task.sleep(for: .milliseconds(Int(env["VERODROME_SHOT_DELAY"] ?? "2500") ?? 2500))
        let first = album.songs.sorted { ($0.track ?? 0) < ($1.track ?? 0) }.first?.title
        let item = WatchItem(kind: .album, remoteId: album.compoundRemoteId, title: album.title, subtitle: nil)
        // A queue restored from the last run can swallow the first play: retry until it sticks.
        for attempt in 0..<6 {
            _ = WatchRemoteCatalog().play(item, from: .recentlyAdded)
            for _ in 0..<30 where player.currentItem?.title != first || !player.isPlaying {
                try? await Task.sleep(for: .milliseconds(100))
            }
            if player.currentItem?.title == first && player.isPlaying { break }
            _ = attempt
        }
        try? await Task.sleep(for: .milliseconds(800))
        if let seek = env["VERODROME_SHOT_SEEK"].flatMap(Double.init) { player.seek(to: seek) }
        if env["VERODROME_SHOT_PAUSE"] == "1" { player.playPause() }
        if env["VERODROME_SHOT_OPEN"] == "player" {
            try? await Task.sleep(for: .milliseconds(400))
            router.openPlayer()
        }
    }
}
''')
edit('Verodrome/Screens/Home/HomeView.swift', [
    ("        .navigationDestination(item: $selectedAlbumId) { AlbumDetailView(albumID: $0) }\n",
     """        .navigationDestination(item: $selectedAlbumId) { AlbumDetailView(albumID: $0) }
        .task {
            guard let title = ProcessInfo.processInfo.environment["VERODROME_SHOT_ALBUM"] else { return }
            for _ in 0..<900 {
                if let album = try? shotContext.fetch(FetchDescriptor<Album>(predicate: #Predicate { $0.title == title })).first,
                   !album.songs.isEmpty {
                    try? await Task.sleep(for: .milliseconds(600))
                    selectedAlbumId = album.compoundRemoteId
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
"""),
    ("    @State private var selectedAlbumId: String?\n",
     "    @State private var selectedAlbumId: String?\n    @Environment(\\.modelContext) private var shotContext\n"),
])
edit('VerodromeWatch/RootView.swift', [
    ("""        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await connection.refreshNowPlaying()
        }
""", """        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await connection.refreshNowPlaying()
        }
        .task {
            let env = ProcessInfo.processInfo.environment
            try? await Task.sleep(for: .milliseconds(Int(env["VERODROME_SHOT_DELAY"] ?? "1500") ?? 1500))
            switch env["VERODROME_SHOT_WATCH"] {
            case "nowPlaying": path = [.nowPlaying]
            case "playlists": path = [.list(.playlists)]
            case "recentlyPlayed": path = [.list(.recentlyPlayed)]
            case "favorites": path = [.list(.favorites)]
            case "recentlyAdded": path = [.list(.recentlyAdded)]
            default: break
            }
        }
"""),
])
print("patched", root)
edit('Verodrome/Screens/Root/MainContainerView.swift', [
    ("@State private var section: RootTabItem = .home",
     "@State private var section: RootTabItem = ProcessInfo.processInfo.environment[\"VERODROME_SHOT_TAB\"].flatMap(RootTabItem.init(rawValue:)) ?? .home"),
])
print("patched tab hook")
