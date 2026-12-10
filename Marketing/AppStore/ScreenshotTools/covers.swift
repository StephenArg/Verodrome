// Draws invented album covers procedurally. Usage: covers <library.json> <outdir>
import Foundation
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers

struct RNG { var s: UInt64; mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) }
  mutating func r(_ a: Double, _ b: Double) -> Double { a + (b - a) * next() } }

func hex(_ h: UInt32) -> CGColor { CGColor(srgbRed: CGFloat((h >> 16) & 255) / 255, green: CGFloat((h >> 8) & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: 1) }

let palettes: [[UInt32]] = [
  [0x1D2B53, 0xF4A261, 0xE76F51, 0xFFD6A5, 0x2A9D8F], // 0 coastal sunset
  [0x2B1E0F, 0xF2B134, 0xE89A1C, 0xFFE6A7, 0x7A4E1D], // 1 honey
  [0x0B1430, 0x1E3A6E, 0xEDE7D9, 0x8FB3E0, 0x274690], // 2 night
  [0xF4EBD9, 0xE4572E, 0x29335C, 0xF3A712, 0x669BBC], // 3 rings
  [0xF1E3D3, 0xD9774B, 0x99B898, 0x2E4057, 0xE8B04B], // 4 arches
  [0x0F3D3E, 0x86C5A4, 0xE2F0D9, 0x2F8F83, 0x0A2526], // 5 topo
  [0xF7EEDD, 0x2B4C7E, 0xE07A5F, 0x81B29A, 0xF2CC8F], // 6 waves
  [0x1A0B3D, 0xFF3CAC, 0xFFB86B, 0x2B86C5, 0x784BA0], // 7 synth
  [0xEFE6D5, 0xE63946, 0x1D3557, 0x457B9D, 0xF4A300], // 8 bauhaus
  [0x2D1E2F, 0xE07A5F, 0xF2CC8F, 0x3D405B, 0x81B29A], // 9
  [0xE9D8C4, 0xA4B494, 0x5E6C5B, 0xD4A373, 0x3B4A3F], // 10 hills
  [0x22333B, 0xF2A65A, 0xEEC170, 0x6A9FB5, 0xF6E8D6], // 11 petals
  [0xFAF3E0, 0x386641, 0x6A994E, 0xA7C957, 0xBC4749], // 12
  [0xD8E2DC, 0x3A6EA5, 0x004E98, 0xEBEBEB, 0xFF6700], // 13
  [0x14213D, 0xFCA311, 0xE5E5E5, 0x2E4A7D, 0xF4D35E], // 14 orb
  [0x0D1321, 0x3E5C76, 0xF0EBD8, 0x748CAB, 0x1D2D44], // 15
  [0xF6F1E9, 0xC1121F, 0x669BBC, 0x003049, 0xFDF0D5], // 16
  [0x2F2235, 0xE3B23C, 0xA39594, 0x60495A, 0xEDEBD7], // 17
  [0xFFE5D9, 0xFF6B6B, 0x4ECDC4, 0x1A535C, 0xFFE66D], // 18 stripes
  [0x0B132B, 0x5BC0BE, 0xF6AE2D, 0x3A506B, 0xF26419], // 19
  [0x1B1B3A, 0xF8C630, 0xE0DFD5, 0x693668, 0xA74482], // 20
  [0x274C77, 0xA3CEF1, 0xE7ECEF, 0x6096BA, 0x8B8C89], // 21
  [0x10002B, 0xFF006E, 0xFB5607, 0x3A86FF, 0x8338EC], // 22
  [0xE9EDC9, 0x4A6741, 0x3F5E5A, 0xCCD5AE, 0xD4A373], // 23
  [0xBDE0FE, 0xFFAFCC, 0x023047, 0xFFC8DD, 0xFB8500], // 24
  [0x081C15, 0x52B788, 0xD8F3DC, 0x2D6A4F, 0xF4A259], // 25
  [0x3C1518, 0xD58936, 0xF2F3AE, 0x69140E, 0xA44200], // 26
  [0x231942, 0xE0B1CB, 0x9F86C0, 0x5E548E, 0xBE95C4], // 27
  [0xFEFAE0, 0xDDA15E, 0xBC6C25, 0x606C38, 0x283618], // 28
  [0x03071E, 0xF48C06, 0xDC2F02, 0x6A040F, 0xFFBA08], // 29
  [0x2B2D42, 0xEF233C, 0xEDF2F4, 0x8D99AE, 0xFFB703], // 30
  [0xF0F3BD, 0x02C39A, 0x05668D, 0x028090, 0x00A896], // 31
]

let S = 600.0
func circle(_ c: CGContext, _ x: Double, _ y: Double, _ r: Double) { c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)) }

