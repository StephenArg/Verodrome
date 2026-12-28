import SwiftUI
import VerodromeKit

/// The song a listening screen shows.
struct ListeningTrack: Equatable {
    var title: String
    var artist: String?
    var artworkToken: String?
    var symbol = "music.note"
    /// Radio has no length to show progress through.
    var isLive = false

    init(title: String, artist: String? = nil, artworkToken: String? = nil) {
        self.title = title
        self.artist = artist
        self.artworkToken = artworkToken
    }

    init(_ item: QueueItem) {
        self.init(title: item.title, artist: item.artistName, artworkToken: item.artworkId)
        if item.kind == .radio { symbol = "dot.radiowaves.left.and.right" }
        isLive = item.isLiveStream
    }
}

/// One listening screen at a given size. Every measure follows from that size, so the same
/// code draws the full screen and the small pictures in settings.
struct ListeningScreenView: View {
    let screen: ListeningScreen
    let track: ListeningTrack
    /// Artwork of the songs around this one, for the wall of covers.
    var covers: [String] = []
    var isPlaying = false
    /// The color from the cover that stands out most.
    var ink: Color
    var animation: VisualizerStyle = .bars
    var palette: VisualizerPalette
    let size: CGSize
    /// Room for the camera and the rounded corners.
    var insets = EdgeInsets()
    /// Leaves room for `ListeningControls`, which go on top.
    var showsControls = false
    /// A picture for settings: nothing moves and nothing follows the player.
    var isStill = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isSideways: Bool { size.width > size.height }
    /// The layouts are drawn for a phone 390 points across.
    private var unit: CGFloat { min(size.width, size.height) / 390 }
    private var isMoving: Bool { isPlaying && !reduceMotion && !isStill }
    /// What the controls and the gap above them take from the bottom.
    private var controlsHeight: CGFloat { showsControls ? (ListeningControls.height + 20) * unit : 0 }
    /// The same from the right-hand side, for what stands beside them.
    private var controlsWidth: CGFloat { showsControls ? (ListeningControls.width + 24) * unit : 0 }
    /// The height left inside the margins.
    private var innerHeight: CGFloat { size.height - insets.top - insets.bottom - 56 * unit }

    var body: some View {
        ZStack {
            background
            Group {
                switch screen {
                case .cover: cover
                case .clock: clock
                case .record: record
                case .sound: sound
                case .colors: colors
                case .wall: wall
                case .stars: stars
                case .turntable: turntable
                }
            }
            .padding(insets)
            .padding(28 * unit)
            if isStill, showsControls {
                ListeningControls(size: size, insets: insets, ink: ink, isPlaying: true)
            }
        }
        .frame(width: size.width, height: size.height)
        .foregroundStyle(.white)
        .clipped()
        .environment(\.colorScheme, .dark)
    }

    @ViewBuilder
    private var background: some View {
        switch screen {
        case .cover, .record:
            ListeningBackdrop(track: track, size: size, dim: 0.5)
        case .turntable:
            ListeningBackdrop(track: track, size: size, dim: 0.66)
        case .wall:
            CoverWall(
                covers: covers.isEmpty ? [track.artworkToken] : covers,
                symbol: track.symbol, size: size, isMoving: isMoving
            )
            .overlay(Color.black.opacity(0.62))
            .overlay(LinearGradient(
                colors: [.black.opacity(0.1), .black.opacity(0.45)],
                startPoint: isSideways ? .leading : .top,
                endPoint: isSideways ? .trailing : .bottom
            ))
            .background(.black)
        case .stars:
            NightSky(ink: ink, size: size, isMoving: isMoving)
        case .sound:
            ListeningBackdrop(track: track, size: size, dim: 0.62)
        case .clock:
            ZStack {
                Color.black
                RadialGradient(
                    colors: [ink.opacity(0.28), .clear],
                    center: isSideways ? .bottomLeading : .bottom,
                    startRadius: 0,
                    endRadius: max(size.width, size.height) * 0.75
                )
            }
        case .colors:
            DriftingColors(track: track, size: size, isMoving: isMoving)
        }
    }

