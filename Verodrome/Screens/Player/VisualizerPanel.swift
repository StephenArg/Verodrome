import SwiftUI
import VerodromeKit

/// A sound animation filling the cover's square: the cover itself, blurred and dimmed,
/// with the animation drawn over it.
struct VisualizerPanel: View {
    let style: VisualizerStyle
    /// Cover behind the animation.
    var artworkToken: String?
    var symbol: String = "music.note"
    /// False while playback is paused or the panel is covered: the drawing settles and
    /// then stops redrawing.
    var isRunning: Bool = true
    var palette: VisualizerPalette = .artwork
    var cornerRadius: CGFloat = VerodromeTheme.cornerRadius

    /// Mixed into each track's pick so the same song isn't given the same animation on
    /// every launch.
    static let sessionSalt = UInt64.random(in: UInt64.min...UInt64.max)

    /// Long enough for the bars to fall to rest after the audio stops.
    private static let settleSeconds: Double = 1.2

    /// A color that takes longer than this to arrive fades in; sooner, and it was there
    /// all along as far as anyone can see.
    private static let noticeableDelay: Duration = .milliseconds(150)

    @ObservedObject private var resolver = ArtworkTintResolver.shared
    @State private var isSettled = false
    @State private var coverInk: (token: String?, color: ArtworkHighlight)?
    /// Bumped to read the cover again once the session that can load it is up.
    @State private var coverAttempt = 0

    var body: some View {
        ZStack {
            backdrop
            VisualizerCanvas(style: style, palette: palette, coverColor: coverColor, isPaused: isSettled)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: CoverRequest(
            token: palette.kind == .artwork ? artworkToken : nil,
            revision: resolver.revision,
            attempt: coverAttempt
        )) {
            await loadCoverColor()
        }
        .onReceive(NotificationCenter.default.publisher(for: .backendAuthenticated)) { _ in
            if resolver.cachedHighlight(for: artworkToken) == nil { coverAttempt += 1 }
        }
        .task(id: isRunning) {
            guard !isRunning else {
                isSettled = false
                return
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.settleSeconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            isSettled = true
        }
        .accessibilityElement()
        .accessibilityLabel("Sound animation")
        .accessibilityValue(style.label)
    }

    private struct CoverRequest: Equatable {
        let token: String?
        let revision: Int
        let attempt: Int
    }

    /// The cover's color. White until it is known, except between tracks, where the last
    /// cover's color stands in rather than flashing white.
    private var coverColor: ArtworkHighlight {
        if let coverInk, coverInk.token == artworkToken { return coverInk.color }
        return resolver.cachedHighlight(for: artworkToken) ?? coverInk?.color ?? .white
    }

    private func loadCoverColor() async {
        guard palette.kind == .artwork else { return }
        let token = artworkToken
        let clock = ContinuousClock()
        let asked = clock.now
        var color = ArtworkHighlight.white
        if let token, !token.isEmpty, let found = await resolver.highlight(for: token) { color = found }
        // The track can change while the cover is still being read.
        guard !Task.isCancelled else { return }
        let isLate = asked.duration(to: clock.now) > Self.noticeableDelay
        withAnimation(isLate ? .easeOut(duration: 0.4) : nil) { coverInk = (token, color) }
    }

    /// Flattened to one image so the blur is worked out once per cover, not on every
    /// refresh of the animation above it.
    private var backdrop: some View {
        ArtworkView(
            token: artworkToken,
            kind: .album,
            cornerRadius: 0,
            symbol: symbol,
            size: ArtworkPixelSize.large,
            // A spinner is a UIKit view, which a flattened group cannot draw.
            showsProgress: false
        )
        .scaleEffect(1.3)
        .saturation(1.3)
        .blur(radius: 34, opaque: true)
        .overlay(Color.black.opacity(0.52))
        .drawingGroup()
    }
}

/// The moving part of the panel. `Animatable`, so a change of cover color is drawn as a
/// fade even while playback is paused and nothing else is redrawing.
private struct VisualizerCanvas: View, Animatable {
    let style: VisualizerStyle
    let palette: VisualizerPalette
    var coverColor: ArtworkHighlight
    let isPaused: Bool

    var animatableData: AnimatablePair<Double, AnimatablePair<Double, Double>> {
        get { AnimatablePair(coverColor.red, AnimatablePair(coverColor.green, coverColor.blue)) }
        set {
            coverColor = ArtworkHighlight(red: newValue.first, green: newValue.second.first, blue: newValue.second.second)
        }
    }

