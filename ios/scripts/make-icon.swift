// Draws Hereby's iPhone icon, the Mac icon's white "H" on blue, as one opaque full-bleed square. iOS rounds the corners.
// usage: swift ios/scripts/make-icon.swift   (from the repo root)
import AppKit
import ImageIO
import UniformTypeIdentifiers

let px = 1024
let space = CGColorSpace(name: CGColorSpace.sRGB)!
// No alpha channel: the App Store refuses an icon that has one.
let context = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
let colors = [CGColor(srgbRed: 30 / 255, green: 72 / 255, blue: 170 / 255, alpha: 1),
              CGColor(srgbRed: 52 / 255, green: 106 / 255, blue: 220 / 255, alpha: 1)] as CFArray
context.drawLinearGradient(CGGradient(colorsSpace: space, colors: colors, locations: [0, 1])!,
                           start: .zero, end: CGPoint(x: 0, y: px), options: [])
let text = NSAttributedString(string: "H", attributes: [.font: NSFont.systemFont(ofSize: 640, weight: .heavy),
                                                        .foregroundColor: NSColor.white])
let line = CTLineCreateWithAttributedString(text)
let glyphs = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
context.textPosition = CGPoint(x: CGFloat(px) / 2 - glyphs.midX, y: CGFloat(px) / 2 - glyphs.midY)
CTLineDraw(line, context)
let out = URL(fileURLWithPath: "ios/HerebyApp/Assets.xcassets/AppIcon.appiconset/icon-1024.png")
let file = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(file, context.makeImage()!, nil)
guard CGImageDestinationFinalize(file) else { fatalError("could not write \(out.path)") }
print("wrote \(out.path)")
