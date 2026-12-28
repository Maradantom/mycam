import AVFoundation
import CoreImage
import MetalKit
import SwiftUI

/// Filme ou photographie avec les caméras avant et arrière en même temps.
final class DualCamera: NSObject, ObservableObject, @unchecked Sendable {
    @Published private(set) var recording = false
    @Published private(set) var seconds = 0
    @Published private(set) var ready = false
    @Published var message: String?

    let preview = PreviewRenderer()
    private let session = AVCaptureMultiCamSession()
    private let queue = DispatchQueue(label: "mycam.dual")
    private let dataQueue = DispatchQueue(label: "mycam.dual.data", qos: .userInteractive)
    private let back = AVCaptureVideoDataOutput(), front = AVCaptureVideoDataOutput(), sound = AVCaptureAudioDataOutput()
    private var configured = false           // sur `queue`
    // Sur `dataQueue`
    private var inset: CVPixelBuffer?
    private var last: CVPixelBuffer?
    private var pool: CVPixelBufferPool?
    private var recorder: Recorder?
    private var swapped = false
    private var clock: Timer?

    static var isSupported: Bool { AVCaptureMultiCamSession.isMultiCamSupported }

    /// `angle` : rotation de l'aperçu principal, la même pour les deux capteurs en vertical, opposée en paysage.
    func start(angle: CGFloat) {
        preview.angle = 0
        preview.options = .init(histogram: false)
        queue.async {
            if !self.configured {
                do { try self.configure(angle) } catch {
                    DispatchQueue.main.async { self.message = error.localizedDescription }
                    return
                }
                self.configured = true
            }
            self.session.startRunning()
            DispatchQueue.main.async { self.ready = true }
        }
    }

    func stop(_ done: @escaping () -> Void = {}) {
        if recording { toggle() }
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async(execute: done)
        }
    }

    private func configure(_ angle: CGFloat) throws {
        guard Self.isSupported else { throw LUTError("Cet iPhone ne peut pas utiliser deux caméras à la fois.") }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        try add(.back, back, angle: angle, mirrored: false)
        let opposite: CGFloat = angle == 0 ? 180 : (angle == 180 ? 0 : angle)
        try add(.front, front, angle: opposite, mirrored: true)
        if let mic = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.addInputWithNoConnections(input)
            if let port = input.ports.first(where: { $0.mediaType == .audio }), session.canAddOutput(sound) {
                session.addOutputWithNoConnections(sound)
                sound.setSampleBufferDelegate(self, queue: dataQueue)
                let link = AVCaptureConnection(inputPorts: [port], output: sound)
                if session.canAddConnection(link) { session.addConnection(link) }
            }
        }
        if session.hardwareCost > 1 { throw LUTError("Les deux caméras demandent trop de puissance à cet iPhone.") }
    }

    private func add(_ position: AVCaptureDevice.Position, _ output: AVCaptureVideoDataOutput, angle: CGFloat, mirrored: Bool) throws {
        let failure = LUTError("La double caméra n'a pas pu démarrer.")
        guard let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else { throw failure }
        let input = try AVCaptureDeviceInput(device: d)
        guard session.canAddInput(input) else { throw failure }
        session.addInputWithNoConnections(input)
        // Le format se choisit après l'ajout : une session multi-caméra n'accepte que certains formats.
        let formats = d.formats.filter {
            let size = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            return $0.isMultiCamSupported && size.width == 1920 && size.height == 1080
                && $0.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }
        if let format = formats.first(where: { $0.isVideoBinned }) ?? formats.first, (try? d.lockForConfiguration()) != nil {
            d.activeFormat = format
            d.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
            d.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: 30)
            d.unlockForConfiguration()
        }
        guard let port = input.ports(for: .video, sourceDeviceType: d.deviceType, sourceDevicePosition: position).first,
              session.canAddOutput(output) else { throw failure }
        session.addOutputWithNoConnections(output)
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: dataQueue)
        let link = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(link) else { throw failure }
        session.addConnection(link)
        if link.isVideoRotationAngleSupported(angle) { link.videoRotationAngle = angle }
        if link.isVideoMirroringSupported {
            link.automaticallyAdjustsVideoMirroring = false
            link.isVideoMirrored = mirrored
        }
    }

    func swap() { dataQueue.async { self.swapped.toggle() } }

    private func compose(_ main: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(main), h = CVPixelBufferGetHeight(main)
        if pool == nil {
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA), kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let output = made else { return nil }
        Render.tagRec709(output)
        let area = CGRect(x: 0, y: 0, width: w, height: h)
        func fit(_ image: CIImage, _ size: CGSize) -> CIImage {
            let scale = max(size.width / image.extent.width, size.height / image.extent.height)
            let big = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            return big.cropped(to: CGRect(x: big.extent.midX - size.width / 2, y: big.extent.midY - size.height / 2, width: size.width, height: size.height))
        }
        var image = Render.image(main)
        if let inset {
            let other = Render.image(inset)
            let large = swapped ? fit(other, area.size) : image
            let little = swapped ? image : other
            let size = CGSize(width: Double(w) * 0.3, height: Double(h) * 0.3)
            let gap = Double(min(w, h)) * 0.04, border = Double(min(w, h)) * 0.004
            func place(_ i: CIImage, _ grow: Double) -> CIImage {
                i.transformed(by: CGAffineTransform(translationX: gap - grow - i.extent.minX, y: Double(h) - gap - size.height - grow - i.extent.minY))
            }
            let frame = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: size.width + border * 2, height: size.height + border * 2))
            image = place(fit(little, size), 0).composited(over: place(frame, border)).composited(over: large)
        }
        Render.rawContext.render(image.cropped(to: area), to: output, bounds: area, colorSpace: nil)
        return output
    }

    func photo() {
        dataQueue.async {
            guard let last = self.last, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
            let image = CIImage(cvPixelBuffer: last, options: [.colorSpace: space])
            guard let data = Render.photoContext.heifRepresentation(of: image, format: .RGBA8, colorSpace: space) else { return }
            Task { @MainActor in
                do { try await Library.savePhoto(raw: nil, processed: data); self.message = "Photo enregistrée." }
                catch { self.message = error.localizedDescription }
            }
        }
    }

    func toggle() {
        if recording {
            recording = false
            clock?.invalidate()
            let background = UIApplication.shared.beginBackgroundTask()
            dataQueue.async {
                let made = self.recorder
                self.recorder = nil
                guard let made else { DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(background) }; return }
                made.finish { result in
                    Task { @MainActor in
                        do { try await Library.saveVideo(result.get()) } catch { self.message = error.localizedDescription }
                        UIApplication.shared.endBackgroundTask(background)
                    }
                }
            }
            return
        }
        dataQueue.async {
            guard let last = self.last else { return }
            let size = CGSize(width: CVPixelBufferGetWidth(last), height: CVPixelBufferGetHeight(last))
            do {
                self.recorder = try Recorder(settings: [
                    AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
                    AVVideoColorPropertiesKey: Recorder.rec709], size: size, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    transform: .identity, filter: nil, crop: CGRect(origin: .zero, size: size))
                DispatchQueue.main.async {
                    self.recording = true
                    self.seconds = 0
                    self.clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.seconds += 1 }
                }
            } catch { DispatchQueue.main.async { self.message = error.localizedDescription } }
        }
    }
}