    var body: some View {
        let ink = palette.matching(coverColor)
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: isPaused)) { timeline in
            // Reading the date ties this closure to the refresh; the values come from the
            // audio clock.
            let _ = timeline.date
            let snapshot = VisualizerDisplay.shared.snapshot()
            Canvas { context, size in
                VisualizerRenderer.draw(style, snapshot, palette: ink, in: &context, size: size)
            }
        }
    }
}

/// A still of a style, small, for the settings list.
struct VisualizerStylePreview: View {
    let style: VisualizerStyle
    var palette: VisualizerPalette
    var side: CGFloat = 44

    var body: some View {
        Canvas { context, size in
            VisualizerRenderer.draw(style, .sample, palette: palette, in: &context, size: size)
        }
        .frame(width: side, height: side)
        .background(Color(white: 0.13))
        .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
        .accessibilityHidden(true)
    }
}

// MARK: - Colors

/// What an animation is drawn in: the cover's own color, one color, or a run of colors
/// blending into one another across the drawing and slowly moving on.
struct VisualizerPalette: Equatable {
    enum Kind: Equatable {
        /// Each cover's own. Whatever draws it has the cover and fills the color in, see
        /// `matching`.
        case artwork
        case single(Color)
        case blend
    }

    var kind: Kind

    static let artwork = VisualizerPalette(kind: .artwork)

    /// Share of the color wheel between one end of the drawing and the other. Under
    /// half, so neighbours are always related colors rather than a full rainbow.
    private static let blendSpan = 0.42
    /// Trips around the color wheel per second: the colors come back round in 40.
    private static let blendDrift = 0.025
    /// A color darker than this would vanish against the dimmed cover.
    private static let minimumBrightness: CGFloat = 0.7
    private static let gradientStops = 9

    init(kind: Kind) {
        self.kind = kind
    }

    /// From the user's choices. `accent` stands in for a color they haven't picked yet.
    init(settings: VisualizerSettings, accent: Color) {
        switch settings.colorMode {
        case .artwork:
            kind = .artwork
        case .single:
            kind = .single(Self.visible(settings.colorHex.flatMap { Color(hex: $0) } ?? accent))
        case .blend:
            kind = .blend
        }
    }

    /// This palette with `cover` filled in where it asks for the cover's color.
    func matching(_ cover: ArtworkHighlight) -> VisualizerPalette {
        guard kind == .artwork else { return self }
        return VisualizerPalette(kind: .single(Color(red: cover.red, green: cover.green, blue: cover.blue)))
    }

    /// `color`, lifted until it shows on the panel's dark backdrop.
    static func visible(_ color: Color) -> Color {
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        guard UIColor(color).getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha),
              brightness < minimumBrightness
        else { return color }
        return Color(hue: Double(hue), saturation: Double(saturation), brightness: Double(minimumBrightness))
    }

    /// The color at `position` (0 at one end of the drawing, 1 at the other) at `time`.
    func color(at position: Double, time: TimeInterval) -> Color {
        switch kind {
        case .artwork:
            return .white
        case .single(let color):
            return color
        case .blend:
            let turn = time * Self.blendDrift + position * Self.blendSpan
            return Color(hue: turn - turn.rounded(.down), saturation: 0.7, brightness: 1)
        }
    }

    /// The whole run of colors as a gradient at `opacity`.
    ///
    /// `mirrored` runs out and back, so a gradient wrapped around a circle meets itself
    /// in the same color. `strength` scales the opacity along the way.
    func gradient(
        time: TimeInterval,
        opacity: Double,
        mirrored: Bool = false,
        strength: (Double) -> Double = { _ in 1 }
    ) -> Gradient {
        let last = Double(Self.gradientStops - 1)
        return Gradient(stops: (0..<Self.gradientStops).map { index in
            let location = Double(index) / last
            let position = mirrored ? 1 - abs(location * 2 - 1) : location
            return Gradient.Stop(
                color: color(at: position, time: time).opacity(opacity * strength(location)),
                location: location
            )
        })
    }
}

// MARK: - Drawing

/// Draws each style from a snapshot. Pure functions of their inputs, so the same code
/// draws the live panel and the stills in settings.
enum VisualizerRenderer {
    typealias Snapshot = VisualizerDisplay.Snapshot