    // MARK: - Cover

    @ViewBuilder
    private var cover: some View {
        if isSideways {
            HStack(spacing: 36 * unit) {
                artwork(radius: 14).shadow(color: .black.opacity(0.45), radius: 24 * unit, y: 10 * unit)
                VStack(alignment: .leading, spacing: 0) {
                    time(24)
                    Spacer(minLength: 0)
                    song(titleSize: 34, artistSize: 21, alignment: .leading)
                    progress.padding(.top, 22 * unit)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 6 * unit)
                .padding(.bottom, controlsHeight)
            }
        } else {
            VStack(spacing: 0) {
                time(24)
                Spacer(minLength: 0)
                artwork(radius: 16).shadow(color: .black.opacity(0.45), radius: 28 * unit, y: 14 * unit)
                song(titleSize: 28, artistSize: 19, alignment: .center).padding(.top, 34 * unit)
                progress.padding(.top, 26 * unit)
                Spacer(minLength: 0)
            }
            .padding(.bottom, controlsHeight)
        }
    }

    // MARK: - Clock

    @ViewBuilder
    private var clock: some View {
        if isSideways {
            VStack(spacing: 0) {
                date(20)
                Spacer(minLength: 0)
                ListeningClock { hour, minute in
                    Text(hour) + Text(":").foregroundColor(.white.opacity(0.5)) + Text(minute).foregroundColor(ink)
                }
                .font(digits(216))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                Spacer(minLength: 0)
                songRow
                    .frame(maxWidth: .infinity, alignment: showsControls ? .leading : .center)
                    .padding(.trailing, controlsWidth)
            }
        } else {
            VStack(spacing: 0) {
                date(20).padding(.top, 20 * unit)
                Spacer(minLength: 0)
                ListeningClock { hour, minute in
                    VStack(spacing: -46 * unit) {
                        Text(hour)
                        Text(minute).foregroundColor(ink)
                    }
                }
                .font(digits(224))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                Spacer(minLength: 0)
                songRow.padding(.bottom, controlsHeight)
            }
        }
    }

    // MARK: - Record

    @ViewBuilder
    private var record: some View {
        if isSideways {
            // The record halfway out of its sleeve.
            let sleeve = size.height * 0.68
            HStack(spacing: 34 * unit) {
                ZStack(alignment: .leading) {
                    TurningRecord(track: track, diameter: sleeve * 0.96, isTurning: isMoving)
                        .offset(x: sleeve * 0.52)
                    artwork(radius: 6)
                        .frame(width: sleeve, height: sleeve)
                        .shadow(color: .black.opacity(0.55), radius: 14 * unit, x: 5 * unit)
                }
                .frame(width: sleeve * 1.48, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) {
                    time(24)
                    Spacer(minLength: 0)
                    song(titleSize: 30, artistSize: 19, alignment: .leading)
                    progress.padding(.top, 20 * unit)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, max(0, controlsHeight - (innerHeight - sleeve) / 2))
                .frame(height: sleeve)
            }
        } else {
            let diameter = size.width * 0.84
            VStack(spacing: 0) {
                time(24)
                Spacer(minLength: 0)
                TurningRecord(track: track, diameter: diameter, isTurning: isMoving)
                    .overlay { Tonearm(diameter: diameter, isDown: isPlaying || isStill) }
                song(titleSize: 28, artistSize: 19, alignment: .center).padding(.top, 40 * unit)
                progress.padding(.top, 26 * unit)
                Spacer(minLength: 0)
            }
            .padding(.bottom, controlsHeight)
        }
    }

    // MARK: - Sound

    @ViewBuilder
    private var sound: some View {
        if isSideways {
            VStack(spacing: 0) {
                if showsControls {
                    time(24).frame(maxWidth: .infinity, alignment: .trailing)
                }
                soundStage
                HStack(alignment: .lastTextBaseline, spacing: 24 * unit) {
                    song(titleSize: 24, artistSize: 17, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.trailing, controlsWidth)
                    if !showsControls { time(40, weight: .light) }
                }
            }
        } else {
            VStack(spacing: 0) {
                time(24)
                soundStage
                song(titleSize: 28, artistSize: 19, alignment: .center)
                    .padding(.bottom, showsControls ? controlsHeight : 24 * unit)
            }
        }
    }

