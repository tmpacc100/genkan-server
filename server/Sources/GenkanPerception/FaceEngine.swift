import CoreGraphics
import CoreML
import Foundation
import ImageIO
import Vision

/// One face seen in one frame: the aligned 112×112 chip, its SFace embedding and a quality score.
public struct FaceSighting: Sendable {
    public var embedding: [Float]
    /// Face width in source pixels; tiny faces are not worth matching.
    public var faceWidth: Double
    /// Vision's capture quality when available (0…1).
    public var quality: Double
    /// JPEG of the aligned chip, kept locally for the 「人」 screen. Never leaves the Mac.
    public var chipJPEG: Data?
}

public enum FaceEngineError: Error, Sendable { case modelMissing(String), compileFailed(String) }

/// Face pipeline (design §6.1 with the §0.8.7 face-chip step): face rectangle → crop 2.2× the box →
/// resample to 400×400 → rev-4 landmarks on the chip → similarity warp to 112×112 → SFace fp16 → L2-normalised
/// 128-d embedding. Runs entirely on this Mac.
public final class FaceEngine: @unchecked Sendable {
    private let model: MLModel
    private let constraint: MLImageConstraint
    private let lock = NSLock()

    /// SFace's ArcFace-style alignment template (112×112, top-left origin): eyes, nose tip, mouth corners.
    static let template: [CGPoint] = [CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
                                      CGPoint(x: 56.0252, y: 71.7366), CGPoint(x: 41.5493, y: 92.3655),
                                      CGPoint(x: 70.7299, y: 92.2041)]