func drawText(_ c: CGContext, _ text: String, color: CGColor, size: Double, y: Double, font: String = "AvenirNext-DemiBold", kern: Double = 4) {
  let f = CTFontCreateWithName(font as CFString, size, nil)
  let attrs: [NSAttributedString.Key: Any] = [.init(kCTFontAttributeName as String): f, .init(kCTForegroundColorAttributeName as String): color, .init(kCTKernAttributeName as String): kern]
  let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
  let w = CTLineGetTypographicBounds(line, nil, nil, nil)
  var size2 = size
  if w > S * 0.86 { size2 = size * S * 0.86 / w; drawText(c, text, color: color, size: size2, y: y, font: font, kern: kern); return }
  c.textPosition = CGPoint(x: (S - w) / 2, y: y)
  CTLineDraw(line, c)
}

func draw(style: String, pal p: [CGColor], seed: UInt64, text: String?, c: CGContext) {
  var g = RNG(s: seed)
  c.setFillColor(p[0]); c.fill(CGRect(x: 0, y: 0, width: S, height: S))
  switch style {
  case "sunset":
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: [p[3], p[2], p[0]] as CFArray, locations: [0, 0.45, 1])!
    c.drawLinearGradient(grad, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: S * 0.3), options: [])
    c.setFillColor(p[1]); circle(c, S * 0.5, S * 0.42, S * 0.2)
    for i in 0..<6 { c.setFillColor(p[i % 2 == 0 ? 4 : 0]); let y = S * 0.3 - Double(i) * 34; c.fill(CGRect(x: 0, y: y - 30, width: S, height: 22 + Double(i) * 2)) }
  case "dots":
    let step = 30.0
    for row in 0..<22 { for col in 0..<22 {
      let x = Double(col) * step + (row % 2 == 0 ? 0 : step / 2), y = Double(row) * step * 0.87
      let k = g.next(); c.setFillColor(k < 0.55 ? p[1] : (k < 0.85 ? p[2] : p[3]))
      circle(c, x, y, step * g.r(0.22, 0.42)) } }
  case "night":
    c.setFillColor(p[1]); c.fill(CGRect(x: 0, y: 0, width: S, height: S * 0.28))
    for _ in 0..<160 { c.setFillColor(p[2].copy(alpha: g.r(0.3, 1))!); circle(c, g.r(0, S), g.r(S * 0.3, S), g.r(0.6, 2.4)) }
    c.setFillColor(p[2]); circle(c, S * 0.62, S * 0.66, S * 0.12)
    c.setFillColor(p[0].copy(alpha: 0.18)!); circle(c, S * 0.585, S * 0.69, S * 0.035); circle(c, S * 0.65, S * 0.62, S * 0.025)
    for i in 0..<8 { c.setFillColor(p[2].copy(alpha: 0.5 - Double(i) * 0.05)!); c.fill(CGRect(x: S * 0.62 - 40 + Double(i * 3), y: S * 0.26 - Double(i) * 16, width: 80 - Double(i * 6), height: 4)) }
  case "rings":
    let n = 11
    for i in 0..<n { c.setFillColor(p[1 + i % 4]); circle(c, S / 2, S / 2, S * 0.48 * Double(n - i) / Double(n)) }
    c.setFillColor(p[0]); circle(c, S / 2, S / 2, S * 0.04)
  case "arches":
    let n = 6
    for i in 0..<n {
      let w = S * 0.8 * Double(n - i) / Double(n), x = (S - w) / 2, h = S * 0.55 * Double(n - i) / Double(n) + 60
      c.setFillColor(p[1 + i % 4])
      c.fill(CGRect(x: x, y: 0, width: w, height: h)); circle(c, S / 2, h, w / 2)
    }
  case "topo":
    c.setLineWidth(2.2)
    let cx = S * g.r(0.35, 0.65), cy = S * g.r(0.35, 0.65)
    for k in 0..<28 {
      c.setStrokeColor(p[k % 3 == 0 ? 1 : (k % 3 == 1 ? 3 : 2)].copy(alpha: 0.85)!)
      let r0 = 14.0 + Double(k) * 16
      let path = CGMutablePath()
      for a in stride(from: 0.0, through: 2 * .pi + 0.01, by: 0.04) {
        let r = r0 * (1 + 0.18 * sin(3 * a + Double(k) * 0.3) + 0.08 * cos(5 * a - Double(k) * 0.2))
        let pt = CGPoint(x: cx + r * cos(a), y: cy + r * sin(a))
        if a == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
      }
      c.addPath(path); c.strokePath()
    }
  case "waves":
    for i in 0..<9 {
      let base = S - Double(i) * 70 - 20
      let path = CGMutablePath(); path.move(to: CGPoint(x: 0, y: 0))
      for x in stride(from: 0.0, through: S, by: 6) { path.addLine(to: CGPoint(x: x, y: base + 22 * sin(x / 55 + Double(i)))) }
      path.addLine(to: CGPoint(x: S, y: 0)); path.closeSubpath()
      c.setFillColor(p[1 + i % 4]); c.addPath(path); c.fillPath()
    }
  case "synth":
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    c.saveGState(); c.addEllipse(in: CGRect(x: S * 0.25, y: S * 0.38, width: S * 0.5, height: S * 0.5)); c.clip()
    let grad = CGGradient(colorsSpace: cs, colors: [p[2], p[1]] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(grad, start: CGPoint(x: 0, y: S * 0.88), end: CGPoint(x: 0, y: S * 0.4), options: [])
    c.restoreGState()
    c.setFillColor(p[0]); for i in 0..<6 { c.fill(CGRect(x: 0, y: S * 0.42 + Double(i) * 22, width: S, height: 8 - Double(i))) }
    c.setFillColor(p[4]); c.fill(CGRect(x: 0, y: 0, width: S, height: S * 0.38))
    c.setStrokeColor(p[1]); c.setLineWidth(2)
    for i in 0..<9 { let y = S * 0.38 * pow(Double(i) / 9, 1.8); c.move(to: CGPoint(x: 0, y: y)); c.addLine(to: CGPoint(x: S, y: y)) }
    for i in -8...8 { c.move(to: CGPoint(x: S / 2 + Double(i) * 18, y: S * 0.38)); c.addLine(to: CGPoint(x: S / 2 + Double(i) * 110, y: 0)) }
    c.strokePath()
  case "bauhaus":
    let cell = S / 3
    for r in 0..<3 { for col in 0..<3 {
      let x = Double(col) * cell, y = Double(r) * cell, k = Int(g.next() * 5)
      c.setFillColor(p[1 + (r + col + k) % 4]); 
      switch k {
      case 0: circle(c, x + cell / 2, y + cell / 2, cell * 0.42)
      case 1: c.fill(CGRect(x: x + 8, y: y + 8, width: cell - 16, height: cell - 16))
      case 2: c.addArc(center: CGPoint(x: x, y: y), radius: cell - 6, startAngle: 0, endAngle: .pi / 2, clockwise: false); c.addLine(to: CGPoint(x: x, y: y)); c.fillPath()
      case 3: c.fill(CGRect(x: x + 8, y: y + 8, width: cell - 16, height: cell / 2 - 12)); c.setFillColor(p[1 + (r + col + k + 1) % 4]); c.fill(CGRect(x: x + 8, y: y + cell / 2 + 4, width: cell - 16, height: cell / 2 - 12))
      default: c.addArc(center: CGPoint(x: x + cell / 2, y: y + 8), radius: cell / 2 - 8, startAngle: 0, endAngle: .pi, clockwise: false); c.fillPath()
      } } }
  case "hills":
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: [p[0], p[3]] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(grad, start: CGPoint(x: 0, y: S), end: CGPoint(x: 0, y: S * 0.4), options: [])
    c.setFillColor(p[3].copy(alpha: 0.9)!); circle(c, S * 0.68, S * 0.62, S * 0.09)
    for i in 0..<4 {
      let base = S * (0.52 - Double(i) * 0.12), amp = 30.0 + Double(i) * 6, ph = g.r(0, 6)
      let path = CGMutablePath(); path.move(to: CGPoint(x: 0, y: 0))
      for x in stride(from: 0.0, through: S, by: 6) { path.addLine(to: CGPoint(x: x, y: base + amp * sin(x / 120 + ph) + 10 * sin(x / 37 + ph))) }
      path.addLine(to: CGPoint(x: S, y: 0)); path.closeSubpath()
      c.setFillColor(p[[1, 4, 2, 4][i]].copy(alpha: 0.75 + Double(i) * 0.08)!); c.addPath(path); c.fillPath()
    }
  case "petals":
    c.translateBy(x: S / 2, y: S / 2)
    for ring in 0..<2 {
      let n = ring == 0 ? 8 : 8, len = ring == 0 ? S * 0.36 : S * 0.24
      for i in 0..<n {
        c.saveGState(); c.rotate(by: Double(i) * 2 * .pi / Double(n) + Double(ring) * .pi / 8)
        c.setFillColor(p[ring == 0 ? 1 : 2]); c.fillEllipse(in: CGRect(x: -len * 0.22, y: 0, width: len * 0.44, height: len))
        c.restoreGState()
      }
    }
    c.setFillColor(p[3]); circle(c, 0, 0, S * 0.08); c.setFillColor(p[0]); circle(c, 0, 0, S * 0.03)
    c.translateBy(x: -S / 2, y: -S / 2)
  case "stripes":
    c.saveGState(); c.translateBy(x: S / 2, y: S / 2); c.rotate(by: -.pi / 5); c.translateBy(x: -S, y: -S)
    for i in 0..<24 { c.setFillColor(p[1 + i % 4]); c.fill(CGRect(x: 0, y: Double(i) * 50, width: 2 * S, height: 50)) }
    c.restoreGState()
    c.setFillColor(p[0]); circle(c, S / 2, S / 2, S * 0.24)
    c.setFillColor(p[4]); circle(c, S / 2, S / 2, S * 0.05)
  default: // orb
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let grad = CGGradient(colorsSpace: cs, colors: [p[1], p[3], p[0]] as CFArray, locations: [0, 0.5, 1])!
    c.drawRadialGradient(grad, startCenter: CGPoint(x: S * 0.45, y: S * 0.55), startRadius: 0, endCenter: CGPoint(x: S * 0.5, y: S * 0.5), endRadius: S * 0.42, options: [])
    c.setStrokeColor(p[2].copy(alpha: 0.6)!); c.setLineWidth(3)
    c.strokeEllipse(in: CGRect(x: S * 0.08, y: S * 0.42, width: S * 0.84, height: S * 0.16))
  }
  if let text {
    let light = style == "dots" || style == "topo" || style == "synth" || style == "night"
    let col = light ? hex(0xFFF6E8) : p[style == "bauhaus" ? 2 : 0]
    let serif = text.contains(where: { $0.isLowercase })
    if serif {
      // Plaque for readability.
      c.setFillColor(p[0].copy(alpha: style == "petals" ? 0 : 0.0)!)
      drawText(c, text, color: style == "petals" ? hex(0xFFF6E8) : hex(0x1B1B1B), size: 40, y: S - 70, font: "Georgia", kern: 0.5)
    } else {
      drawText(c, text, color: col, size: 40, y: style == "synth" ? S - 70 : 30, kern: 5)
    }
  }
}

let args = CommandLine.arguments
let data = try! Data(contentsOf: URL(fileURLWithPath: args[1]))
let lib = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
let out = URL(fileURLWithPath: args[2])
for (i, a) in (lib["albums"] as! [[String: Any]]).enumerated() {
  let pal = palettes[(a["palette"] as! Int) % palettes.count].map(hex)
  let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
  draw(style: a["style"] as! String, pal: pal, seed: UInt64(i * 7919 + 17), text: a["text"] as? String, c: ctx)
  let url = out.appendingPathComponent("\(a["id"] as! String).jpg")
  let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
  CGImageDestinationFinalize(dest)
}
print("done")
