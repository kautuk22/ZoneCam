import SwiftUI

struct CameraView: View {
    private enum Sheet: String, Identifiable {
        case library, setup
        var id: String { rawValue }
    }

    @EnvironmentObject private var camera: CameraEngine
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var store: ShotStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Sheet?
    @State private var dial = Dial.shutter
    @State private var blink = false
    @State private var focusPoint: CGPoint?

    var body: some View {
        GeometryReader { space in
            let isWide = space.size.width > space.size.height
            Group {
                switch camera.access {
                case .denied: AccessView(title: "Camera access is off", detail: "Turn on Camera for ZoneCam in the Settings app.", showsSettings: true)
                case .noCamera: AccessView(title: "No camera found", detail: "Run ZoneCam on an iPhone. The Simulator has no camera.", showsSettings: false)
                case .unknown, .allowed:
                    if isWide { wideLayout } else { tallLayout }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: isWide) { camera.updatePreviewRotation() }
        }
        .background(Theme.background.ignoresSafeArea())
        .foregroundStyle(Theme.text)
        .statusBarHidden()
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active, sheet == nil { camera.start() }
            if scenePhase == .background { camera.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // Covers turning straight from one landscape side to the other.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { camera.updatePreviewRotation() }
        }
        .fullScreenCover(item: $sheet, onDismiss: { camera.start() }) { sheet in
            switch sheet {
            case .library: LibraryView()
            case .setup: SetupView()
            }
        }
        .alert("ZoneCam", isPresented: Binding(get: { camera.message != nil }, set: { if !$0 { camera.message = nil } })) {
            Button("OK") { camera.message = nil }
        } message: {
            Text(camera.message ?? "")
        }
    }

    // MARK: Layouts

    private var tallLayout: some View {
        VStack(spacing: 6) {
            topBar
            finder(wide: false)
            if camera.mode == .bracket { BracketPanel() } else { DialPanel(dial: $dial) }
            if camera.mode == .video { FocusPullPanel() }
            shutterRow
            modeRow
        }
        .padding(.horizontal, 12)
    }

    private var wideLayout: some View {
        HStack(spacing: 12) {
            finder(wide: true)
                .overlay(alignment: .bottom) {
                    Group { if camera.mode == .bracket { BracketPanel() } else { DialPanel(dial: $dial) } }
                        .padding(6)
                        .background(Theme.scrim)
                }
            VStack(spacing: 8) {
                topBar
                lensRow
                if camera.mode == .video { FocusPullPanel() }
                Spacer(minLength: 0)
                shutterRow
                modeRow
            }
            .frame(width: 220)
        }
        .padding(.vertical, 8)
    }

    // MARK: Parts

    private var topBar: some View {
        HStack {
            Button { open(.setup) } label: {
                VStack(alignment: .leading, spacing: 0) {
                    Text(camera.mode == .video ? settings.video.codec.rawValue : camera.format.short)
                        .font(.subheadline.weight(.semibold))
                    Text(roomLeft).font(.caption).foregroundStyle(Theme.quiet)
                }
                .frame(minHeight: 44)
            }
            Spacer()
            if camera.mode == .video {
                WaveformView(columns: camera.statistics.waveform).frame(width: 110, height: 36)
            } else {
                HistogramView(statistics: camera.statistics).frame(width: 110, height: 32)
            }
            Spacer()
            Button { open(.setup) } label: { Image(systemName: "slider.horizontal.3").font(.title3).frame(width: 44, height: 44) }
                .accessibilityLabel("Setup")
        }
        .buttonStyle(.plain)
        .disabled(camera.isBusy)
    }

    private func finder(wide: Bool) -> some View {
        let ratio: CGFloat = camera.mode == .video ? 16.0 / 9 : 4.0 / 3
        return Viewfinder(renderer: camera.processor.renderer, onPrimaryButton: shoot, onSecondaryButton: secondButton)
            .overlay { GeometryReader { area in
                Color.clear.contentShape(Rectangle())
                    .onTapGesture { location in
                        focusPoint = location
                        camera.focus(at: CGPoint(x: location.x / area.size.width, y: location.y / area.size.height))
                    }
            } }
            .overlay { if camera.gridOn { GridLines().stroke(.white.opacity(0.35), lineWidth: 1).allowsHitTesting(false) } }
            .overlay(alignment: .topLeading) {
                if let focusPoint {
                    RoundedRectangle(cornerRadius: 4).stroke(Theme.text, lineWidth: 1.5).frame(width: 64, height: 64)
                        .position(focusPoint)
                        .allowsHitTesting(false)
                        .task(id: focusPoint.debugDescription) {
                            try? await Task.sleep(for: .seconds(1.2))
                            if !Task.isCancelled { self.focusPoint = nil }
                        }
                }
            }
            .overlay(alignment: .leading) { if camera.zonesOn { ZoneKey().padding(8).allowsHitTesting(false) } }
            .overlay(alignment: .top) { toolRow.padding(8) }
            .overlay(alignment: .trailing) { if camera.mode == .video { AudioMeter(levels: camera.audioLevels).padding(10) } }
            .overlay(alignment: wide ? .top : .bottom) {
                VStack(spacing: 6) {
                    if let warning { Text(warning).font(.footnote.weight(.semibold)).padding(.horizontal, 10).padding(.vertical, 6)
                        .foregroundStyle(.black).background(Theme.warning, in: RoundedRectangle(cornerRadius: 4)) }
                    if !wide { lensRow }
                }
                .padding(8)
                .padding(.top, wide ? 52 : 0)
            }
            .overlay { Color.black.opacity(blink ? 1 : 0).allowsHitTesting(false) }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay { if camera.isRecording { RoundedRectangle(cornerRadius: 6).stroke(Theme.record, lineWidth: 2) } }
            .aspectRatio(wide ? ratio : 1 / ratio, contentMode: .fit)
            .layoutPriority(-1)
    }

    private var toolRow: some View {
        HStack(spacing: 6) {
            ToggleTile(title: "Zone map", isOn: camera.zonesOn, background: Theme.scrim) { camera.zonesOn.toggle() }
            ToggleTile(title: "Focus peaks", isOn: camera.peakingOn, background: Theme.scrim) { camera.peakingOn.toggle() }
            ToggleTile(title: "Grid", isOn: camera.gridOn, background: Theme.scrim) { camera.gridOn.toggle() }
        }
        .frame(maxWidth: 380)
    }

    private var lensRow: some View {
        HStack(spacing: 0) {
            ForEach(camera.lenses) { lens in
                Button { camera.select(lens: lens) } label: {
                    Text(lens.label).font(.subheadline.weight(.semibold)).frame(width: 52, height: 44)
                        .foregroundStyle(lens.id == camera.lensID ? Theme.manual : Theme.text)
                }
                .buttonStyle(.plain)
            }
        }
        .background(Theme.scrim, in: RoundedRectangle(cornerRadius: 8))
        .disabled(camera.isBusy)
    }

    private var shutterRow: some View {
        HStack {
            Button { open(.library) } label: { LastShot(shot: store.shots.first) }
                .buttonStyle(.plain)
                .disabled(camera.isBusy)
                .accessibilityLabel("Library")
            Spacer()
            ShutterButton(mode: camera.mode, isRecording: camera.isRecording, isBusy: camera.isCapturing, count: remainingFrames, action: shoot)
            Spacer()
            Group {
                if camera.isRecording {
                    Text(Readout.time(camera.recordedSeconds)).foregroundStyle(Theme.record).font(.footnote.monospacedDigit().weight(.semibold))
                } else if camera.isMerging {
                    ProgressView().accessibilityLabel("Merging bracket")
                }
            }
            .frame(width: 64)
        }
        .frame(height: 76)
    }

    private var modeRow: some View {
        HStack(spacing: 0) {
            ForEach(CaptureMode.allCases) { mode in
                Button {
                    if mode == .video { Task { await camera.openVideo() } } else { camera.select(mode: mode) }
                } label: {
                    Text(mode.rawValue).font(.subheadline.weight(.semibold)).frame(maxWidth: 92, minHeight: 44)
                        .foregroundStyle(mode == camera.mode ? Theme.manual : Theme.text)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == camera.mode ? .isSelected : [])
            }
        }
        .disabled(camera.isBusy)
    }

    // MARK: Behaviour

    private var remainingFrames: Int? {
        guard camera.mode == .bracket else { return nil }
        return camera.bracketCount - (camera.bracketFrame ?? 0)
    }

    private var warning: String? {
        if camera.statistics.clipped > 0.03 { return "Highlights are clipping" }
        if camera.statistics.crushed > 0.25 { return "Shadows are crushed" }
        return nil
    }

    private var roomLeft: String {
        let free = store.freeGigabytes
        if camera.mode == .video {
            let minutes = Int(free / (settings.video.codec.gigabytesPerMinute * settings.video.fps / 24))
            return minutes > 120 ? "about \(minutes / 60) h left" : "about \(minutes) min left"
        }
        return "about \(Int(free * 1000 / camera.format.typicalMegabytes)) left"
    }

    private func open(_ next: Sheet) {
        camera.stop()
        sheet = next
    }

    private func shoot() {
        guard sheet == nil else { return }
        if camera.mode != .video, !camera.isCapturing {
            blink = true
            // A separate update, or SwiftUI never draws the black frame.
            Task {
                try? await Task.sleep(for: .milliseconds(50))
                withAnimation(.easeOut(duration: 0.18)) { blink = false }
            }
        }
        camera.shutterPressed()
    }

    private func secondButton() {
        guard sheet == nil else { return }
        switch settings.secondButton {
        case .shoot: shoot()
        case .zones: camera.zonesOn.toggle()
        case .peaking: camera.peakingOn.toggle()
        case .lens:
            guard let position = camera.lenses.firstIndex(where: { $0.id == camera.lensID }) else { return }
            camera.select(lens: camera.lenses[(position + 1) % camera.lenses.count])
        }
    }
}

private struct AccessView: View {
    let title: String
    let detail: String
    let showsSettings: Bool

