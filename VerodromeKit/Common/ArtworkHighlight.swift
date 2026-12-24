import Foundation

/// The color from a cover that shows best when drawn on a dimmed copy of that cover,
/// which is what the player's sound animations sit on.
///
/// The cover's most common color is the wrong one for this: the backdrop is made of it.
/// So the colors on the cover compete on how much of it they fill, how colorful they are
/// once they are light enough to see, and how far they stand off the backdrop.
public struct ArtworkHighlight: Equatable, Sendable {
    /// sRGB, each 0...1.
    public let red: Double
    public let green: Double
    public let blue: Double

    /// For covers with no color of their own.
    public static let white = ArtworkHighlight(red: 1, green: 1, blue: 1)

    /// How bright the cover still is behind the animation, 0...1.
    public static let backdropBrightness = 0.48

    /// Slices of the color wheel the cover's colors are sorted into.
    private static let hueSlices = 36
    /// Anything duller or darker than this has no color of its own to offer.
    private static let minimumChroma = 0.1
    private static let minimumSaturation = 0.18
    /// Share of the cover a color has to fill. Less is noise from image compression.
    private static let minimumShare = 0.006
    /// A small patch can beat a large one, but not by being tiny.
    private static let presenceExponent = 0.4
    /// The usual minimum for telling graphics apart from what is behind them is 3. A little
    /// more, since quiet notes are drawn half see-through.
    private static let minimumContrast = 3.5
    private static let saturationRange = 0.38...0.82

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// The best color in `rgba`, a cover's pixels as 8-bit red, green, blue, alpha. Nil
    /// when the cover has none, as a black and white photo doesn't.
    public static func pick(rgba: [UInt8]) -> ArtworkHighlight? {
        var slices = [Slice](repeating: Slice(), count: hueSlices)
        var mean = ArtworkHighlight(red: 0, green: 0, blue: 0)
        var total = 0.0

        for offset in stride(from: 0, to: rgba.count - rgba.count % 4, by: 4) where rgba[offset + 3] > 127 {
            let pixel = ArtworkHighlight(
                red: Double(rgba[offset]) / 255,
                green: Double(rgba[offset + 1]) / 255,
                blue: Double(rgba[offset + 2]) / 255
            )
            total += 1
            mean = ArtworkHighlight(red: mean.red + pixel.red, green: mean.green + pixel.green, blue: mean.blue + pixel.blue)
            let (hue, saturation, chroma) = pixel.hueSaturationChroma
            guard chroma >= minimumChroma, saturation >= minimumSaturation else { continue }
            slices[min(Int(hue * Double(hueSlices)), hueSlices - 1)].add(hue: hue, saturation: saturation, chroma: chroma)
        }
        guard total > 0 else { return nil }
        let backdrop = ArtworkHighlight(
            red: mean.red / total * backdropBrightness,
            green: mean.green / total * backdropBrightness,
            blue: mean.blue / total * backdropBrightness
        )

        var best: (score: Double, color: ArtworkHighlight)?
        for index in slices.indices {
            // With its neighbours, so a color on the line between two slices isn't halved.
            var slice = slices[index]
            slice.add(slices[(index + 1) % hueSlices])
            slice.add(slices[(index + hueSlices - 1) % hueSlices])
            guard slice.count / total >= minimumShare else { continue }
            // Counted by how vivid it is: a bird matters more than the plain sky around it.
            let presence = pow(slice.vividness / total, presenceExponent)
            let color = legible(hue: slice.hue, saturation: slice.saturation, on: backdrop)
            let score = presence * color.hueSaturationChroma.chroma * color.distance(to: backdrop)
            if best == nil || score > best!.score { best = (score, color) }
        }
        return best?.color
    }

    /// `hue` at full brightness, paled no more than it takes to stand out from `backdrop`.
    static func legible(hue: Double, saturation: Double, on backdrop: ArtworkHighlight) -> ArtworkHighlight {
        // White itself can miss the target on a very light cover. Ask for most of what
        // white would give there, or every color would end up white.
        let target = min(minimumContrast, 0.7 * white.contrast(with: backdrop))
        var saturation = min(max(saturation, saturationRange.lowerBound), saturationRange.upperBound)
        var color = ArtworkHighlight(hue: hue, saturation: saturation)
        while saturation > 0, color.contrast(with: backdrop) < target {
            saturation = max(0, saturation - 0.02)
            color = ArtworkHighlight(hue: hue, saturation: saturation)
        }
        return color
    }

    /// What one slice of the color wheel holds. Stronger colors count for more, so the
    /// result isn't watered down by the dull edges around them.
    private struct Slice {
        var count = 0.0
        var vividness = 0.0
        private var saturationSum = 0.0
        // Hue is an angle: averaged as a direction, so reds either side of 0 stay red.
        private var x = 0.0
        private var y = 0.0

        var saturation: Double { vividness > 0 ? saturationSum / vividness : 0 }
        var hue: Double {
            let turn = atan2(y, x) / (2 * .pi)
            return turn < 0 ? turn + 1 : turn
        }

        mutating func add(hue: Double, saturation: Double, chroma: Double) {
            count += 1
            vividness += chroma
            saturationSum += saturation * chroma
            x += cos(hue * 2 * .pi) * chroma
            y += sin(hue * 2 * .pi) * chroma
        }

        mutating func add(_ other: Slice) {
            count += other.count
            vividness += other.vividness
            saturationSum += other.saturationSum
            x += other.x
            y += other.y
        }
    }
}

// MARK: - Color math

extension ArtworkHighlight {
    /// A fully bright color.
    init(hue: Double, saturation: Double) {
        func channel(_ offset: Double) -> Double {
            let k = (offset + hue * 6).truncatingRemainder(dividingBy: 6)
            return 1 - saturation * max(0, min(k, 4 - k, 1))
        }
        self.init(red: channel(5), green: channel(3), blue: channel(1))
    }

    var hueSaturationChroma: (hue: Double, saturation: Double, chroma: Double) {
        let high = max(red, green, blue)
        let chroma = high - min(red, green, blue)
        guard chroma > 0 else { return (0, 0, 0) }
        let sector: Double
        if high == red {
            sector = (green - blue) / chroma
        } else if high == green {
            sector = 2 + (blue - red) / chroma
        } else {
            sector = 4 + (red - green) / chroma
        }
        return ((sector < 0 ? sector + 6 : sector) / 6, chroma / high, chroma)
    }

    private var linear: (red: Double, green: Double, blue: Double) {
        func decode(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return (decode(red), decode(green), decode(blue))
    }

    /// WCAG contrast ratio, 1...21.
    func contrast(with other: ArtworkHighlight) -> Double {
        func luminance(_ color: ArtworkHighlight) -> Double {
            let light = color.linear
            return 0.2126 * light.red + 0.7152 * light.green + 0.0722 * light.blue
        }
        let pair = [luminance(self), luminance(other)]
        return (pair.max()! + 0.05) / (pair.min()! + 0.05)
    }

    /// How different two colors look: distance in OKLab, where equal steps look equal.
    func distance(to other: ArtworkHighlight) -> Double {
        func oklab(_ color: ArtworkHighlight) -> [Double] {
            let c = color.linear
            let l = cbrt(0.4122214708 * c.red + 0.5363325363 * c.green + 0.0514459929 * c.blue)
            let m = cbrt(0.2119034982 * c.red + 0.6806995451 * c.green + 0.1073969566 * c.blue)
            let s = cbrt(0.0883024619 * c.red + 0.2817188376 * c.green + 0.6299787005 * c.blue)
            return [
                0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
            ]
        }
        return zip(oklab(self), oklab(other)).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot()
    }
}
