import Foundation

/// The eleven zones, 0 (black) to X (white).
enum Zones {
    static let count = 11
    static let names = ["0", "I", "II", "III", "IV", "V", "VI", "VII", "VIII", "IX", "X"]

    /// Blue is nearly black, green is mid-grey, orange and red are about to blow out.
    static let colors: [SIMD3<Float>] = [
        [0.11, 0.16, 0.42], [0.14, 0.25, 0.56], [0.17, 0.17, 0.18], [0.27, 0.27, 0.29], [0.38, 0.38, 0.40],
        [0.25, 0.71, 0.55], [0.55, 0.55, 0.57], [0.66, 0.66, 0.68], [0.78, 0.78, 0.80],
        [1.00, 0.75, 0.30], [1.00, 0.35, 0.24]
    ]

    static func index(luma: Float) -> Int { min(count - 1, max(0, Int(luma * Float(count)))) }

    static func luma(_ r: Float, _ g: Float, _ b: Float) -> Float { 0.2126 * r + 0.7152 * g + 0.0722 * b }

    /// Colour cube (red varies fastest) that turns any picture into the zone map.
    static func colorCube(size: Int) -> Data {
        var values = [Float]()
        values.reserveCapacity(size * size * size * 4)
        let top = Float(size - 1)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let color = colors[index(luma: luma(Float(r) / top, Float(g) / top, Float(b) / top))]
                    values.append(contentsOf: [color.x, color.y, color.z, 1])
                }
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// A tone curve set by brightening or darkening each zone, in stops.
struct ZoneCurve: Codable, Equatable {
    var stops = [Double](repeating: 0, count: Zones.count)

    var isFlat: Bool { stops.allSatisfy { abs($0) < 0.001 } }

    /// Samples the curve from 0 to 1. It never runs backwards, so tones can't invert.
    func samples(_ count: Int) -> [Float] {
        var highest: Float = 0
        return (0..<count).map { step in
            let x = Double(step) / Double(count - 1)
            let position = x * Double(Zones.count - 1)
            let low = min(Int(position), Zones.count - 2)
            let t = position - Double(low)
            let smooth = t * t * (3 - 2 * t)
            let ev = stops[low] + (stops[low + 1] - stops[low]) * smooth
            highest = max(highest, Float(min(1, x * pow(2, ev / 2.2))))
            return highest
        }
    }

    /// RGB triples for Core Image's colour-curves filter.
    func curveData(_ count: Int = 256) -> Data {
        let triples = samples(count).flatMap { [$0, $0, $0] }
        return triples.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// Measurements taken from a small 8-bit RGBA copy of the frame.
struct FrameStatistics: Equatable {
    var histogram = [Float](repeating: 0, count: 64)
    /// Lowest and highest brightness in each column, for the video waveform.
    var waveform: [ClosedRange<Float>] = []
    var clipped: Float = 0
    var crushed: Float = 0

    init() {}

    init(rgba: [UInt8], width: Int, height: Int, columns: Int = 44) {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return }
        var bins = [Int](repeating: 0, count: 64)
        var low = [Float](repeating: 1, count: columns)
        var high = [Float](repeating: 0, count: columns)
        var clippedCount = 0, crushedCount = 0
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let r = rgba[i], g = rgba[i + 1], b = rgba[i + 2]
                let luma = Zones.luma(Float(r) / 255, Float(g) / 255, Float(b) / 255)
                bins[min(63, Int(luma * 64))] += 1
                if max(r, g, b) >= 253 { clippedCount += 1 }
                if max(r, g, b) <= 3 { crushedCount += 1 }
                let column = x * columns / width
                low[column] = min(low[column], luma)
                high[column] = max(high[column], luma)
            }
        }
        // The end bins hold every clipped pixel, so scale to the tallest bin between them.
        let peak = Float(max(1, bins[1..<63].max() ?? 1))
        histogram = bins.map { min(1, Float($0) / peak) }
        waveform = zip(low, high).map { min($0, $1)...max($0, $1) }
        clipped = Float(clippedCount) / Float(width * height)
        crushed = Float(crushedCount) / Float(width * height)
    }

    /// Variance of a Laplacian: low values mean no fine detail anywhere in the picture.
    static func sharpness(rgba: [UInt8], width: Int, height: Int) -> Double {
        guard width > 2, height > 2, rgba.count >= width * height * 4 else { return 0 }
        func gray(_ x: Int, _ y: Int) -> Double {
            let i = (y * width + x) * 4
            return Double(Zones.luma(Float(rgba[i]), Float(rgba[i + 1]), Float(rgba[i + 2])))
        }
        var sum = 0.0, squares = 0.0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let v = 4 * gray(x, y) - gray(x - 1, y) - gray(x + 1, y) - gray(x, y - 1) - gray(x, y + 1)
                sum += v
                squares += v * v
            }
        }
        let n = Double((width - 2) * (height - 2))
        return squares / n - (sum / n) * (sum / n)
    }
}