    var body: some View {
        VStack(spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            Text(detail).foregroundStyle(Theme.quiet).multilineTextAlignment(.center)
            if showsSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: url).frame(minHeight: 44)
            }
        }
        .padding(32)
    }
}

private struct ShutterButton: View {
    let mode: CaptureMode
    let isRecording: Bool
    let isBusy: Bool
    let count: Int?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Theme.text, lineWidth: 3).frame(width: 72, height: 72)
                RoundedRectangle(cornerRadius: isRecording ? 6 : 29)
                    .fill(mode == .video ? Theme.record : isBusy ? Theme.manual : Theme.text)
                    .frame(width: isRecording ? 28 : 58, height: isRecording ? 28 : 58)
                if let count { Text("\(count)").font(.title2.weight(.semibold)).foregroundStyle(Theme.background) }
            }
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: isRecording)
        .sensoryFeedback(.impact, trigger: isBusy) { _, now in now }
        .accessibilityLabel(mode == .video ? (isRecording ? "Stop recording" : "Start recording") : mode == .bracket ? "Shoot bracket" : "Take photo")
    }
}

private struct LastShot: View {
    @EnvironmentObject private var store: ShotStore
    let shot: Shot?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Theme.panel)
            if let shot { ShotThumbnail(url: store.thumbnailURL(for: shot)) } else { Image(systemName: "photo.on.rectangle").foregroundStyle(Theme.quiet) }
        }
        .frame(width: 52, height: 52)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .frame(width: 64)
    }
}