    /// The animation from edge to edge. An overlay, so its width doesn't push the song and
    /// the time out of the margins.
    private var soundStage: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { soundAnimation.frame(width: size.width) }
    }

    @ViewBuilder
    private var soundAnimation: some View {
        if isStill {
            Canvas { context, size in
                VisualizerRenderer.draw(animation, .sample, palette: palette, in: &context, size: size)
            }
        } else {
            LiveSoundAnimation(style: animation, palette: palette, isPlaying: isPlaying)
        }
    }

    // MARK: - Colors

    @ViewBuilder
    private var colors: some View {
        if isSideways, showsControls {
            VStack(spacing: 0) {
                time(92, weight: .light).frame(maxWidth: .infinity, alignment: .trailing)
                Spacer(minLength: 0)
                song(titleSize: 44, artistSize: 23, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, controlsWidth)
            }
        } else if isSideways {
            HStack(alignment: .lastTextBaseline, spacing: 30 * unit) {
                song(titleSize: 44, artistSize: 23, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                time(92, weight: .light)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                time(84, weight: .light)
                Spacer(minLength: 0)
                song(titleSize: 46, artistSize: 24, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 14 * unit)
            .padding(.bottom, controlsHeight)
        }
    }

    // MARK: - Cover wall

    @ViewBuilder
    private var wall: some View {
        if isSideways {
            HStack(spacing: 40 * unit) {
                glowingArtwork(side: 226)
                VStack(alignment: .leading, spacing: 18 * unit) {
                    song(titleSize: 34, artistSize: 20, alignment: .leading)
                    lyrics(22)
                }
                .padding(.top, showsControls ? 34 * unit : 0)
                .padding(.bottom, controlsHeight)
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topTrailing) { time(24) }
        } else {
            VStack(spacing: 0) {
                time(24)
                Spacer(minLength: 0)
                // Smaller on a short screen, where the words need the room.
                glowingArtwork(side: min(236, (innerHeight - controlsHeight) / unit - 336))
                song(titleSize: 28, artistSize: 19, alignment: .center).padding(.top, 34 * unit)
                Spacer(minLength: 0)
                lyrics(24, upcoming: 2, alignment: .center)
                Spacer(minLength: 0)
            }
            .padding(.bottom, controlsHeight)
        }
    }

    private func glowingArtwork(side: CGFloat) -> some View {
        artwork(radius: 14)
            .frame(width: side * unit, height: side * unit)
            .shadow(color: ink.opacity(0.5), radius: 38 * unit)
    }

    // MARK: - Night sky

    private var stars: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12 * unit) {
                artwork(radius: 8).frame(width: 46 * unit, height: 46 * unit)
                if let artist = track.artist, !artist.isEmpty {
                    Text(artist)
                        .font(.system(size: 18 * unit, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8))
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                time(24)
            }
            Spacer(minLength: 0)
            Text(track.title)
                .font(.system(size: (isSideways ? 66 : 56) * unit, weight: .thin))
                .lineLimit(isSideways ? 2 : 3)
                .minimumScaleFactor(0.55)
            Spacer(minLength: 0)
            if isSideways {
                lyrics(23).padding(.trailing, controlsWidth)
            } else {
                lyrics(25, upcoming: 2).padding(.bottom, controlsHeight)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Turntable

    @ViewBuilder
    private var turntable: some View {
        if isSideways {
            HStack(spacing: 48 * unit) {
                playingRecord(diameter: innerHeight)
                VStack(alignment: .leading, spacing: 18 * unit) {
                    song(titleSize: 32, artistSize: 19, alignment: .leading)
                    lyrics(21)
                }
                .padding(.top, showsControls ? 34 * unit : 0)
                .padding(.bottom, controlsHeight)
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topTrailing) { time(24) }
        } else {
            // Partly off the screen, with whatever height the words leave it.
            let diameter = min(size.width, innerHeight - controlsHeight - 284 * unit)
            VStack(alignment: .leading, spacing: 0) {
                Color.clear
                    .frame(height: diameter)
                    .overlay(alignment: .leading) {
                        playingRecord(diameter: diameter).offset(x: -28 * unit - diameter * 0.28)
                    }
                    .overlay(alignment: .topTrailing) { time(24) }
                Spacer(minLength: 0)
                song(titleSize: 32, artistSize: 20, alignment: .leading)
                lyrics(24, upcoming: 2).padding(.top, 20 * unit)
            }
            .padding(.bottom, controlsHeight)
        }
    }

    private func playingRecord(diameter: CGFloat) -> some View {
        TurningRecord(track: track, diameter: diameter, isTurning: isMoving)
            .overlay { Tonearm(diameter: diameter, isDown: isPlaying || isStill) }
    }

    // MARK: - Pieces

    private func lyrics(_ points: CGFloat, upcoming: Int = 1, alignment: HorizontalAlignment = .leading) -> some View {
        ListeningLyrics(size: points * unit, upcoming: upcoming, alignment: alignment, isStill: isStill)
    }

    private func artwork(radius: CGFloat) -> some View {
        ArtworkView(
            token: track.artworkToken,
            cornerRadius: radius * unit,
            symbol: track.symbol,
            size: isStill ? ArtworkPixelSize.thumbnail : ArtworkPixelSize.large,
            showsProgress: false
        )
    }

    private func song(titleSize: CGFloat, artistSize: CGFloat, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 6 * unit) {
            Text(track.title)
                .font(.system(size: titleSize * unit, weight: .bold))
                .lineLimit(2)
                .minimumScaleFactor(0.7)
            if let artist = track.artist, !artist.isEmpty {
                Text(artist)
                    .font(.system(size: artistSize * unit, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
    }

    /// Small cover and one line each, for the screen that belongs to the time.
    private var songRow: some View {
        HStack(spacing: 14 * unit) {
            artwork(radius: 8).frame(width: 54 * unit, height: 54 * unit)
            VStack(alignment: .leading, spacing: 3 * unit) {
                Text(track.title).font(.system(size: 19 * unit, weight: .semibold))
                if let artist = track.artist, !artist.isEmpty {
                    Text(artist).font(.system(size: 16 * unit)).foregroundStyle(.white.opacity(0.65))
                }
            }
            .lineLimit(1)
        }
    }

    private func time(_ points: CGFloat, weight: Font.Weight = .semibold) -> some View {
        ListeningClock { hour, minute in Text("\(hour):\(minute)") }
            .font(.system(size: points * unit, weight: weight, design: .rounded).monospacedDigit())
            .foregroundStyle(.white.opacity(0.9))
            .lineLimit(1)
            .fixedSize()
    }

    private func date(_ points: CGFloat) -> some View {
        TimelineView(.everyMinute) { timeline in
            Text(timeline.date, format: .dateTime.weekday(.wide).month(.wide).day())
        }
        .font(.system(size: points * unit, weight: .semibold))
        .foregroundStyle(.white.opacity(0.7))
        .lineLimit(1)
    }

    private func digits(_ points: CGFloat) -> Font {
        .system(size: points * unit, weight: .bold, design: .rounded).monospacedDigit()
    }

    @ViewBuilder
    private var progress: some View {
        if !track.isLive {
            Group {
                if isStill { ProgressLine(share: 0.4) } else { LiveProgressLine() }
            }
            .frame(height: 5 * unit)
        }
    }
}

// MARK: - Time

/// Hour and minute in the digits and the 12- or 24-hour style the phone is set to, without
/// the AM or PM a large clock has no room for.
private struct ListeningClock<Content: View>: View {
    @ViewBuilder let content: (_ hour: String, _ minute: String) -> Content

    var body: some View {
        TimelineView(.everyMinute) { timeline in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: timeline.date)
            content(Self.hour(parts.hour ?? 0), Self.twoDigits(parts.minute ?? 0))
        }
    }

    private static func hour(_ hour: Int) -> String {
        let pattern = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .autoupdatingCurrent) ?? ""
        guard pattern.contains("a") else { return twoDigits(hour) }
        return ((hour + 11) % 12 + 1).formatted()
    }

    private static func twoDigits(_ value: Int) -> String {
        value.formatted(.number.precision(.integerLength(2)))
    }
}

/// Seconds of music, for movements that stop with it and carry on where they were.
struct PlaybackStopwatch {
    private var counted: TimeInterval = 0
    private var startedAt: Date?

    mutating func run(_ isRunning: Bool, at date: Date = Date()) {
        counted = elapsed(at: date)
        startedAt = isRunning ? date : nil
    }

    func elapsed(at date: Date) -> TimeInterval {
        counted + (startedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }
}

// MARK: - Progress

private struct ProgressLine: View {
    let share: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22))
                Capsule().fill(.white.opacity(0.85))
                    .frame(width: max(geometry.size.height, geometry.size.width * min(max(share, 0), 1)))
            }
        }
    }
}

