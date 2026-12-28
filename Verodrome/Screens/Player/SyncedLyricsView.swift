import SwiftUI
import VerodromeKit

/// Scrollable lyrics. When the lyrics carry timestamps the active line is
/// highlighted and kept centered, and tapping a line seeks to it. With word timings the
/// words of that line light up as they are sung.
struct SyncedLyricsView: View {
    /// Observed here rather than in the player so the 0.25s clock only redraws
    /// the lyrics, not the whole player screen.
    @EnvironmentObject private var progress: PlayerProgressModel
    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var settings: SettingsStore

    var horizontalPadding: CGFloat = VerodromeTheme.playerContentHorizontalPadding
    var alignment: TextAlignment = .leading
    /// Double-tap anywhere in the list (including on a line) toggles lyrics in the
    /// popup player. Optional so the inspector lyrics pane stays tap-to-seek only.
    var onDoubleTap: (() -> Void)? = nil
    /// Hold left = 0.5×, hold right = 2×. Nil keeps the inspector tap-to-seek only.
    var onHoldSpeedStart: ((Float) -> Void)? = nil
    var onHoldSpeedEnd: (() -> Void)? = nil

    /// Auto-scroll stays out of the way for this long after the user drags.
    private let manualScrollGracePeriod: TimeInterval = 4
    private let scrollSpace = "lyrics.scroll"

    @State private var lastManualScroll: Date?
    /// Lines currently on screen. Auto-scroll only recenters a line that is already
    /// visible, so a reader who has scrolled ahead is never yanked back.
    @State private var visibleLines: Set<Int> = []
    @State private var isHoldSpeed = false
    /// Stays true through touch-up so a hold-speed press cannot also seek a line.
    @State private var speedHoldConsumedThisPress = false

    private static let holdDuration: TimeInterval = 0.2
    /// Opacity of whatever isn't being sung.
    private static let dimmed = LyricLineText.dimmed

    private var lines: [LyricLine] { player.lyricLines }
    private var isSynced: Bool { LyricsParser.isSynced(lines) }

    private var activeIndex: Int? {
        guard isSynced else { return nil }
        let lead = showsWords ? LyricLineText.wordLeadTime : 0
        return LyricsParser.activeIndex(in: lines, at: progress.currentTime + lead)
    }

