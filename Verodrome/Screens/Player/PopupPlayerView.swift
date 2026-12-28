import SwiftUI
import AVKit
import UIKit
import VerodromeKit

struct PopupPlayerView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var settings: SettingsStore
    @ObservedObject private var downloadCenter = DownloadCenter.shared
    @ObservedObject private var tintResolver = ArtworkTintResolver.shared
    /// Not read here, but the quality label depends on it (`currentStreamingQuality`).
    @ObservedObject private var networkMonitor = NetworkMonitor.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.playerChrome) private var chrome
    @State private var playerTint: ArtworkTint?
    @State private var currentSong: Song?
    @State private var bottomPanel: BottomPanel?
    @State private var artistCredits: [PlayerArtistCredit] = []
    /// False until the artwork hold elapses (or the user toggles lyrics on manually).
    @State private var lyricsRevealReady = false

    var body: some View {
        NavigationStack(path: $router.playerDestinations) {
            ZStack {
                playerContent
                if player.isStartingRadio {
                    startingRadioOverlay
                }
            }
            .background(playerBackground)
            .navigationDestination(for: PlayerDestination.self) { destination in
                switch destination {
                case .album(let id):
                    AlbumDetailView(albumID: id)
                case .artist(let id):
                    ArtistDetailView(artistID: id)
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .task(id: player.currentItem?.playableId) {
                currentSong = resolveCurrentSong()
                artistCredits = resolveArtistCredits()
                if settings.showLyricsInPlayer { player.requestLyrics() }
                // Cached lyrics would otherwise replace the cover on the first frame.
                let holdSeconds = settings.lyricsArtworkHold.rawValue
                lyricsRevealReady = holdSeconds <= 0
                guard holdSeconds > 0 else { return }
                let nanos = UInt64(holdSeconds * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanos)
                guard !Task.isCancelled else { return }
                lyricsRevealReady = true
            }
            .task(id: playerTintRequest) {
                // Nothing to sample for a player the user has asked to leave plain.
                guard settings.changingColorsInPlayer else { return }
                let tint = await tintResolver.tint(
                    for: playerTintKey,
                    token: player.currentItem?.artworkId
                )
                // The track can change while the cover is still being read; without this
                // the previous album's color wins the race and stays behind the new one.
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.4)) { playerTint = tint }
            }
            .onReceive(NotificationCenter.default.publisher(for: .songMetadataRefreshed)) { note in
                guard let playableId = note.object as? String,
                      playableId == player.currentItem?.playableId
                else { return }
                currentSong = resolveCurrentSong()
            }
            .sheet(item: $bottomPanel) { panel in
                switch panel {
                case .queue:
                    NavigationStack {
                        QueueView(
                            onDismiss: { bottomPanel = nil },
                            onClear: { router.showFullPlayer = false }
                        )
                            .navigationTitle("Queue")
                    }
                    .presentationDetents([.large])
                case .addToPlaylist:
                    if let song = currentSong {
                        AddToPlaylistSheet(song: song)
                    }
                case .equalizer:
                    NavigationStack {
                        EqualizerView()
                            .navigationTitle("Equalizer")
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) { Button("Done") { bottomPanel = nil } }
                            }
                    }
                    .presentationDetents([.large])
                }
            }
        }
        .listeningScreens(
            isCovered: bottomPanel != nil || !router.playerDestinations.isEmpty || player.isStartingRadio,
            isReading: showingLyrics
        )
        .presentationDragIndicator(.visible)
        .presentationDetents([.large])
        .presentationCornerRadius(24)
        .playerPageSheetSizing()
    }

    private var playerContent: some View {
        VStack(spacing: 0) {
            playerHeader
                .padding(.horizontal, VerodromeTheme.playerContentHorizontalPadding)
                .padding(.top, 36)
                .padding(.bottom, 4)
                .layoutPriority(1)

            heroPanel
                .padding(.top, chrome.heroTopPadding)

            // Everything below the cover carries a layout priority so it is
            // measured first and keeps its full height; the artwork then takes
            // whatever is left. Without this the cover claims its ideal square
            // and the transport controls are pushed past the bottom edge.
            VStack(alignment: .leading, spacing: 6) {
                if settings.showRatingStars || settings.showSongInfo || player.holdSpeedRate != nil {
                    HStack(alignment: .center, spacing: 12) {
                        // Hold-speed sits just right of the stars; when stars are hidden it
                        // keeps the leading slot so it still lands where they would be.
                        HStack(spacing: 8) {
                            if settings.showRatingStars, let song = currentSong {
                                RatingStarsView(rating: song.rating, starSize: 13, spacing: 6) { newRating in
                                    Task { try? await LibraryActions.shared.setRating(song: song, rating: newRating) }
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }

                            if let holdRate = player.holdSpeedRate {
                                Text(PlaybackSpeed.label(for: holdRate))
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(themeManager.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(themeManager.accentColor, lineWidth: 1)
                                    )
                                    .accessibilityLabel("Hold speed \(PlaybackSpeed.label(for: holdRate))")
                                    .transition(.opacity)
                            }
                        }

                        Spacer(minLength: 0)

                        if settings.showSongInfo, let song = currentSong, let info = songInfoText(for: song) {
                            HStack(spacing: 4) {
                                if isTranscoding(song) {
                                    Image(systemName: "wave.3.up")
                                        .font(.caption2.weight(.semibold))
                                        .accessibilityLabel("Transcoding")
                                }
                                Text(info)
                                    .lineLimit(1)
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        MarqueeText(
                            text: player.currentItem?.title ?? "Not Playing",
                            font: .title2.bold(),
                            fitAlignment: .leading
                        )

                        if settings.playerLayout.showsArtist || settings.playerLayout.showsBadges {
                            artistCreditsRow
                                .opacity(
                                    artistCredits.isEmpty
                                        && downloadStatus == .none
                                        && player.currentItem?.isLyricsExplicit != true
                                        ? 0 : 1
                                )
                        }
                    }

                    if settings.playerLayout.showsFavorite {
                        favoriteButton
                    }
                }

                if !player.statusMessage.isEmpty {
                    Label(player.statusMessage, systemImage: "wifi.exclamationmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            // Match artwork / seek bar width.
            .padding(.horizontal, VerodromeTheme.playerContentHorizontalPadding)
            .padding(.top, 12)
            .padding(.bottom, 6)
            .clipped()
            .animation(.easeInOut(duration: 0.2), value: settings.showRatingStars)
            .animation(.easeInOut(duration: 0.2), value: settings.showSongInfo)
            .layoutPriority(1)

            PlayerControlView()
                .frame(maxWidth: .infinity)
                .layoutPriority(1)

            bottomActionBar
                .padding(.horizontal)
                .padding(.top, chrome.bottomBarTopPadding)
                .padding(.bottom, chrome.bottomBarBottomPadding)
                .layoutPriority(1)
        }
    }

    private var startingRadioOverlay: some View {
        ZStack {
            Color.black.opacity(0.28)
                .ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .controlSize(.large)
                Text("Starting Radio…")
                    .font(.headline)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Starting Radio")
        .transition(.opacity)
        .animation(.easeOut(duration: 0.2), value: player.isStartingRadio)
    }

    // MARK: - Changing colors

    /// Wash of the cover's own color behind the player, in the same hue the album's
    /// detail screen uses. Off leaves the sheet on its plain background.
    @ViewBuilder
    private var playerBackground: some View {
        if settings.changingColorsInPlayer, let playerTint {
            LinearGradient(
                colors: [playerTint.top(for: colorScheme), Color.clear],
                startPoint: .top,
                endPoint: .center
            )
            .ignoresSafeArea()
            .transition(.opacity)
        }
    }

    /// The album the playing track belongs to, so every song on a record shares one
    /// stored color. Tracks with no album fall back to the artist, then to the cover
    /// itself for anything outside the library.
    private var playerTintKey: ArtworkTintKey? {
        if let albumId = currentSong?.album?.compoundRemoteId { return .album(albumId) }
        if let artistId = currentSong?.artist?.compoundRemoteId { return .artist(artistId) }
        return nil
    }

    /// Turning the feature back on has to sample a cover that was skipped while it
    /// was off, so the setting belongs in what the lookup is keyed on.
    private var playerTintRequest: ArtworkTintRequest {
        ArtworkTintRequest(
            key: playerTintKey,
            token: settings.changingColorsInPlayer ? player.currentItem?.artworkId : nil,
            revision: tintResolver.revision
        )
    }

    // MARK: - Hero panel (artwork / lyrics)

    /// A track only has lyrics once the lookup has actually produced text.
    private var lyricsAvailable: Bool { !player.lyrics.isEmpty }

    /// Lyrics take over the hero slot only when the user asked for them, this track has
    /// some, and the optional artwork hold has elapsed (or the user toggled lyrics on).
    private var showingLyrics: Bool {
        settings.showLyricsInPlayer && lyricsAvailable && lyricsRevealReady
    }

    /// Mini-skip mode moves 0.5× / 2× onto the artwork or lyrics hero.
    private var heroHoldSpeedEnabled: Bool {
        settings.miniSkipEnabled && player.currentItem?.isLiveStream != true
    }

    /// Artwork and lyrics are crossfaded rather than swapped, so the cover keeps its
    /// place behind the lyrics instead of being torn down and reloaded on the way back.
    private var heroPanel: some View {
        let adjacent = player.adjacentQueueItems
        return ZStack {
            LargeArtworkView(
                urlString: player.currentItem?.artworkId,
                symbol: player.currentItem?.kind == .radio
                    ? "dot.radiowaves.left.and.right"
                    : "music.note",
                trackID: player.currentItem?.id,
                slideDirection: player.artworkSlideDirection,
                previousCover: adjacent.previous.map(Self.artworkPeek),
                nextCover: adjacent.next.map(Self.artworkPeek),
                allowsSkipSwipe: player.currentItem?.isLiveStream != true,
                onSkipNext: player.skipForward,
                onSkipPrevious: player.skipToPreviousTrack,
                onDismiss: { dismiss() },
                onHoldSpeedStart: heroHoldSpeedEnabled && !showingLyrics
                    ? { player.beginHoldSpeed($0) } : nil,
                onHoldSpeedEnd: heroHoldSpeedEnabled && !showingLyrics
                    ? { player.endHoldSpeed() } : nil,
                onDoubleTap: { handleHeroDoubleTap() },
                visualizer: settings.visualizer.showsInArtworkSlot
                    ? ArtworkVisualizer(
                        styles: settings.visualizer.styles,
                        isRunning: visualizerVisible && player.isPlaying,
                        palette: VisualizerPalette(settings: settings.visualizer, accent: themeManager.accentColor)
                    )
                    : nil
            )
            // Slide / scale with the crossfade so double-tap feels like the cover
            // gives way to lyrics (and the reverse when lyrics close).
            .offset(y: showingLyrics ? -28 : 0)
            .opacity(showingLyrics ? 0 : 1)
            .scaleEffect(showingLyrics ? 0.96 : 1, anchor: .center)
            .allowsHitTesting(!showingLyrics)
            .accessibilityHint(heroDoubleTapHint)

            // Only mounted while the user wants lyrics, so the playback clock isn't
            // redrawing an invisible lyric list four times a second.
            if settings.showLyricsInPlayer {
                SyncedLyricsView(
                    onDoubleTap: {
                        handleHeroDoubleTap()
                    },
                    onHoldSpeedStart: heroHoldSpeedEnabled && showingLyrics
                        ? { player.beginHoldSpeed($0) } : nil,
                    onHoldSpeedEnd: heroHoldSpeedEnabled && showingLyrics
                        ? { player.endHoldSpeed() } : nil
                )
                .offset(y: showingLyrics ? 0 : 28)
                .opacity(showingLyrics ? 1 : 0)
                .allowsHitTesting(showingLyrics)
                .transition(
                    .asymmetric(
                        insertion: .opacity.combined(with: .offset(y: 28)),
                        removal: .opacity.combined(with: .offset(y: 28))
                    )
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.28), value: showingLyrics)
        // The engine only copies audio out for the animation while one can be seen.
        // Going to an album or artist page from here counts as leaving, like closing.
        .onAppear { player.setVisualizerActive(visualizerVisible) }
        .onDisappear { player.setVisualizerActive(false) }
        .onChange(of: visualizerVisible) { _, visible in
            player.setVisualizerActive(visible)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            player.setVisualizerActive(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            player.setVisualizerActive(visualizerVisible)
        }
    }

    /// A sound animation is in the artwork slot and nothing is covering it.
    private var visualizerVisible: Bool {
        settings.visualizer.showsInArtworkSlot && !showingLyrics && player.currentItem != nil
    }

    private var heroDoubleTapHint: String {
        if settings.visualizer.takesDoubleTap {
            return "Double tap to \(settings.visualizer.isRevealed ? "hide" : "show") the sound animation"
        }
        return "Double tap to \(settings.showLyricsInPlayer ? "hide" : "show") lyrics"
    }

    private static func artworkPeek(_ item: QueueItem) -> ArtworkPeek {
        ArtworkPeek(
            trackID: item.id,
            urlString: item.artworkId,
            symbol: item.kind == .radio
                ? "dot.radiowaves.left.and.right"
                : "music.note"
        )
    }

    private var lyricsButtonTint: Color {
        // Same `themeManager.accentColor` as the active speed control (not `.accentColor`,
        // which can diverge from the themed tint in this presentation).
        // Dim only while lyrics mode is on but this track has nothing to show — never
        // while the preference is off.
        if settings.showLyricsInPlayer {
            return lyricsAvailable ? themeManager.accentColor : lyricsModeDimTint
        }
        return .primary
    }

    /// Accent, nudged darker so "lyrics on, no text" doesn't read as fully active.
    private var lyricsModeDimTint: Color {
        let ui = themeManager.accentUIColor
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard ui.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else {
            return themeManager.accentColor.opacity(0.75)
        }
        return Color(
            hue: hue,
            saturation: saturation,
            brightness: max(0, brightness * 0.78),
            opacity: alpha
        )
    }

    /// Matches the timer icon: accent when Random or non-1×, otherwise primary.
    private var playbackSpeedLabelColor: Color {
        if player.currentItem?.isLiveStream == true {
            return Color.secondary.opacity(0.4)
        }
        if player.isRandomPlaybackSpeed { return themeManager.accentColor }
        return PlaybackSpeed.isEqual(player.playbackSpeed, 1)
            ? .primary
            : themeManager.accentColor
    }

    /// Double tap on the artwork or the lyrics. It belongs to lyrics, unless the user
    /// gave it to the sound animation: then lyrics give way to the animation, and from
    /// there it goes back and forth between the animation and the cover. The lyrics
    /// button still opens lyrics either way.
    private func handleHeroDoubleTap() {
        guard settings.visualizer.takesDoubleTap else {
            toggleLyrics()
            return
        }
        withAnimation(.easeInOut(duration: 0.28)) {
            if showingLyrics {
                settings.showLyricsInPlayer = false
                settings.visualizer.isRevealed = true
            } else {
                settings.visualizer.isRevealed.toggle()
            }
        }
        settings.save()
    }

    private func toggleLyrics() {
        withAnimation(.easeInOut(duration: 0.28)) {
            settings.showLyricsInPlayer.toggle()
            // Manual show skips the hold so double-tap / the lyrics button feel instant.
            if settings.showLyricsInPlayer {
                lyricsRevealReady = true
            }
        }
        settings.save()
        if settings.showLyricsInPlayer { player.requestLyrics() }
    }

    /// Centered header label: radio seed title when the queue is a song radio, else album.
    private var headerTitle: String {
        if let seed = player.radioSeedTitle, !seed.isEmpty {
            return seed
        }
        let name = player.currentItem?.albumName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return "" }
        return name
    }

    // MARK: - Player header (dismiss / album / overflow)

    /// Custom header so it can sit a little below the top safe area instead of
    /// being pinned to it by the system navigation bar. The album title is
    /// z-centered so unequal chevron / menu widths don't shift it.
    private var playerHeader: some View {
        EquatableView(content: PlayerHeader(
            headerTitle: settings.playerLayout.showsAlbum ? headerTitle : "",
            albumId: currentSong?.album?.compoundRemoteId,
            isRadioContext: settings.playerLayout.showsAlbum && player.radioSeedTitle != nil,
            song: currentSong,
            downloadStatus: overflowDownloadStatus,
            showRatingStars: settings.showRatingStars,
            showSongInfo: settings.showSongInfo,
            showLyrics: settings.showLyricsInPlayer,
            changingColors: settings.changingColorsInPlayer,
            hasLyrics: lyricsAvailable,
            playbackSpeed: player.playbackSpeed,
            isRandomPlaybackSpeed: player.isRandomPlaybackSpeed,
            speedMenuEnabled: player.currentItem?.isLiveStream != true,
            sleepTimerDeadline: player.sleepTimerDeadline,
            onDismiss: { dismiss() },
            onOpenAlbum: {
                if let albumId = currentSong?.album?.compoundRemoteId {
                    router.pushPlayer(.album(albumId))
                }
            },
            onShare: { presentShareSheet() },
            onAddToPlaylist: { bottomPanel = .addToPlaylist },
            onStartRadio: {
                Task {
                    if let song = currentSong {
                        await ActionToast.startRadio(song: song, player: player, router: router)
                    } else if let item = player.currentItem, item.kind == .song {
                        await ActionToast.startRadio(seed: item, player: player, router: router)
                    }
                }
            },
            onOpenQueue: { bottomPanel = .queue },
            onEqualizer: { bottomPanel = .equalizer },
            onSetPlaybackSpeed: { player.setPlaybackSpeed($0) },
            onSetPlaybackSpeedRandom: { player.setPlaybackSpeedRandom() },
            onStartSleepTimer: { player.startSleepTimer(hours: $0, minutes: $1) },
            onCancelSleepTimer: { player.cancelSleepTimer() },
            onToggleRatingStars: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    settings.showRatingStars.toggle()
                }
                settings.save()
            },
            onToggleSongInfo: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    settings.showSongInfo.toggle()
                }
                settings.save()
            },
            onToggleLyrics: { toggleLyrics() },
            onToggleChangingColors: {
                withAnimation(.easeInOut(duration: 0.35)) {
                    settings.changingColorsInPlayer.toggle()
                }
                settings.save()
            },
            isStartingRadio: player.isStartingRadio
        ))
    }

    /// Download state of the playing track, or `.none` when the queue item isn't a
    /// library song (radio, for instance).
    private var downloadStatus: DownloadStatus {
        guard let song = currentSong else { return .none }
        return downloadCenter.status(for: song.remoteId, isDownloaded: song.isDownloadedLocally)
    }

    /// The overflow menu only needs to know *that* a download is running, not how far
    /// along it is. Feeding it the live fraction would rebuild the `UIMenu` on every
    /// progress callback — the exact churn the UIKit menu exists to avoid.
    private var overflowDownloadStatus: DownloadStatus {
        if case .downloading = downloadStatus { return .downloading(0) }
        return downloadStatus
    }

    /// Compact quality label shown opposite the rating stars: "FLAC 96/24" for lossless
    /// files whose resolution is known, file type and bitrate for the rest.
    /// While a converted copy plays, show its format and bitrate instead of the library
    /// file's own.
    private func songInfoText(for song: Song) -> String? {
        if let quality = activeTranscodeQuality(for: song), let kbps = quality.maxBitRate {
            return "\(quality.isAAC ? "AAC" : "MP3") · \(kbps) kbps"
        }
        let format = fileTypeLabel(for: song.contentType)
        if let format, let resolution = AudioResolution.label(
            contentType: song.contentType,
            sampleRate: song.sampleRate,
            bitDepth: song.bitDepth
        ) {
            return "\(format) \(resolution)"
        }
        var parts: [String] = []
        if let format {
            parts.append(format)
        }
        if let bitrate = song.bitrate, bitrate > 0 {
            parts.append("\(displayKilobitsPerSecond(bitrate)) kbps")
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// True when the server converts this lossless file, or already did.
    private func isTranscoding(_ song: Song) -> Bool {
        activeTranscodeQuality(for: song) != nil
    }

    private func activeTranscodeQuality(for song: Song) -> AudioTranscodeQuality? {
        // Before anything is loaded, what the settings would ask for.
        let quality = player.playingQuality ?? settings.currentStreamingQuality
        let resolved = AudioTranscodeResolver.resolve(quality: quality, contentType: song.contentType)
        return resolved.format != nil ? quality : nil
    }

    /// Library bitrates are stored in kbps (Subsonic/Navidrome). Ampache historically
    /// stored bits/sec; values that large are still converted for display.
    private func displayKilobitsPerSecond(_ bitrate: Int) -> Int {
        bitrate >= 100_000 ? bitrate / 1000 : bitrate
    }

    private func fileTypeLabel(for contentType: String?) -> String? {
        guard let raw = contentType?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let token: String
        if let slash = raw.lastIndex(of: "/") {
            token = String(raw[raw.index(after: slash)...])
        } else {
            token = raw
        }
        switch token.lowercased() {
        case "mpeg", "mpga": return "MP3"
        case "mp4", "x-m4a", "m4a": return "M4A"
        case "x-flac", "flac": return "FLAC"
        case "ogg", "vorbis", "x-vorbis": return "OGG"
        case "opus", "x-opus": return "OPUS"
        case "wav", "x-wav": return "WAV"
        case "aiff", "x-aiff": return "AIFF"
        case "aac", "x-aac": return "AAC"
        default: return token.uppercased()
        }
    }

    // MARK: - Bottom action bar

    /// The buttons the user has kept, in their order. The usual six stand in two groups of
    /// three, unless a running sleep timer needs the room between them. Fewer are drawn
    /// larger and spread evenly, more just spread evenly.
    private var bottomActionBar: some View {
        let buttons = settings.playerLayout.buttons
        let showsTimerChip = player.sleepTimerDeadline != nil && !buttons.contains(.sleepTimer)
        let isGrouped = buttons.count == 6 && !showsTimerChip
        let isSparse = buttons.count < 6
        let size = BottomIconSize(chrome: chrome, buttonCount: buttons.count)
        return HStack(spacing: isGrouped ? chrome.bottomBarSpacing : 0) {
            if isSparse { Spacer(minLength: 0) }
            if buttons.isEmpty { bottomBarMiddle(isGrouped: false) }
            ForEach(Array(buttons.enumerated()), id: \.element) { index, button in
                if index == buttons.count / 2 {
                    bottomBarMiddle(isGrouped: isGrouped)
                }
                bottomBarButton(button, size: size)
                if !isGrouped, isSparse || index < buttons.count - 1 {
                    Spacer(minLength: 4)
                }
            }
        }
        .buttonStyle(.plain)
        // The same for any number of buttons, none included, so that hiding some never moves
        // what is above. Larger icons use a little of the padding.
        .frame(height: chrome.bottomIconFrame)
        // The others make room for the countdown.
        .animation(.snappy, value: player.sleepTimerDeadline != nil)
    }

    /// A running sleep timer shows in the middle of a row that has no button for it.
    @ViewBuilder
    private func bottomBarMiddle(isGrouped: Bool) -> some View {
        if let deadline = player.sleepTimerDeadline, !settings.playerLayout.buttons.contains(.sleepTimer) {
            SleepTimerChip(
                deadline: deadline,
                accentColor: themeManager.accentColor,
                onStart: { player.startSleepTimer(hours: $0, minutes: $1) },
                onCancel: { player.cancelSleepTimer() }
            )
            .fixedSize()
            Spacer(minLength: 4)
        } else if isGrouped {
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func bottomBarButton(_ button: PlayerButton, size: BottomIconSize) -> some View {
        switch button {
        case .airPlay:
            AirPlayRoutePicker()
                .frame(width: 24, height: 24)
                .scaleEffect(size.frame / 24)
                .frame(width: size.frame, height: size.frame)

        case .lyrics:
            Button {
                // Always tappable so SwiftUI's disabled styling can't grey the icon out
                // while lyrics mode is off. Tint alone reflects active / empty-lyrics state.
                toggleLyrics()
            } label: {
                Image(systemName: "text.quote")
                    .font(size.font)
                    .foregroundStyle(lyricsButtonTint)
                    .frame(width: size.frame, height: size.frame)
            }
            .accessibilityLabel(settings.showLyricsInPlayer ? "Show Artwork" : "Show Lyrics")

        case .speed:
            HStack(spacing: 6) {
                PlaybackSpeedMenuButton(
                    playbackSpeed: player.playbackSpeed,
                    isRandomPlaybackSpeed: player.isRandomPlaybackSpeed,
                    isEnabled: player.currentItem?.isLiveStream != true,
                    accentColor: themeManager.accentColor,
                    iconFontSize: size.glyph,
                    onSelect: { player.setPlaybackSpeed($0) },
                    onSelectRandom: { player.setPlaybackSpeedRandom() }
                )
                .frame(width: size.frame, height: size.frame)
                .accessibilityLabel("Playback Speed")

                // A running sleep timer needs room for its countdown; keep the speed
                // control as an icon only then.
                if player.sleepTimerDeadline == nil,
                   player.isRandomPlaybackSpeed
                    || !PlaybackSpeed.isEqual(player.playbackSpeed, 1)
                {
                    Text(PlaybackSpeed.label(for: player.playbackSpeed))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(playbackSpeedLabelColor)
                        .fixedSize()
                        .accessibilityLabel("Current speed \(PlaybackSpeed.label(for: player.playbackSpeed))")
                }
            }

        case .share:
            Button {
                presentShareSheet()
            } label: {
                Image(systemName: "square.and.arrow.up")
                    // Slightly under the neighboring outline icons at the same point size.
                    .font(.system(size: size.glyph, weight: .regular))
                    .foregroundStyle(.primary)
                    .frame(width: size.frame, height: size.frame)
            }
            .accessibilityLabel("Share")

        case .playlist:
            PlayerPlaylistButton(songId: currentSong?.remoteId, iconSize: size.frame, font: size.font) {
                bottomPanel = .addToPlaylist
            }

        case .sleepTimer:
            SleepTimerButton(
                deadline: player.sleepTimerDeadline,
                accentColor: themeManager.accentColor,
                iconSize: size.frame,
                font: size.font,
                onStart: { player.startSleepTimer(hours: $0, minutes: $1) },
                onCancel: { player.cancelSleepTimer() }
            )

        case .queue:
            Button {
                bottomPanel = .queue
            } label: {
                Image(systemName: "list.bullet")
                    .font(size.font)
                    .foregroundStyle(.primary)
                    .frame(width: size.frame, height: size.frame)
            }
            .accessibilityLabel("Queue")
        }
    }

    // MARK: - Favorite

    @ViewBuilder
    private var favoriteButton: some View {
        if let song = currentSong, settings.combinesFavoriteAndPlaylists {
            SaveSongButton(
                song: song,
                font: .system(size: 24),
                onColor: themeManager.accentColor,
                offColor: .primary,
                size: CGSize(width: 36, height: 36),
                onFavorite: { Task { await ActionToast.addFavorite(song: song) } },
                onOpenPlaylists: { bottomPanel = .addToPlaylist }
            )
        } else if let song = currentSong {
            Button {
                Task { await ActionToast.toggleFavorite(song: song) }
            } label: {
                FavoriteHeartIcon(
                    isFavorite: song.isFavorite,
                    itemID: song.remoteId,
                    font: .system(size: 24),
                    onColor: themeManager.accentColor,
                    offColor: .primary
                )
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(song.isFavorite ? "Remove from Favorites" : "Add to Favorites")
        }
    }

    // MARK: - Artist credits

    @ViewBuilder
    private var artistCreditsRow: some View {
        // Spacing matches list rows (EntityRow / EntityTableCell). The download glyph is
        // only inserted when it has something to show — a zero-size icon still claimed
        // HStack spacing and pushed the artist name off the title's leading edge.
        HStack(spacing: 5) {
            if settings.playerLayout.showsBadges {
                if downloadStatus != .none {
                    DownloadStatusIcon(status: downloadStatus, size: 14, tint: themeManager.accentColor)
                        .accessibilityLabel(downloadAccessibilityLabel)
                }
                if player.currentItem?.isLyricsExplicit == true {
                    ExplicitBadge()
                }
            }

            if settings.playerLayout.showsArtist {
                artistCreditsContent
            }
        }
    }

    private var downloadAccessibilityLabel: String {
        switch downloadStatus {
        case .pending: return "Waiting to download"
        case .waiting: return "Waiting for Wi-Fi"
        case .downloading: return "Downloading"
        case .partial: return "Partially downloaded"
        case .cached: return "Cached"
        case .downloaded: return "Downloaded"
        case .failed: return "Download failed"
        case .none: return ""
        }
    }

    @ViewBuilder
    private var artistCreditsContent: some View {
        if artistCredits.count == 1, let only = artistCredits.first {
            // Single credit — keep marquee for long names.
            if let artistID = only.artistID {
                Button {
                    router.pushPlayer(.artist(artistID))
                } label: {
                    MarqueeText(
                        text: only.name,
                        font: .subheadline,
                        speed: 24,
                        fitAlignment: .leading
                    )
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            } else {
                MarqueeText(
                    text: only.name,
                    font: .subheadline,
                    speed: 24,
                    fitAlignment: .leading
                )
                .foregroundStyle(.secondary)
            }
        } else if !artistCredits.isEmpty {
            // Multiple credits — each resolved name is tappable.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(artistCredits.enumerated()), id: \.offset) { index, credit in
                        if index > 0 {
                            Text(" & ")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if let artistID = credit.artistID {
                            Button {
                                router.pushPlayer(.artist(artistID))
                            } label: {
                                Text(credit.name)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text(credit.name)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func presentShareSheet() {
        presentNowPlayingShare(item: player.currentItem)
    }

    private func resolveCurrentSong() -> Song? {
        guard let playableId = player.currentItem?.playableId,
              player.currentItem?.kind == .song,
              let account = try? VerodromeKit.shared.activeAccount(),
              let song = try? VerodromeKit.shared.repository()?.resolveSong(remoteId: playableId, account: account)
        else { return nil }
        return song
    }

    private func resolveArtistCredits() -> [PlayerArtistCredit] {
        let raw = currentSong?.displayArtist
            ?? player.currentItem?.artist
            ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "Unknown Artist" else { return [] }

        let names = Self.splitArtistNames(trimmed)
        let primary = currentSong?.artist ?? currentSong?.album?.artist

        // Most songs have one linked artist — navigate there even if the
        // display string is a slight variant of the library name.
        if names.count == 1, let primary {
            return [PlayerArtistCredit(name: names[0], artistID: primary.compoundRemoteId)]
        }

        let catalog: [Artist] = {
            guard let account = try? VerodromeKit.shared.activeAccount(),
                  let repo = VerodromeKit.shared.repository(),
                  let artists = try? repo.fetchArtists(account: account)
            else { return [] }
            return artists
        }()

        return names.map { name in
            let id = Self.matchArtistID(named: name, preferred: primary, catalog: catalog)
            return PlayerArtistCredit(name: name, artistID: id)
        }
    }

    private static func matchArtistID(named name: String, preferred: Artist?, catalog: [Artist]) -> String? {
        if let preferred,
           preferred.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame {
            return preferred.compoundRemoteId
        }
        return catalog.first(where: {
            $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        })?.compoundRemoteId
    }

    /// Splits common multi-artist credit strings ("A & B", "A feat. B", "A, B", …).
    private static func splitArtistNames(_ raw: String) -> [String] {
        let separators = [
            " feat. ", " feat ", " featuring ", " ft. ", " ft ",
            " vs. ", " vs ", " x ", " / ", " & ", ", "
        ]
        var parts = [raw]
        for separator in separators {
            parts = parts.flatMap { $0.components(separatedBy: separator) }
        }
        return parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

private extension View {
    /// iPadOS 18 defaults sheets to a compact form card. The player needs page width
    /// so the shuffle / repeat row isn't clipped.
    @ViewBuilder
    func playerPageSheetSizing() -> some View {
        if #available(iOS 18.0, *) {
            self.presentationSizing(.page)
        } else {
            self
        }
    }
}

private struct PlayerArtistCredit: Equatable {
    let name: String
    let artistID: String?
}

/// Header containing the dismiss chevron, centered album title, and overflow
/// menu.
private struct PlayerHeader: View, Equatable {
    let headerTitle: String
    let albumId: String?
    /// Header title is a radio seed, not an album name — tapping it shouldn't open an album.
    let isRadioContext: Bool
    let song: Song?
    let downloadStatus: DownloadStatus
    let showRatingStars: Bool
    let showSongInfo: Bool
    let showLyrics: Bool
    let changingColors: Bool
    let hasLyrics: Bool
    let playbackSpeed: Float
    let isRandomPlaybackSpeed: Bool
    let speedMenuEnabled: Bool
    let sleepTimerDeadline: Date?
    let onDismiss: () -> Void
    let onOpenAlbum: () -> Void
    let onShare: () -> Void
    let onAddToPlaylist: () -> Void
    let onStartRadio: () -> Void
    let onOpenQueue: () -> Void
    let onEqualizer: () -> Void
    let onSetPlaybackSpeed: (Float) -> Void
    let onSetPlaybackSpeedRandom: () -> Void
    let onStartSleepTimer: (Int, Int) -> Void
    let onCancelSleepTimer: () -> Void
    let onToggleRatingStars: () -> Void
    let onToggleSongInfo: () -> Void
    let onToggleLyrics: () -> Void
    let onToggleChangingColors: () -> Void
    let isStartingRadio: Bool

    private let sideButtonWidth: CGFloat = 52

    var body: some View {
        ZStack {
            // Below the buttons in z-order, and inset past them, so a long title
            // can never swallow taps meant for the chevron / overflow menu.
            Button { onOpenAlbum() } label: {
                if isRadioContext {
                    MarqueeText(
                        text: "\(headerTitle) radio",
                        font: .footnote.weight(.semibold),
                        fitAlignment: .center,
                        trailingSystemImage: "dot.radiowaves.left.and.right"
                    )
                } else {
                    Text(headerTitle)
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .buttonStyle(.plain)
            .disabled(albumId == nil || isRadioContext)
            .padding(.horizontal, sideButtonWidth + 8)

            HStack(spacing: 0) {
                Button { onDismiss() } label: {
                    Image(systemName: "chevron.down")
                        .font(.body.weight(.semibold))
                        .frame(width: sideButtonWidth, height: sideButtonWidth, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")

                Spacer(minLength: 0)

                PlayerOverflowMenuButton(
                    menuState: PlayerOverflowMenuButton.MenuState(
                        hasSong: song != nil,
                        hasAlbum: albumId != nil,
                        isFavorite: song?.isFavorite == true,
                        downloadStatus: downloadStatus,
                        showRatingStars: showRatingStars,
                        showSongInfo: showSongInfo,
                        showLyrics: showLyrics,
                        changingColors: changingColors,
                        hasLyrics: hasLyrics,
                        playbackSpeed: playbackSpeed,
                        isRandomPlaybackSpeed: isRandomPlaybackSpeed,
                        speedMenuEnabled: speedMenuEnabled,
                        sleepTimerDeadline: sleepTimerDeadline,
                        isStartingRadio: isStartingRadio
                    ),
                    onShare: onShare,
                    onToggleFavorite: {
                        guard let song else { return }
                        Task { await ActionToast.toggleFavorite(song: song) }
                    },
                    onDownload: {
                        guard let song else { return }
                        Task { await LibraryActions.shared.downloadOrCancel(song: song) }
                    },
                    onAddToPlaylist: onAddToPlaylist,
                    onStartRadio: onStartRadio,
                    onOpenQueue: onOpenQueue,
                    onOpenAlbum: onOpenAlbum,
                    onEqualizer: onEqualizer,
                    onSetPlaybackSpeed: onSetPlaybackSpeed,
                    onSetPlaybackSpeedRandom: onSetPlaybackSpeedRandom,
                    onStartSleepTimer: onStartSleepTimer,
                    onCancelSleepTimer: onCancelSleepTimer,
                    onToggleRatingStars: onToggleRatingStars,
                    onToggleSongInfo: onToggleSongInfo,
                    onToggleLyrics: onToggleLyrics,
                    onToggleChangingColors: onToggleChangingColors
                )
                .frame(width: sideButtonWidth, height: sideButtonWidth)
                .accessibilityLabel("More options")
            }
        }
        .frame(height: sideButtonWidth)
    }

    static func == (lhs: PlayerHeader, rhs: PlayerHeader) -> Bool {
        lhs.headerTitle == rhs.headerTitle
            && lhs.albumId == rhs.albumId
            && lhs.isRadioContext == rhs.isRadioContext
            && lhs.song?.remoteId == rhs.song?.remoteId
            && lhs.song?.isFavorite == rhs.song?.isFavorite
            && lhs.downloadStatus == rhs.downloadStatus
            && lhs.showRatingStars == rhs.showRatingStars
            && lhs.showSongInfo == rhs.showSongInfo
            && lhs.showLyrics == rhs.showLyrics
            && lhs.changingColors == rhs.changingColors
            && lhs.hasLyrics == rhs.hasLyrics
            && PlaybackSpeed.isEqual(lhs.playbackSpeed, rhs.playbackSpeed)
            && lhs.isRandomPlaybackSpeed == rhs.isRandomPlaybackSpeed
            && lhs.speedMenuEnabled == rhs.speedMenuEnabled
            && lhs.sleepTimerDeadline == rhs.sleepTimerDeadline
            && lhs.isStartingRadio == rhs.isStartingRadio
    }
}

/// Overflow menu as a custom popover. System `UIMenu` clips near the top of the
/// player and forces a scrollbar; this sizes to its content so every row is visible.
/// Kept outside a SwiftUI `Menu` so continuous player re-renders cannot pulse rows.
private struct PlayerOverflowMenuButton: View {
    struct MenuState: Equatable {
        var hasSong: Bool
        var hasAlbum: Bool
        var isFavorite: Bool
        var downloadStatus: DownloadStatus
        var showRatingStars: Bool
        var showSongInfo: Bool
        var showLyrics: Bool
        var changingColors: Bool
        var hasLyrics: Bool
        var playbackSpeed: Float
        var isRandomPlaybackSpeed: Bool
        var speedMenuEnabled: Bool
        var sleepTimerDeadline: Date?
        var isStartingRadio: Bool

        static func == (lhs: MenuState, rhs: MenuState) -> Bool {
            lhs.hasSong == rhs.hasSong
                && lhs.hasAlbum == rhs.hasAlbum
                && lhs.isFavorite == rhs.isFavorite
                && lhs.downloadStatus == rhs.downloadStatus
                && lhs.showRatingStars == rhs.showRatingStars
                && lhs.showSongInfo == rhs.showSongInfo
                && lhs.showLyrics == rhs.showLyrics
                && lhs.changingColors == rhs.changingColors
                && lhs.hasLyrics == rhs.hasLyrics
                && PlaybackSpeed.isEqual(lhs.playbackSpeed, rhs.playbackSpeed)
                && lhs.isRandomPlaybackSpeed == rhs.isRandomPlaybackSpeed
                && lhs.speedMenuEnabled == rhs.speedMenuEnabled
                && lhs.sleepTimerDeadline == rhs.sleepTimerDeadline
                && lhs.isStartingRadio == rhs.isStartingRadio
        }
    }

    private enum Submenu {
        case none
        case speed
        case sleepTimer
    }

    var menuState: MenuState
    var onShare: () -> Void
    var onToggleFavorite: () -> Void
    var onDownload: () -> Void
    var onAddToPlaylist: () -> Void
    var onStartRadio: () -> Void
    var onOpenQueue: () -> Void
    var onOpenAlbum: () -> Void
    var onEqualizer: () -> Void
    var onSetPlaybackSpeed: (Float) -> Void
    var onSetPlaybackSpeedRandom: () -> Void
    var onStartSleepTimer: (Int, Int) -> Void
    var onCancelSleepTimer: () -> Void
    var onToggleRatingStars: () -> Void
    var onToggleSongInfo: () -> Void
    var onToggleLyrics: () -> Void
    var onToggleChangingColors: () -> Void

    @State private var showMenu = false
    @State private var submenu: Submenu = .none

    private var sleepTimerTrailingLabel: String {
        guard let deadline = menuState.sleepTimerDeadline else { return "off" }
        return SleepTimer.label(remaining: deadline.timeIntervalSinceNow)
    }

    var body: some View {
        Button {
            submenu = .none
            showMenu = true
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showMenu, arrowEdge: .top) {
            Group {
                switch submenu {
                case .speed:
                    speedOptionsContent
                case .sleepTimer:
                    SleepTimerPanel(
                        deadline: menuState.sleepTimerDeadline,
                        onStart: { hours, minutes in
                            showMenu = false
                            onStartSleepTimer(hours, minutes)
                        },
                        onCancel: {
                            showMenu = false
                            onCancelSleepTimer()
                        },
                        onBack: { submenu = .none }
                    )
                case .none:
                    mainMenuContent
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .fixedSize(horizontal: true, vertical: true)
            .presentationCompactAdaptation(.popover)
            .onDisappear { submenu = .none }
        }
    }

    private var mainMenuContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            menuRow(title: "Share Song", systemImage: "square.and.arrow.up", action: onShare)

            Divider().padding(.vertical, 4)

            menuRow(
                title: menuState.isFavorite ? "Unlike Song" : "Like Song",
                systemImage: menuState.isFavorite ? "heart.slash" : "heart",
                disabled: !menuState.hasSong,
                action: onToggleFavorite
            )
            menuRow(
                title: Self.downloadTitle(for: menuState.downloadStatus),
                systemImage: Self.downloadSymbol(for: menuState.downloadStatus),
                disabled: !menuState.hasSong,
                action: onDownload
            )
            menuRow(
                title: "Add to Playlist",
                systemImage: "text.badge.plus",
                disabled: !menuState.hasSong,
                action: onAddToPlaylist
            )
            menuRow(
                title: "Start Radio",
                systemImage: "dot.radiowaves.left.and.right",
                disabled: !menuState.hasSong || menuState.isStartingRadio,
                action: onStartRadio
            )
            menuRow(title: "Open Queue", systemImage: "list.bullet", action: onOpenQueue)
            menuRow(
                title: "Open Album",
                systemImage: "square.stack",
                disabled: !menuState.hasAlbum,
                action: onOpenAlbum
            )

            Divider().padding(.vertical, 4)

            menuRow(
                title: menuState.changingColors ? "Hide Changing Colors" : "Show Changing Colors",
                systemImage: menuState.changingColors ? "paintpalette.fill" : "paintpalette",
                action: onToggleChangingColors
            )
            menuRow(
                title: menuState.showLyrics ? "Show Artwork" : "Show Lyrics",
                systemImage: menuState.showLyrics ? "photo" : "text.quote",
                action: onToggleLyrics
            )
            menuRow(
                title: menuState.showRatingStars ? "Hide Rating Stars" : "Show Rating Stars",
                systemImage: menuState.showRatingStars ? "star.slash" : "star",
                action: onToggleRatingStars
            )
            menuRow(
                title: menuState.showSongInfo ? "Hide Song Info" : "Show Song Info",
                systemImage: menuState.showSongInfo ? "info.circle.fill" : "info.circle",
                action: onToggleSongInfo
            )
            menuRow(title: "Equalizer", systemImage: "slider.vertical.3", action: onEqualizer)
            Button {
                submenu = .sleepTimer
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "moon.zzz")
                        .font(.body)
                        .frame(width: 20, alignment: .center)
                    Text("Sleep Timer")
                        .font(.body)
                    Spacer(minLength: 12)
                    Text(sleepTimerTrailingLabel)
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                submenu = .speed
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gauge.open.with.lines.needle.33percent")
                        .font(.body)
                        .frame(width: 20, alignment: .center)
                    Text("Playback Speed")
                        .font(.body)
                    Spacer(minLength: 12)
                    Text(
                        menuState.isRandomPlaybackSpeed
                            ? PlaybackSpeed.randomMenuLabel
                            : PlaybackSpeed.label(for: menuState.playbackSpeed)
                    )
                        .font(.body)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(menuState.speedMenuEnabled ? .primary : .tertiary)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!menuState.speedMenuEnabled)
        }
    }

    private var speedOptionsContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                submenu = .none
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                        .frame(width: 20, alignment: .center)
                    Text("Playback Speed")
                        .font(.body.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider().padding(.vertical, 4)

            Button {
                showMenu = false
                onSetPlaybackSpeedRandom()
            } label: {
                HStack(spacing: 12) {
                    Text(PlaybackSpeed.randomMenuLabel)
                        .font(.body)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                    Spacer(minLength: 16)
                    if menuState.isRandomPlaybackSpeed {
                        Text(PlaybackSpeed.label(for: menuState.playbackSpeed))
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: true)
                    }
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .frame(width: 16)
                        .opacity(menuState.isRandomPlaybackSpeed ? 1 : 0)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ForEach(Array(PlaybackSpeed.options.enumerated()), id: \.offset) { _, rate in
                let selected = !menuState.isRandomPlaybackSpeed
                    && PlaybackSpeed.isEqual(rate, menuState.playbackSpeed)
                Button {
                    showMenu = false
                    onSetPlaybackSpeed(rate)
                } label: {
                    HStack(spacing: 12) {
                        Text(PlaybackSpeed.label(for: rate))
                            .font(.body)
                            .lineLimit(1)
                            .frame(minWidth: 56, alignment: .leading)
                        Spacer(minLength: 16)
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .frame(width: 16)
                            .opacity(selected ? 1 : 0)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        // Wide enough for "Random" + rolled rate + checkmark on one line.
        .frame(minWidth: 220)
    }

    private func menuRow(
        title: String,
        systemImage: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            showMenu = false
            // Let the popover finish dismissing before presenting a sheet / share UI.
            DispatchQueue.main.async(execute: action)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.body)
                    .frame(width: 20, alignment: .center)
                Text(title)
                    .font(.body)
            }
            .foregroundStyle(disabled ? .tertiary : .primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private static func downloadTitle(for status: DownloadStatus) -> String {
        switch status {
        case .pending, .downloading: return "Cancel Download"
        case .waiting: return "Download Now"
        case .downloaded: return "Remove Download"
        case .failed: return "Retry Download"
        case .none, .partial, .cached: return "Download Song"
        }
    }

    private static func downloadSymbol(for status: DownloadStatus) -> String {
        switch status {
        case .pending, .downloading: return "stop.circle"
        case .downloaded: return "arrow.down.circle.fill"
        case .failed: return "exclamationmark.circle"
        case .none, .waiting, .partial, .cached: return "arrow.down.circle"
        }
    }
}

/// Bottom-bar speed control. Popover hosts a discrete custom slider:
/// `Random — 0.8x — · — 1x — · — 1.5x — · — 2x`
private struct PlaybackSpeedMenuButton: View {
    var playbackSpeed: Float
    var isRandomPlaybackSpeed: Bool
    var isEnabled: Bool
    /// Same accent the lyrics button uses when active.
    var accentColor: Color
    var iconFontSize: CGFloat = 17
    var onSelect: (Float) -> Void
    var onSelectRandom: () -> Void

    @State private var showMenu = false
    /// 0 = Random; 1...n = `sliderRates`.
    @State private var selectedIndex = 0
    @State private var isDragging = false

    /// Fixed stops on the slider (ascending), after Random.
    private static let sliderRates: [Float] = [0.8, 0.9, 1, 1.25, 1.5, 1.75, 2]
    private var stepCount: Int { Self.sliderRates.count + 1 }

    private static let restingThumbSize: CGFloat = 9
    private static let draggingThumbSize: CGFloat = 15
    private static let trackHeight: CGFloat = 3

    private var iconColor: Color {
        guard isEnabled else { return Color.secondary.opacity(0.4) }
        if isRandomPlaybackSpeed { return accentColor }
        return PlaybackSpeed.isEqual(playbackSpeed, 1) ? .primary : accentColor
    }

    private var resolvedIndex: Int {
        if isRandomPlaybackSpeed { return 0 }
        if let match = Self.sliderRates.firstIndex(where: { PlaybackSpeed.isEqual($0, playbackSpeed) }) {
            return match + 1
        }
        // Nearest stop when the rate came from the overflow menu (e.g. 0.5×).
        var best = 0
        var bestDelta = Float.greatestFiniteMagnitude
        for (i, rate) in Self.sliderRates.enumerated() {
            let delta = abs(rate - playbackSpeed)
            if delta < bestDelta {
                bestDelta = delta
                best = i
            }
        }
        return best + 1
    }

    var body: some View {
        Button {
            selectedIndex = resolvedIndex
            showMenu = true
        } label: {
            Image(systemName: "gauge.open.with.lines.needle.33percent")
                .font(.system(size: iconFontSize))
                .foregroundStyle(iconColor)
        }
        .disabled(!isEnabled)
        .popover(isPresented: $showMenu, arrowEdge: .bottom) {
            VStack(spacing: 6) {
                discreteSliderTrack

                HStack(spacing: 0) {
                    ForEach(0..<stepCount, id: \.self) { index in
                        let selected = selectedIndex == index
                        Button {
                            moveSelection(to: index)
                        } label: {
                            Text(Self.tickLabel(at: index))
                                .font(.caption2.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? accentColor : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(maxWidth: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)
            .padding(.bottom, 12)
            .frame(width: 360)
            .presentationCompactAdaptation(.popover)
            .onAppear { selectedIndex = resolvedIndex }
        }
    }

    private var discreteSliderTrack: some View {
        GeometryReader { geo in
            let count = CGFloat(stepCount)
            let cellWidth = geo.size.width / count
            let thumbSize = isDragging ? Self.draggingThumbSize : Self.restingThumbSize
            let thumbX = cellWidth * (CGFloat(selectedIndex) + 0.5)
            let midY = geo.size.height / 2

            ZStack {
                Capsule()
                    .fill(Color.secondary.opacity(0.28))
                    .frame(height: Self.trackHeight)

                // Quiet ticks at each stop center so the jump targets are visible.
                ForEach(0..<stepCount, id: \.self) { index in
                    Circle()
                        .fill(Color.secondary.opacity(0.35))
                        .frame(width: 3, height: 3)
                        .position(x: cellWidth * (CGFloat(index) + 0.5), y: midY)
                }

                Circle()
                    .fill(accentColor)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: accentColor.opacity(isDragging ? 0.35 : 0), radius: isDragging ? 4 : 0)
                    .position(x: thumbX, y: midY)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: selectedIndex)
                    .animation(.easeOut(duration: 0.12), value: isDragging)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDragging { isDragging = true }
                        let raw = Int(value.location.x / cellWidth)
                        let index = min(max(raw, 0), stepCount - 1)
                        if index != selectedIndex {
                            moveSelection(to: index)
                        }
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
        }
        .frame(height: 28)
    }

    private func moveSelection(to index: Int) {
        guard index != selectedIndex else {
            // Re-apply when tapping the already-selected label (no-op for rate).
            applySliderIndex(index)
            return
        }
        selectedIndex = index
        UISelectionFeedbackGenerator().selectionChanged()
        applySliderIndex(index)
    }

    private func applySliderIndex(_ index: Int) {
        if index <= 0 {
            guard !isRandomPlaybackSpeed else { return }
            onSelectRandom()
            return
        }
        let rateIndex = min(max(index - 1, 0), Self.sliderRates.count - 1)
        let rate = Self.sliderRates[rateIndex]
        if !isRandomPlaybackSpeed, PlaybackSpeed.isEqual(rate, playbackSpeed) { return }
        onSelect(rate)
    }

    /// Random, then labeled majors with dots for the implied in-between stops.
    private static func tickLabel(at index: Int) -> String {
        if index == 0 { return PlaybackSpeed.randomMenuLabel }
        switch index - 1 {
        case 0: return "0.8x"
        case 1: return "·"
        case 2: return "1x"
        case 3: return "·"
        case 4: return "1.5x"
        case 5: return "·"
        case 6: return "2x"
        default: return "·"
        }
    }
}

/// Sleep-timer duration picker, laid out like the Clock app's timer wheels.
/// Used from the overflow submenu and from the bottom-bar countdown chip popover.
private struct SleepTimerPanel: View {
    var deadline: Date?
    var onStart: (Int, Int) -> Void
    var onCancel: () -> Void
    /// When non-nil, shows a back chevron that returns to the overflow menu.
    var onBack: (() -> Void)? = nil

    @State private var hours = 0
    @State private var minutes = 15

    private static let wheelWidth: CGFloat = 74
    private static let unitWidth: CGFloat = 56
    private static let wheelHeight: CGFloat = 180

    private var isActive: Bool { deadline != nil }
    private var canStart: Bool { hours > 0 || minutes > 0 }

    var body: some View {
        VStack(spacing: 0) {
            header
            wheels
            actions
        }
        .frame(width: 2 * (Self.wheelWidth + Self.unitWidth) + 16)
        .onAppear { seedFromDeadline() }
    }

    @ViewBuilder
    private var header: some View {
        if let onBack {
            Button(action: onBack) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.left")
                        .font(.footnote.weight(.semibold))
                    Text("Sleep Timer")
                        .font(.body.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()
        } else {
            Text("Sleep Timer")
                .font(.body.weight(.semibold))
                .padding(.top, 2)
                .padding(.bottom, 6)
        }

        if let deadline {
            Text("Pauses at \(deadline.formatted(date: .omitted, time: .shortened))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 8)
        }
    }

    private var wheels: some View {
        HStack(spacing: 0) {
            wheel("Hours", selection: $hours, range: 0...SleepTimer.maxHours, unit: "hours")
            wheel("Minutes", selection: $minutes, range: 0...59, unit: "min")
        }
        .frame(height: Self.wheelHeight)
        .padding(.horizontal, 8)
    }

    private func wheel(
        _ name: String,
        selection: Binding<Int>,
        range: ClosedRange<Int>,
        unit: String
    ) -> some View {
        HStack(spacing: 2) {
            // Narrow wheels with the unit sitting just after the digits, so the two
            // columns read as one "0 hours 15 min" line the way the Clock app does.
            Picker(name, selection: selection) {
                ForEach(Array(range), id: \.self) { value in
                    Text("\(value)")
                        .font(.title3)
                        .monospacedDigit()
                }
            }
            .pickerStyle(.wheel)
            .frame(width: Self.wheelWidth, height: Self.wheelHeight)
            .clipped()

            Text(unit)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: Self.unitWidth, alignment: .leading)
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            Button {
                onStart(hours, minutes)
            } label: {
                Text(isActive ? "Update" : "Start")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canStart)

            if isActive {
                Button(role: .destructive, action: onCancel) {
                    Text("Turn Off")
                        .font(.body)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private func seedFromDeadline() {
        guard let deadline else { return }
        let remaining = max(0, deadline.timeIntervalSinceNow)
        let totalMinutes = Int((remaining / 60).rounded(.up))
        hours = min(totalMinutes / 60, SleepTimer.maxHours)
        minutes = totalMinutes % 60
    }
}

/// Live countdown chip shown in the bottom bar's center while a sleep timer is active.
private struct SleepTimerChip: View {
    let deadline: Date
    var accentColor: Color
    var onStart: (Int, Int) -> Void
    var onCancel: () -> Void

    @State private var showPanel = false

    var body: some View {
        Button {
            showPanel = true
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "moon.zzz.fill")
                    .font(.system(size: 14, weight: .semibold))
                SleepTimerCountdown(deadline: deadline)
            }
            .frame(maxWidth: .infinity)
            .foregroundStyle(accentColor)
            .contentShape(Rectangle())
            .accessibilityLabel("Sleep timer")
        }
        .sleepTimerPopover(isPresented: $showPanel, deadline: deadline, onStart: onStart, onCancel: onCancel)
    }
}

/// Measures of the bottom row's icons, which grow as there are fewer of them.
private struct BottomIconSize {
    let frame: CGFloat
    /// Point size for the icons that need a smaller one to look as large as the rest.
    let glyph: CGFloat
    let font: Font

    init(chrome: PlayerChrome, buttonCount: Int) {
        let scale = CGFloat(PlayerLayoutSettings.iconScale(buttonCount: buttonCount))
        frame = chrome.bottomIconFrame * scale
        glyph = chrome.bottomGlyphSize * scale
        font = scale == 1
            ? chrome.bottomIconFont
            : .system(size: UIFont.preferredFont(forTextStyle: chrome.isLarge ? .title2 : .title3).pointSize * scale)
    }
}

/// Sleep timer icon in the bottom bar, there whether or not a timer is running. A running one
/// lights it up and puts the countdown beside it, in place of `SleepTimerChip`.
private struct SleepTimerButton: View {
    let deadline: Date?
    var accentColor: Color
    let iconSize: CGFloat
    let font: Font
    var onStart: (Int, Int) -> Void
    var onCancel: () -> Void

    @State private var showPanel = false

    var body: some View {
        Button {
            showPanel = true
        } label: {
            HStack(spacing: 4) {
                // Ahead of the moon, so it opens toward the middle of the bar and the moon
                // stays put.
                if let deadline {
                    SleepTimerCountdown(deadline: deadline)
                        .fixedSize()
                        .transition(.opacity)
                }
                Image(systemName: deadline == nil ? "moon.zzz" : "moon.zzz.fill")
                    .font(font)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: iconSize, height: iconSize)
            }
            .foregroundStyle(deadline == nil ? Color.primary : accentColor)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("Sleep Timer")
        .sleepTimerPopover(isPresented: $showPanel, deadline: deadline, onStart: onStart, onCancel: onCancel)
    }
}

/// Time left on a sleep timer: `H:MM` while an hour or more remains (no seconds), then `M:SS`.
/// Ticks locally via `TimelineView` so the rest of the player is not redrawn each second.
private struct SleepTimerCountdown: View {
    let deadline: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            Text(Self.label(until: deadline, at: context.date))
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
    }

    private static func label(until deadline: Date, at now: Date) -> String {
        let total = max(0, Int(deadline.timeIntervalSince(now).rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d", hours, minutes)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

private extension View {
    /// The timer wheels in a popover over the control that opened them.
    func sleepTimerPopover(
        isPresented: Binding<Bool>,
        deadline: Date?,
        onStart: @escaping (Int, Int) -> Void,
        onCancel: @escaping () -> Void
    ) -> some View {
        popover(isPresented: isPresented, arrowEdge: .bottom) {
            SleepTimerPanel(
                deadline: deadline,
                onStart: { hours, minutes in
                    isPresented.wrappedValue = false
                    onStart(hours, minutes)
                },
                onCancel: {
                    isPresented.wrappedValue = false
                    onCancel()
                }
            )
            .padding(.vertical, 10)
            .padding(.horizontal, 4)
            .presentationCompactAdaptation(.popover)
        }
    }
}

private enum BottomPanel: Identifiable {
    case queue, equalizer, addToPlaylist
    var id: Int { hashValue }
}

/// The playlist membership sheet, as the full player and the mini player present it.
/// Its own view so the detent starts over at the short height on every presentation.
struct AddToPlaylistSheet: View {
    let song: Song

    /// The short height the sheet opens at.
    private let compactDetent: PresentationDetent

    @State private var detent: PresentationDetent
    /// Room below the last row so it can scroll clear of the bottom Done.
    @ScaledMetric(relativeTo: .headline) private var doneClearance: CGFloat = 72
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.dismiss) private var dismiss

    /// - Parameter compactFraction: how far up the screen the sheet opens. The full
    ///   player's default stays below the halfway mark so more of the player is in view.
    init(song: Song, compactFraction: CGFloat = 0.4) {
        self.song = song
        let compact = PresentationDetent.fraction(compactFraction)
        compactDetent = compact
        _detent = State(initialValue: compact)
    }

    var body: some View {
        PlaylistMembershipView(song: song)
            // At full height the toolbar's Done is out of thumb reach, so another floats at
            // the bottom over the rows. The short sheet doesn't need one.
            .overlay(alignment: .bottom) {
                if detent == .large {
                    doneButton
                        .padding(.bottom, 8)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .contentMargins(.bottom, detent == .large ? doneClearance : 0, for: .scrollContent)
            .animation(.snappy, value: detent == .large)
            // Once expanded, the short detent is dropped: with it in place a pull down
            // only settled back to it, and dismissing took a second, longer drag. Without
            // it the sheet dismisses like any full-height one.
            .presentationDetents(
                detent == .large ? [.large] : [compactDetent, .large],
                selection: $detent
            )
            // A swipe anywhere on the list grows the sheet to full height before the
            // list itself starts scrolling.
            .presentationContentInteraction(.resizes)
            .presentationDragIndicator(.visible)
    }

    /// Opaque so the rows scrolling under it don't show through the label.
    private var doneButton: some View {
        Button { dismiss() } label: {
            Text("Done")
                .font(.headline)
                .padding(.horizontal, 24)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .tint(themeManager.accentColor)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
    }
}

// MARK: - Add to playlist button

/// Plus when the track is in no playlist, check when it's in at least one.
///
/// Its own view so that only this icon observes the membership index. A toggle in the
/// sheet publishes several times while its write is in flight, and each one used to
/// redraw the whole player underneath the sheet.
private struct PlayerPlaylistButton: View {
    let songId: String?
    let iconSize: CGFloat
    let font: Font
    let action: () -> Void

    @ObservedObject private var membership = PlaylistMembershipIndex.shared
    @EnvironmentObject private var themeManager: ThemeManager

    var body: some View {
        let isInAnyPlaylist = songId.map { membership.isInAnyPlaylist(songId: $0) } ?? false
        Button(action: action) {
            Image(systemName: isInAnyPlaylist ? "checkmark.circle.fill" : "plus.circle")
                .font(font)
                // Theme accent — not `.tint` / `Color.accentColor`, and not under the
                // bar-wide `.foregroundStyle(.primary)` that used to paint over it.
                .foregroundStyle(isInAnyPlaylist ? themeManager.accentColor : Color.primary)
                .symbolRenderingMode(.monochrome)
                .contentTransition(.symbolEffect(.replace))
                // The index publishes outside any transaction, so without this the replace
                // transition above has nothing to animate with.
                .animation(.snappy, value: isInAnyPlaylist)
                .frame(width: iconSize, height: iconSize)
        }
        .disabled(songId == nil)
        .accessibilityLabel(isInAnyPlaylist ? "Edit Playlists" : "Add to Playlist")
    }
}

// MARK: - AirPlay route picker

/// AirPlay route picker rendered as a plain SwiftUI view.
/// `AVRoutePickerView` shows the system AirPlay icon and presents the route
/// picker when tapped; we forward its intrinsic size into SwiftUI.
struct AirPlayRoutePicker: UIViewRepresentable {
    var tint: UIColor = .label

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = tint
        view.activeTintColor = tint
        view.prioritizesVideoDevices = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = tint
        uiView.activeTintColor = tint
        uiView.backgroundColor = .clear
    }
}
