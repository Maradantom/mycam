import AVFoundation
import CoreImage
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Applique une LUT après coup, sur une photo (RAW compris) ou une vidéo.
@MainActor final class Editor: ObservableObject {
    @Published var image: UIImage?
    @Published var isVideo = false
    @Published var isRAW = false
    @Published var log = false { didSet { if log != oldValue { reloadVideoFrame() } } }
    @Published var exposure: Float = 0 { didSet { render() } }
    @Published var temperature: Float = 0 { didSet { render() } }
    @Published var vertical: Float = 0 { didSet { render() } }
    @Published var horizontal: Float = 0 { didSet { render() } }
    @Published var rotation: Float = 0 { didSet { render() } }
    @Published var grain: Float = 0 { didSet { render() } }
    @Published var lutID: String? { didSet { rebuildFilter() } }
    @Published var intensity: Float = 1 { didSet { rebuildFilter() } }
    @Published var working = false
    @Published var progress = 0.0
    @Published var message: String?

    var luts: LUTStore?
    private var url: URL?
    private var frame: CIImage?
    private var filter: CubeFilter?
    private var rendering: Task<Void, Never>?
    var ready: Bool { url != nil && !working }

    func open(_ item: PhotosPickerItem) async {
        working = true
        defer { working = false }
        do {
            guard let id = item.itemIdentifier else { throw LUTError("Autorise l'accès à tes photos dans Réglages.") }
            let original = try await Library.original(of: id)
            if let url { try? FileManager.default.removeItem(at: url) }
            url = original.url
            isVideo = original.isVideo
            isRAW = !isVideo && UTType(filenameExtension: original.url.pathExtension)?.conforms(to: .rawImage) == true
            exposure = 0
            temperature = 0
            vertical = 0
            horizontal = 0
            rotation = 0
            if isVideo { reloadVideoFrame() } else { rebuildFilter() }
        } catch { message = error.localizedDescription }
    }

    private func rebuildFilter() {
        filter = luts?.lut(lutID).map { CubeFilter($0, log: isVideo && log, intensity: intensity) }
        render()
    }

    private func reloadVideoFrame() {
        guard isVideo, let url else { return }
        let log = self.log
        Task {
            do { frame = try await VideoLUT.firstFrame(url, log: log) } catch { message = error.localizedDescription }
            rebuildFilter()
        }
    }

    private func developed(scale: Float) -> CIImage? {
        guard let url else { return nil }
        if isRAW, let raw = CIRAWFilter(imageURL: url) {
            raw.scaleFactor = scale
            raw.exposure = exposure
            if temperature != 0 { raw.neutralTemperature += temperature }
            return raw.outputImage
        }
        guard var image = CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) else { return nil }
        let properties = image.properties
        if exposure != 0 { image = image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": exposure]) }
        if temperature != 0 {
            image = image.applyingFilter("CITemperatureAndTint", parameters: [
                "inputNeutral": CIVector(x: CGFloat(6500 + temperature), y: 0), "inputTargetNeutral": CIVector(x: 6500, y: 0)])
        }
        if scale < 1 { image = image.transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))) }
        return image.settingProperties(properties)
    }

    /// Perspective avant la LUT, grain après.
    private func graded(_ base: CIImage) -> CIImage {
        var out = base
        if vertical != 0 || horizontal != 0 || rotation != 0 {
            out = Perspective.correct(out, up: Perspective.up(vertical: Double(vertical), rotation: Double(rotation)),
                                      yaw: Double(horizontal) * .pi / 180, focal: 0.72 * Double(max(out.extent.width, out.extent.height)))
        }
        out = filter?.applyManaged(out) ?? out
        return Grain.apply(out, amount: grain)
    }

    private func render() {
        rendering?.cancel()
        rendering = Task {
            // Regroupe les mouvements rapides d'un curseur.
            try? await Task.sleep(nanoseconds: 40_000_000)
            if Task.isCancelled { return }
            if isVideo {
                guard let frame else { return }
                let result = filter?.applyRaw(frame) ?? frame
                let space = CGColorSpace(name: CGColorSpace.sRGB)
                if let cg = Render.rawContext.createCGImage(result, from: result.extent, format: .BGRA8, colorSpace: space) { image = UIImage(cgImage: cg) }
            } else if let base = developed(scale: 0.3) {
                let result = graded(base)
                if let cg = Render.photoContext.createCGImage(result, from: result.extent) { image = UIImage(cgImage: cg) }
            }
        }
    }

    func export() async {
        guard let url else { return }
        working = true
        progress = 0
        defer { working = false }
        do {
            if isVideo {
                guard let lut = luts?.lut(lutID) else { throw LUTError("Choisis d'abord une LUT.") }
                let output = try await VideoLUT.export(url, filter: CubeFilter(lut, log: log, intensity: intensity), log: log) { value in
                    Task { @MainActor in self.progress = value }
                }
                try await Library.saveVideo(output)
            } else {
                guard let base = developed(scale: 1), let space = CGColorSpace(name: CGColorSpace.displayP3) else { throw LUTError("Image illisible.") }
                let result = graded(base).settingProperties(base.properties)
                guard let data = Render.photoContext.heifRepresentation(of: result, format: .RGBA8, colorSpace: space) else { throw LUTError("Export impossible.") }
                try await Library.savePhoto(raw: nil, processed: data)
            }
            message = "Copie enregistrée dans Photos. L'original n'a pas changé."
        } catch { message = error.localizedDescription }
    }
}

