import AVFoundation

struct CapturedPhoto {
    var data: Data
    var fileExtension: String
}

/// Waits for one photo to finish and hands back its file data.
final class PhotoReceiver: NSObject, AVCapturePhotoCaptureDelegate {
    private var result: Result<CapturedPhoto, Error> = .failure(CameraError.noPhotoData)
    private let finish: (Result<CapturedPhoto, Error>) -> Void

    init(finish: @escaping (Result<CapturedPhoto, Error>) -> Void) { self.finish = finish }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            result = .failure(error)
        } else if let data = photo.fileDataRepresentation() {
            result = .success(CapturedPhoto(data: data, fileExtension: photo.isRawPhoto ? "dng" : "heic"))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { result = .failure(error) }
        finish(result)
    }
}

final class MovieReceiver: NSObject, AVCaptureFileOutputRecordingDelegate {
    private let finish: (Error?) -> Void

    init(finish: @escaping (Error?) -> Void) { self.finish = finish }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL, from connections: [AVCaptureConnection], error: Error?) {
        // A full disk or a phone call reports an error but still leaves a playable file.
        let isUsable = (error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false
        finish(isUsable ? nil : error)
    }
}