    static func draw(
        _ style: VisualizerStyle,
        _ snapshot: Snapshot,
        palette: VisualizerPalette,
        in context: inout GraphicsContext,
        size: CGSize
    ) {
        guard size.width > 1, size.height > 1 else { return }
        let ink = Ink(palette: palette, time: snapshot.now)
        switch style {
        case .bars: drawBars(snapshot, ink, &context, size)
        case .ring: drawRing(snapshot, ink, &context, size)
        case .wave: drawWave(snapshot, ink, &context, size)
        case .pulse: drawPulse(snapshot, ink, &context, size)
        case .seismograph: drawSeismograph(snapshot, ink, &context, size)
        }
    }

    /// The palette at this refresh's moment, in the forms the drawing needs.
    private struct Ink {
        let palette: VisualizerPalette
        let time: TimeInterval

        /// One mark's color, by where it sits in the drawing.
        func color(_ position: Double, _ opacity: Double) -> GraphicsContext.Shading {
            .color(palette.color(at: position, time: time).opacity(opacity))
        }

        /// The colors laid left to right across `width`.
        func across(_ width: CGFloat, opacity: Double, strength: (Double) -> Double = { _ in 1 }) -> GraphicsContext.Shading {
            .linearGradient(
                palette.gradient(time: time, opacity: opacity, strength: strength),
                startPoint: .zero,
                endPoint: CGPoint(x: width, y: 0)
            )
        }

        /// The colors wrapped around `center`, starting and ending at the top.
        func around(_ center: CGPoint, opacity: Double) -> GraphicsContext.Shading {
            .conicGradient(
                palette.gradient(time: time, opacity: opacity, mirrored: true),
                center: center,
                angle: .degrees(-90)
            )
        }
    }

    /// Line widths are designed for a panel about this wide and scale with it.
    private static let designSide: CGFloat = 340

    private static func unit(_ size: CGSize) -> CGFloat {
        max(min(size.width, size.height) / designSide, 0.3)
    }

    /// Small enough that fine detail would turn to mush: draw fewer, bolder marks.
    private static func isCompact(_ size: CGSize) -> Bool {
        min(size.width, size.height) < 120
    }

    /// Opens up the top of the range, so a loud band stands clear of a middling one.
    private static func shaped(_ value: Float) -> CGFloat {
        CGFloat(powf(max(0, min(1, value)), 1.35))
    }

    /// Squeezes `values` into `count` slots, keeping the loudest of each stretch.
    private static func resample(_ values: [Float], to count: Int) -> [Float] {
        guard !values.isEmpty, count > 0 else { return [] }
        return (0..<count).map { slot in
            let from = slot * values.count / count
            let to = max(from + 1, (slot + 1) * values.count / count)
            return values[from..<min(to, values.count)].max() ?? 0
        }
    }

    /// Like `resample` for values that swing both ways: keeps each stretch's average.
    private static func resampleSigned(_ values: [Float], to count: Int) -> [Float] {
        guard !values.isEmpty, count > 0 else { return [] }
        return (0..<count).map { slot in
            let from = slot * values.count / count
            let to = min(max(from + 1, (slot + 1) * values.count / count), values.count)
            return values[from..<to].reduce(0, +) / Float(to - from)
        }
    }

