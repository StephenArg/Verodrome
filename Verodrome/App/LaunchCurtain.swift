import SwiftUI
import UIKit

/// What has to be there before the launch animation makes way for the app.
@MainActor
final class LaunchProgress {
    static let shared = LaunchProgress()

    enum Step { case player, home }

    /// Once per start: a second window on iPad opens straight away.
    fileprivate(set) var isOver = false
    private var finished: Set<Step> = []

    func finish(_ step: Step) { finished.insert(step) }

    fileprivate func isReady(waitsForHome: Bool) -> Bool {
        finished.contains(.player) && (!waitsForHome || finished.contains(.home))
    }
}

/// The logo drawing itself over the app while that loads behind it, so nobody sees screens
/// come and go or fill up. It continues the system's launch screen, which shows the same
/// disc in the same place. With the animation turned off in the settings, the finished logo
/// stands there instead.
struct LaunchCurtain: View {
    let isAnimated: Bool
    let waitsForHome: Bool
    let onFinish: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A big library on an old phone may need longer. It can fill up on screen from there.
    private static let longest = Duration.seconds(4)

    var body: some View {
        ZStack {
            VerodromeTheme.background
            LaunchLogo(entrance: entrance)
                .frame(width: LaunchLogoView.side, height: LaunchLogoView.side)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .accessibilityElement()
        .accessibilityLabel("Loading")
        .task {
            let start = ContinuousClock.now
            try? await Task.sleep(for: .seconds(entrance.shortest))
            while !LaunchProgress.shared.isReady(waitsForHome: waitsForHome), .now - start < Self.longest {
                try? await Task.sleep(for: .milliseconds(50))
            }
            LaunchProgress.shared.isOver = true
            onFinish()
        }
    }

    private var entrance: LaunchLogoView.Entrance {
        guard isAnimated else { return .still }
        return reduceMotion ? .fades : .drawsItself
    }
}

private struct LaunchLogo: UIViewRepresentable {
    let entrance: LaunchLogoView.Entrance

    func makeUIView(context: Context) -> LaunchLogoView { LaunchLogoView(entrance: entrance) }
    func updateUIView(_ view: LaunchLogoView, context: Context) {}
}

/// The app icon's logo in layers. The V rises, the record's label pops in and the sound waves
/// draw themselves from the inside out. If loading takes longer, a soft pulse keeps running
/// through the waves.
///
/// Core Animation rather than SwiftUI: it runs outside the app's main thread, which is busy
/// building the first screen at this very moment.
private final class LaunchLogoView: UIView {
    enum Entrance {
        case drawsItself, fades, still

        /// Seconds until the logo is complete, with a moment to see it. The still one is
        /// complete from the start and only has to stay long enough not to flicker.
        var shortest: Double { self == .still ? 0.4 : 0.86 }
    }

    static let side: CGFloat = 144

    private let label = LaunchLogoView.layer("LaunchHub")
    private let letter = LaunchLogoView.layer("LaunchV")
    /// The inner wave first, the ring last.
    private let waves = ["LaunchWave1", "LaunchWave2", "LaunchWave3", "LaunchRing"].map(LaunchLogoView.layer)
    private let entrance: Entrance
    private var hasStarted = false