    private var showsWords: Bool {
        settings.wordByWordLyricsEnabled && LyricsParser.hasWordTimings(lines)
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: horizontalAlignment, spacing: 18) {
                        // Padding as spacers so the first and last lines can still
                        // settle in the middle of the viewport.
                        Color.clear.frame(height: isSynced ? geometry.size.height * 0.38 : 12)

                        ForEach(lines) { line in
                            lineView(line)
                                .id(line.id)
                                .background(visibilityReader(for: line, viewportHeight: geometry.size.height))
                        }

                        Color.clear.frame(height: isSynced ? geometry.size.height * 0.5 : 24)
                    }
                    .frame(maxWidth: .infinity, alignment: frameAlignment)
                    .padding(.horizontal, horizontalPadding)
                }
                .coordinateSpace(name: scrollSpace)
                // iOS 17 has no scroll-phase callback, so a passive drag gesture is
                // what tells us the user took over.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 4).onChanged { _ in lastManualScroll = Date() }
                )
                .holdSpeed(
                    enabled: onHoldSpeedStart != nil && player.currentItem?.isLiveStream != true,
                    duration: Self.holdDuration,
                    maxDistance: 14,
                    onStart: { point in beginHoldSpeed(at: point, width: geometry.size.width) },
                    onEnd: { finishHoldSpeed() }
                )
                .simultaneousGesture(
                    TapGesture(count: 2).onEnded {
                        onDoubleTap?()
                    },
                    including: onDoubleTap != nil ? .all : .subviews
                )
                .onDisappear { finishHoldSpeed() }
                .onPreferenceChange(VisibleLyricLinesKey.self) { visibleLines = $0 }
                .onChange(of: activeIndex) { _, index in
                    scroll(to: index, using: proxy)
                }
                .onChange(of: player.lyrics) { _, _ in
                    // New track: drop the manual-scroll hold and start from the top.
                    lastManualScroll = nil
                    visibleLines = []
                    if let first = lines.first?.id {
                        proxy.scrollTo(first, anchor: .top)
                    }
                    scroll(to: activeIndex, using: proxy, animated: false, force: true)
                }
                .onAppear { scroll(to: activeIndex, using: proxy, animated: false, force: true) }
            }
        }
        // Dissolve rather than clip at the edges of the panel.
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0),
                    .init(color: .black, location: 0.08),
                    .init(color: .black, location: 0.9),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }

    private var horizontalAlignment: HorizontalAlignment {
        alignment == .center ? .center : .leading
    }

    private var frameAlignment: Alignment {
        alignment == .center ? .center : .leading
    }

    @ViewBuilder
    private func lineView(_ line: LyricLine) -> some View {
        let activeIndex = activeIndex
        let isActive = activeIndex == line.id
        // The line before stays on the clock, as its last word can run into this one.
        let isSungByWord = !line.words.isEmpty && showsWords
            && (isActive || activeIndex.map { $0 - 1 } == line.id)
        let styledText = LyricLineText(line: line, isSungByWord: isSungByWord, progress: progress)
            .font(.title3.weight(isActive ? .bold : .semibold))
            .multilineTextAlignment(alignment)
            .foregroundStyle(.primary)
            .opacity(isSynced ? (isActive ? 1 : Self.dimmed) : 1)
            // Its words start out dimmed themselves, so fading the line in on top of that
            // would make it blink.
            .animation(isSungByWord && isActive ? nil : .easeInOut(duration: 0.25), value: isActive)
            .scaleEffect(isActive ? 1.04 : 1, anchor: anchor)
            .animation(.easeInOut(duration: 0.25), value: isActive)
            // Keep multi-line wrapping (horizontal flexible) but let the view
            // size to the text height so its bounds hug the glyphs. That way the
            // Spacers on either side stay tappable dead-zones for the container's
            // double-tap-to-toggle-lyrics gesture on shorter lines.
            .fixedSize(horizontal: false, vertical: true)

        if let start = line.start {
            HStack(spacing: 0) {
                if alignment == .center { Spacer(minLength: 0) }
                styledText
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !speedHoldConsumedThisPress else { return }
                        lastManualScroll = nil
                        player.seek(to: start)
                    }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("Plays from this line")
                Spacer(minLength: 0)
            }
        } else {
            styledText
                .frame(maxWidth: .infinity, alignment: frameAlignment)
        }
    }

    private var anchor: UnitPoint {
        alignment == .center ? .center : .leading
    }

    private func beginHoldSpeed(at point: CGPoint, width: CGFloat) {
        guard !isHoldSpeed else { return }
        guard onHoldSpeedStart != nil, player.currentItem?.isLiveStream != true else { return }
        guard let rate = HoldSpeedZone.zone(x: point.x, width: width).rate else { return }
        isHoldSpeed = true
        speedHoldConsumedThisPress = true
        onHoldSpeedStart?(rate)
    }

    private func finishHoldSpeed() {
        guard isHoldSpeed else {
            speedHoldConsumedThisPress = false
            return
        }
        isHoldSpeed = false
        onHoldSpeedEnd?()
        // Swallow any late tap that fires on the same finger release.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)
            speedHoldConsumedThisPress = false
        }
    }

    /// Reports whether `line` currently overlaps the visible part of the scroll view.
    private func visibilityReader(for line: LyricLine, viewportHeight: CGFloat) -> some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .named(scrollSpace))
            let isVisible = frame.maxY > 0 && frame.minY < viewportHeight
            Color.clear.preference(
                key: VisibleLyricLinesKey.self,
                value: isVisible ? [line.id] : []
            )
        }
    }

    /// - Parameter force: Skips the "already on screen" test, for positioning the list
    ///   when it first appears or when a new track's lyrics arrive.
    private func scroll(
        to index: Int?,
        using proxy: ScrollViewProxy,
        animated: Bool = true,
        force: Bool = false
    ) {
        guard isSynced, let index else { return }
        // Once the reader has scrolled the active line off screen they are reading
        // ahead (or behind) deliberately, so leave the list where they put it until
        // playback catches back up to what they are looking at.
        if !force, !visibleLines.isEmpty, !visibleLines.contains(index) { return }
        if let lastManualScroll, Date().timeIntervalSince(lastManualScroll) < manualScrollGracePeriod {
            return
        }
        guard animated else {
            proxy.scrollTo(index, anchor: .center)
            return
        }
        withAnimation(.easeInOut(duration: 0.35)) {
            proxy.scrollTo(index, anchor: .center)
        }
    }
}

