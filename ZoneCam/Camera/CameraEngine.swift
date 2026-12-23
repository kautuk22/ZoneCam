import AVFoundation
import Combine
import CoreImage
import UIKit

/// Owns the capture session. Published values are only touched on the main thread;
/// everything marked "queue" is only touched on `sessionQueue`.
final class CameraEngine: NSObject, ObservableObject {
    enum Access { case unknown, allowed, denied, noCamera }

    // MARK: State for the screen

    @Published private(set) var access = Access.unknown
    @Published private(set) var mode = CaptureMode.photo
    @Published private(set) var controls = ManualControls()
    @Published private(set) var reading = ExposureReading()
    @Published private(set) var limits = ExposureLimits()
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var lensID = ""
    @Published private(set) var formats: [PhotoFormat] = [.heif12]
    /// What this lens will shoot. `settings.photoFormat` keeps what the photographer asked for.
    @Published private(set) var format = PhotoFormat.heif12
    @Published private(set) var videoCodecs: [VideoCodec] = [.hevc]
    @Published private(set) var frameRates: [Double] = [24, 30]
    @Published private(set) var supportsAppleLog = false
    @Published private(set) var statistics = FrameStatistics()
    @Published private(set) var isCapturing = false
    @Published private(set) var bracketFrame: Int?
    @Published private(set) var isMerging = false
    @Published private(set) var isRecording = false
    @Published private(set) var recordedSeconds = 0.0
    @Published private(set) var audioLevels: [Float] = []
    @Published private(set) var focusMarks: [Double?] = [nil, nil]
    @Published private(set) var angle: Double?
    @Published var message: String?
    @Published var zonesOn = false { didSet { processor.zonesOn = zonesOn } }
    @Published var peakingOn = false { didSet { processor.peakingOn = peakingOn } }
    @Published var gridOn = true
    @Published var bracketCount = 5
    @Published var bracketStep = 1.0

    let processor = FrameProcessor()
    let settings: AppSettings
    let store: ShotStore

    var lens: Lens? { lenses.first { $0.id == lensID } }
    var isBusy: Bool { isCapturing || isRecording }