    init(entrance: Entrance) {
        self.entrance = entrance
        super.init(frame: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        for layer in [Self.layer("LaunchDisc")] + waves.reversed() + [label, letter] { self.layer.addSublayer(layer) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func layer(_ name: String) -> CALayer {
        let layer = CALayer()
        layer.frame = CGRect(x: 0, y: 0, width: side, height: side)
        layer.contents = UIImage(named: name)?.cgImage
        return layer
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, !hasStarted, entrance != .still else { return }
        hasStarted = true
        let now = CACurrentMediaTime()
        if entrance == .drawsItself {
            raise(letter, at: now + 0.04)
            pop(label, at: now + 0.19)
            for (index, wave) in waves.enumerated() {
                let isRing = index == waves.count - 1
                draw(
                    wave, from: isRing ? 100 : 178, to: isRing ? 440 : 362,
                    at: now + 0.21 + 0.06 * Double(index), duration: isRing ? 0.45 : 0.34
                )
            }
        } else {
            for layer in waves + [label, letter] { fade(layer, at: now, duration: 0.23) }
        }
        for (index, wave) in waves.enumerated() { pulse(wave, at: now + 1 + 0.13 * Double(index)) }
    }

    // MARK: - Movements

    /// Uncovers the letter from its foot upwards.
    private func raise(_ layer: CALayer, at time: CFTimeInterval) {
        let mask = CALayer()
        mask.backgroundColor = UIColor.black.cgColor
        mask.anchorPoint = CGPoint(x: 0.5, y: 1)
        mask.bounds = layer.bounds
        mask.position = CGPoint(x: Self.side / 2, y: Self.side)
        layer.mask = mask
        // The letter fills the lower half of the picture, up to a little above its foot.
        add("transform.scale.y", from: 0.05, to: 0.52, to: mask, at: time, duration: 0.34, curve: .easeOut)
        add("transform.translation.y", from: 8, to: 0, to: layer, at: time, duration: 0.34, curve: .easeOut)
        fade(layer, at: time, duration: 0.11)
    }

    private func pop(_ layer: CALayer, at time: CFTimeInterval) {
        add("transform.scale", from: 0.6, to: 1, to: layer, at: time, duration: 0.3, curve: .overshoot)
        fade(layer, at: time, duration: 0.15)
    }

    /// Uncovers an arc like the hand of a clock, between two angles in degrees.
    private func draw(
        _ layer: CALayer, from start: CGFloat, to end: CGFloat, at time: CFTimeInterval, duration: CFTimeInterval
    ) {
        let mask = CAShapeLayer()
        mask.frame = layer.bounds
        mask.path = UIBezierPath(
            arcCenter: CGPoint(x: Self.side / 2, y: Self.side / 2), radius: Self.side / 4,
            startAngle: start * .pi / 180, endAngle: end * .pi / 180, clockwise: true
        ).cgPath
        mask.fillColor = nil
        mask.strokeColor = UIColor.black.cgColor
        mask.lineWidth = Self.side / 2
        layer.mask = mask
        add("strokeEnd", from: 0, to: 1, to: mask, at: time, duration: duration, curve: .easeInOut)
    }

    private func fade(_ layer: CALayer, at time: CFTimeInterval, duration: CFTimeInterval) {
        add("opacity", from: 0, to: 1, to: layer, at: time, duration: duration, curve: .easeOut)
    }

    private func pulse(_ layer: CALayer, at time: CFTimeInterval) {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = [1, 0.35, 1, 1]
        animation.keyTimes = [0, 0.3, 0.7, 1]
        animation.calculationMode = .cubic
        animation.beginTime = time
        animation.duration = 1.5
        animation.repeatCount = .infinity
        layer.add(animation, forKey: "pulse")
    }

    private func add(
        _ keyPath: String, from: CGFloat, to: CGFloat, to layer: CALayer,
        at time: CFTimeInterval, duration: CFTimeInterval, curve: CAMediaTimingFunction
    ) {
        let animation = CABasicAnimation(keyPath: keyPath)
        animation.fromValue = from
        animation.toValue = to
        animation.beginTime = time
        animation.duration = duration
        animation.timingFunction = curve
        // Holds the first value until its turn. Afterwards the layer is as it always was.
        animation.fillMode = .backwards
        layer.add(animation, forKey: keyPath)
    }
}

private extension CAMediaTimingFunction {
    static let easeOut = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
    static let easeInOut = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.2, 1)
    static let overshoot = CAMediaTimingFunction(controlPoints: 0.34, 1.5, 0.64, 1)
}
