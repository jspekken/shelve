// Draws the Shelve app icon (books on a shelf) as a 1024 x 1024 PNG.
// Usage: swift scripts/make-icon.swift <output.png>
import AppKit

let size = 1024
let space = CGColorSpaceCreateDeviceRGB()
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func rounded(_ rect: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// Background: the macOS icon shape with a dark blue gradient.
let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
ctx.saveGState()
ctx.addPath(rounded(plate, 185))
ctx.clip()
let gradient = CGGradient(colorsSpace: space, colors: [color(0x34466B), color(0x1A2236)] as CFArray,
                          locations: [0, 1])!
ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
ctx.restoreGState()

// The shelf.
let shelfTop: CGFloat = 334
ctx.addPath(rounded(CGRect(x: 212, y: shelfTop - 44, width: 600, height: 44), 14))
ctx.setFillColor(color(0xE9CDA6))
ctx.fillPath()

// A book: a spine with a band near the top. The origin is the lower left corner.
func book(width: CGFloat, height: CGFloat, fill: UInt32) {
    ctx.addPath(rounded(CGRect(x: 0, y: 0, width: width, height: height), 14))
    ctx.setFillColor(color(fill))
    ctx.fillPath()
    ctx.setFillColor(color(0x000000, 0.16))
    ctx.fill(CGRect(x: 0, y: height * 0.78, width: width, height: 20))
}

// Three books that stand on the shelf.
for (x, width, height, fill) in [(270.0, 92.0, 330.0, 0xF2B544), (374.0, 110.0, 400.0, 0xE8674A),
                                 (496.0, 80.0, 300.0, 0xF4EDE1)] as [(CGFloat, CGFloat, CGFloat, UInt32)] {
    ctx.saveGState()
    ctx.translateBy(x: x, y: shelfTop)
    book(width: width, height: height, fill: fill)
    ctx.restoreGState()
}

// One book that leans on the others: the book that was added last.
ctx.saveGState()
ctx.translateBy(x: 658, y: shelfTop)
ctx.rotate(by: 15 * .pi / 180)
book(width: 92, height: 340, fill: 0x5FB3A8)
ctx.restoreGState()

let image = ctx.makeImage()!
let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
