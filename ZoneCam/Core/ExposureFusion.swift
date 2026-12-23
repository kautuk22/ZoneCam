import Dispatch
import Foundation

/// Merges a bracket into one picture by exposure fusion (Mertens, Kautz and Van Reeth, 2007).
/// Each frame contributes most where it is well exposed; blending happens per level of a
/// Laplacian pyramid, which avoids visible seams. Frames are added one at a time, so memory
/// use does not grow with the size of the bracket.
final class ExposureFusion {
    struct Plane {
        var width: Int
        var height: Int
        var values: [Float]

        init(width: Int, height: Int) {
            self.width = width
            self.height = height
            values = [Float](repeating: 0, count: width * height)
        }
    }

    let width: Int
    let height: Int
    private let levels: Int
    private var totals: [[Plane]]
    private var weightTotals: [Plane]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        levels = max(1, Int(log2(Double(max(2, min(width, height))))) - 2)
        var sizes = [Plane(width: width, height: height)]
        for _ in 1..<max(2, levels) where sizes.count < levels {
            let last = sizes[sizes.count - 1]
            sizes.append(Plane(width: (last.width + 1) / 2, height: (last.height + 1) / 2))
        }
        weightTotals = sizes
        totals = [sizes, sizes, sizes]
    }

    /// Adds one frame as interleaved 16-bit RGBA.
    func add(rgba: [UInt16]) {
        precondition(rgba.count >= width * height * 4)
        let weights = Self.gaussianPyramid(weightPlane(rgba), levels: levels)
        for level in 0..<levels { Self.accumulate(&weightTotals[level], weights[level], nil) }
        for channel in 0..<3 {
            var current = Plane(width: width, height: height)
            Self.rows(height, &current.values, stride: width) { y, out in
                for x in 0..<self.width { out[x] = Float(rgba[(y * self.width + x) * 4 + channel]) / 65535 }
            }
            for level in 0..<levels {
                if level == levels - 1 {
                    Self.accumulate(&totals[channel][level], current, weights[level])
                } else {
                    let smaller = Self.down(current)
                    let blurred = Self.up(smaller, width: current.width, height: current.height)
                    let w = current.width
                    Self.rows(current.height, &current.values, stride: w) { y, out in
                        for x in 0..<w { out[x] -= blurred.values[y * w + x] }
                    }
                    Self.accumulate(&totals[channel][level], current, weights[level])
                    current = smaller
                }
            }
        }
    }

    /// Interleaved RGBA, 0 to 1.
    func result() -> [Float] {
        var output = [Float](repeating: 1, count: width * height * 4)
        for channel in 0..<3 {
            var image = normalized(channel, levels - 1)
            for level in stride(from: levels - 2, through: 0, by: -1) {
                var detail = normalized(channel, level)
                let base = Self.up(image, width: detail.width, height: detail.height)
                let w = detail.width
                Self.rows(detail.height, &detail.values, stride: w) { y, out in
                    for x in 0..<w { out[x] += base.values[y * w + x] }
                }
                image = detail
            }
            let w = width
            Self.rows(height, &output, stride: w * 4) { y, out in
                for x in 0..<w { out[x * 4 + channel] = min(1, max(0, image.values[y * w + x])) }
            }
        }
        return output
    }

    private func normalized(_ channel: Int, _ level: Int) -> Plane {
        var plane = totals[channel][level]
        let weights = weightTotals[level]
        let w = plane.width
        Self.rows(plane.height, &plane.values, stride: w) { y, out in
            for x in 0..<w { out[x] /= max(1e-9, weights.values[y * w + x]) }
        }
        return plane
    }

    private func weightPlane(_ rgba: [UInt16]) -> Plane {
        var plane = Plane(width: width, height: height)
        let w = width, h = height
        Self.rows(h, &plane.values, stride: w) { y, out in
            func gray(_ x: Int, _ y: Int) -> Float {
                let i = (y * w + x) * 4
                return (Float(rgba[i]) + Float(rgba[i + 1]) + Float(rgba[i + 2])) / 196605
            }
            func exposed(_ v: Float) -> Float { exp(-(v - 0.5) * (v - 0.5) / 0.08) }
            for x in 0..<w {
                let i = (y * w + x) * 4
                let r = Float(rgba[i]) / 65535, g = Float(rgba[i + 1]) / 65535, b = Float(rgba[i + 2]) / 65535
                let mean = (r + g + b) / 3
                let dr = r - mean, dg = g - mean, db = b - mean
                let variance: Float = (dr * dr + dg * dg + db * db) / 3
                let sides: Float = gray(max(0, x - 1), y) + gray(min(w - 1, x + 1), y)
                let ends: Float = gray(x, max(0, y - 1)) + gray(x, min(h - 1, y + 1))
                let contrast: Float = abs(4 * mean - sides - ends)
                let detail: Float = (contrast + 0.05) * (variance.squareRoot() + 0.05)
                let exposure: Float = exposed(r) * exposed(g) * exposed(b)
                out[x] = detail * exposure + 1e-7
            }
        }
        return plane
    }

    // MARK: Pyramid steps

    private static func gaussianPyramid(_ plane: Plane, levels: Int) -> [Plane] {
        var pyramid = [plane]
        while pyramid.count < levels { pyramid.append(down(pyramid[pyramid.count - 1])) }
        return pyramid
    }

    static func down(_ source: Plane) -> Plane {
        let w = source.width, h = source.height, halfW = (w + 1) / 2, halfH = (h + 1) / 2
        var narrow = Plane(width: halfW, height: h)
        rows(h, &narrow.values, stride: halfW) { y, out in
            let row = y * w
            func at(_ x: Int) -> Float { source.values[row + min(w - 1, max(0, x))] }
            for x in 0..<halfW {
                let c = x * 2
                let outer: Float = at(c - 2) + at(c + 2)
                let inner: Float = at(c - 1) + at(c + 1)
                out[x] = (outer + 4 * inner + 6 * at(c)) / 16
            }
        }
        var result = Plane(width: halfW, height: halfH)
        rows(halfH, &result.values, stride: halfW) { y, out in
            func row(_ offset: Int) -> Int { min(h - 1, max(0, y * 2 + offset)) * halfW }
            let a = row(-2), b = row(-1), c = row(0), d = row(1), e = row(2)
            for x in 0..<halfW {
                let outer = narrow.values[a + x] + narrow.values[e + x]
                let inner = narrow.values[b + x] + narrow.values[d + x]
                out[x] = (outer + 4 * inner + 6 * narrow.values[c + x]) / 16
            }
        }
        return result
    }

    static func up(_ source: Plane, width: Int, height: Int) -> Plane {
        let w = source.width, h = source.height
        var tall = Plane(width: w, height: height)
        rows(height, &tall.values, stride: w) { y, out in
            let c = y / 2
            let here = min(h - 1, c) * w, next = min(h - 1, c + 1) * w, previous = max(0, c - 1) * w
            for x in 0..<w {
                out[x] = y % 2 == 0
                    ? (source.values[previous + x] + 6 * source.values[here + x] + source.values[next + x]) / 8
                    : (source.values[here + x] + source.values[next + x]) / 2
            }
        }
        var result = Plane(width: width, height: height)
        rows(height, &result.values, stride: width) { y, out in
            let row = y * w
            for x in 0..<width {
                let c = x / 2
                let here = tall.values[row + min(w - 1, c)], next = tall.values[row + min(w - 1, c + 1)]
                out[x] = x % 2 == 0 ? (tall.values[row + max(0, c - 1)] + 6 * here + next) / 8 : (here + next) / 2
            }
        }
        return result
    }

    private static func accumulate(_ total: inout Plane, _ plane: Plane, _ weight: Plane?) {
        let w = plane.width
        rows(plane.height, &total.values, stride: w) { y, out in
            let row = y * w
            if let weight {
                for x in 0..<w { out[x] += plane.values[row + x] * weight.values[row + x] }
            } else {
                for x in 0..<w { out[x] += plane.values[row + x] }
            }
        }
    }

    /// Runs `body` for every row, spread over the processor's cores.
    private static func rows(_ count: Int, _ values: inout [Float], stride: Int, _ body: (Int, UnsafeMutablePointer<Float>) -> Void) {
        values.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let chunk = 32
            DispatchQueue.concurrentPerform(iterations: (count + chunk - 1) / chunk) { part in
                for y in (part * chunk)..<min(count, (part + 1) * chunk) { body(y, base + y * stride) }
            }
        }
    }
}
