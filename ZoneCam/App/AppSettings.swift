import Combine
import Foundation

enum HardwareDial: String, CaseIterable, Identifiable, Codable {
    case shutter = "Shutter speed", iso = "ISO", focus = "Focus", compensation = "Exposure comp"
    var id: String { rawValue }
}

enum SecondButton: String, CaseIterable, Identifiable, Codable {
    case shoot = "Take photo", zones = "Zone map", peaking = "Focus peaks", lens = "Next lens"
    var id: String { rawValue }
}

struct CameraPreset: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var format: PhotoFormat
    var controls: ManualControls

    var summary: String {
        var parts = [format.short]
        if let shutter = controls.shutter { parts.append(Readout.shutter(shutter)) }
        if let iso = controls.iso { parts.append("ISO " + Readout.iso(iso)) }
        if let kelvin = controls.kelvin { parts.append(Readout.kelvin(kelvin)) }
        if abs(controls.compensation) > 0.05 { parts.append(Readout.ev(controls.compensation) + " EV") }
        return parts.joined(separator: ", ")
    }

    static let starters = [
        CameraPreset(name: "Landscape", format: .proRAWMax, controls: ManualControls(iso: 100)),
        CameraPreset(name: "Street", format: .heif12, controls: ManualControls(shutter: 1.0 / 500)),
        CameraPreset(name: "Night", format: .proRAW12, controls: ManualControls(shutter: 1.0 / 15))
    ]
}

/// Everything remembered between launches.
final class AppSettings: ObservableObject {
    @Published var photoFormat: PhotoFormat { didSet { save(photoFormat, "photoFormat") } }
    @Published var video: VideoSettings { didSet { save(video, "video") } }
    @Published var hardwareDial: HardwareDial { didSet { save(hardwareDial, "hardwareDial") } }
    @Published var secondButton: SecondButton { didSet { save(secondButton, "secondButton") } }
    @Published var saveToPhotos: Bool { didSet { save(saveToPhotos, "saveToPhotos") } }
    @Published var mergeBrackets: Bool { didSet { save(mergeBrackets, "mergeBrackets") } }
    @Published var presets: [CameraPreset] { didSet { save(presets, "presets") } }

    init() {
        photoFormat = Self.load("photoFormat") ?? .proRAWMax
        video = Self.load("video") ?? VideoSettings()
        hardwareDial = Self.load("hardwareDial") ?? .shutter
        secondButton = Self.load("secondButton") ?? .zones
        saveToPhotos = Self.load("saveToPhotos") ?? true
        mergeBrackets = Self.load("mergeBrackets") ?? true
        presets = Self.load("presets") ?? CameraPreset.starters
    }

    private func save<Value: Encodable>(_ value: Value, _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }

    private static func load<Value: Decodable>(_ key: String) -> Value? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }
}
