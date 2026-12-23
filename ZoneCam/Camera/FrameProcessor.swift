import AVFoundation
import AVKit
import CoreImage
import CoreImage.CIFilterBuiltins
import MetalKit
import SwiftUI

/// Turns raw camera frames into the viewfinder picture and measures them.
final class FrameProcessor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "zonecam.frames", qos: .userInteractive)
    let renderer = PreviewRenderer()
    var onStatistics: ((FrameStatistics) -> Void)?

    var zonesOn: Bool {
        get { lock.withLock { flags.zones } }
        set { lock.withLock { flags.zones = newValue } }
    }
    var peakingOn: Bool {
        get { lock.withLock { flags.peaking } }
        set { lock.withLock { flags.peaking = newValue } }
    }

    private let lock = NSLock()
    private var flags = (zones: false, peaking: false)
    private var frameNumber = 0
    private let context = CIContext(options: [.cacheIntermediates: false])

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let picture = CIImage(cvPixelBuffer: buffer)
        frameNumber += 1
        if frameNumber % 5 == 0 { measure(picture) }
        var shown = picture
        if zonesOn { shown = PictureEffects.zoneMap(shown) }
        if peakingOn { shown = PictureEffects.focusPeaks(over: shown, from: picture) }
        renderer.show(shown)
    }

    private func measure(_ picture: CIImage) {
        guard let small = PictureEffects.bitmap(of: picture, longestSide: 160, context: context) else { return }
        let statistics = FrameStatistics(rgba: small.pixels, width: small.width, height: small.height)
        DispatchQueue.main.async { self.onStatistics?(statistics) }
    }
}

enum PictureEffects {
    static let displaySpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let cubeSize = 32
    private static let zoneCube = Zones.colorCube(size: cubeSize)

    static func zoneMap(_ image: CIImage) -> CIImage {
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = Float(cubeSize)
        filter.cubeData = zoneCube
        filter.colorSpace = displaySpace
        return filter.outputImage ?? image
    }

    static func focusPeaks(over shown: CIImage, from picture: CIImage) -> CIImage {
        let gray = CIFilter.colorControls()
        gray.inputImage = picture
        gray.saturation = 0
        let edges = CIFilter.edges()
        edges.inputImage = gray.outputImage
        edges.intensity = 6
        let threshold = CIFilter.colorThreshold()
        threshold.inputImage = edges.outputImage
        threshold.threshold = 0.45
        let blend = CIFilter.blendWithMask()
        blend.inputImage = CIImage(color: CIColor(red: 0.36, green: 0.76, blue: 1)).cropped(to: picture.extent)
        blend.backgroundImage = shown
        blend.maskImage = threshold.outputImage?.cropped(to: picture.extent)
        return blend.outputImage ?? shown
    }

    static func bitmap(of image: CIImage, longestSide: CGFloat, context: CIContext) -> (pixels: [UInt8], width: Int, height: Int)? {
        guard image.extent.width >= 1, image.extent.height >= 1, !image.extent.isInfinite else { return nil }
        let scale = min(1, longestSide / max(image.extent.width, image.extent.height))
        let small = image
            .transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let width = Int(small.extent.width), height = Int(small.extent.height)
        guard width > 0, height > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            context.render(small, toBitmap: base, rowBytes: width * 4, bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: displaySpace)
        }
        return (pixels, width, height)
    }
}

/// Draws the newest frame with Metal.
final class PreviewRenderer: NSObject, MTKViewDelegate {
    let device = MTLCreateSystemDefaultDevice()
    private lazy var commands = device?.makeCommandQueue()
    private lazy var context = device.map { CIContext(mtlDevice: $0, options: [.cacheIntermediates: false]) }
    private let lock = NSLock()
    private var latest: CIImage?

    func show(_ image: CIImage) { lock.withLock { latest = image } }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    /// MTKView always calls this on the main thread.
    func draw(in view: MTKView) { MainActor.assumeIsolated { drawLatest(in: view) } }

    @MainActor private func drawLatest(in view: MTKView) {
        guard let image = lock.withLock({ latest }), let context, let drawable = view.currentDrawable,
              let buffer = commands?.makeCommandBuffer() else { return }
        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let scale = max(size.width / image.extent.width, size.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let placed = scaled.transformed(by: CGAffineTransform(
            translationX: (size.width - scaled.extent.width) / 2 - scaled.extent.minX,
            y: (size.height - scaled.extent.height) / 2 - scaled.extent.minY))
        context.render(placed, to: drawable.texture, commandBuffer: buffer, bounds: CGRect(origin: .zero, size: size), colorSpace: PictureEffects.displaySpace)
        buffer.present(drawable)
        buffer.commit()
    }
}

/// The live viewfinder. It also listens to the volume buttons and Camera Control.
struct Viewfinder: UIViewRepresentable {
    let renderer: PreviewRenderer
    let onPrimaryButton: () -> Void
    let onSecondaryButton: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 30
        view.delegate = renderer
        view.backgroundColor = .black
        if #available(iOS 17.2, *) {
            let coordinator = context.coordinator
            view.addInteraction(AVCaptureEventInteraction(
                primary: { event in if event.phase == .ended { coordinator.primary() } },
                secondary: { event in if event.phase == .ended { coordinator.secondary() } }))
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.primary = onPrimaryButton
        context.coordinator.secondary = onSecondaryButton
    }

    final class Coordinator {
        var primary: () -> Void = {}
        var secondary: () -> Void = {}
    }
}
