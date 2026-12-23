// Package the original Overlap tile in Apple's 1x and 2x icon slots.
// The clipping path follows the white tile inside the 1254 pt presentation board.
import AppKit

let source = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])
guard let image = NSImage(contentsOf: source),
      let tile = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      tile.width == 1254, tile.height == 1254 else { fatalError("Expected the original Overlap PNG") }

// PNG-backed ICNS entries use a four-byte type and a big-endian length
// including the eight-byte header. This also works on headless builders.
func chunk(_ type: String, _ payload: Data) -> Data {
    var length = UInt32(payload.count + 8).bigEndian
    return Data(type.utf8) + withUnsafeBytes(of: &length) { Data($0) } + payload
}
var icons = Data()
for (size, types) in [(16, ["icp4", "ic11"]), (32, ["icp5", "ic12"]),
                      (128, ["ic07", "ic13"]), (256, ["ic08", "ic14"]), (512, ["ic09", "ic10"])] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!.cgContext
        let factor = CGFloat(pixels) / 1254
        context.scaleBy(x: factor, y: factor)
        context.addPath(CGPath(roundedRect: CGRect(x: 91, y: 92, width: 1068, height: 1064),
                               cornerWidth: 268, cornerHeight: 268, transform: nil))
        context.clip()
        context.interpolationQuality = .high
        context.draw(tile, in: CGRect(x: 0, y: 0, width: 1254, height: 1254))
        icons += chunk(types[scale - 1], bitmap.representation(using: .png, properties: [:])!)
    }
}
try chunk("icns", icons).write(to: output, options: .atomic)
guard let icon = NSImage(contentsOf: output),
      icon.representations.contains(where: { $0.pixelsWide == 1024 }) else {
    fatalError("Cannot read the packaged icon")
}
