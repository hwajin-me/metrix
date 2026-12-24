// Run from the repository root with swift scripts/render-icon.swift.
// One vector silhouette for Icon Composer and the template in Settings.
// The system supplies the outer mask, glass and appearance variants.
import CoreGraphics
import Foundation
import ImageIO

func bubble(side: Int) throws -> Data {
    let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(side) / 1024
    context.translateBy(x: 0, y: CGFloat(side))
    context.scaleBy(x: scale, y: -scale)
    let path = CGMutablePath()
    // 176 pt radius, with a soft transition where the tail meets the body.
    path.move(to: CGPoint(x: 338, y: 202))
    path.addLine(to: CGPoint(x: 686, y: 202))
    path.addCurve(to: CGPoint(x: 862, y: 378), control1: CGPoint(x: 783.2, y: 202), control2: CGPoint(x: 862, y: 280.8))
    path.addLine(to: CGPoint(x: 862, y: 546))
    path.addCurve(to: CGPoint(x: 686, y: 722), control1: CGPoint(x: 862, y: 643.2), control2: CGPoint(x: 783.2, y: 722))
    path.addLine(to: CGPoint(x: 466, y: 722))
    path.addCurve(to: CGPoint(x: 257, y: 841), control1: CGPoint(x: 418, y: 766), control2: CGPoint(x: 330, y: 821))
    path.addCurve(to: CGPoint(x: 248, y: 827), control1: CGPoint(x: 247, y: 844), control2: CGPoint(x: 241, y: 835))
    path.addCurve(to: CGPoint(x: 298, y: 717), control1: CGPoint(x: 279, y: 787), control2: CGPoint(x: 294, y: 750))
    path.addCurve(to: CGPoint(x: 162, y: 546), control1: CGPoint(x: 220, y: 699), control2: CGPoint(x: 162, y: 629))
    path.addLine(to: CGPoint(x: 162, y: 378))
    path.addCurve(to: CGPoint(x: 338, y: 202), control1: CGPoint(x: 162, y: 280.8), control2: CGPoint(x: 240.8, y: 202))
    path.closeSubpath()
    context.addPath(path)
    context.setFillColor(gray: 1, alpha: 1)
    context.fillPath()
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    return output as Data
}

let root = URL(fileURLWithPath: "Metrix", isDirectory: true)
let alternates = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("AppIcons"),
                                                             includingPropertiesForKeys: nil)
let glyph = try bubble(side: 1024)
for folder in [root.appendingPathComponent("MetrixPrimary.icon")] + alternates where folder.pathExtension == "icon" {
    try glyph.write(to: folder.appendingPathComponent("Assets/glyph.png"), options: .atomic)
}
try bubble(side: 256).write(to: root.appendingPathComponent("Assets.xcassets/AppIconGlyph.imageset/AppIconGlyph.png"), options: .atomic)
