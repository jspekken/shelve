// Draws the social preview image of the repository (1280 x 640 PNG).
// Usage: swift scripts/make-social.swift <icon.png> <output.png>
// The icon comes from scripts/make-icon.swift.
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let icon = NSImage(contentsOfFile: args[1]) else {
    FileHandle.standardError.write("Usage: make-social.swift <icon.png> <output.png>\n".data(using: .utf8)!)
    exit(2)
}

let width = 1280, height = 640
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func color(_ hex: UInt32) -> NSColor {
    NSColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

// Background: the light colour of the shelf in the icon.
color(0xF4EBDD).setFill()
NSRect(x: 0, y: 0, width: width, height: height).fill()

// The icon on the left. GitHub crops the edges, so everything stays 80 px inside.
icon.draw(in: NSRect(x: 90, y: 130, width: 380, height: 380))

func draw(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat, weight: NSFont.Weight, hex: UInt32) {
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color(hex),
    ]
    NSAttributedString(string: text, attributes: attributes).draw(at: NSPoint(x: x, y: y))
}

draw("Shelve", x: 510, y: 340, size: 112, weight: .bold, hex: 0x1A2236)
draw("Put .acsm ebooks on your e-reader.", x: 514, y: 268, size: 38, weight: .medium, hex: 0x34466B)
draw("A simple Adobe Digital Editions", x: 514, y: 200, size: 34, weight: .regular, hex: 0x5A6478)
draw("alternative for Mac. Open source.", x: 514, y: 156, size: 34, weight: .regular, hex: 0x5A6478)

NSGraphicsContext.current?.flushGraphics()
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
