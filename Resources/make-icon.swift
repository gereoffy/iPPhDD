// Az alkalmazás ikonjának megrajzolása (1024×1024 PNG).
// Használat:  swiftc Resources/make-icon.swift -o build/make-icon && build/make-icon Resources/AppIcon-1024.png
import AppKit
import CoreGraphics

let S: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: cs, colors: colors as CFArray, locations: nil)!
}

func roundedRect(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Szív alakzat; `c` a középpont, `w` a szélesség (a CoreGraphics y tengelye felfelé mutat).
func heart(center c: CGPoint, width w: CGFloat) -> CGPath {
    let h = w * 0.92
    let x = c.x - w / 2, y = c.y - h / 2
    let p = CGMutablePath()
    p.move(to: CGPoint(x: c.x, y: y))
    p.addCurve(to: CGPoint(x: x, y: y + h * 0.68),
               control1: CGPoint(x: c.x - w * 0.12, y: y + h * 0.14),
               control2: CGPoint(x: x, y: y + h * 0.38))
    p.addArc(center: CGPoint(x: x + w / 4, y: y + h * 0.68), radius: w / 4,
             startAngle: .pi, endAngle: 0, clockwise: true)
    p.addArc(center: CGPoint(x: x + 3 * w / 4, y: y + h * 0.68), radius: w / 4,
             startAngle: .pi, endAngle: 0, clockwise: true)
    p.addCurve(to: CGPoint(x: c.x, y: y),
               control1: CGPoint(x: x + w, y: y + h * 0.38),
               control2: CGPoint(x: c.x + w * 0.12, y: y + h * 0.14))
    p.closeSubpath()
    return p
}

// --- Háttér: macOS ikonrács (824×824 test, 100 px margó), árnyékkal és színátmenettel
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let bodyPath = roundedRect(body, 185)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0x000000, 0.35))
ctx.addPath(bodyPath)
ctx.setFillColor(rgb(0x3A7BD5))
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
ctx.drawLinearGradient(gradient([rgb(0x56CCF2), rgb(0x2F80ED), rgb(0x5B3FD6)]),
                       start: CGPoint(x: 260, y: 924), end: CGPoint(x: 760, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
// finom fényfolt fent
ctx.drawRadialGradient(gradient([rgb(0xFFFFFF, 0.28), rgb(0xFFFFFF, 0)]),
                       startCenter: CGPoint(x: 330, y: 860), startRadius: 0,
                       endCenter: CGPoint(x: 330, y: 860), endRadius: 520, options: [])
ctx.restoreGState()

// --- Telefon
let phone = CGRect(x: 312, y: 168, width: 400, height: 688)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0x0B1A40, 0.45))
ctx.addPath(roundedRect(phone, 78))
ctx.setFillColor(rgb(0xF5F7FA))
ctx.fillPath()
ctx.restoreGState()
// keret belső éle
ctx.addPath(roundedRect(phone.insetBy(dx: 10, dy: 10), 70))
ctx.setFillColor(rgb(0x1C1C1E))
ctx.fillPath()

// --- Képernyő: naplementés tájkép
let screen = phone.insetBy(dx: 22, dy: 22)
ctx.saveGState()
ctx.addPath(roundedRect(screen, 58))
ctx.clip()
ctx.drawLinearGradient(gradient([rgb(0xFFD27A), rgb(0xFF9A6B), rgb(0xFF6B8B)]),
                       start: CGPoint(x: screen.midX, y: screen.maxY), end: CGPoint(x: screen.midX, y: screen.minY + 220), options: [.drawsAfterEndLocation])
// nap
ctx.setFillColor(rgb(0xFFF4C2))
ctx.fillEllipse(in: CGRect(x: screen.midX + 10, y: screen.minY + 360, width: 130, height: 130))
// hátsó hegy
let back = CGMutablePath()
back.move(to: CGPoint(x: screen.minX - 20, y: screen.minY + 250))
back.addLine(to: CGPoint(x: screen.minX + 110, y: screen.minY + 420))
back.addLine(to: CGPoint(x: screen.minX + 230, y: screen.minY + 290))
back.addLine(to: CGPoint(x: screen.maxX - 70, y: screen.minY + 470))
back.addLine(to: CGPoint(x: screen.maxX + 20, y: screen.minY + 380))
back.addLine(to: CGPoint(x: screen.maxX + 20, y: screen.minY - 20))
back.addLine(to: CGPoint(x: screen.minX - 20, y: screen.minY - 20))
back.closeSubpath()
ctx.addPath(back)
ctx.setFillColor(rgb(0x2A9D8F))
ctx.fillPath()
// első hegy
let front = CGMutablePath()
front.move(to: CGPoint(x: screen.minX - 20, y: screen.minY + 150))
front.addLine(to: CGPoint(x: screen.minX + 150, y: screen.minY + 300))
front.addLine(to: CGPoint(x: screen.midX + 40, y: screen.minY + 170))
front.addLine(to: CGPoint(x: screen.maxX - 40, y: screen.minY + 290))
front.addLine(to: CGPoint(x: screen.maxX + 20, y: screen.minY + 230))
front.addLine(to: CGPoint(x: screen.maxX + 20, y: screen.minY - 20))
front.addLine(to: CGPoint(x: screen.minX - 20, y: screen.minY - 20))
front.closeSubpath()
ctx.addPath(front)
ctx.setFillColor(rgb(0x1D5C63))
ctx.fillPath()
ctx.restoreGState()

// Dynamic Island
ctx.addPath(roundedRect(CGRect(x: phone.midX - 62, y: screen.maxY - 58, width: 124, height: 36), 18))
ctx.setFillColor(rgb(0x000000))
ctx.fillPath()

// --- Kedvenc jelvény: fehér kör, benne piros szív
let badgeC = CGPoint(x: 704, y: 262)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: rgb(0x000000, 0.35))
ctx.setFillColor(rgb(0xFFFFFF))
ctx.fillEllipse(in: CGRect(x: badgeC.x - 118, y: badgeC.y - 118, width: 236, height: 236))
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(heart(center: CGPoint(x: badgeC.x, y: badgeC.y - 4), width: 140))
ctx.clip()
ctx.drawLinearGradient(gradient([rgb(0xFF5E62), rgb(0xE0213B)]),
                       start: CGPoint(x: badgeC.x, y: badgeC.y + 70), end: CGPoint(x: badgeC.x, y: badgeC.y - 70), options: [])
ctx.restoreGState()

// --- Mentés
let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon-1024.png")
let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: out)
print("✓ \(out.path)")
