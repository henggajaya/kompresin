// Membuat ikon placeholder 1024x1024: kotak gelap + simbol kompres oranye. Pakai: swift make_icon.swift out.png
import AppKit

let size = 1024.0
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: 100, dy: 100)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
// Placeholder sampai ikon final diputuskan: permukaan gelap merek + garis tipis, tanpa gradasi.
NSColor(calibratedRed: 0x11/255.0, green: 0x11/255.0, blue: 0x11/255.0, alpha: 1).setFill(); path.fill()
NSColor.white.withAlphaComponent(0.12).setStroke(); path.lineWidth = 6; path.stroke()
let cfg = NSImage.SymbolConfiguration(pointSize: 380, weight: .semibold)
    .applying(.init(paletteColors: [NSColor(calibratedRed: 1, green: 0x5A/255.0, blue: 0x1F/255.0, alpha: 1)]))
if let sym = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: nil)?
    .withSymbolConfiguration(cfg) {
    let s = sym.size
    sym.draw(in: NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