    // MARK: Queue state

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "zonecam.session")
    private let photoOutput = AVCapturePhotoOutput()
    private let movieOutput = AVCaptureMovieFileOutput()
    private let frameOutput = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var live = ManualControls()
    private var liveMode = CaptureMode.photo
    private var liveLimits = ExposureLimits()
    private var liveVideo = VideoSettings()
    private var isExposureHeld = false
    private var isPrepared = false
    private var meterTimer: DispatchSourceTimer?
    private var pullTimer: DispatchSourceTimer?
    private var photoDelegates: [Int64: PhotoReceiver] = [:]
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var hardwareChoice = HardwareDial.shutter
    private var movieReceiver: MovieReceiver?
    private var cancellables = Set<AnyCancellable>()
    private var wantsRunning = false
    private var restartsLeft = 0

    // MARK: Main thread state

    /// An `AVCaptureControl`, a type that only exists from iOS 18.
    private var hardwareControl: NSObject?
    private var isSavingMovie = false
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    init(settings: AppSettings, store: ShotStore) {
        self.settings = settings
        self.store = store
        super.init()
        processor.onStatistics = { [weak self] statistics in self?.statistics = statistics }
        settings.$hardwareDial
            .dropFirst()
            .sink { [weak self] choice in
                guard let self else { return }
                self.sessionQueue.async {
                    self.hardwareChoice = choice
                    self.installCameraControl()
                }
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: Notification.Name("AVCaptureSessionRuntimeErrorNotification"), object: session)
            .sink { [weak self] _ in
                guard let self else { return }
                self.sessionQueue.async {
                    guard self.wantsRunning, self.restartsLeft > 0 else { return }
                    self.restartsLeft -= 1
                    self.session.startRunning()
                    self.applyControls()
                }
            }
            .store(in: &cancellables)
    }

    // MARK: Starting and stopping

    func start() {
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                access = .denied
                return
            }
            if lenses.isEmpty {
                lenses = Lens.discover()
                lensID = (lenses.first { $0.label == "1×" } ?? lenses.first)?.id ?? ""
            }
            guard let lens else {
                access = .noCamera
                return
            }
            access = .allowed
            UIApplication.shared.isIdleTimerDisabled = true
            let mode = self.mode, video = settings.video, choice = settings.hardwareDial
            sessionQueue.async {
                self.hardwareChoice = choice
                if !self.isPrepared { self.prepare(lens.device, mode: mode, video: video) }
                self.wantsRunning = true
                self.restartsLeft = 3
                if !self.session.isRunning { self.session.startRunning() }
                // Restores settings that stopping may have interrupted, such as a focus pull.
                self.applyControls()
                self.startMeter()
            }
        }
    }

    @MainActor func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        // Gives a clip that is still recording time to be saved after the app leaves the screen.
        if isRecording || isSavingMovie, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in
                // Called on the main thread, and the task must end before this returns.
                MainActor.assumeIsolated { self?.endBackgroundTask() }
            }
        }
        sessionQueue.async {
            self.wantsRunning = false
            self.pullTimer?.cancel()
            self.pullTimer = nil
            self.meterTimer?.cancel()
            self.meterTimer = nil
            if self.movieOutput.isRecording { self.movieOutput.stopRecording() }
            self.session.stopRunning()
        }
    }

    @MainActor private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Changing things

    func update(_ change: (inout ManualControls) -> Void) {
        change(&controls)
        let next = controls
        syncHardwareControl()
        sessionQueue.async {
            // Moving the focus dial or choosing Auto takes over from a focus pull.
            if next.focus != self.live.focus {
                self.pullTimer?.cancel()
                self.pullTimer = nil
            }
            self.live = next
            self.applyControls()
        }
    }

    func setAngle(_ value: Double?) {
        angle = value
        let fps = settings.video.fps
        update { $0.shutter = value.map { ExposureSolver.shutter(angle: $0, fps: fps) } }
    }

    func select(lens: Lens) {
        guard !isBusy, lens.id != lensID else { return }
        lensID = lens.id
        reconfigure()
    }

    func select(mode: CaptureMode) {
        guard !isBusy, mode != self.mode else { return }
        let wasVideo = self.mode == .video
        self.mode = mode
        if wasVideo || mode == .video {
            angle = nil
            controls.shutter = nil
            reconfigure()
        } else {
            sessionQueue.async { self.liveMode = mode }
        }
    }

    func set(video: VideoSettings) {
        guard !isRecording, video != settings.video else { return }
        settings.video = video
        if let angle { controls.shutter = ExposureSolver.shutter(angle: angle, fps: video.fps) }
        reconfigure()
    }

    func set(format: PhotoFormat) {
        settings.photoFormat = format
        self.format = closestFormat(to: format, in: formats)
    }

    func apply(preset: CameraPreset) {
        set(format: preset.format)
        angle = nil
        update { $0 = preset.controls }
    }

    private func closestFormat(to wanted: PhotoFormat, in available: [PhotoFormat]) -> PhotoFormat {
        if available.contains(wanted) { return wanted }
        // Without ProRAW, fall back to HEIF rather than to unprocessed RAW.
        let fallbacks: [PhotoFormat] = switch wanted {
        case .proRAWMax: [.proRAW12, .heifMax, .heif12]
        case .proRAW12: [.heif12]
        case .bayerRAW: [.proRAW12, .heif12]
        case .heifMax, .heif12: [.heif12]
        }
        return fallbacks.first(where: available.contains) ?? available.first ?? .heif12
    }

    /// Focuses and meters at a point given in the upright picture, 0 to 1 on both axes.
    func focus(at point: CGPoint) {
        sessionQueue.async {
            guard let device = self.input?.device else { return }
            let angle = self.frameOutput.connection(with: .video)?.videoRotationAngle ?? 90
            let target: CGPoint = switch Int(angle) {
            case 0: point
            case 180: CGPoint(x: 1 - point.x, y: 1 - point.y)
            case 270: CGPoint(x: 1 - point.y, y: point.x)
            default: CGPoint(x: point.y, y: 1 - point.x)
            }
            self.locked(device) {
                if self.live.focus == nil, device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusPointOfInterest = target
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = target
                    if self.live.isFullAuto { device.exposureMode = .continuousAutoExposure }
                }
            }
        }
    }

    // MARK: Focus pulls

    func setFocusMark(_ index: Int) { focusMarks[index] = reading.focus }

    func clearFocusMarks() { focusMarks = [nil, nil] }

    /// Glides the lens to a stored mark, easing in and out.
    func pullFocus(to index: Int, seconds: Double = 1.5) {
        guard let goal = focusMarks[index] else { return }
        let start = reading.focus
        controls.focus = goal
        let next = controls
        syncHardwareControl()
        sessionQueue.async {
            self.live = next
            self.pullTimer?.cancel()
            self.pullTimer = nil
            guard let device = self.input?.device, device.isLockingFocusWithCustomLensPositionSupported else { return }
            let steps = max(1, Int(seconds * 30))
            var step = 0
            let timer = DispatchSource.makeTimerSource(queue: self.sessionQueue)
            timer.schedule(deadline: .now(), repeating: 1.0 / 30)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                step += 1
                let t = min(1, Double(step) / Double(steps))
                let position = start + (goal - start) * t * t * (3 - 2 * t)
                self.locked(device) { device.setFocusModeLocked(lensPosition: Float(position.clamped(to: 0...1)), completionHandler: nil) }
                if step >= steps {
                    self.pullTimer?.cancel()
                    self.pullTimer = nil
                }
            }
            self.pullTimer = timer
            timer.resume()
        }
    }

    // MARK: The shutter button

    func shutterPressed() {
        guard access == .allowed else { return }
        switch mode {
        case .photo: takePhoto()
        case .bracket: takeBracket()
        case .video: toggleRecording()
        }
    }

    private func takePhoto() {
        guard !isCapturing else { return }
        isCapturing = true
        let format = self.format, details = shotDetails()
        Task { @MainActor in
            defer { isCapturing = false }
            do {
                let photo = try await capture(format)
                let shot = try await store.add(photo.data, fileExtension: photo.fileExtension, details: details)
                await copyToPhotos([shot])
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func takeBracket() {
        guard !isCapturing else { return }
        isCapturing = true
        let format = self.format, details = shotDetails()
        let base = ExposurePair(iso: reading.iso, duration: reading.duration)
        let frames = ExposureSolver.bracket(base: base, frames: bracketCount, step: bracketStep, limits: limits)
        let merge = settings.mergeBrackets, group = UUID()
        Task { @MainActor in
            var saved: [Shot] = []
            do {
                for (index, frame) in frames.enumerated() {
                    bracketFrame = index
                    await holdExposure(frame.exposure)
                    let photo = try await capture(format)
                    var frameDetails = details
                    frameDetails.shutter = frame.exposure.duration
                    frameDetails.iso = frame.exposure.iso
                    frameDetails.bracketEV = frame.ev
                    frameDetails.bracketID = group
                    saved.append(try await store.add(photo.data, fileExtension: photo.fileExtension, details: frameDetails))
                }
            } catch {
                message = error.localizedDescription
            }
            bracketFrame = nil
            releaseExposure()
            isCapturing = false
            await copyToPhotos(saved)
            guard merge, saved.count == frames.count else { return }
            isMerging = true
            defer { isMerging = false }
            do {
                let urls = saved.map { store.url(for: $0) }
                let data = try await Task.detached(priority: .userInitiated) { try BracketMerger.merge(urls: urls) }.value
                var mergedDetails = details
                mergedDetails.bracketID = group
                mergedDetails.isMerged = true
                let shot = try await store.add(data, fileExtension: "heic", details: mergedDetails)
                await copyToPhotos([shot])
            } catch {
                message = error.localizedDescription
            }
        }
    }

    @MainActor private func copyToPhotos(_ shots: [Shot]) async {
        guard settings.saveToPhotos else { return }
        do {
            for shot in shots { try await store.copyToPhotos(shot) }
        } catch {
            message = error.localizedDescription
        }
    }

    private func shotDetails() -> ShotDetails {
        ShotDetails(shutter: reading.duration, iso: reading.iso, lens: lens?.label ?? "", kelvin: reading.kelvin, format: mode == .video ? settings.video.codec.rawValue : format.short)
    }

    private func capture(_ format: PhotoFormat) async throws -> CapturedPhoto {
        try await withCheckedThrowingContinuation { continuation in
            sessionQueue.async {
                // capturePhoto raises an exception, which cannot be caught, without a working connection.
                guard self.session.isRunning, let video = self.photoOutput.connection(with: .video), video.isActive, video.isEnabled else {
                    continuation.resume(throwing: CameraError.noPhotoData)
                    return
                }
                let settings = self.photoSettings(for: format)
                if let connection = self.photoOutput.connection(with: .video), let angle = self.rotation?.videoRotationAngleForHorizonLevelCapture,
                   connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
                let id = settings.uniqueID
                let receiver = PhotoReceiver { result in
                    self.sessionQueue.async { self.photoDelegates[id] = nil }
                    continuation.resume(with: result)
                }
                self.photoDelegates[id] = receiver
                self.photoOutput.capturePhoto(with: settings, delegate: receiver)
            }
        }
    }

    // MARK: Video

    private func toggleRecording() {
        if isRecording {
            sessionQueue.async { self.movieOutput.stopRecording() }
            return
        }
        isRecording = true
        recordedSeconds = 0
        let details = shotDetails()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("mov")
        let receiver = MovieReceiver { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.isSavingMovie = true
                self.isRecording = false
                self.audioLevels = []
                defer {
                    self.isSavingMovie = false
                    self.endBackgroundTask()
                }
                if let error { self.message = error.localizedDescription }
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                do {
                    let shot = try await self.store.add(movie: url, details: details)
                    await self.copyToPhotos([shot])
                } catch {
                    self.message = error.localizedDescription
                }
            }
        }
        sessionQueue.async {
            guard let connection = self.movieOutput.connection(with: .video), connection.isActive else {
                DispatchQueue.main.async {
                    self.isRecording = false
                    Task { @MainActor in self.endBackgroundTask() }
                    self.message = "Video isn't ready yet. Try again in a moment."
                }
                return
            }
            if let angle = self.rotation?.videoRotationAngleForHorizonLevelCapture, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
            let codec = self.liveVideo.codec.type
            if self.movieOutput.availableVideoCodecTypes.contains(codec) {
                self.movieOutput.setOutputSettings([AVVideoCodecKey: codec], for: connection)
            }
            self.movieReceiver = receiver
            self.movieOutput.startRecording(to: url, recordingDelegate: receiver)
        }
    }
}

/// Runs its action the first time only. Used from `sessionQueue`.
private final class Once {
    private var action: (() -> Void)?
    init(_ action: @escaping () -> Void) { self.action = action }
    func run() {
        action?()
        action = nil
    }
}

// MARK: - Session set-up (queue)

private extension CameraEngine {
    func reconfigure() {
        guard let device = lens?.device else { return }
        let mode = self.mode, video = settings.video, next = controls
        sessionQueue.async {
            self.live = next
            self.prepare(device, mode: mode, video: video)
        }
    }

    static let allFrameRates = [24.0, 25, 30, 60, 120]

    /// Swaps any video choice this lens cannot do for the closest one it can.
    static func resolved(_ video: VideoSettings, for device: AVCaptureDevice) -> VideoSettings {
        let formats = ultraHD(device)
        let rates = allFrameRates.filter { fps in formats.contains { supports($0, fps: fps) } }
        var next = video
        if !rates.contains(next.fps), let nearest = rates.min(by: { abs($0 - video.fps) < abs($1 - video.fps) }) { next.fps = nearest }
        if next.codec == .proRes, !formats.contains(where: { isProRes($0) && supports($0, fps: next.fps) }) { next.codec = .hevc }
        if next.appleLog, !formats.contains(where: { $0.supportedColorSpaces.contains(.appleLog) && supports($0, fps: next.fps) }) {
            next.appleLog = false
        }
        return next
    }

    func prepare(_ device: AVCaptureDevice, mode: CaptureMode, video requested: VideoSettings) {
        pullTimer?.cancel()
        pullTimer = nil
        let video = mode == .video ? Self.resolved(requested, for: device) : requested
        if video != requested {
            DispatchQueue.main.async {
                self.settings.video = video
                if let angle = self.angle { self.update { $0.shutter = ExposureSolver.shutter(angle: angle, fps: video.fps) } }
            }
        }
        liveMode = mode
        liveVideo = video
        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = mode != .video
        if input?.device != device {
            if let input { session.removeInput(input) }
            input = nil
            if let next = try? AVCaptureDeviceInput(device: device), session.canAddInput(next) {
                session.addInput(next)
                input = next
            }
        }
        if !session.outputs.contains(frameOutput), session.canAddOutput(frameOutput) {
            session.addOutput(frameOutput)
            frameOutput.alwaysDiscardsLateVideoFrames = true
            frameOutput.setSampleBufferDelegate(processor, queue: processor.queue)
        }
        if mode == .video {
            if session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
            addMicrophone()
            session.sessionPreset = .inputPriority
            configureVideo(device, video)
            if !session.outputs.contains(movieOutput), session.canAddOutput(movieOutput) { session.addOutput(movieOutput) }
        } else {
            if session.outputs.contains(movieOutput) { session.removeOutput(movieOutput) }
            if let audioInput { session.removeInput(audioInput) }
            audioInput = nil
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        }
        session.commitConfiguration()
        // Set here rather than as recording starts, which would disturb the first frames.
        if mode == .video, let connection = movieOutput.connection(with: .video), connection.isVideoStabilizationSupported {
            connection.preferredVideoStabilizationMode = .auto
        }
        // The lens only reports its photo sizes correctly once the change above has taken effect.
        if mode != .video {
            session.beginConfiguration()
            configurePhoto(device)
            session.commitConfiguration()
        }

        rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        isPrepared = input != nil
        readCapabilities(device, mode: mode)
        installCameraControl()
        applyControls()
        DispatchQueue.main.async { self.updatePreviewRotation() }
    }

    func configurePhoto(_ device: AVCaptureDevice) {
        photoOutput.maxPhotoQualityPrioritization = .quality
        if photoOutput.isAppleProRAWSupported { photoOutput.isAppleProRAWEnabled = true }
        if let largest = photoSizes(device).last { photoOutput.maxPhotoDimensions = largest }
    }

    func photoSizes(_ device: AVCaptureDevice) -> [CMVideoDimensions] {
        device.activeFormat.supportedMaxPhotoDimensions.sorted { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }
    }

    func addMicrophone() {
        guard audioInput == nil, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let microphone = AVCaptureDevice.default(for: .audio),
              let next = try? AVCaptureDeviceInput(device: microphone), session.canAddInput(next) else { return }
        session.addInput(next)
        audioInput = next
    }

    static func isProRes(_ format: AVCaptureDevice.Format) -> Bool {
        let type = CMFormatDescriptionGetMediaSubType(format.formatDescription)
        return type == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
    }

    static func ultraHD(_ device: AVCaptureDevice) -> [AVCaptureDevice.Format] {
        let sized = { (width: Int32, height: Int32) in
            device.formats.filter {
                let size = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return size.width == width && size.height == height
            }
        }
        let large = sized(3840, 2160)
        return large.isEmpty ? sized(1920, 1080) : large
    }

    static func supports(_ format: AVCaptureDevice.Format, fps: Double) -> Bool {
        format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= fps && $0.maxFrameRate >= fps }
    }

    func configureVideo(_ device: AVCaptureDevice, _ video: VideoSettings) {
        let usable = Self.ultraHD(device).filter { Self.supports($0, fps: video.fps) }
        let wantsProRes = video.codec == .proRes
        let matching = usable.filter { Self.isProRes($0) == wantsProRes }
        let candidates = matching.isEmpty ? usable : matching
        // Log may only exist on 10-bit formats, even when recording HEVC.
        let logFormats = video.appleLog ? usable.filter { $0.supportedColorSpaces.contains(.appleLog) } : []
        guard let format = logFormats.first(where: { Self.isProRes($0) == wantsProRes }) ?? logFormats.first ?? candidates.first else { return }
        locked(device) {
            device.activeFormat = format
            let frame = CMTime(value: 1, timescale: CMTimeScale(video.fps))
            device.activeVideoMinFrameDuration = frame
            device.activeVideoMaxFrameDuration = frame
            device.activeColorSpace = logFormats.isEmpty ? .sRGB : .appleLog
        }
    }

    func readCapabilities(_ device: AVCaptureDevice, mode: CaptureMode) {
        let format = device.activeFormat
        let slowest = mode == .video ? 1 / liveVideo.fps : format.maxExposureDuration.seconds
        let next = ExposureLimits(
            iso: Double(format.minISO)...Double(format.maxISO),
            duration: format.minExposureDuration.seconds...max(slowest, format.minExposureDuration.seconds),
            slowestAutomatic: mode == .video ? slowest : 1.0 / 15
        )
        liveLimits = next

        var photoFormats: [PhotoFormat] = []
        if mode != .video {
            let types = photoOutput.availableRawPhotoPixelFormatTypes
            let hasLargeSize = photoSizes(device).last.map { Int($0.width) * Int($0.height) > 13_000_000 } ?? false
            if types.contains(where: { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }) {
                photoFormats += hasLargeSize ? [.proRAWMax, .proRAW12] : [.proRAW12]
            }
            if types.contains(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) { photoFormats.append(.bayerRAW) }
            photoFormats += hasLargeSize ? [.heifMax, .heif12] : [.heif12]
        }
        let videoFormats = Self.ultraHD(device)
        let rates = Self.allFrameRates.filter { fps in videoFormats.contains { Self.supports($0, fps: fps) } }
        let codecs: [VideoCodec] = videoFormats.contains(where: { Self.isProRes($0) && Self.supports($0, fps: liveVideo.fps) }) ? [.hevc, .proRes] : [.hevc]
        let log = videoFormats.contains { $0.supportedColorSpaces.contains(.appleLog) && Self.supports($0, fps: liveVideo.fps) }

        DispatchQueue.main.async {
            self.limits = next
            if !photoFormats.isEmpty {
                self.formats = photoFormats
                self.format = self.closestFormat(to: self.settings.photoFormat, in: photoFormats)
            }
            self.frameRates = rates
            self.videoCodecs = codecs
            self.supportsAppleLog = log
        }
    }

    func photoSettings(for format: PhotoFormat) -> AVCapturePhotoSettings {
        let raw = photoOutput.availableRawPhotoPixelFormatTypes
        let settings: AVCapturePhotoSettings
        let proRAW = raw.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
        let bayer = raw.first { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }
        var isBayer = false
        if format == .bayerRAW, let bayer {
            settings = AVCapturePhotoSettings(rawPixelFormatType: bayer)
            isBayer = true
        } else if format.isRAW, let proRAW {
            settings = AVCapturePhotoSettings(rawPixelFormatType: proRAW)
        } else if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        if let device = input?.device {
            let sizes = photoSizes(device)
            let small = sizes.first { Int($0.width) * Int($0.height) >= 11_500_000 } ?? sizes.last
            if let size = format.isFullSize && !isBayer ? sizes.last : small { settings.maxPhotoDimensions = size }
        }
        // Unprocessed RAW must be a single quick frame. With a manual exposure, only .speed stops iOS
        // changing the shutter and ISO at capture.
        let isManual = input?.device.exposureMode == .custom
        settings.photoQualityPrioritization = isBayer || isManual ? .speed : .balanced
        settings.flashMode = .off
        return settings
    }

    /// Lets iPhones with a Camera Control button change one setting from it.
    func installCameraControl() {
        guard #available(iOS 18.0, *), session.supportsControls else { return }
        session.beginConfiguration()
        session.controls.forEach { session.removeControl($0) }
        let control: AVCaptureControl
        let current = input.map { read($0.device) } ?? ExposureReading()
        switch hardwareChoice {
        case .shutter:
            let stops = Ladder.within(liveLimits.duration, Ladder.shutter)
            let picker = AVCaptureIndexPicker("Shutter", symbolName: "camera.aperture", localizedIndexTitles: stops.map(Readout.shutter))
            picker.selectedIndex = Ladder.nearestIndex(to: log2(live.shutter ?? current.duration), in: stops.map { log2($0) })
            picker.setActionQueue(.main) { [weak self] index in
                self?.angle = nil
                self?.update { $0.shutter = stops[index] }
            }
            control = picker
        case .iso:
            let stops = Ladder.within(liveLimits.iso, Ladder.iso)
            let picker = AVCaptureIndexPicker("ISO", symbolName: "camera.filters", localizedIndexTitles: stops.map(Readout.iso))
            picker.selectedIndex = Ladder.nearestIndex(to: log2(live.iso ?? current.iso), in: stops.map { log2($0) })
            picker.setActionQueue(.main) { [weak self] index in self?.update { $0.iso = stops[index] } }
            control = picker
        case .focus:
            let slider = AVCaptureSlider("Focus", symbolName: "scope", in: Float(0)...Float(1))
            slider.value = Float((live.focus ?? current.focus).clamped(to: 0...1))
            slider.setActionQueue(.main) { [weak self] value in self?.update { $0.focus = Double(value) } }
            control = slider
        case .compensation:
            let slider = AVCaptureSlider("Exposure", symbolName: "plusminus.circle", in: Float(-3)...Float(3))
            slider.value = Float(live.compensation.clamped(to: -3...3))
            slider.setActionQueue(.main) { [weak self] value in self?.update { $0.compensation = Double(value) } }
            control = slider
        }
        if session.canAddControl(control) { session.addControl(control) }
        session.setControlsDelegate(self, queue: .main)
        session.commitConfiguration()
        DispatchQueue.main.async { self.hardwareControl = control }
    }

    /// Main thread. Keeps the Camera Control button on the value shown on screen.
    func syncHardwareControl() {
        guard #available(iOS 18.0, *) else { return }
        if let picker = hardwareControl as? AVCaptureIndexPicker {
            let value: Double, stops: [Double]
            switch picker.localizedTitle {
            case "Shutter": (value, stops) = (controls.shutter ?? reading.duration, Ladder.within(limits.duration, Ladder.shutter))
            case "ISO": (value, stops) = (controls.iso ?? reading.iso, Ladder.within(limits.iso, Ladder.iso))
            default: return
            }
            let index = Ladder.nearestIndex(to: log2(value), in: stops.map { log2($0) })
            if index < picker.localizedIndexTitles.count, index != picker.selectedIndex { picker.selectedIndex = index }
        } else if let slider = hardwareControl as? AVCaptureSlider {
            let value: Float
            switch slider.localizedTitle {
            case "Focus": value = Float((controls.focus ?? reading.focus).clamped(to: 0...1))
            case "Exposure": value = Float(controls.compensation.clamped(to: -3...3))
            default: return
            }
            if abs(value - slider.value) > 0.001 { slider.value = value }
        }
    }

    func locked(_ device: AVCaptureDevice, _ body: () -> Void) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        body()
        device.unlockForConfiguration()
    }
}