enum VideoLUT {
    private struct Source {
        let reader: AVAssetReader
        let video: AVAssetReaderOutput
        let size: CGSize
        let transform: CGAffineTransform
        let duration: Double
    }

    /// En log, on lit le signal brut. Sinon, iOS convertit d'abord la vidéo (HDR compris) en Rec.709.
    private static func open(_ asset: AVURLAsset, log: Bool) async throws -> Source {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw LUTError("Vidéo illisible.") }
        let duration = try await asset.load(.duration).seconds
        let reader = try AVAssetReader(asset: asset)
        if log {
            let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)])
            reader.add(output)
            return Source(reader: reader, video: output, size: size, transform: transform, duration: duration)
        }
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)])
        output.videoComposition = composition
        reader.add(output)
        return Source(reader: reader, video: output, size: composition.renderSize, transform: .identity, duration: duration)
    }

    static func firstFrame(_ url: URL, log: Bool) async throws -> CIImage {
        let source = try await open(AVURLAsset(url: url), log: log)
        guard source.reader.startReading(), let sample = source.video.copyNextSampleBuffer(),
              let buffer = CMSampleBufferGetImageBuffer(sample) else { throw source.reader.error ?? LUTError("Vidéo illisible.") }
        // Core Image compte l'axe vertical vers le haut, d'où l'angle inversé.
        let angle = -atan2(source.transform.b, source.transform.a)
        var image = Render.image(buffer).transformed(by: CGAffineTransform(rotationAngle: angle))
        let scale = min(1, 1280 / max(image.extent.width, image.extent.height))
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    static func export(_ url: URL, filter: CubeFilter, log: Bool, progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: url)
        let source = try await open(asset, log: log)
        let target = FileManager.default.temporaryDirectory.appendingPathComponent("LUT_\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: target, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(source.size.width), AVVideoHeightKey: Int(source.size.height),
            AVVideoColorPropertiesKey: Recorder.rec709,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Int(source.size.width * source.size.height * 6)]])
        video.transform = source.transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferWidthKey as String: Int(source.size.width),
            kCVPixelBufferHeightKey as String: Int(source.size.height),
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        writer.add(video)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if let track = try await asset.loadTracks(withMediaType: .audio).first {
            let hint = try await track.load(.formatDescriptions).first
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            if source.reader.canAdd(output), writer.canAdd(input) {
                source.reader.add(output)
                writer.add(input)
                audioOutput = output
                audioInput = input
            }
        }
        guard source.reader.startReading() else { throw source.reader.error ?? LUTError("Lecture impossible.") }
        guard writer.startWriting() else { throw writer.error ?? LUTError("Écriture impossible.") }
        writer.startSession(atSourceTime: .zero)

        var videoDone = false
        var audioDone = audioInput == nil
        while !videoDone || !audioDone {
            guard writer.status == .writing else { throw writer.error ?? LUTError("Export interrompu.") }
            var idle = true
            if !videoDone, video.isReadyForMoreMediaData {
                idle = false
                try autoreleasepool {
                    guard let sample = source.video.copyNextSampleBuffer() else { video.markAsFinished(); videoDone = true; return }
                    guard let input = CMSampleBufferGetImageBuffer(sample), let pool = adaptor.pixelBufferPool else { return }
                    var made: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
                    guard let output = made else { throw LUTError("Mémoire insuffisante.") }
                    Render.bake(input, into: output, with: filter)
                    let time = CMSampleBufferGetPresentationTimeStamp(sample)
                    _ = adaptor.append(output, withPresentationTime: time)
                    if source.duration > 0 { progress(time.seconds / source.duration) }
                }
            }
            if !audioDone, let audioInput, let audioOutput, audioInput.isReadyForMoreMediaData {
                idle = false
                if let sample = audioOutput.copyNextSampleBuffer() { audioInput.append(sample) }
                else { audioInput.markAsFinished(); audioDone = true }
            }
            if idle { try await Task.sleep(nanoseconds: 5_000_000) }
        }
        if source.reader.status == .failed { throw source.reader.error ?? LUTError("Lecture interrompue.") }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? LUTError("Export interrompu.") }
        return target
    }
}