extension DualCamera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === sound { recorder?.appendAudio(sample); return }
        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
        if output === front { inset = buffer; return }
        guard let made = compose(buffer) else { return }
        last = made
        preview.push(made)
        recorder?.append(made, at: CMSampleBufferGetPresentationTimeStamp(sample))
    }
}

private struct DualPreview: UIViewRepresentable {
    let renderer: PreviewRenderer
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 30
        view.delegate = renderer
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {}
}

struct DualView: View {
    let angle: CGFloat
    let close: () -> Void
    @StateObject private var dual = DualCamera()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        let vertical = Int(angle.rounded()) % 180 != 0
        ZStack {
            Color.black.ignoresSafeArea()
            Color.black.aspectRatio(vertical ? 9.0 / 16 : 16.0 / 9, contentMode: .fit)
                .overlay { DualPreview(renderer: dual.preview) }
                .onTapGesture { dual.swap() }
            VStack {
                HStack {
                    Button(action: { dual.stop(close) }) { Image(systemName: "xmark").frame(width: 44, height: 44).background(.black.opacity(0.5), in: Circle()) }
                        .accessibilityLabel("Fermer")
                    Spacer()
                    if dual.recording { Text(String(format: "● %02d:%02d", dual.seconds / 60, dual.seconds % 60)).foregroundStyle(.red).monospacedDigit() }
                }
                Spacer()
                HStack(spacing: 36) {
                    Button(action: dual.photo) { Image(systemName: "camera").frame(width: 50, height: 50).background(.black.opacity(0.5), in: Circle()) }
                        .accessibilityLabel("Prendre une photo")
                    Button(action: dual.toggle) {
                        ZStack {
                            Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                            RoundedRectangle(cornerRadius: dual.recording ? 6 : 29).fill(.red)
                                .frame(width: dual.recording ? 30 : 58, height: dual.recording ? 30 : 58)
                        }
                    }
                    .accessibilityLabel(dual.recording ? "Arrêter" : "Filmer")
                    Button(action: dual.swap) { Image(systemName: "arrow.triangle.2.circlepath.camera").frame(width: 50, height: 50).background(.black.opacity(0.5), in: Circle()) }
                        .accessibilityLabel("Inverser les caméras")
                }
            }
            .foregroundStyle(.white).padding()
        }
        .onAppear { dual.start(angle: angle) }
        .onChange(of: phase) { _, new in
            if new == .background { dual.stop() }
            if new == .active, dual.ready { dual.start(angle: angle) }
        }
        .alert("Double caméra", isPresented: Binding(get: { dual.message != nil }, set: { if !$0 { dual.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(dual.message ?? "") }
    }
}
