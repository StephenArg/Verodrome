import SwiftUI

@main
struct VerodromeWatchApp: App {
    @StateObject private var connection = WatchConnection()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(connection)
        }
    }
}

enum WatchRoute: Hashable {
    case nowPlaying
    case list(WatchBrowseList)
}
