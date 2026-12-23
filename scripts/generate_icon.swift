import CoreGraphics
import Foundation
import ImageIO

guard CommandLine.arguments.count >= 4 else {
    fputs("Usage: generate_icon <mac_source.jpg> <output.icns> <ios_source.jpg> [ios_output_1024.png]\n", stderr)
    exit(1)
}

let macSourcePath = CommandLine.arguments[1]
let outputICNSPath = CommandLine.arguments[2]
let iosSourcePath = CommandLine.arguments[3]
let iosOutputPNGPath = CommandLine.arguments.count >= 5 ? CommandLine.arguments[4] : nil

func loadCGImage(at path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

/// Renders the user's crisp monochrome Arched Door icon into a macOS Sonoma/Sequoia warm-paper squircle.
func renderMacIconPNG(source: CGImage, pixelSize: Int) -> Data? {
    let size = CGFloat(pixelSize)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.interpolationQuality = .high

    // Standard macOS Big Sur / Sequoia icon inset + squircle corner
    let inset = size * 0.095
    let squircleRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let corner = squircleRect.width * 0.225
    let squircle = CGPath(roundedRect: squircleRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    // Subtle soft drop shadow for dock depth
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -size * 0.015),
        blur: size * 0.03,
        color: CGColor(red: 0.08, green: 0.08, blue: 0.07, alpha: 0.18)
    )
    ctx.setFillColor(CGColor(red: 0.980, green: 0.976, blue: 0.965, alpha: 1.0)) // #FAF9F6 warm paper
    ctx.addPath(squircle)
    ctx.fillPath()
    ctx.restoreGState()

    // Clip inside squircle and draw source artwork with multiply blend so white background merges seamlessly
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    let pad = squircleRect.width * 0.11
    let artRect = squircleRect.insetBy(dx: pad, dy: pad)
    ctx.setBlendMode(.multiply)
    ctx.draw(source, in: artRect)
    ctx.restoreGState()

    // Crisp hairline border matching warm-paper stationery theme
    ctx.saveGState()
    ctx.setStrokeColor(CGColor(red: 0.85, green: 0.83, blue: 0.79, alpha: 1.0))
    ctx.setLineWidth(max(1.0, size * 0.008))
    ctx.addPath(squircle)
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else { return nil }
    let mutableData = CFDataCreateMutable(nil, 0)!
    guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutableData as Data
}

/// Renders the user's crisp Black Sesame seed onto a full-bleed opaque 1024x1024 warm-paper iOS AppIcon (iOS applies its own mask).
func renderIOSIconPNG(source: CGImage, pixelSize: Int = 1024) -> Data? {
    let size = CGFloat(pixelSize)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    ) else { return nil }

    ctx.interpolationQuality = .high
    // Opaque warm-paper #FAF9F6 background (iOS AppIcons must be opaque without transparency)
    ctx.setFillColor(CGColor(red: 0.980, green: 0.976, blue: 0.965, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))

    let pad = size * 0.13
    let artRect = CGRect(x: pad, y: pad, width: size - pad * 2, height: size - pad * 2)
    ctx.setBlendMode(.multiply)
    ctx.draw(source, in: artRect)

    guard let cgImage = ctx.makeImage() else { return nil }
    let mutableData = CFDataCreateMutable(nil, 0)!
    guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(dest, cgImage, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return mutableData as Data
}

guard let macSource = loadCGImage(at: macSourcePath) else {
    fputs("Failed to load macOS icon source at \(macSourcePath)\n", stderr)
    exit(1)
}

let entries: [(osType: String, pixels: Int)] = [
    ("icp4", 16), ("ic11", 32), ("icp5", 32), ("ic12", 64),
    ("ic07", 128), ("ic13", 256), ("ic08", 256), ("ic14", 512),
    ("ic09", 512), ("ic10", 1024)
]

var chunksData = Data()
for entry in entries {
    guard let png = renderMacIconPNG(source: macSource, pixelSize: entry.pixels) else { continue }
    chunksData.append(contentsOf: entry.osType.utf8)
    var chunkLenBE = UInt32(8 + png.count).bigEndian
    chunksData.append(Data(bytes: &chunkLenBE, count: 4))
    chunksData.append(png)
}

var icnsData = Data()
icnsData.append(contentsOf: "icns".utf8)
var totalLenBE = UInt32(8 + chunksData.count).bigEndian
icnsData.append(Data(bytes: &totalLenBE, count: 4))
icnsData.append(chunksData)
try icnsData.write(to: URL(fileURLWithPath: outputICNSPath))

if let iosOut = iosOutputPNGPath, let iosSource = loadCGImage(at: iosSourcePath),
   let iosPNG = renderIOSIconPNG(source: iosSource, pixelSize: 1024) {
    try iosPNG.write(to: URL(fileURLWithPath: iosOut))
}
