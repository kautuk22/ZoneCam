import SwiftUI

/// Bracket size and spacing, with the shutter speed each frame will use.
struct BracketPanel: View {
    @EnvironmentObject private var camera: CameraEngine

    private var plan: [BracketFrame] {
        ExposureSolver.bracket(base: ExposurePair(iso: camera.reading.iso, duration: camera.reading.duration),
                               frames: camera.bracketCount, step: camera.bracketStep, limits: camera.limits)
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(Array(plan.enumerated()), id: \.offset) { index, frame in
                    VStack(spacing: 0) {
                        Text(Readout.ev(frame.ev)).font(.subheadline.monospacedDigit().weight(.semibold))
                        Text(Readout.shutter(frame.exposure.duration)).font(.caption2.monospacedDigit()).foregroundStyle(Theme.quiet)
                    }
                    .fontWidth(.condensed)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(camera.bracketFrame == index ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 4))
                    .overlay { if camera.bracketFrame == index { RoundedRectangle(cornerRadius: 4).stroke(Theme.manual, lineWidth: 2) } }
                }
            }
            HStack(spacing: 4) {
                ForEach([3, 5, 7], id: \.self) { count in
                    ToggleTile(title: "\(count) shots", isOn: camera.bracketCount == count) { camera.bracketCount = count }
                }
            }
            HStack(spacing: 4) {
                ForEach([0.5, 1, 1.5, 2], id: \.self) { step in
                    ToggleTile(title: String(format: step == step.rounded() ? "%.0f EV" : "%.1f EV", step), isOn: camera.bracketStep == step) { camera.bracketStep = step }
                }
            }
        }
        .disabled(camera.isCapturing)
    }
}

/// Stores two focus distances and glides between them.
struct FocusPullPanel: View {
    @EnvironmentObject private var camera: CameraEngine

    var body: some View {
        HStack(spacing: 4) {
            ForEach(0..<2, id: \.self) { index in
                let mark = camera.focusMarks[index], letter = index == 0 ? "A" : "B"
                ToggleTile(title: mark == nil ? "Set \(letter)" : "Focus to \(letter)", isOn: false) {
                    if mark == nil { camera.setFocusMark(index) } else { camera.pullFocus(to: index) }
                }
            }
            ToggleTile(title: "Clear", isOn: false) { camera.clearFocusMarks() }
                .disabled(camera.focusMarks.allSatisfy { $0 == nil })
        }
    }
}

struct HistogramView: View {
    let statistics: FrameStatistics

    var body: some View {
        Canvas { context, size in
            var shape = Path()
            shape.move(to: CGPoint(x: 0, y: size.height))
            for (index, value) in statistics.histogram.enumerated() {
                let x = size.width * CGFloat(index) / CGFloat(max(1, statistics.histogram.count - 1))
                shape.addLine(to: CGPoint(x: x, y: size.height * (1 - CGFloat(value) * 0.92)))
            }
            shape.addLine(to: CGPoint(x: size.width, y: size.height))
            shape.closeSubpath()
            context.fill(shape, with: .color(Theme.text.opacity(0.85)))
            if statistics.crushed > 0.01 { context.fill(Path(CGRect(x: 0, y: 0, width: 3, height: size.height)), with: .color(Theme.manual)) }
            if statistics.clipped > 0.01 { context.fill(Path(CGRect(x: size.width - 3, y: 0, width: 3, height: size.height)), with: .color(Theme.warning)) }
        }
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 4))
        .accessibilityLabel("Histogram")
    }
}

struct WaveformView: View {
    let columns: [ClosedRange<Float>]

    var body: some View {
        Canvas { context, size in
            guard !columns.isEmpty else { return }
            let gap = size.width / CGFloat(columns.count)
            for (index, range) in columns.enumerated() {
                let top = size.height * (1 - CGFloat(range.upperBound)), bottom = size.height * (1 - CGFloat(range.lowerBound))
                let color = range.upperBound > 0.98 ? Theme.warning : Theme.text
                context.fill(Path(CGRect(x: CGFloat(index) * gap, y: top, width: gap * 0.6, height: max(1, bottom - top))), with: .color(color.opacity(0.85)))
            }
        }
        .padding(2)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 4))
        .accessibilityLabel("Brightness waveform")
    }
}

/// Sound level for each microphone channel, from −60 to 0 dB.
struct AudioMeter: View {
    let levels: [Float]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(levels.prefix(2).enumerated()), id: \.offset) { _, level in
                VStack(spacing: 2) {
                    ForEach(0..<14, id: \.self) { row in
                        let threshold = Float(13 - row) / 14 * 60 - 60
                        Rectangle()
                            .fill(level > threshold ? (row < 1 ? Theme.record : row < 3 ? Theme.warning : Theme.text) : Theme.raised)
                            .frame(width: 10, height: 5)
                    }
                }
            }
        }
        .padding(levels.isEmpty ? 0 : 6)
        .background(Theme.scrim, in: RoundedRectangle(cornerRadius: 6))
        .allowsHitTesting(false)
        .accessibilityLabel("Sound level")
    }
}

struct ZoneKey: View {
    var body: some View {
        VStack(spacing: 0) {
            ForEach((0..<Zones.count).reversed(), id: \.self) { zone in
                Text(Zones.names[zone]).font(.caption2.weight(.semibold))
                    .foregroundStyle(zone < 5 ? .white : .black)
                    .frame(width: 28, height: 18)
                    .background(Color(zone: zone))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
    }
}

extension Color {
    init(zone: Int) {
        let color = Zones.colors[zone]
        self.init(red: Double(color.x), green: Double(color.y), blue: Double(color.z))
    }
}

struct GridLines: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        for part in [1.0 / 3, 2.0 / 3] {
            path.move(to: CGPoint(x: rect.width * part, y: 0))
            path.addLine(to: CGPoint(x: rect.width * part, y: rect.height))
            path.move(to: CGPoint(x: 0, y: rect.height * part))
            path.addLine(to: CGPoint(x: rect.width, y: rect.height * part))
        }
        return path
    }
}
