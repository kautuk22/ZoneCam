import SwiftUI

struct DevelopView: View {
    @EnvironmentObject private var store: ShotStore
    @EnvironmentObject private var settings: AppSettings
    @StateObject private var session: DevelopSession
    @State private var zone = 5
    @State private var note: String?
    /// State, so that saving a copy cannot swap in a different shot underneath the open editor.
    @State private var shot: Shot

    init(shot: Shot, url: URL) {
        _shot = State(initialValue: shot)
        _session = StateObject(wrappedValue: DevelopSession(url: url, edit: shot.edit ?? DevelopEdit()))
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                Color.black
                if let preview = session.preview { Image(uiImage: preview).resizable().scaledToFit() } else { ProgressView() }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .topLeading) {
                if session.showsOriginal { Text("Original").font(.footnote.weight(.semibold)).padding(8).background(Theme.scrim).padding(8) }
            }
            HStack {
                Text("Zones").font(.headline)
                Spacer()
                Text("Zone \(Zones.names[zone]), \(Readout.ev(session.edit.curve.stops[zone])) EV").font(.subheadline.monospacedDigit()).foregroundStyle(Theme.quiet)
            }
            ZoneMixer(stops: $session.edit.curve.stops, selected: $zone).frame(height: 140)
            slider("Warmth", value: $session.edit.warmth, in: -3000...3000, step: 50, text: String(format: "%+.0f K", session.edit.warmth))
            slider("Colour", value: $session.edit.saturation, in: 0...2, step: 0.01, text: "\(Int((session.edit.saturation * 100).rounded()))%")
            HStack(spacing: 8) {
                ToggleTile(title: "Show original", isOn: session.showsOriginal) { session.showsOriginal.toggle() }
                ToggleTile(title: "Reset", isOn: false) { session.edit = DevelopEdit() }
            }
        }
        .padding(12)
        .background(Theme.background.ignoresSafeArea())
        .navigationTitle(shot.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if session.isSaving { ProgressView() } else { Button("Save copy", action: save) }
            }
        }
        .onAppear { session.render() }
        .onDisappear { store.update(shot.id) { $0.edit = session.edit == DevelopEdit() ? nil : session.edit } }
        .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) { Button("OK") {} }
    }

    private func slider(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, step: Double, text: String) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.subheadline).frame(width: 66, alignment: .leading)
            Slider(value: value, in: range, step: step).accessibilityLabel(title)
            Text(text).font(.subheadline.monospacedDigit().weight(.semibold)).frame(width: 70, alignment: .trailing)
        }
        .frame(minHeight: 44)
    }

    private func save() {
        Task {
            do {
                let data = try await session.export()
                var details = shot.details
                details.format = "HEIF edit"
                let copy = try await store.add(data, fileExtension: "heic", details: details)
                if settings.saveToPhotos { try await store.copyToPhotos(copy) }
                note = settings.saveToPhotos ? "Saved to the library and Photos." : "Saved to the library."
            } catch {
                note = error.localizedDescription
            }
        }
    }
}

/// Eleven bars, one per zone. Drag a bar up to brighten that zone, down to darken it.
struct ZoneMixer: View {
    @Binding var stops: [Double]
    @Binding var selected: Int
    private let limit = 2.0

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { area in
                let width = area.size.width / CGFloat(Zones.count), height = area.size.height
                ZStack(alignment: .bottomLeading) {
                    Theme.panel
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(0..<Zones.count, id: \.self) { zone in
                            Rectangle()
                                .fill(Color(white: 0.16 + 0.075 * Double(zone)))
                                .overlay(alignment: .top) {
                                    Rectangle().fill(zone == selected ? Theme.manual : Theme.text).frame(height: 3)
                                        .opacity(zone == selected || abs(stops[zone]) > 0.01 ? 1 : 0)
                                }
                                .padding(.horizontal, 1)
                                .frame(width: width, height: height * (0.5 + 0.45 * stops[zone] / limit))
                                .accessibilityElement()
                                .accessibilityLabel("Zone \(Zones.names[zone])")
                                .accessibilityValue(Readout.ev(stops[zone]) + " EV")
                                .accessibilityAdjustableAction { direction in
                                    selected = zone
                                    stops[zone] = (stops[zone] + (direction == .increment ? 0.2 : -0.2)).clamped(to: -limit...limit)
                                }
                        }
                    }
                    Rectangle().fill(Theme.quiet).frame(height: 1).offset(y: -height / 2).allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                    // Stay on the bar the finger first touched.
                    let zone = Int(drag.startLocation.x / width).clamped(to: 0...(Zones.count - 1))
                    let value = (0.5 - drag.location.y / height) / 0.45 * limit
                    selected = zone
                    stops[zone] = ((value * 10).rounded() / 10).clamped(to: -limit...limit)
                })
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            HStack(spacing: 0) {
                ForEach(0..<Zones.count, id: \.self) { zone in Text(Zones.names[zone]).font(.caption2).foregroundStyle(Theme.quiet).frame(maxWidth: .infinity) }
            }
            .accessibilityHidden(true)
        }
    }
}