struct EditorView: View {
    @EnvironmentObject var luts: LUTStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var editor = Editor()
    @State private var item: PhotosPickerItem?

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                Group {
                    if let image = editor.image {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else {
                        ContentUnavailableView("Choisis une photo ou une vidéo", systemImage: "photo.on.rectangle",
                                               description: Text("Les RAW et les vidéos log s'ouvrent dans leur version d'origine."))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if editor.working {
                        VStack { ProgressView(); if editor.progress > 0 { Text("\(Int(editor.progress * 100)) %").monospacedDigit() } }
                            .padding(20).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
                    }
                }
                if editor.image != nil { adjustments.frame(width: wide ? 340 : nil, height: wide ? nil : 330).disabled(editor.working) }
            }
            }
            .navigationTitle("Développer").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Fermer") { dismiss() }.disabled(editor.working) }
                ToolbarItem(placement: .principal) {
                    PhotosPicker("Choisir", selection: $item, matching: .any(of: [.images, .videos]),
                                 preferredItemEncoding: .current, photoLibrary: .shared()).disabled(editor.working)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Exporter") { Task { await editor.export() } }.disabled(!editor.ready) }
            }
            .alert("Développer", isPresented: Binding(get: { editor.message != nil }, set: { if !$0 { editor.message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(editor.message ?? "") }
        }
        .onAppear { editor.luts = luts }
        .onChange(of: item) { _, new in if let new { Task { await editor.open(new) } } }
    }

    private func slider(_ name: String, _ value: Binding<Float>, _ limit: Float) -> some View {
        VStack(alignment: .leading) {
            Text("\(name) : " + String(format: "%+.1f°", value.wrappedValue))
            Slider(value: value, in: -limit...limit)
        }
    }

    private var adjustments: some View {
        Form {
            Section {
                if editor.isVideo {
                    Toggle("Vidéo filmée en Apple Log", isOn: $editor.log)
                } else {
                    VStack(alignment: .leading) {
                        Text("Exposition : " + String(format: "%+.1f EV", editor.exposure))
                        Slider(value: $editor.exposure, in: -3...3)
                    }
                    VStack(alignment: .leading) {
                        Text("Température : " + String(format: "%+.0f K", editor.temperature))
                        Slider(value: $editor.temperature, in: -2000...2000)
                    }
                    slider("Verticales", $editor.vertical, 30)
                    slider("Horizontales", $editor.horizontal, 25)
                    slider("Rotation", $editor.rotation, 15)
                    VStack(alignment: .leading) {
                        Text("Grain : \(Int(editor.grain * 100)) %")
                        Slider(value: $editor.grain, in: 0...1)
                    }
                }
                if editor.lutID != nil { IntensitySlider(value: $editor.intensity) }
            }
            LUTPicker(selection: $editor.lutID)
        }
    }
}