// MARK: - Exposure, focus and white balance (queue)

private extension CameraEngine {
    func applyControls() {
        guard let device = input?.device else { return }
        let controls = live
        locked(device) {
            let bias = Float(controls.compensation).clamped(to: device.minExposureTargetBias...device.maxExposureTargetBias)
            device.setExposureTargetBias(controls.isFullManual ? 0 : bias, completionHandler: nil)
            if controls.isFullAuto, !isExposureHeld, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            if let focus = controls.focus, device.isLockingFocusWithCustomLensPositionSupported {
                if pullTimer == nil { device.setFocusModeLocked(lensPosition: Float(focus.clamped(to: 0...1)), completionHandler: nil) }
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if let kelvin = controls.kelvin, device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let target = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: Float(kelvin), tint: 0)
                var gains = device.deviceWhiteBalanceGains(for: target)
                let range = 1...device.maxWhiteBalanceGain
                gains.redGain = gains.redGain.clamped(to: range)
                gains.greenGain = gains.greenGain.clamped(to: range)
                gains.blueGain = gains.blueGain.clamped(to: range)
                device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            } else if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
        correctExposure(device)
    }

    func correctExposure(_ device: AVCaptureDevice) {
        guard !isExposureHeld, device.isExposureModeSupported(.custom),
              let next = ExposureSolver.semiAutomatic(live, reading: read(device), limits: liveLimits) else { return }
        expose(device, next)
    }

