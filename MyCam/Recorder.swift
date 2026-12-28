import AVFoundation
import VideoToolbox

/// Écrit la vidéo image par image, avec ou sans LUT incrustée. À n'utiliser que depuis la file des données.
final class Recorder {
    let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let filter: CubeFilter?
    private let crop: CGRect?
    private let grain: Float
    /// Ralenti : durée multipliée. Accéléré : une image toutes les `interval` secondes, lues à `fps`.
    enum Pace { case normal, slow(Double), lapse(interval: Double, fps: Int) }
    private let pace: Pace
    private let scope: URL?
    var folderName: String? { external ? url.deletingLastPathComponent().lastPathComponent : nil }
    private let external: Bool
    private var origin = CMTime.zero
    private(set) var frames = 0
    private var started = false
    private(set) var dropped = 0

    init(settings: [String: Any], size: CGSize, format: OSType, transform: CGAffineTransform, filter: CubeFilter?, crop: CGRect?,
         grain: Float = 0, pace: Pace = .normal, folder: URL? = nil) throws {
        self.grain = grain
        self.pace = pace
        external = folder != nil
        scope = folder.flatMap { $0.startAccessingSecurityScopedResource() ? $0 : nil }
        url = (folder ?? FileManager.default.temporaryDirectory).appendingPathComponent("MYCAM_\(Int(Date().timeIntervalSince1970 * 1000)).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Le fichier reste lisible même si l'app est coupée en plein enregistrement.
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        self.filter = filter
        self.crop = crop
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw LUTError("Ce codec n'est pas disponible avec ces réglages.")
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        video.transform = transform
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128000])
        audio.expectsMediaDataInRealTime = true
        if filter != nil || crop != nil || grain > 0 {
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(format),
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        } else {
            adaptor = nil
        }
        writer.add(video)
        if case .normal = pace, writer.canAdd(audio) { writer.add(audio) }   // pas de son en ralenti ni en accéléré
        guard writer.startWriting() else { throw writer.error ?? LUTError("Enregistrement impossible.") }
    }

    func appendVideo(_ sample: CMSampleBuffer) {
        guard writer.status == .writing else { return }
        guard let time = moment(CMSampleBufferGetPresentationTimeStamp(sample)) else { return }
        guard video.isReadyForMoreMediaData else { dropped += 1; return }
        guard adaptor != nil else {
            var kept: CMSampleBuffer? = sample
            if case .normal = pace {} else {
                var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
                kept = nil
                CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample, sampleTimingEntryCount: 1,
                                                      sampleTimingArray: &timing, sampleBufferOut: &kept)
            }
            if let kept, video.append(kept) { frames += 1 } else { dropped += 1 }
            return
        }
        if let source = CMSampleBufferGetImageBuffer(sample) { write(source, time) }
    }

    /// Image déjà composée (double caméra).
    func append(_ source: CVPixelBuffer, at stamp: CMTime) {
        guard writer.status == .writing, let time = moment(stamp) else { return }
        guard video.isReadyForMoreMediaData else { dropped += 1; return }
        write(source, time)
    }

    /// Instant dans le fichier, ou nil si l'image n'est pas à garder.
    private func moment(_ stamp: CMTime) -> CMTime? {
        if !started {
            origin = stamp
            if case .normal = pace { writer.startSession(atSourceTime: stamp) } else { writer.startSession(atSourceTime: .zero) }
            started = true
        }
        switch pace {
        case .normal: return stamp
        case .slow(let factor): return CMTime(seconds: (stamp - origin).seconds * factor, preferredTimescale: 90_000)
        case .lapse(let interval, let fps):
            guard (stamp - origin).seconds >= Double(frames) * interval - 0.004 else { return nil }
            return CMTime(value: CMTimeValue(frames), timescale: CMTimeScale(fps))
        }
    }

    private func write(_ source: CVPixelBuffer, _ time: CMTime) {
        guard let adaptor, let pool = adaptor.pixelBufferPool else { return }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let output = made else { dropped += 1; return }
        Render.bake(source, into: output, with: filter, crop: crop, grain: grain, seed: frames)
        if adaptor.append(output, withPresentationTime: time) { frames += 1 } else { dropped += 1 }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard started, case .normal = pace, writer.status == .writing, audio.isReadyForMoreMediaData else { return }
        audio.append(sample)
    }

    func finish(_ done: @escaping (Result<URL, Error>) -> Void) {
        guard started, writer.status == .writing else {
            let error = writer.error ?? LUTError("Aucune image enregistrée.")
            writer.cancelWriting()
            scope?.stopAccessingSecurityScopedResource()
            done(.failure(error))
            return
        }
        video.markAsFinished()
        if case .normal = pace { audio.markAsFinished() }
        let writer = self.writer, url = self.url, scope = self.scope
        writer.finishWriting {
            defer { scope?.stopAccessingSecurityScopedResource() }
            if writer.status == .completed { done(.success(url)) }
            else { done(.failure(writer.error ?? LUTError("Enregistrement interrompu."))) }
        }
    }

    static let rec709: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
}
