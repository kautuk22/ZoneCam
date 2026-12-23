import Foundation

/// What the photographer has fixed by hand. `nil` means the app decides.
struct ManualControls: Codable, Equatable {
    var shutter: Double?
    var iso: Double?
    var focus: Double?
    var kelvin: Double?
    var compensation: Double = 0

    var isFullManual: Bool { shutter != nil && iso != nil }
    var isFullAuto: Bool { shutter == nil && iso == nil }
}

/// What the camera hardware is doing right now.
struct ExposureReading: Equatable {
    var iso: Double = 100
    var duration: Double = 1.0 / 250
    /// Stops above (+) or below (−) the metered target.
    var offset: Double = 0
    var focus: Double = 0.5
    var kelvin: Double = 5500
}

struct ExposureLimits: Equatable {
    var iso: ClosedRange<Double> = 50...3200
    var duration: ClosedRange<Double> = (1.0 / 8000)...1
    /// Slowest shutter the app may pick by itself.
    var slowestAutomatic: Double = 1.0 / 15
}

struct ExposurePair: Equatable {
    var iso: Double
    var duration: Double
}

struct BracketFrame: Equatable {
    var ev: Double
    var exposure: ExposurePair
}

enum ExposureSolver {
    /// iOS has no shutter-priority or ISO-priority mode, so the app closes the loop itself:
    /// it reads the meter and moves whichever value is still automatic. It corrects a quarter at a time
    /// because the meter lags a few frames behind; larger steps make the exposure pulse.
    static func semiAutomatic(_ controls: ManualControls, reading: ExposureReading, limits: ExposureLimits) -> ExposurePair? {
        let total = reading.iso * reading.duration * pow(2, -reading.offset * 0.25)
        guard total.isFinite, total > 0 else { return nil }
        let next: ExposurePair
        switch (controls.shutter, controls.iso) {
        case let (shutter?, nil):
            let fixed = shutter.clamped(to: limits.duration)
            next = ExposurePair(iso: (total / fixed).clamped(to: limits.iso), duration: fixed)
        case let (nil, iso?):
            let fixed = iso.clamped(to: limits.iso)
            let slowest = max(limits.duration.lowerBound, min(limits.duration.upperBound, limits.slowestAutomatic))
            next = ExposurePair(iso: fixed, duration: (total / fixed).clamped(to: limits.duration.lowerBound...slowest))
        case let (shutter?, iso?):
            next = ExposurePair(iso: iso.clamped(to: limits.iso), duration: shutter.clamped(to: limits.duration))
        case (nil, nil):
            return nil
        }
        let change = abs(log2(next.iso / reading.iso)) + abs(log2(next.duration / reading.duration))
        return change < 0.02 ? nil : next
    }

    /// Darkest frame first. Shutter does the work; ISO only helps once shutter runs out of range.
    static func bracket(base: ExposurePair, frames: Int, step: Double, limits: ExposureLimits) -> [BracketFrame] {
        let middle = Double(frames - 1) / 2
        return (0..<frames).map { index in
            let ev = (Double(index) - middle) * step
            let wanted = base.duration * pow(2, ev)
            let duration = wanted.clamped(to: limits.duration)
            let iso = (base.iso * wanted / duration).clamped(to: limits.iso)
            return BracketFrame(ev: ev, exposure: ExposurePair(iso: iso, duration: duration))
        }
    }

    static func shutter(angle: Double, fps: Double) -> Double { angle / 360 / fps }
}

/// The stops shown on the ruler.
enum Ladder {
    private static let denominators: [Double] = [
        8000, 6400, 5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640, 500, 400, 320, 250, 200, 160,
        125, 100, 80, 60, 50, 40, 30, 25, 20, 15, 13, 10, 8, 6, 5, 4
    ]
    static let shutter: [Double] = denominators.map { 1 / $0 } + [0.3, 0.4, 0.5, 0.6, 0.8, 1]
    static let iso: [Double] = [
        25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600, 2000,
        2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800
    ]
    static let kelvin: [Double] = stride(from: 2500.0, through: 9000, by: 250).map { $0 }
    static let focus: [Double] = (0...40).map { Double($0) / 40 }
    static let compensation: [Double] = (-9...9).map { Double($0) / 3 }
    static let angle: [Double] = [22.5, 45, 90, 120, 144, 172.8, 180, 216, 270, 360]

    static func within(_ range: ClosedRange<Double>, _ values: [Double]) -> [Double] {
        let kept = values.filter { $0 >= range.lowerBound * 0.98 && $0 <= range.upperBound * 1.02 }
        return kept.isEmpty ? values : kept
    }

    static func nearestIndex(to value: Double, in values: [Double]) -> Int {
        values.indices.min { abs(values[$0] - value) < abs(values[$1] - value) } ?? 0
    }
}

enum Readout {
    static func shutter(_ seconds: Double) -> String {
        guard seconds > 0 else { return "–" }
        if seconds >= 0.29 { return String(format: "%.1fs", seconds) }
        let known = Ladder.shutter.map { 1 / $0 }
        let raw = 1 / seconds
        let nearest = known.min { abs(log2($0 / raw)) < abs(log2($1 / raw)) } ?? raw
        let shown = abs(log2(nearest / raw)) < 0.17 ? nearest : raw
        return "1/\(Int(shown.rounded()))"
    }

    static func iso(_ value: Double) -> String { "\(Int(value.rounded()))" }
    static func kelvin(_ value: Double) -> String { "\(Int((value / 50).rounded()) * 50) K" }
    static func focus(_ value: Double) -> String { String(format: "%.2f", value) }
    static func angle(_ value: Double) -> String {
        value == value.rounded() ? "\(Int(value))°" : String(format: "%.1f°", value)
    }
    static func ev(_ value: Double) -> String {
        if abs(value) < 0.05 { return "0.0" }
        return (value > 0 ? "+" : "−") + String(format: "%.1f", abs(value))
    }
    static func time(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds))
        return String(format: "%02d:%02d:%02d", whole / 3600, whole / 60 % 60, whole % 60)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