    /// Loads the model, compiling `models/SFace_fp16.mlpackage` once into `cacheDir`. A cached copy that no
    /// longer loads (macOS prunes files in the temp folder one by one after 3 days, leaving a partial
    /// `.mlmodelc`) is compiled again.
    public init(package: URL, cacheDir: URL) throws {
        let compiled = cacheDir.appending(path: "SFace_fp16.mlmodelc")
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .all
        if FileManager.default.fileExists(atPath: compiled.path),
           let cached = try? MLModel(contentsOf: compiled, configuration: cfg) {
            model = cached
        } else {
            try Self.compile(package, to: compiled)
            model = try MLModel(contentsOf: compiled, configuration: cfg)
        }
        guard let c = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
            throw FaceEngineError.compileFailed("no image input")
        }
        constraint = c
    }

    static func compile(_ package: URL, to compiled: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: package.path) else { throw FaceEngineError.modelMissing(package.path) }
        try fm.createDirectory(at: compiled.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = try MLModel.compileModel(at: package)
        try? fm.removeItem(at: compiled)
        try fm.moveItem(at: tmp, to: compiled)
    }

    public static func decode(_ data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public static func load(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    /// The largest face in the frame, or nil when there is none worth matching.
    public func observe(_ image: CGImage, minFaceWidth: Double = 20) async -> FaceSighting? {
        let w = Double(image.width)
        var chip: CGImage?, points: [CGPoint]?
        var faceWidth = 0.0
        var found: (image: CGImage, face: FaceObservation, minWidth: Double)?
        if let faces = try? await DetectFaceRectanglesRequest().perform(on: image),
           let face = faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }) {
            let box = face.boundingBox.cgRect
            faceWidth = box.width * w
            found = (image, face, minFaceWidth)
            if faceWidth >= minFaceWidth, let c = Self.chip(image, box: box), let p = await Self.fivePoints(c) {
                chip = c
                points = p
            }
        }
        // Second stage for small or dim faces (an 896-px stream, evening light): find the person, upscale
        // their head region and look for the face there.
        if chip == nil, let head = await Self.headRegion(image),
           let faces = try? await DetectFaceRectanglesRequest().perform(on: head.image),
           let face = faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }) {
            let box = face.boundingBox.cgRect
            faceWidth = box.width * head.sourceWidth
            found = (head.image, face, minFaceWidth * 0.75)
            if faceWidth >= minFaceWidth * 0.75, let c = Self.chip(head.image, box: box), let p = await Self.fivePoints(c) {
                chip = c
                points = p
            }
        }
        // Last resort: the landmark pass on the chip detects the face again, and for a dim face only ~30 px wide
        // that re-detection depends on the chip (an M1 finds nothing on the evening test frame, an M5 does).
        // Take the landmarks on the frame the face was found in, given that face, and map them into the chip.
        if chip == nil, let found, faceWidth >= found.minWidth,
           let rect = Self.chipRect(found.image, box: found.face.boundingBox.cgRect),
           let c = Self.chip(found.image, rect: rect),
           let p = await Self.fivePoints(found.image, face: found.face, into: rect, chipSize: Double(c.width)) {
            chip = c
            points = p
        }
        guard let chip, let points else { return nil }
        guard let aligned = Self.align(chip, points) else { return nil }
        guard let embedding = embed(aligned) else { return nil }
        var quality = 0.5
        if let q = try? await DetectFaceCaptureQualityRequest().perform(on: chip).first?.captureQuality?.score { quality = Double(q) }
        return FaceSighting(embedding: embedding, faceWidth: faceWidth, quality: quality, chipJPEG: Self.jpeg(aligned))
    }

    func embed(_ aligned: CGImage) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard let fv = try? MLFeatureValue(cgImage: aligned, constraint: constraint, options: nil),
              let out = try? model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["image": fv])),
              let arr = out.featureValue(for: "embedding")?.multiArrayValue else { return nil }
        var v = (0..<arr.count).map { Float(truncating: arr[$0]) }
        let n = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard n > 0 else { return nil }
        v = v.map { $0 / n }
        return v
    }

    /// The upper part of the largest person, square, upscaled to 480 px; `sourceWidth` is its width in
    /// source pixels (to report face sizes in frame pixels).
    static func headRegion(_ image: CGImage) async -> (image: CGImage, sourceWidth: Double)? {
        var request = DetectHumanRectanglesRequest()
        request.upperBodyOnly = false
        guard let people = try? await request.perform(on: image),
              let p = people.max(by: { $0.boundingBox.width * $0.boundingBox.height < $1.boundingBox.width * $1.boundingBox.height })
        else { return nil }
        let w = Double(image.width), h = Double(image.height)
        let b = p.boundingBox.cgRect
        let top = (1 - (b.origin.y + b.height)) * h
        let side = max(b.width * w, b.height * h * 0.32)
        let cx = (b.origin.x + b.width / 2) * w
        let rect = CGRect(x: cx - side / 2, y: top - side * 0.1, width: side, height: side).integral
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard rect.width >= 16, let crop = image.cropping(to: rect), let up = render(crop, size: 480) else { return nil }
        return (up, rect.width)
    }

    /// Crop 2.2× the face box (square, top-left origin) and resample to 400×400 so landmarks work on
    /// the 60–80 px faces a doorbell frame contains.
    static func chip(_ image: CGImage, box: CGRect) -> CGImage? {
        guard let rect = chipRect(image, box: box) else { return nil }
        return chip(image, rect: rect)
    }

    /// The chip's source rectangle in image pixels (top-left origin), or nil when it falls outside the image.
    static func chipRect(_ image: CGImage, box: CGRect) -> CGRect? {
        let w = Double(image.width), h = Double(image.height)
        let cx = (box.origin.x + box.width / 2) * w
        let cy = (1 - (box.origin.y + box.height / 2)) * h
        let side = max(box.width * w, box.height * h) * 2.2
        let rect = CGRect(x: cx - side / 2, y: cy - side / 2, width: side, height: side).integral
            .intersection(CGRect(x: 0, y: 0, width: w, height: h))
        return rect.isEmpty ? nil : rect
    }

    static func chip(_ image: CGImage, rect: CGRect) -> CGImage? {
        guard let crop = image.cropping(to: rect) else { return nil }
        return render(crop, size: 400)
    }

    static func render(_ image: CGImage, size: Int) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()
    }

    /// Eyes (sorted by x), nose tip (lowest nose-crest point) and outer mouth corners, top-left origin.
    static func fivePoints(_ image: CGImage) async -> [CGPoint]? {
        guard let faces = try? await DetectFaceLandmarksRequest().perform(on: image),
              let f = faces.max(by: { $0.boundingBox.width < $1.boundingBox.width }), let lm = f.landmarks else { return nil }
        return fivePoints(lm, size: CGSize(width: image.width, height: image.height))
    }

    /// The same five points for a face already found in `image`, mapped from `rect` (image pixels, top-left
    /// origin) into a `chipSize`-pixel square chip cut from that rectangle.
    static func fivePoints(_ image: CGImage, face: FaceObservation, into rect: CGRect, chipSize: Double) async -> [CGPoint]? {
        var request = DetectFaceLandmarksRequest()
        request.inputFaceObservations = [face]
        guard let f = try? await request.perform(on: image).first, let lm = f.landmarks,
              let p = fivePoints(lm, size: CGSize(width: image.width, height: image.height)) else { return nil }
        let sx = chipSize / rect.width, sy = chipSize / rect.height
        return p.map { CGPoint(x: ($0.x - rect.minX) * sx, y: ($0.y - rect.minY) * sy) }
    }

    static func fivePoints(_ lm: FaceObservation.Landmarks2D, size: CGSize) -> [CGPoint]? {
        guard let p1 = lm.leftPupil.pointsInImageCoordinates(size, origin: .upperLeft).first,
              let p2 = lm.rightPupil.pointsInImageCoordinates(size, origin: .upperLeft).first else { return nil }
        let eyes = [p1, p2].sorted { $0.x < $1.x }
        let lips = lm.outerLips.pointsInImageCoordinates(size, origin: .upperLeft)
        guard let ml = lips.min(by: { $0.x < $1.x }), let mr = lips.max(by: { $0.x < $1.x }) else { return nil }
        let crest = lm.noseCrest.pointsInImageCoordinates(size, origin: .upperLeft)
        let nose = lm.nose.pointsInImageCoordinates(size, origin: .upperLeft)
        guard let tip = crest.max(by: { $0.y < $1.y }) ?? nose.first else { return nil }
        return [eyes[0], eyes[1], tip, ml, mr]
    }

    /// Least-squares similarity transform (no reflection) from `src` to `dst`: x' = a·x − b·y + tx, y' = b·x + a·y + ty.
    static func similarity(_ src: [CGPoint], _ dst: [CGPoint]) -> (a: Double, b: Double, tx: Double, ty: Double) {
        let n = Double(src.count)
        let sx = src.map { Double($0.x) }.reduce(0, +) / n, sy = src.map { Double($0.y) }.reduce(0, +) / n
        let dx = dst.map { Double($0.x) }.reduce(0, +) / n, dy = dst.map { Double($0.y) }.reduce(0, +) / n
        var num1 = 0.0, num2 = 0.0, den = 0.0
        for (s, d) in zip(src, dst) {
            let x = Double(s.x) - sx, y = Double(s.y) - sy, u = Double(d.x) - dx, v = Double(d.y) - dy
            num1 += x * u + y * v
            num2 += x * v - y * u
            den += x * x + y * y
        }
        let a = num1 / den, b = num2 / den
        return (a, b, dx - (a * sx - b * sy), dy - (b * sx + a * sy))
    }

    static func align(_ image: CGImage, _ points: [CGPoint]) -> CGImage? {
        let t = similarity(points, template)
        guard let ctx = CGContext(data: nil, width: 112, height: 112, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        // The transform maps top-left image coordinates to top-left chip coordinates; CoreGraphics draws
        // with a lower-left origin, so flip on the way in and out.
        let m = CGAffineTransform(a: t.a, b: t.b, c: -t.b, d: t.a, tx: t.tx, ty: t.ty)
        let flipIn = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: Double(image.height))
        let flipOut = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 112)
        ctx.concatenate(flipIn.concatenating(m).concatenating(flipOut))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return data as Data
    }
}

@inlinable public func cosine(_ a: [Float], _ b: [Float]) -> Double {
    Double(zip(a, b).reduce(Float(0)) { $0 + $1.0 * $1.1 })
}
