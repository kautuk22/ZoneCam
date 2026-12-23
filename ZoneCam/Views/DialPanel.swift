import SwiftUI

/// The setting currently on the ruler.
enum Dial: String, CaseIterable, Identifiable {
    case shutter, iso, compensation, focus, white
    var id: String { rawValue }
}

/// Five readouts and a ruler for whichever one is selected.
struct DialPanel: View {
    @EnvironmentObject private var camera: CameraEngine
    @EnvironmentObject private var settings: AppSettings
    @Binding var dial: Dial

    private var usesAngles: Bool { camera.mode == .video }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) { ForEach(Dial.allCases) { tile($0) } }
            HStack(spacing: 8) {
                ToggleTile(title: dial == .compensation ? "Zero" : "Auto", isOn: !isManual(dial), action: reset).frame(width: 60)
                Ruler(stops: stops, labels: labels, index: index, isManual: isManual(dial), name: name(dial), choose: choose)
            }
            .frame(height: 54)
        }
    }

    private func tile(_ item: Dial) -> some View {
        Button { dial = item } label: {
            VStack(spacing: 1) {
                Text(name(item)).font(.caption).foregroundStyle(Theme.quiet)
                Text(value(item)).font(.headline.monospacedDigit()).fontWidth(.condensed)
                    .foregroundStyle(isManual(item) ? Theme.manual : Theme.text)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.6)
            .padding(.horizontal, 2)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(dial == item ? Theme.raised : Theme.panel, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(dial == item ? .isSelected : [])
    }

    private func name(_ item: Dial) -> String {
        switch item {
        case .shutter: "Shutter"
        case .iso: "ISO"
        case .compensation: camera.controls.isFullManual ? "Meter" : "Exp. comp"
        case .focus: "Focus"
        case .white: "White bal."
        }
    }

    private func isManual(_ item: Dial) -> Bool {
        switch item {
        case .shutter: camera.controls.shutter != nil
        case .iso: camera.controls.iso != nil
        case .compensation: !camera.controls.isFullManual && abs(camera.controls.compensation) > 0.01
        case .focus: camera.controls.focus != nil
        case .white: camera.controls.kelvin != nil
        }
    }

    private func value(_ item: Dial) -> String {
        switch item {
        case .shutter:
            if usesAngles, let angle = camera.angle { Readout.angle(angle) } else { Readout.shutter(camera.controls.shutter ?? camera.reading.duration) }
        case .iso: Readout.iso(camera.controls.iso ?? camera.reading.iso)
        case .compensation: Readout.ev(camera.controls.isFullManual ? camera.reading.offset : camera.controls.compensation)
        case .focus: camera.controls.focus.map(Readout.focus) ?? "AF"
        case .white: camera.controls.kelvin.map(Readout.kelvin) ?? "AWB"
        }
    }

    // MARK: Ruler contents

    private var stops: [Double] {
        switch dial {
        case .shutter: usesAngles ? Ladder.angle : Ladder.within(camera.limits.duration, Ladder.shutter)
        case .iso: Ladder.within(camera.limits.iso, Ladder.iso)
        case .compensation: Ladder.compensation
        case .focus: Ladder.focus
        case .white: Ladder.kelvin
        }
    }

    private var labels: [String] {
        switch dial {
        case .shutter: stops.map(usesAngles ? Readout.angle : Readout.shutter)
        case .iso: stops.map(Readout.iso)
        case .compensation: stops.map(Readout.ev)
        case .focus: stops.map(Readout.focus)
        case .white: stops.map(Readout.kelvin)
        }
    }

    private var index: Int {
        let current: Double
        switch dial {
        case .shutter:
            if usesAngles { current = camera.angle ?? camera.reading.duration * settings.video.fps * 360 } else {
                let shutter = camera.controls.shutter ?? camera.reading.duration
                return Ladder.nearestIndex(to: log2(shutter), in: stops.map { log2($0) })
            }
        case .iso: return Ladder.nearestIndex(to: log2(camera.controls.iso ?? camera.reading.iso), in: stops.map { log2($0) })
        case .compensation: current = camera.controls.isFullManual ? camera.reading.offset : camera.controls.compensation
        case .focus: current = camera.controls.focus ?? camera.reading.focus
        case .white: current = camera.controls.kelvin ?? camera.reading.kelvin
        }
        return Ladder.nearestIndex(to: current, in: stops)
    }

    private func choose(_ index: Int) {
        // The limits can shrink while a finger is still on the ruler.
        guard stops.indices.contains(index) else { return }
        let stop = stops[index]
        switch dial {
        case .shutter: if usesAngles { camera.setAngle(stop) } else { camera.update { $0.shutter = stop } }
        case .iso: camera.update { $0.iso = stop }
        case .compensation: if !camera.controls.isFullManual { camera.update { $0.compensation = stop } }
        case .focus: camera.update { $0.focus = stop }
        case .white: camera.update { $0.kelvin = stop }
        }
    }

    private func reset() {
        switch dial {
        case .shutter: camera.setAngle(nil)
        case .iso: camera.update { $0.iso = nil }
        case .compensation: camera.update { $0.compensation = 0 }
        case .focus: camera.update { $0.focus = nil }
        case .white: camera.update { $0.kelvin = nil }
        }
    }
}

/// Drag anywhere along it to choose a stop.
struct Ruler: View {
    let stops: [Double]
    let labels: [String]
    let index: Int
    let isManual: Bool
    let name: String
    let choose: (Int) -> Void

    private let inset: CGFloat = 22

    var body: some View {
        GeometryReader { area in
            let gap = (area.size.width - inset * 2) / CGFloat(max(1, stops.count - 1))
            let every = max(1, Int((48 / max(gap, 1)).rounded(.up)))
            Canvas { context, _ in
                for position in stops.indices {
                    let x = inset + CGFloat(position) * gap
                    let isMajor = position % every == 0
                    let tick = Path(CGRect(x: x - 0.75, y: 8, width: 1.5, height: isMajor ? 16 : 9))
                    context.fill(tick, with: .color(isMajor ? Theme.text : Theme.quiet.opacity(0.6)))
                    if isMajor, position < labels.count {
                        context.draw(Text(labels[position]).font(.caption2).foregroundColor(Theme.quiet), at: CGPoint(x: x, y: 38))
                    }
                }
                let mark = CGRect(x: inset + CGFloat(index) * gap - 2, y: 2, width: 4, height: 24)
                context.fill(Path(roundedRect: mark, cornerRadius: 2), with: .color(isManual ? Theme.manual : Theme.text))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                let next = Int(((drag.location.x - inset) / max(gap, 0.1)).rounded()).clamped(to: 0...max(0, stops.count - 1))
                if next != index || !isManual { choose(next) }
            })
        }
        .sensoryFeedback(.selection, trigger: isManual ? index : -1)
        .accessibilityElement()
        .accessibilityLabel(name)
        .accessibilityValue(index < labels.count ? labels[index] : "")
        .accessibilityAdjustableAction { direction in
            let next = direction == .increment ? index + 1 : index - 1
            if stops.indices.contains(next) { choose(next) }
        }
    }
}