/// Alone in watching the playback clock, so its four updates a second redraw only the line.
private struct LiveProgressLine: View {
    @EnvironmentObject private var progress: PlayerProgressModel

    var body: some View {
        ProgressLine(share: progress.duration > 0 ? progress.currentTime / progress.duration : 0)
            .animation(.linear(duration: 0.25), value: progress.currentTime)
    }
}

// MARK: - Backgrounds

/// The cover out of focus, edge to edge. Blurred small and scaled up: nobody can tell, and
/// it costs next to nothing.
private struct ListeningBackdrop: View {
    let track: ListeningTrack
    let size: CGSize
    let dim: Double

    var body: some View {
        Color.black
            .overlay {
                BlurredCover(track: track)
                    .scaleEffect(max(size.width, size.height) / BlurredCover.side * 1.15)
            }
            .overlay(Color.black.opacity(dim))
            .clipped()
    }
}

private struct BlurredCover: View {
    static let side: CGFloat = 100
    let track: ListeningTrack

    var body: some View {
        ArtworkView(
            token: track.artworkToken,
            cornerRadius: 0,
            symbol: track.symbol,
            size: ArtworkPixelSize.homeTile,
            showsProgress: false
        )
        .frame(width: Self.side, height: Self.side)
        .saturation(1.35)
        .blur(radius: 11, opaque: true)
        .drawingGroup()
    }
}

