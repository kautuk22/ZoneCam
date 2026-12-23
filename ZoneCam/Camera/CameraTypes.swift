import AVFoundation

enum CaptureMode: String, CaseIterable, Identifiable {
    case photo = "Photo", video = "Video", bracket = "Bracket"
    var id: String { rawValue }
}

enum PhotoFormat: String, CaseIterable, Identifiable, Codable {
    case proRAWMax = "ProRAW, full size"
    case proRAW12 = "ProRAW, 12 MP"
    case bayerRAW = "RAW, unprocessed"
    case heifMax = "HEIF, full size"
    case heif12 = "HEIF, 12 MP"

    var id: String { rawValue }
    var isRAW: Bool { self == .proRAWMax || self == .proRAW12 || self == .bayerRAW }
    var isFullSize: Bool { self == .proRAWMax || self == .heifMax }

    var short: String {
        switch self {
        case .proRAWMax: "ProRAW max"
        case .proRAW12: "ProRAW 12"
        case .bayerRAW: "RAW"
        case .heifMax: "HEIF max"
        case .heif12: "HEIF 12"
        }
    }

    /// Rough size of one photo, used only for the "shots left" estimate.
    var typicalMegabytes: Double {
        switch self {
        case .proRAWMax: 75
        case .proRAW12: 25
        case .bayerRAW: 12
        case .heifMax: 5
        case .heif12: 2
        }
    }
}

enum VideoCodec: String, CaseIterable, Identifiable, Codable {
    case hevc = "HEVC", proRes = "ProRes HQ"
    var id: String { rawValue }
    var type: AVVideoCodecType { self == .hevc ? .hevc : .proRes422HQ }
    /// Rough gigabytes per minute for 4K at 24 fps.
    var gigabytesPerMinute: Double { self == .hevc ? 0.135 : 5.3 }
}

struct VideoSettings: Codable, Equatable {
    var codec = VideoCodec.hevc
    var fps = 24.0
    var appleLog = false
}

struct Lens: Identifiable, Equatable {
    let id: String
    let label: String
    let device: AVCaptureDevice

    /// The back cameras of this iPhone, widest first, labelled relative to the main camera.
    static func discover() -> [Lens] {
        let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        func reach(_ device: AVCaptureDevice) -> Double {
            1 / tan(Double(device.activeFormat.videoFieldOfView) * .pi / 360)
        }
        guard let main = found.first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? found.first else { return [] }
        return found
            .sorted { reach($0) < reach($1) }
            .map { device in
                let zoom = reach(device) / reach(main)
                let label = device == main ? "1×" : zoom < 1 ? String(format: ".%d×", Int((zoom * 10).rounded())) : "\(Int(zoom.rounded()))×"
                return Lens(id: device.uniqueID, label: label, device: device)
            }
    }
}

enum CameraError: LocalizedError {
    case noPhotoData, mergeFailed
    var errorDescription: String? {
        switch self {
        case .noPhotoData: "The camera returned no picture."
        case .mergeFailed: "The bracket couldn't be merged. The separate frames are saved."
        }
    }
}
