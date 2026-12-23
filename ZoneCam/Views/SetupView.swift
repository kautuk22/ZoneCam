import SwiftUI

struct SetupView: View {
    @EnvironmentObject private var camera: CameraEngine
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    @State private var isNaming = false
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            Form {
                if camera.mode == .video { videoSection } else { photoSections }
                Section("Physical buttons") {
                    Picker("Camera Control", selection: $settings.hardwareDial) { ForEach(HardwareDial.allCases) { Text($0.rawValue).tag($0) } }
                    LabeledContent("Volume down", value: "Take photo")
                    Picker("Volume up", selection: $settings.secondButton) { ForEach(SecondButton.allCases) { Text($0.rawValue).tag($0) } }
                }
                Section {
                    Toggle("Also save to Photos", isOn: $settings.saveToPhotos)
                    Toggle("Merge brackets into HDR", isOn: $settings.mergeBrackets)
                } header: {
                    Text("Saving")
                } footer: {
                    Text("Originals are always kept in the ZoneCam folder in the Files app.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background.ignoresSafeArea())
            .navigationTitle("Setup")
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .alert("Save current settings", isPresented: $isNaming) {
                TextField("Name", text: $newName)
                Button("Save", action: savePreset)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Keeps the format, shutter, ISO, focus, white balance and exposure comp you have now.")
            }
        }
        .tint(Theme.manual)
    }

    @ViewBuilder private var photoSections: some View {
        Section("Presets") {
            ForEach(settings.presets) { preset in
                Button {
                    camera.apply(preset: preset)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(preset.name).foregroundStyle(Theme.text)
                        Text(preset.summary).font(.footnote).foregroundStyle(Theme.quiet)
                    }
                }
            }
            .onDelete { settings.presets.remove(atOffsets: $0) }
            Button("Save current settings…") {
                newName = ""
                isNaming = true
            }
        }
        Section {
            Picker("Photo format", selection: Binding(get: { camera.format }, set: { camera.set(format: $0) })) {
                ForEach(camera.formats) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("Photo format")
        } footer: {
            Text("Only formats this lens supports are listed. ProRAW needs a Pro iPhone.")
        }
    }

    private var videoSection: some View {
        Section {
            Picker("Codec", selection: video(\.codec)) { ForEach(camera.videoCodecs) { Text($0.rawValue).tag($0) } }
            Picker("Frame rate", selection: video(\.fps)) { ForEach(camera.frameRates, id: \.self) { Text("\(Int($0)) fps").tag($0) } }
            if camera.supportsAppleLog { Toggle("Apple Log", isOn: video(\.appleLog)) }
        } header: {
            Text("Video")
        } footer: {
            Text("Records in 4K where the lens supports it. Apple Log looks flat until it is graded.")
        }
    }

    private func video<Value>(_ path: WritableKeyPath<VideoSettings, Value>) -> Binding<Value> {
        Binding(get: { settings.video[keyPath: path] }, set: { value in
            var next = settings.video
            next[keyPath: path] = value
            camera.set(video: next)
        })
    }

    private func savePreset() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        settings.presets.append(CameraPreset(name: name.isEmpty ? "Preset \(settings.presets.count + 1)" : name, format: camera.format, controls: camera.controls))
    }
}