/// Soft copies of the cover circling at different speeds, so its colors run into one another.
private struct DriftingColors: View {
    let track: ListeningTrack
    let size: CGSize
    let isMoving: Bool

    @State private var stopwatch = PlaybackStopwatch()

    /// Radians a second, where on its round it starts, and its size.
    private static let layers: [(speed: Double, phase: Double, scale: CGFloat)] = [
        (0.055, 0.4, 1.5), (-0.08, 2.5, 1.2), (0.11, 4.4, 1.0),
    ]

    var body: some View {
        let reach = max(size.width, size.height)
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isMoving)) { timeline in
            let seconds = stopwatch.elapsed(at: timeline.date)
            ZStack {
                Color.black
                ForEach(Self.layers.indices, id: \.self) { index in
                    let layer = Self.layers[index]
                    let angle = seconds * layer.speed + layer.phase
                    blob
                        .scaleEffect(reach / BlurredCover.side * layer.scale)
                        .rotationEffect(.radians(angle * 1.7))
                        .offset(x: cos(angle) * size.width * 0.34, y: sin(angle * 1.3) * size.height * 0.34)
                }
                // Keeps the white text readable over a pale cover.
                LinearGradient(
                    colors: [.black.opacity(0.35), .black.opacity(0.2), .black.opacity(0.55)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
            .frame(width: size.width, height: size.height)
            .clipped()
        }
        .onChange(of: isMoving, initial: true) { _, moving in stopwatch.run(moving) }
    }

    private var blob: some View {
        BlurredCover(track: track)
            .mask(RadialGradient(
                colors: [.black, .black.opacity(0.75), .clear],
                center: .center,
                startRadius: 0,
                endRadius: BlurredCover.side / 2
            ))
            .drawingGroup()
    }
}

// MARK: - Record

private struct TurningRecord: View {
    let track: ListeningTrack
    let diameter: CGFloat
    let isTurning: Bool

    @State private var stopwatch = PlaybackStopwatch()
    /// Slower than the real 200, which is a blur at this size.
    private static let degreesPerSecond = 30.0

    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(
                colors: [Color(white: 0.16), Color(white: 0.05)],
                center: .center, startRadius: diameter * 0.18, endRadius: diameter * 0.5
            ))
            ForEach(0..<9, id: \.self) { groove in
                Circle()
                    .stroke(.white.opacity(groove.isMultiple(of: 3) ? 0.1 : 0.05), lineWidth: max(diameter / 420, 0.3))
                    .frame(width: diameter * (0.5 + 0.053 * CGFloat(groove)))
            }
            // Light on the grooves. It stays put while the record turns below it.
            Circle().fill(AngularGradient(
                colors: [.clear, .white.opacity(0.17), .clear, .clear, .white.opacity(0.17), .clear, .clear],
                center: .center, angle: .degrees(20)
            ))
            TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !isTurning)) { timeline in
                label.rotationEffect(.degrees(
                    (stopwatch.elapsed(at: timeline.date) * Self.degreesPerSecond).truncatingRemainder(dividingBy: 360)
                ))
            }
            Circle().fill(.black).frame(width: diameter * 0.025)
        }
        .frame(width: diameter, height: diameter)
        .shadow(color: .black.opacity(0.5), radius: diameter * 0.06, y: diameter * 0.03)
        .onChange(of: isTurning, initial: true) { _, turning in stopwatch.run(turning) }
    }

    private var label: some View {
        ArtworkView(
            token: track.artworkToken,
            cornerRadius: 0,
            symbol: track.symbol,
            size: ArtworkPixelSize.grid,
            showsProgress: false
        )
        .frame(width: diameter * 0.42, height: diameter * 0.42)
        .clipShape(Circle())
        .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: diameter * 0.008))
        .drawingGroup()
    }
}

