import AVFoundation
import Combine
import CoreImage
import ImageIO
import Photos
import UIKit

struct ShotDetails: Codable, Equatable {
    var shutter: Double
    var iso: Double
    var lens: String
    var kelvin: Double
    var format: String
    var bracketEV: Double?
    var bracketID: UUID?
    var isMerged = false
}

struct Shot: Identifiable, Codable, Equatable {
    enum Flag: String, Codable { case clipped = "Clipped", soft = "Soft" }

    var id = UUID()
    var fileName: String
    var date = Date()
    var details: ShotDetails
    var isPicked = false
    var flag: Flag?
    var edit: DevelopEdit?

    var isVideo: Bool { fileName.hasSuffix(".mov") }
    var isRAW: Bool { fileName.hasSuffix(".dng") }
    var title: String { (fileName as NSString).deletingPathExtension }
}

/// Keeps every shot in the app's own folder (visible in the Files app) and copies it to Photos.
@MainActor
final class ShotStore: ObservableObject {
    @Published private(set) var shots: [Shot] = []
    @Published private(set) var freeGigabytes = 0.0

    nonisolated let folder: URL
    private let index: URL
    private let thumbnails: URL

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        folder = documents
        index = support.appendingPathComponent("shots.json")
        thumbnails = support.appendingPathComponent("Thumbnails")
        try? FileManager.default.createDirectory(at: thumbnails, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: index), let saved = try? JSONDecoder().decode([Shot].self, from: data) {
            shots = saved.filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.fileName).path) }
        }
        measureSpace()
    }

    nonisolated func url(for shot: Shot) -> URL { folder.appendingPathComponent(shot.fileName) }
    func thumbnailURL(for shot: Shot) -> URL { thumbnails.appendingPathComponent(shot.id.uuidString + ".jpg") }

    @discardableResult
    func add(_ data: Data, fileExtension: String, details: ShotDetails, toPhotos: Bool) async throws -> Shot {
        var shot = Shot(fileName: nextName(fileExtension), details: details)
        let url = url(for: shot), thumbnail = thumbnailURL(for: shot)
        shot.flag = try await Task.detached(priority: .userInitiated) {
            try data.write(to: url, options: .atomic)
            return Thumbnailer.makeForPhoto(url, saveTo: thumbnail)
        }.value
        insert(shot)
        if toPhotos { try await copyToPhotos(url, type: .photo) }
        return shot
    }

    func add(movie temporary: URL, details: ShotDetails, toPhotos: Bool) async throws {
        let shot = Shot(fileName: nextName("mov"), details: details)
        let url = url(for: shot)
        try FileManager.default.moveItem(at: temporary, to: url)
        await Thumbnailer.makeForMovie(url, saveTo: thumbnailURL(for: shot))
        insert(shot)
        if toPhotos { try await copyToPhotos(url, type: .video) }
    }

    func update(_ id: Shot.ID, _ change: (inout Shot) -> Void) {
        guard let position = shots.firstIndex(where: { $0.id == id }) else { return }
        change(&shots[position])
        save()
    }

    /// Removes the app's copy. Anything already copied to Photos stays there.
    func delete(_ shot: Shot) {
        try? FileManager.default.removeItem(at: url(for: shot))
        try? FileManager.default.removeItem(at: thumbnailURL(for: shot))
        shots.removeAll { $0.id == shot.id }
        save()
    }

    /// Asking iOS for free space is slow, so it is only done after something is saved or deleted.
    private func measureSpace() {
        let folder = self.folder
        Task {
            freeGigabytes = await Task.detached {
                let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                return Double(values?.volumeAvailableCapacityForImportantUsage ?? 0) / 1_000_000_000
            }.value
        }
    }

    private func insert(_ shot: Shot) {
        shots.insert(shot, at: 0)
        save()
    }

    private func save() {
        measureSpace()
        guard let data = try? JSONEncoder().encode(shots) else { return }
        try? data.write(to: index, options: .atomic)
    }

    private func nextName(_ fileExtension: String) -> String {
        let number = UserDefaults.standard.integer(forKey: "shotNumber") + 1
        UserDefaults.standard.set(number, forKey: "shotNumber")
        return String(format: "ZONE_%04d.", number) + fileExtension
    }

    private func copyToPhotos(_ url: URL, type: PHAssetResourceType) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw StoreError.photosDenied }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: type, fileURL: url, options: nil)
        }
    }
}

enum StoreError: LocalizedError {
    case photosDenied
    var errorDescription: String? { "Saved in the app, but not in Photos. Allow Photos access in the Settings app, or turn off “Also save to Photos”." }
}

enum Thumbnailer {
    /// Saves a small preview and checks the picture for blown highlights and missed focus.
    static func makeForPhoto(_ url: URL, saveTo target: URL) -> Shot.Flag? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 600
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        try? UIImage(cgImage: image).jpegData(compressionQuality: 0.85)?.write(to: target)
        guard let small = PictureEffects.bitmap(of: CIImage(cgImage: image), longestSide: 600, context: CIContext()) else { return nil }
        let statistics = FrameStatistics(rgba: small.pixels, width: small.width, height: small.height)
        if statistics.clipped > 0.05 { return .clipped }
        return FrameStatistics.sharpness(rgba: small.pixels, width: small.width, height: small.height) < 12 ? .soft : nil
    }

    static func makeForMovie(_ url: URL, saveTo target: URL) async {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 600)
        guard let image = try? await generator.image(at: .zero).image else { return }
        try? UIImage(cgImage: image).jpegData(compressionQuality: 0.85)?.write(to: target)
    }
}
