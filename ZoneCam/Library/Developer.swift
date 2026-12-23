import Combine
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

struct DevelopEdit: Codable, Equatable {
    var curve = ZoneCurve()
    /// Kelvin added to or taken from the camera's white balance. Positive is warmer.
    var warmth = 0.0
    var saturation = 1.0
}

enum PictureLoader {
    /// Opens a photo upright. RAW files go through Apple's RAW engine.
    static func load(_ url: URL, longestSide: CGFloat?, warmth: Double = 0) -> CIImage? {
        if url.pathExtension.lowercased() == "dng" {
            guard let raw = CIRAWFilter(imageURL: url) else { return nil }
            if warmth != 0 { raw.neutralTemperature = Float((Double(raw.neutralTemperature) + warmth).clamped(to: 2000...12000)) }
            if let longestSide { raw.scaleFactor = Float(min(1, longestSide / max(raw.nativeSize.width, raw.nativeSize.height))) }
            return raw.outputImage.map(atOrigin)
        }
        guard var image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        if let longestSide {
            let scale = min(1, longestSide / max(image.extent.width, image.extent.height))
            image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }
        if warmth != 0 {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = image
            filter.neutral = CIVector(x: 6500 + warmth, y: 0)
            filter.targetNeutral = CIVector(x: 6500, y: 0)
            image = filter.outputImage ?? image
        }
        return atOrigin(image)
    }

    private static func atOrigin(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    static func develop(_ url: URL, _ edit: DevelopEdit, longestSide: CGFloat?) -> CIImage? {
        guard var image = load(url, longestSide: longestSide, warmth: edit.warmth) else { return nil }
        if edit.saturation != 1 {
            let filter = CIFilter.colorControls()
            filter.inputImage = image
            filter.saturation = Float(edit.saturation)
            image = filter.outputImage ?? image
        }
        if !edit.curve.isFlat {
            let filter = CIFilter.colorCurves()
            filter.inputImage = image
            filter.curvesData = edit.curve.curveData()
            filter.curvesDomain = CIVector(x: 0, y: 1)
            filter.colorSpace = PictureEffects.displaySpace
            image = filter.outputImage ?? image
        }
        return image
    }
}

/// Renders edits in the background, always skipping ahead to the newest one.
@MainActor
final class DevelopSession: ObservableObject {
    @Published private(set) var preview: UIImage?
    @Published private(set) var isSaving = false
    @Published var edit: DevelopEdit { didSet { if edit != oldValue { render() } } }
    @Published var showsOriginal = false { didSet { render() } }

    private let url: URL
    private let context = CIContext()
    private var isRendering = false
    private var needsAnother = false

    init(url: URL, edit: DevelopEdit) {
        self.url = url
        self.edit = edit
    }

    func render() {
        guard !isRendering else {
            needsAnother = true
            return
        }
        isRendering = true
        let url = self.url, context = self.context, edit = showsOriginal ? DevelopEdit() : self.edit
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let image = PictureLoader.develop(url, edit, longestSide: 1400) else { return nil }
                return context.createCGImage(image, from: image.extent.integral)
            }.value
            if let result { preview = UIImage(cgImage: result) }
            isRendering = false
            if needsAnother {
                needsAnother = false
                render()
            }
        }
    }

    /// Full-size HEIF of the finished edit.
    func export() async throws -> Data {
        isSaving = true
        defer { isSaving = false }
        let url = self.url, context = self.context, edit = self.edit
        return try await Task.detached(priority: .userInitiated) {
            guard let image = PictureLoader.develop(url, edit, longestSide: nil) else { throw CameraError.noPhotoData }
            let space = CGColorSpace(name: CGColorSpace.displayP3) ?? PictureEffects.displaySpace
            return try context.heif10Representation(of: image, colorSpace: space, options: [:])
        }.value
    }
}