    /// A curve through `points` that rounds the corners instead of joining them with
    /// straight segments.
    private static func smoothPath(through points: [CGPoint], closed: Bool) -> Path {
        var path = Path()
        guard points.count > 2 else { return path }
        func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }
        if closed {
            path.move(to: midpoint(points[points.count - 1], points[0]))
            for index in points.indices {
                let next = points[(index + 1) % points.count]
                path.addQuadCurve(to: midpoint(points[index], next), control: points[index])
            }
            path.closeSubpath()
        } else {
            path.move(to: points[0])
            for index in 1..<(points.count - 1) {
                path.addQuadCurve(to: midpoint(points[index], points[index + 1]), control: points[index])
            }
            path.addLine(to: points[points.count - 1])
        }
        return path
    }

    /// A bright line with a soft halo, without paying for a blur on every refresh.
    /// `shading` gives the line's colors at the opacity it is asked for.
    private static func strokeGlowing(
        _ path: Path,
        in context: inout GraphicsContext,
        width: CGFloat,
        shading: (Double) -> GraphicsContext.Shading
    ) {
        for (scale, opacity) in [(4.0, 0.07), (2.2, 0.1), (1.0, 0.95)] {
            context.stroke(
                path,
                with: shading(opacity),
                style: StrokeStyle(lineWidth: width * scale, lineCap: .round, lineJoin: .round)
            )
        }
    }

    // MARK: Bars

    private static func drawBars(_ snapshot: Snapshot, _ ink: Ink, _ context: inout GraphicsContext, _ size: CGSize) {
        let count = isCompact(size) ? 7 : 24
        let inset = size.width * 0.1
        let slot = (size.width - inset * 2) / CGFloat(count)
        let barWidth = slot * 0.56
        let tallest = size.height * 0.64
        let midY = size.height / 2
        for (index, value) in resample(snapshot.bands, to: count).enumerated() {
            let amount = shaped(value)
            // A dot at rest, growing both ways from the middle.
            let height = barWidth + (tallest - barWidth) * amount
            let rect = CGRect(
                x: inset + slot * (CGFloat(index) + 0.5) - barWidth / 2,
                y: midY - height / 2,
                width: barWidth,
                height: height
            )
            context.fill(
                Path(roundedRect: rect, cornerRadius: barWidth / 2, style: .continuous),
                with: ink.color(Double(index) / Double(count - 1), 0.5 + 0.45 * amount)
            )
        }
    }

    // MARK: Ring

    private static func drawRing(_ snapshot: Snapshot, _ ink: Ink, _ context: inout GraphicsContext, _ size: CGSize) {
        let side = min(size.width, size.height)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let perSide = isCompact(size) ? 10 : 36
        let total = perSide * 2
        let radius = side * 0.2 * (1 + 0.1 * CGFloat(snapshot.bass))
        let longest = side * 0.23
        let lineWidth = 2 * .pi * radius / CGFloat(total) * 0.5
        let values = resample(snapshot.bands, to: perSide)

        let disc = Path(ellipseIn: CGRect(
            x: center.x - radius * 0.8,
            y: center.y - radius * 0.8,
            width: radius * 1.6,
            height: radius * 1.6
        ))
        context.fill(disc, with: ink.around(center, opacity: 0.06 + 0.16 * Double(snapshot.level)))

        // Bass at the top, treble at the bottom, the same down both sides: in sound
        // and in color.
        for step in 0..<total {
            let band = step < perSide ? step : total - 1 - step
            let amount = shaped(values[band])
            let angle = -CGFloat.pi / 2 + (CGFloat(step) + 0.5) / CGFloat(total) * 2 * .pi
            let direction = CGPoint(x: cos(angle), y: sin(angle))
            let length = longest * amount
            var spoke = Path()
            spoke.move(to: CGPoint(x: center.x + direction.x * radius, y: center.y + direction.y * radius))
            spoke.addLine(to: CGPoint(
                x: center.x + direction.x * (radius + length),
                y: center.y + direction.y * (radius + length)
            ))
            context.stroke(
                spoke,
                with: ink.color(Double(band) / Double(perSide - 1), 0.5 + 0.45 * amount),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
            )
        }
    }

    // MARK: Wave

    private static func drawWave(_ snapshot: Snapshot, _ ink: Ink, _ context: inout GraphicsContext, _ size: CGSize) {
        let samples = isCompact(size) ? resampleSigned(snapshot.waveform, to: 24) : snapshot.waveform
        guard samples.count > 2 else { return }
        let midY = size.height / 2
        // The wave's shape always fills its height; how loud the music is sets the height.
        let reach = size.height * 0.34 * (0.45 + 0.55 * CGFloat(snapshot.level))
        func line(scale: CGFloat) -> Path {
            let points = samples.enumerated().map { index, sample -> CGPoint in
                let position = CGFloat(index) / CGFloat(samples.count - 1)
                // Pinned to the middle at both edges, fullest in the centre.
                let taper = pow(sin(position * .pi), 0.6)
                return CGPoint(x: position * size.width, y: midY - CGFloat(sample) * reach * taper * scale)
            }
            return smoothPath(through: points, closed: false)
        }
        let width = 2.6 * unit(size)
        context.stroke(
            line(scale: -0.5),
            with: ink.across(size.width, opacity: 0.28),
            style: StrokeStyle(lineWidth: width * 0.6, lineCap: .round, lineJoin: .round)
        )
        strokeGlowing(line(scale: 1), in: &context, width: width) { ink.across(size.width, opacity: $0) }
    }

    // MARK: Pulse

    private static func drawPulse(_ snapshot: Snapshot, _ ink: Ink, _ context: inout GraphicsContext, _ size: CGSize) {
        let samples = isCompact(size) ? resampleSigned(snapshot.waveform, to: 16) : snapshot.waveform
        guard samples.count > 2 else { return }
        let side = min(size.width, size.height)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = side * 0.24 * (1 + 0.1 * CGFloat(snapshot.bass))
        let level = Double(snapshot.level)
        let reach = side * 0.11 * (0.45 + 0.55 * CGFloat(level))
        let width = 2.6 * unit(size)

        // Echoes of the shape further out, brighter the louder it gets.
        for (scale, strength) in [(1.5, 0.3), (1.9, 0.16)] {
            let echo = radius * scale + side * 0.03 * CGFloat(level)
            let ring = Path(ellipseIn: CGRect(x: center.x - echo, y: center.y - echo, width: echo * 2, height: echo * 2))
            context.stroke(ring, with: ink.around(center, opacity: 0.05 + strength * level), lineWidth: width * 0.55)
        }

        // The wave runs down one side and back up the other, so the outline closes
        // without a jump where its two ends would otherwise meet.
        let count = samples.count * 2
        let points = (0..<count).map { step -> CGPoint in
            let sample = samples[step < samples.count ? step : count - 1 - step]
            let angle = -CGFloat.pi / 2 + CGFloat(step) / CGFloat(count) * 2 * .pi
            let distance = radius + CGFloat(sample) * reach
            return CGPoint(x: center.x + cos(angle) * distance, y: center.y + sin(angle) * distance)
        }
        let outline = smoothPath(through: points, closed: true)
        context.fill(outline, with: ink.around(center, opacity: 0.08 + 0.1 * level))
        strokeGlowing(outline, in: &context, width: width) { ink.around(center, opacity: $0) }
    }

    // MARK: Seismograph

    private static func drawSeismograph(_ snapshot: Snapshot, _ ink: Ink, _ context: inout GraphicsContext, _ size: CGSize) {
        let midY = size.height / 2
        let reach = size.height * 0.34
        let window = VisualizerDisplay.traceWindow
        // The pen sits just in from the right edge; the paper moves left under it.
        let penX = size.width * 0.92
        let pointsPerSecond = penX / CGFloat(window)
        let width = 1.7 * unit(size)

        if !isCompact(size) {
            var grid = Path()
            grid.move(to: CGPoint(x: 0, y: midY))
            grid.addLine(to: CGPoint(x: size.width, y: midY))
            // A tick every half second, moving with the paper.
            let tickEvery = 0.5
            var age = snapshot.now.truncatingRemainder(dividingBy: tickEvery)
            while age < window {
                let x = penX - CGFloat(age) * pointsPerSecond
                grid.move(to: CGPoint(x: x, y: midY - reach))
                grid.addLine(to: CGPoint(x: x, y: midY + reach))
                age += tickEvery
            }
            context.stroke(grid, with: ink.across(size.width, opacity: 0.09), lineWidth: 1)
        }

        // In a small still, every other pair of points: the full trace would smear.
        let stride = isCompact(size) ? 4 : 1
        var line = Path()
        var last: CGPoint?
        for (index, point) in snapshot.trace.enumerated() where index % stride < max(1, stride / 2) {
            let age = snapshot.now - point.time
            guard age <= window + 0.2 else { continue }
            let spot = CGPoint(x: penX - CGFloat(age) * pointsPerSecond, y: midY - CGFloat(point.value) * reach)
            if last == nil { line.move(to: spot) } else { line.addLine(to: spot) }
            last = spot
        }
        guard let pen = last else { return }
        // Old ink fades out over the left third of the paper.
        strokeGlowing(line, in: &context, width: width) { opacity in
            ink.across(size.width, opacity: opacity) { min(1, $0 / 0.3) }
        }

        let dot = max(3.2 * unit(size), 1.5)
        context.fill(
            Path(ellipseIn: CGRect(x: pen.x - dot, y: pen.y - dot, width: dot * 2, height: dot * 2)),
            with: ink.color(Double(pen.x / size.width), 1)
        )
    }
}
