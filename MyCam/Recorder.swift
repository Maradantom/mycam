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
    private var started = false
    private(set) var dropped = 0

    init(settings: [String: Any], size: CGSize, tenBit: Bool, transform: CGAffineTransform, filter: CubeFilter?) throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("MYCAM_\(Int(Date().timeIntervalSince1970)).mov")
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // Le fichier reste lisible même si l'app est coupée en plein enregistrement.
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        self.filter = filter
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
        if filter != nil {
            let format = tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(format),
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        } else {
            adaptor = nil
        }
        writer.add(video)
        if writer.canAdd(audio) { writer.add(audio) }
        guard writer.startWriting() else { throw writer.error ?? LUTError("Enregistrement impossible.") }
    }

    func appendVideo(_ sample: CMSampleBuffer) {
        guard writer.status == .writing else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        if !started {
            writer.startSession(atSourceTime: time)
            started = true
        }
        guard video.isReadyForMoreMediaData else { dropped += 1; return }
        guard let adaptor else {
            if !video.append(sample) { dropped += 1 }
            return
        }
        guard let source = CMSampleBufferGetImageBuffer(sample), let pool = adaptor.pixelBufferPool else { return }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let output = made else { dropped += 1; return }
        Render.bake(source, into: output, with: filter)
        if !adaptor.append(output, withPresentationTime: time) { dropped += 1 }
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard started, writer.status == .writing, audio.isReadyForMoreMediaData else { return }
        audio.append(sample)
    }

    func finish(_ done: @escaping (Result<URL, Error>) -> Void) {
        guard started, writer.status == .writing else {
            let error = writer.error ?? LUTError("Aucune image enregistrée.")
            writer.cancelWriting()
            done(.failure(error))
            return
        }
        video.markAsFinished()
        audio.markAsFinished()
        let writer = self.writer, url = self.url
        writer.finishWriting {
            if writer.status == .completed { done(.success(url)) }
            else { done(.failure(writer.error ?? LUTError("Enregistrement interrompu."))) }
        }
    }

    static let rec709: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
}
