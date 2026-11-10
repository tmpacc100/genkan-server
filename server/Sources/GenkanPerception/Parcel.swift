import CoreGraphics
import Foundation
import Vision

/// Packages left behind (design §6.5): the door area of an empty-porch reference frame is compared with
/// the frame a few seconds after the visitor walked away, and Vision's classifier must agree that what
/// changed looks like a parcel.
public struct ParcelDetector: Sendable {
    /// Door area as a normalised rect, top-left origin (drawn once in the app; the sim's default).
    public var roi = CGRect(x: 0.22, y: 0.50, width: 0.56, height: 0.50)
    /// Mean absolute luminance difference (0…255) inside the ROI that counts as "something changed".
    public var diffThreshold = 9.0
    public var labelThreshold = 0.15
    static let parcelLabels: Set<String> = ["cardboard_box", "carton", "box", "envelope", "paper_bag", "bag", "package", "shopping_bag",
                                            "container", "crate"]

    public init() {}

    public struct Verdict: Sendable, Equatable {
        public var left: Bool
        public var diff: Double
        public var label: String?
        public var confidence: Double
    }

    /// `courier`: the visitor was a courier, so a compact new object on the floor is most likely their parcel
    /// even when Vision cannot name it (it often reads cardboard as "material"). Otherwise a parcel label is
    /// required.
    public func check(reference: CGImage, now: CGImage, courier: Bool = false) async -> Verdict {
        let diff = Self.meanDiff(reference, now, roi: roi)
        guard diff >= diffThreshold, let changed = Self.changedRegion(reference, now, roi: roi) else {
            return Verdict(left: false, diff: diff, label: nil, confidence: 0)
        }
        // Classify only what changed: in a whole door-area crop the plant or the door wins every time.
        let (label, conf) = await Self.parcelLabel(now, roi: changed)
        let compact = changed.width * changed.height < 0.15 && changed.midY > roi.minY + roi.height * 0.4
        let left = conf >= labelThreshold || (courier && compact)
        return Verdict(left: left, diff: diff, label: label ?? (left ? "object" : nil), confidence: conf)
    }

    /// The dense core of what changed inside the ROI (normalised, top-left origin), padded by 25 %.
    /// Frames are smoothed first and the box is taken between the 10th and 90th percentile of changed
    /// pixels, so sensor noise and compression speckle do not stretch it over the whole door area.
    static func changedRegion(_ a: CGImage, _ b: CGImage, roi: CGRect, w: Int = 96, h: Int = 72) -> CGRect? {
        let x = smooth(gray(a, roi: roi, w: w, h: h), w: w, h: h), y = smooth(gray(b, roi: roi, w: w, h: h), w: w, h: h)
        guard x.count == y.count, !x.isEmpty else { return nil }
        let mx = x.reduce(0, +) / Double(x.count), my = y.reduce(0, +) / Double(y.count)
        var xs: [Int] = [], ys: [Int] = []
        for j in 0..<h {
            for i in 0..<w where abs((x[j * w + i] - mx) - (y[j * w + i] - my)) > 40 {
                xs.append(i)
                ys.append(j)   // bitmap memory starts at the top row
            }
        }
        guard xs.count >= (w * h) / 100 else { return nil }
        xs.sort(); ys.sort()
        let p = { (v: [Int], q: Double) in v[min(v.count - 1, Int(Double(v.count) * q))] }
        let minX = p(xs, 0.10), maxX = p(xs, 0.90), minY = p(ys, 0.10), maxY = p(ys, 0.90)
        guard maxX > minX, maxY > minY else { return nil }
        let bw = Double(maxX - minX + 1) / Double(w), bh = Double(maxY - minY + 1) / Double(h)
        let bx = Double(minX) / Double(w), by = Double(minY) / Double(h)
        let pad = 0.25
        var r = CGRect(x: roi.minX + (bx - bw * pad / 2) * roi.width, y: roi.minY + (by - bh * pad / 2) * roi.height,
                       width: bw * (1 + pad) * roi.width, height: bh * (1 + pad) * roi.height)
        r = r.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return r.isEmpty ? nil : r
    }

    /// 3×3 box blur.
    static func smooth(_ p: [UInt8], w: Int, h: Int) -> [Double] {
        guard p.count == w * h else { return [] }
        var out = [Double](repeating: 0, count: p.count)
        for j in 0..<h {
            for i in 0..<w {
                var sum = 0.0, n = 0.0
                for dj in -1...1 {
                    for di in -1...1 {
                        let jj = j + dj, ii = i + di
                        if jj >= 0, jj < h, ii >= 0, ii < w { sum += Double(p[jj * w + ii]); n += 1 }
                    }
                }
                out[j * w + i] = sum / n
            }
        }
        return out
    }

    static func gray(_ image: CGImage, roi: CGRect, w: Int = 96, h: Int = 72) -> [UInt8] {
        let rect = CGRect(x: roi.minX * Double(image.width), y: roi.minY * Double(image.height),
                          width: roi.width * Double(image.width), height: roi.height * Double(image.height)).integral
        guard let crop = image.cropping(to: rect),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return [] }
        ctx.interpolationQuality = .medium
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = ctx.data else { return [] }
        return Array(UnsafeBufferPointer(start: p.assumingMemoryBound(to: UInt8.self), count: w * h))
    }

    static func meanDiff(_ a: CGImage, _ b: CGImage, roi: CGRect) -> Double {
        let x = gray(a, roi: roi), y = gray(b, roi: roi)
        guard x.count == y.count, !x.isEmpty else { return 0 }
        // Normalise brightness first so a passing cloud does not look like a parcel.
        let mx = Double(x.reduce(0) { $0 + Int($1) }) / Double(x.count), my = Double(y.reduce(0) { $0 + Int($1) }) / Double(y.count)
        var sum = 0.0
        for i in x.indices { sum += abs((Double(x[i]) - mx) - (Double(y[i]) - my)) }
        return sum / Double(x.count)
    }

    static func parcelLabel(_ image: CGImage, roi: CGRect) async -> (String?, Double) {
        let rect = CGRect(x: roi.minX * Double(image.width), y: roi.minY * Double(image.height),
                          width: roi.width * Double(image.width), height: roi.height * Double(image.height)).integral
        guard let crop = image.cropping(to: rect), let obs = try? await ClassifyImageRequest().perform(on: crop) else { return (nil, 0) }
        let hits = obs.filter { parcelLabels.contains($0.identifier) }.sorted { $0.confidence > $1.confidence }
        guard let top = hits.first else { return (nil, 0) }
        return (top.identifier, Double(top.confidence))
    }

    /// Top classifier labels for diagnostics (tests, `genkanctl`).
    public static func labels(_ image: CGImage, roi: CGRect, top: Int = 8) async -> [(String, Double)] {
        let rect = CGRect(x: roi.minX * Double(image.width), y: roi.minY * Double(image.height),
                          width: roi.width * Double(image.width), height: roi.height * Double(image.height)).integral
        guard let crop = image.cropping(to: rect), let obs = try? await ClassifyImageRequest().perform(on: crop) else { return [] }
        return obs.sorted { $0.confidence > $1.confidence }.prefix(top).map { ($0.identifier, Double($0.confidence)) }
    }
}