/// The words of one line, lighting up as they are sung if their times are known.
struct LyricLineText: View {
    let line: LyricLine
    let isSungByWord: Bool
    /// Only read while words light up. Observing it would redraw every line on each tick.
    let progress: PlayerProgressModel

    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var settings: SettingsStore

    /// Opacity of whatever isn't being sung.
    static let dimmed = 0.35
    /// The clock moves four times a second, so a line would light up when its first word is
    /// already half over. This evens the delay out.
    static let wordLeadTime: TimeInterval = 0.12
    private static let explicitHighlightColor = Color.yellow.opacity(0.55)

    var body: some View {
        if isSungByWord {
            wordTimedText
        } else {
            lineText
        }
    }

    private var lineText: Text {
        let display = line.text.isEmpty ? " " : line.text
        guard settings.highlightExplicitLyrics else { return Text(display) }
        return Text(highlighting(explicitRanges(in: display), in: AttributedString(display)))
    }

    /// The line redrawn as its words are sung, each one brightening over its own length.
    private var wordTimedText: some View {
        // Looked up here, as the closure runs for every frame.
        let explicitRanges = settings.highlightExplicitLyrics ? explicitRanges(in: line.text) : []
        let isPlaying = player.isPlaying
        let rate = player.holdSpeedRate ?? player.playbackSpeed
        return TimelineView(.animation(minimumInterval: 1 / 30, paused: !isPlaying)) { context in
            let time = progress.time(at: context.date, isPlaying: isPlaying, rate: rate)
            var text = AttributedString()
            for word in line.words {
                var piece = AttributedString(word.text)
                let opacity = Self.dimmed + (1 - Self.dimmed) * word.sungFraction(at: time)
                piece.foregroundColor = .primary.opacity(opacity)
                text += piece
            }
            return Text(highlighting(explicitRanges, in: text))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(line.text)
    }

    private func explicitRanges(in text: String) -> [Range<String.Index>] {
        let words = LyricsExplicitMatcher.activeWords(
            sensitivity: settings.explicitSensitivity,
            blacklist: settings.explicitBlacklistWords,
            whitelist: settings.explicitWhitelistWords
        )
        return LyricsExplicitMatcher.matchingRanges(in: text, words: words)
    }

    private func highlighting(_ ranges: [Range<String.Index>], in line: AttributedString) -> AttributedString {
        var attributed = line
        for range in ranges {
            guard let attributedRange = Range(range, in: attributed) else { continue }
            attributed[attributedRange].backgroundColor = Self.explicitHighlightColor
        }
        return attributed
    }
}

private struct VisibleLyricLinesKey: PreferenceKey {
    static var defaultValue: Set<Int> = []

    static func reduce(value: inout Set<Int>, nextValue: () -> Set<Int>) {
        value.formUnion(nextValue())
    }
}