    func expose(_ device: AVCaptureDevice, _ pair: ExposurePair, done: (() -> Void)? = nil) {
        let format = device.activeFormat
        let shortest = format.minExposureDuration, longest = format.maxExposureDuration
        let wanted = CMTime(seconds: pair.duration, preferredTimescale: 1_000_000_000)
        let duration = CMTimeMaximum(shortest, CMTimeMinimum(longest, wanted))
        let iso = Float(pair.iso).clamped(to: format.minISO...format.maxISO)
        guard (try? device.lockForConfiguration()) != nil else {
            done?()
            return
        }
        device.setExposureModeCustom(duration: duration, iso: iso) { _ in done?() }
        device.unlockForConfiguration()
    }

    func read(_ device: AVCaptureDevice) -> ExposureReading {
        let gains = device.deviceWhiteBalanceGains
        let range = 1...device.maxWhiteBalanceGain
        var kelvin = 5500.0
        if range.contains(gains.redGain), range.contains(gains.greenGain), range.contains(gains.blueGain) {
            kelvin = Double(device.temperatureAndTintValues(for: gains).temperature)
        }
        return ExposureReading(iso: max(1, Double(device.iso)), duration: max(1e-6, device.exposureDuration.seconds),
                               offset: Double(device.exposureTargetOffset), focus: Double(device.lensPosition), kelvin: kelvin)
    }

