import SwiftUI
import VerodromeKit

// MARK: - Controls

/// Back, pause and next, in the same corner of every listening screen, so they stay under
/// the finger when the screen changes with the song.
///
/// The screens leave this space free only while the controls are on.
struct ListeningControls: View {
    struct Actions {
        let back: () -> Void
        let playPause: () -> Void
        let next: () -> Void
    }

    /// The whole screen, which this places itself in.
    let size: CGSize
    var insets = EdgeInsets()
    let ink: Color
    let isPlaying: Bool
    /// Radio has nothing to skip to.
    var isLive = false
    /// Nil for a picture.
    var actions: Actions?

    /// For a phone 390 points across, like the layouts.
    static let width: CGFloat = 188
    static let height: CGFloat = 54
    /// Around the panel, where touches do nothing.
    private static let margin: CGFloat = 12

    private var isSideways: Bool { size.width > size.height }
    private var unit: CGFloat { min(size.width, size.height) / 390 }

    var body: some View {
        HStack(spacing: 0) {
            skipButton(.backward, label: "Previous", action: actions?.back)
            Button { actions?.playPause() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 21 * unit, weight: .bold))
                    .foregroundStyle(ink)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 42 * unit, height: 42 * unit)
                    .background(.white.opacity(0.12), in: Circle())
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(isPlaying ? "Pause" : "Play")
            skipButton(.forward, label: "Next", action: actions?.next)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6 * unit)
        .frame(width: Self.width * unit, height: Self.height * unit)
        .background(.white.opacity(0.1), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: max(unit, 0.3)))
        // A touch that just misses the panel must not close the screen.
        .padding(Self.margin * unit)
        .contentShape(Rectangle())
        .onTapGesture {}
        .gesture(DragGesture(minimumDistance: 10))
        .allowsHitTesting(actions != nil)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isSideways ? .bottomTrailing : .bottom)
        .padding(insets)
        .padding((28 - Self.margin) * unit)
        .frame(width: size.width, height: size.height)
    }

    private func skipButton(
        _ direction: SkipControlIcon.Direction, label: String, action: (() -> Void)?
    ) -> some View {
        Button { action?() } label: {
            SkipControlIcon(direction: direction)
                .frame(width: 21 * unit, height: 18 * unit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .disabled(isLive)
        .opacity(isLive ? 0.35 : 1)
        .accessibilityLabel(label)
    }
}

// MARK: - Lyrics

/// The line being sung, large, with the ones that follow below it.
struct ListeningLyrics: View {
    /// Point size of the line being sung.
    let size: CGFloat
    /// How many of the following lines there is room for.
    var upcoming = 1
    var alignment: HorizontalAlignment = .leading
    /// A picture for settings.
    var isStill = false

    var body: some View {
        Group {
            if isStill {
                ListeningLyricLines(lines: Self.sample, active: 0, size: size, upcoming: upcoming, alignment: alignment) {
                    Text($0.text)
                }
            } else {
                LiveListeningLyrics(size: size, upcoming: upcoming, alignment: alignment)
            }
        }
        // As high for every line, so nothing around it moves as the song goes on.
        .frame(height: size * (2.5 + 1.55 * CGFloat(upcoming)), alignment: .top)
        .frame(maxWidth: .infinity, alignment: alignment == .center ? .center : .leading)
        .mask(LinearGradient(
            stops: [.init(color: .black, location: 0.78), .init(color: .clear, location: 1)],
            startPoint: .top,
            endPoint: .bottom
        ))
    }

    private static let sample = ["Lights along the harbor", "Drift across the water", "Carry me home"]
        .enumerated().map { LyricLine(id: $0.offset, start: 0, text: $0.element) }
}

/// Alone in watching the playback clock, like the progress line.
private struct LiveListeningLyrics: View {
    let size: CGFloat
    let upcoming: Int
    let alignment: HorizontalAlignment

    @EnvironmentObject private var player: PlayerViewModel
    @EnvironmentObject private var progress: PlayerProgressModel
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        let lines = player.lyricLines
        if LyricsParser.isSynced(lines) {
            let showsWords = settings.wordByWordLyricsEnabled && LyricsParser.hasWordTimings(lines)
            let lead = showsWords ? LyricLineText.wordLeadTime : 0
            let active = LyricsParser.activeIndex(in: lines, at: progress.currentTime + lead)
            ListeningLyricLines(lines: lines, active: active, size: size, upcoming: upcoming, alignment: alignment) { line in
                LyricLineText(
                    line: line,
                    isSungByWord: showsWords && !line.words.isEmpty && line.id == active,
                    progress: progress
                )
            }
            .animation(.easeInOut(duration: 0.45), value: active)
            // Another song's first line is not this song's line moving up.
            .id(player.currentItem?.entryId)
            .transition(.opacity)
        }
    }
}

private struct ListeningLyricLines<Line: View>: View {
    let lines: [LyricLine]
    /// Nil before the first line is sung.
    let active: Int?
    let size: CGFloat
    let upcoming: Int
    let alignment: HorizontalAlignment
    @ViewBuilder let text: (LyricLine) -> Line

