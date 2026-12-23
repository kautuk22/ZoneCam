import CoreImage
import Vision

/// Lines up the frames of a bracket and fuses them into one HEIF.
enum BracketMerger {
    /// 12 MP is enough for the merge and keeps memory use reasonable.
    private static let longestSide: CGFloat = 4032

    static func merge(urls: [URL]) throws -> Data {
        let context = CIContext(options: [.cacheIntermediates: false])
        guard urls.count > 1, let reference = PictureLoader.load(urls[urls.count / 2], longestSide: longestSide) else { throw CameraError.mergeFailed }
        let bounds = CGRect(x: 0, y: 0, width: reference.extent.width.rounded(.down), height: reference.extent.height.rounded(.down))
        let width = Int(bounds.width), height = Int(bounds.height)
        let referenceGray = evened(reference, bounds, context)
        let fusion = ExposureFusion(width: width, height: height)

        for (index, url) in urls.enumerated() {
            try autoreleasepool {
                guard var picture = index == urls.count / 2 ? reference : PictureLoader.load(url, longestSide: longestSide) else { throw CameraError.mergeFailed }
                if index != urls.count / 2, let shift = shift(of: evened(picture, bounds, context), onto: referenceGray, bounds) {
                    picture = picture.clampedToExtent().transformed(by: shift)
                }
                picture = picture.clampedToExtent().cropped(to: bounds)
                var pixels = [UInt16](repeating: 0, count: width * height * 4)
                pixels.withUnsafeMutableBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    context.render(picture, toBitmap: base, rowBytes: width * 8, bounds: bounds, format: .RGBA16, colorSpace: PictureEffects.displaySpace)
                }
                fusion.add(rgba: pixels)
            }
        }

        let values = fusion.result()
        let data = values.withUnsafeBufferPointer { Data(buffer: $0) }
        let image = CIImage(bitmapData: data, bytesPerRow: width * 16, size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: PictureEffects.displaySpace)
        let output = CGColorSpace(name: CGColorSpace.displayP3) ?? PictureEffects.displaySpace
        return try context.heif10Representation(of: image, colorSpace: output, options: [:])
    }

    /// A small copy with average brightness, so frames of different exposure can be compared.
    private static func evened(_ image: CIImage, _ bounds: CGRect, _ context: CIContext) -> CGImage? {
        let scale = 800 / max(bounds.width, bounds.height)
        let small = image.cropped(to: bounds).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let average = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: small, kCIInputExtentKey: CIVector(cgRect: small.extent)])?.outputImage
        var pixel = [UInt8](repeating: 128, count: 4)
        if let average {
            context.render(average, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: PictureEffects.displaySpace)
        }
        let luma = max(0.02, Double(Zones.luma(Float(pixel[0]), Float(pixel[1]), Float(pixel[2]))) / 255)
        let stops = 2.2 * log2(0.45 / luma)
        let evened = small.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: stops])
        return context.createCGImage(evened, from: small.extent.integral)
    }

    private static func shift(of image: CGImage?, onto reference: CGImage?, _ bounds: CGRect) -> CGAffineTransform? {
        guard let image, let reference else { return nil }
        let request = VNTranslationalImageRegistrationRequest(targetedCGImage: image, options: [:])
        try? VNImageRequestHandler(cgImage: reference, options: [:]).perform([request])
        guard let found = request.results?.first as? VNImageTranslationAlignmentObservation else { return nil }
        let scale = max(bounds.width, bounds.height) / 800
        let x = found.alignmentTransform.tx * scale, y = found.alignmentTransform.ty * scale
        // A jump bigger than this is a bad match, not a shaky hand.
        guard abs(x) < bounds.width * 0.08, abs(y) < bounds.height * 0.08 else { return nil }
        return CGAffineTransform(translationX: x, y: y)
    }
}
