// Turns a square picture into a macOS icon set: rounded tile on Apple's icon grid (824 of 1024
// points) with the usual soft shadow. iOS rounds the corners itself, macOS does not.
// swift make_mac_icon.swift <picture> <out.iconset>
import AppKit
import SwiftUI

let args = CommandLine.arguments
guard args.count == 3, let source = NSImage(contentsOfFile: args[1]),
      let picture = source.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fatalError("usage: make_mac_icon.swift <picture> <out.iconset>")
}
try FileManager.default.createDirectory(atPath: args[2], withIntermediateDirectories: true)

func write(pixels: Int, name: String) throws {
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = RoundedRectangle(cornerRadius: 185.4, style: .continuous).path(in: tile).cgPath
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 20 * scale,
                      color: CGColor(gray: 0, alpha: 0.3))
    context.addPath(shape)
    context.setFillColor(CGColor(gray: 0, alpha: 1))
    context.fillPath()
    context.restoreGState()
    context.addPath(shape)
    context.clip()
    context.draw(picture, in: tile)
    let png = NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: URL(fileURLWithPath: args[2]).appendingPathComponent(name))
}

for size in [16, 32, 128, 256, 512] {
    try write(pixels: size, name: "icon_\(size)x\(size).png")
    try write(pixels: size * 2, name: "icon_\(size)x\(size)@2x.png")
}