/// Rests beside the record while playback is paused and swings onto it when music plays.
private struct Tonearm: View {
    let diameter: CGFloat
    let isDown: Bool

    var body: some View {
        let length = diameter * 0.6
        let metal = LinearGradient(colors: [Color(white: 0.92), Color(white: 0.6)], startPoint: .leading, endPoint: .trailing)
        ZStack(alignment: .top) {
            Capsule().fill(metal).frame(width: diameter * 0.016, height: length)
            RoundedRectangle(cornerRadius: diameter * 0.01)
                .fill(metal)
                .frame(width: diameter * 0.045, height: diameter * 0.09)
                .offset(y: length - diameter * 0.05)
        }
        .frame(width: diameter * 0.1, height: length, alignment: .top)
        .rotationEffect(.degrees(isDown ? 23 : -7), anchor: .top)
        .shadow(color: .black.opacity(0.4), radius: diameter * 0.015, x: diameter * 0.01, y: diameter * 0.01)
        .overlay(alignment: .top) {
            Circle().fill(metal)
                .frame(width: diameter * 0.1, height: diameter * 0.1)
                .overlay(Circle().fill(Color(white: 0.3)).padding(diameter * 0.03))
                .offset(y: -diameter * 0.05)
        }
        .position(x: diameter * 0.96, y: diameter * 0.04 + length / 2)
        .animation(.easeInOut(duration: 0.8), value: isDown)
    }
}

// MARK: - Sound

private struct LiveSoundAnimation: View {
    let style: VisualizerStyle
    let palette: VisualizerPalette
    let isPlaying: Bool

    /// Stops redrawing once the bars have fallen to rest after a pause.
    @State private var isSettled = false

    var body: some View {
        VisualizerCanvas(style: style, palette: palette, coverColor: .white, isPaused: isSettled)
            .task(id: isPlaying) {
                if !isPlaying {
                    try? await Task.sleep(for: .seconds(1.2))
                    guard !Task.isCancelled else { return }
                }
                isSettled = !isPlaying
            }
    }
}