    var body: some View {
        let first = active ?? 0
        VStack(alignment: alignment, spacing: size * 0.38) {
            ForEach(lines[first..<min(first + upcoming + 1, lines.count)]) { line in
                let isActive = line.id == active
                text(line)
                    .font(.system(size: size, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .fixedSize(horizontal: false, vertical: true)
                    .opacity(isActive ? 1 : 0.5)
                    .scaleEffect(isActive ? 1 : 0.8, anchor: alignment == .center ? .top : .topLeading)
                    .transition(.asymmetric(insertion: .opacity, removal: .opacity.combined(with: .offset(y: -size))))
            }
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
    }
}

// MARK: - Cover wall

/// Covers in slanted rows, each drifting the other way from the one before.
struct CoverWall: View {
    /// Artwork tokens, at least one. Nil draws the placeholder.
    let covers: [String?]
    let symbol: String
    let size: CGSize
    let isMoving: Bool

    @State private var stopwatch = PlaybackStopwatch()

    private static let slant = Angle.degrees(-9)
    /// Tile widths a second.
    private static let speed = 0.045

    var body: some View {
        let tile = min(size.width, size.height) * 0.38
        let step = tile * 1.09
        let sine = abs(sin(Self.slant.radians)), cosine = cos(Self.slant.radians)
        let reach = CGSize(width: size.width * cosine + size.height * sine, height: size.width * sine + size.height * cosine)
        let rows = Int((reach.height / step).rounded(.up))
        // One more than fit, to come in on one side while another leaves on the other.
        let columns = Int((reach.width / step).rounded(.up)) + 1
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isMoving)) { timeline in
            let shift = stopwatch.elapsed(at: timeline.date) * Self.speed
            ZStack {
                ForEach(0..<rows * columns, id: \.self) { index in
                    let row = index / columns, column = index % columns
                    let place = Double(column) + (row.isMultiple(of: 2) ? shift : -shift) + Double(row) * 0.37
                    ArtworkView(
                        token: covers[(column + row * 3) % covers.count],
                        cornerRadius: tile * 0.07,
                        symbol: symbol,
                        size: ArtworkPixelSize.homeTile,
                        showsProgress: false
                    )
                    .frame(width: tile, height: tile)
                    .offset(
                        x: (Self.wrap(place, Double(columns)) + 0.5 - Double(columns) / 2) * step,
                        y: (Double(row) + 0.5 - Double(rows) / 2) * step
                    )
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .rotationEffect(Self.slant)
        .frame(width: size.width, height: size.height)
        .clipped()
        .onChange(of: isMoving, initial: true) { _, moving in stopwatch.run(moving) }
    }

    private static func wrap(_ value: Double, _ length: Double) -> Double {
        let rest = value.truncatingRemainder(dividingBy: length)
        return rest < 0 ? rest + length : rest
    }
}

// MARK: - Night sky

/// Stars that twinkle and drift, over a glow in the cover's color.
struct NightSky: View {
    let ink: Color
    let size: CGSize
    let isMoving: Bool

    @State private var stopwatch = PlaybackStopwatch()

    private struct Star {
        let x, y, radius, brightness, phase, pace: Double
        /// Near ones are larger and move faster.
        let nearness: Double
    }

    /// The same sky every time.
    private static let stars: [Star] = {
        var state: UInt64 = 0x5EED
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 33) / Double(UInt64(1) << 31)
        }
        return (0..<170).map { _ in
            let nearness = pow(random(), 4)
            return Star(
                x: random(), y: random(), radius: 0.45 + nearness * 1.6, brightness: 0.35 + random() * 0.65,
                phase: random() * 2 * .pi, pace: 0.5 + random() * 1.3, nearness: nearness
            )
        }
    }()

    var body: some View {
        let unit = min(size.width, size.height) / 390
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.01, green: 0.015, blue: 0.05), Color(red: 0.035, green: 0.06, blue: 0.17)],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [ink.opacity(0.34), ink.opacity(0.1), .clear],
                center: UnitPoint(x: 0.85, y: 1.1),
                startRadius: 0,
                endRadius: max(size.width, size.height) * 0.7
            )
            TimelineView(.animation(minimumInterval: 1.0 / 20.0, paused: !isMoving)) { timeline in
                let seconds = stopwatch.elapsed(at: timeline.date)
                Canvas { context, size in
                    for star in Self.stars { draw(star, at: seconds, unit: unit, in: &context, size: size) }
                }
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .onChange(of: isMoving, initial: true) { _, moving in stopwatch.run(moving) }
    }

    private func draw(_ star: Star, at seconds: Double, unit: CGFloat, in context: inout GraphicsContext, size: CGSize) {
        let x = (star.x + seconds * 0.0007 * (0.4 + star.nearness * 2)).truncatingRemainder(dividingBy: 1)
        let center = CGPoint(x: x * size.width, y: star.y * size.height)
        let twinkle = 0.72 + 0.28 * sin(seconds * star.pace + star.phase)
        let radius = star.radius * unit
        func circle(_ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        }
        if star.nearness > 0.45 {
            let glow = radius * 5
            context.fill(circle(glow), with: .radialGradient(
                Gradient(colors: [.white.opacity(0.3 * twinkle), .clear]), center: center, startRadius: 0, endRadius: glow
            ))
        }
        context.fill(circle(radius), with: .color(.white.opacity(star.brightness * twinkle)))
    }
}
