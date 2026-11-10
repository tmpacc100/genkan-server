import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO

/// Renders the simulated doorbell camera from still frames: crossfades between shots, a slow push-in,
/// sensor noise and a Reolink-style timestamp overlay. Output is BGRA bytes for ffmpeg.
public final class SceneRenderer: @unchecked Sendable {
    public let width: Int
    public let height: Int
    private let ci = CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    private var stills: [String: CIImage] = [:]
    private let stillsDir: URL
    private let lock = NSLock()
    private var current = "plate_day"
    private var previous: String?
    private var shotStart: Double = 0
    private var fadeDuration: Double = 0
    private var frameIndex = 0
    private let ctx: CGContext
    private let timeFormatter: DateFormatter

    public init(stillsDir: URL, width: Int = 896, height: Int = 672) {
        self.stillsDir = stillsDir
        self.width = width
        self.height = height
        ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                        space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.timeZone = TimeZone(identifier: "Asia/Tokyo")
        timeFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    }

    /// The plate for a scenario ("day" / "evening").
    public func plateName(_ plate: String) -> String { plate == "evening" ? "plate_evening" : "plate_day" }

    public func setShot(_ name: String, fade: Double, at t: Double) {
        lock.withLock {
            guard name != current else { return }
            previous = current
            current = name
            shotStart = t
            fadeDuration = max(0, fade)
        }
    }

    public var currentShot: String { lock.withLock { current } }

    private func image(_ name: String) -> CIImage {
        if let hit = stills[name] { return hit }
        let url = stillsDir.appending(path: "\(name).jpg")
        var img = CIImage(contentsOf: url) ?? CIImage(color: CIColor(red: 0.2, green: 0.2, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        let sx = CGFloat(width) / img.extent.width, sy = CGFloat(height) / img.extent.height
        img = img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        stills[name] = img
        return img
    }

    /// Render one frame into BGRA bytes.
    public func render(at t: Double, wall: Date) -> Data {
        let (cur, prev, start, fade) = lock.withLock { (current, previous, shotStart, fadeDuration) }
        frameIndex += 1
        let age = t - start
        // A doorbell camera is fixed: a constant 2 % crop (room for the sub-pixel shake), never a push-in,
        // or an empty porch would never line up with itself for the parcel check.
        let zoom = 1.02
        var frame = pushIn(image(cur), zoom: zoom)
        if let prev, age < fade {
            let alpha = max(0, min(1, age / fade))
            let old = pushIn(image(prev), zoom: zoom)
            if let blend = CIFilter(name: "CIDissolveTransition") {
                blend.setValue(old, forKey: kCIInputImageKey)
                blend.setValue(frame, forKey: kCIInputTargetImageKey)
                blend.setValue(alpha, forKey: kCIInputTimeKey)
                frame = blend.outputImage ?? frame
            }
        }
        frame = addNoise(frame)
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        if let cg = ci.createCGImage(frame, from: rect) {
            ctx.draw(cg, in: rect)
        }
        drawOSD(wall)
        guard let data = ctx.data else { return Data(count: width * height * 4) }
        return Data(bytes: data, count: width * height * 4)
    }

    private func pushIn(_ img: CIImage, zoom: Double) -> CIImage {
        let w = CGFloat(width), h = CGFloat(height), z = CGFloat(zoom)
        let t = CGAffineTransform(translationX: -w / 2, y: -h / 2).concatenating(CGAffineTransform(scaleX: z, y: z))
            .concatenating(CGAffineTransform(translationX: w / 2, y: h / 2))
        return img.transformed(by: t).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    private func addNoise(_ img: CIImage) -> CIImage {
        guard let noise = CIFilter(name: "CIRandomGenerator")?.outputImage else { return img }
        let shifted = noise.transformed(by: CGAffineTransform(translationX: CGFloat(frameIndex % 97) * 3, y: CGFloat(frameIndex % 89) * 5))
        let gray = shifted.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.02, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0.02, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: 0.02, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            "inputBiasVector": CIVector(x: -0.01, y: -0.01, z: -0.01, w: 0),
        ])
        return gray.applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: img])
            .cropped(to: img.extent)
    }

    private func drawOSD(_ wall: Date) {
        let text = timeFormatter.string(from: wall)
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 20, nil)
        for (dx, dy, white) in [(1.5, -1.5, false), (0.0, 0.0, true)] {
            let color = white ? CGColor(red: 1, green: 1, blue: 1, alpha: 0.95) : CGColor(red: 0, green: 0, blue: 0, alpha: 0.6)
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 18 + dx, y: CGFloat(height) - 34 + dy)
            CTLineDraw(line, ctx)
        }
        let label = NSAttributedString(string: "FRONT DOOR · SIM", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 15, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 0.85),
        ])
        ctx.textPosition = CGPoint(x: CGFloat(width) - 170, y: 18)
        CTLineDraw(CTLineCreateWithAttributedString(label), ctx)
    }

    /// The current frame as JPEG (for the sim's `snap` and thumbnails).
    public func jpeg(at t: Double, wall: Date) -> Data? {
        _ = render(at: t, wall: wall)
        guard let cg = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(dest)
        return out as Data
    }
}