    func startMeter() {
        meterTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: sessionQueue)
        timer.schedule(deadline: .now(), repeating: 0.12)
        timer.setEventHandler { [weak self] in
            guard let self, let device = self.input?.device else { return }
            if self.live.isFullAuto != true { self.correctExposure(device) }
            let reading = self.read(device)
            let recording = self.movieOutput.isRecording
            let seconds = recording ? self.movieOutput.recordedDuration.seconds : 0
            let levels = self.liveMode == .video
                ? self.movieOutput.connection(with: .audio)?.audioChannels.map(\.averagePowerLevel) ?? []
                : []
            DispatchQueue.main.async {
                if self.reading != reading { self.reading = reading }
                if recording, seconds.isFinite { self.recordedSeconds = seconds }
                if self.audioLevels != levels { self.audioLevels = levels }
            }
        }
        meterTimer = timer
        timer.resume()
    }

    func holdExposure(_ pair: ExposurePair) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                self.isExposureHeld = true
                guard self.session.isRunning, let device = self.input?.device, device.isExposureModeSupported(.custom) else {
                    continuation.resume()
                    return
                }
                // The completion never arrives if the camera stops first, so a timeout backs it up.
                let once = Once { continuation.resume() }
                self.sessionQueue.asyncAfter(deadline: .now() + pair.duration * 4 + 2) { once.run() }
                self.expose(device, pair) { self.sessionQueue.async { once.run() } }
            }
        }
    }

    func releaseExposure() {
        sessionQueue.async {
            self.isExposureHeld = false
            self.applyControls()
        }
    }
}

// MARK: - Rotation and permissions

extension CameraEngine {
    /// Turns the live picture to match the way the screen is being held.
    @MainActor func updatePreviewRotation() {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let angle: CGFloat = switch scene?.interfaceOrientation {
        case .landscapeRight: 0
        case .landscapeLeft: 180
        case .portraitUpsideDown: 270
        default: 90
        }
        sessionQueue.async {
            guard let connection = self.frameOutput.connection(with: .video), connection.isVideoRotationAngleSupported(angle) else { return }
            connection.videoRotationAngle = angle
        }
    }

    /// Asked the first time someone opens Video, not at launch.
    @MainActor func openVideo() async {
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        select(mode: .video)
    }
}

@available(iOS 18.0, *)
extension CameraEngine: AVCaptureSessionControlsDelegate {
    // In Auto the value drifts, so catch up as the button is first touched.
    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) { syncHardwareControl() }
    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {}
    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {}
}
