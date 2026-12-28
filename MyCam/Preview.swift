import AVFoundation
import CoreImage
import MetalKit
import SwiftUI

/// Affiche le flux avec LUT, zebra et focus peaking, et calcule l'histogramme.
final class PreviewRenderer: NSObject, MTKViewDelegate {
    struct Options { var log = false; var zebra: Float?; var peaking = false; var histogram = true
        var falseColor = false; var waveform = false; var grain: Float = 0 }
    /// Rotation de l'image pour l'écran, en degrés. Elle change quand l'iPhone Duo s'ouvre ou pivote.
    var angle: CGFloat = 90
    private var orientation: CGImagePropertyOrientation { Self.orientation(angle) }
    static func orientation(_ angle: CGFloat) -> CGImagePropertyOrientation {
        switch Int(angle.rounded()) {
        case 0: return .up
        case 180: return .down
        case 270: return .left
        default: return .right
        }
    }

    let device = MTLCreateSystemDefaultDevice()
    var options = Options()
    var onHistogram: (([SIMD3<Float>]) -> Void)?
    var onWaveform: ((CGImage) -> Void)?

    private lazy var commands = device?.makeCommandQueue()
    private lazy var context: CIContext? = device.map {
        CIContext(mtlDevice: $0, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    }
    private var lut: CubeFilter?
    private var lutKey = ""
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var frame = 0
    private var received = 0
    private var drawn = 0
    private var failure: String?
    /// Appelé sur le fil principal quand la première image est réellement affichée.
    var onFirstFrame: (() -> Void)?

    var stats: (received: Int, drawn: Int, failure: String?) {
        lock.lock(); defer { lock.unlock() }
        return (received, drawn, failure)
    }

    func setLUT(_ make: (() -> CubeFilter)?, key: String) {
        guard key != lutKey else { return }
        lutKey = key
        lut = make?()
    }

    func push(_ buffer: CVPixelBuffer) {
        lock.lock(); latest = buffer; received += 1; lock.unlock()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        lock.lock()
        let pending = latest
        latest = nil
        lock.unlock()
        guard let next = pending, let context, let drawable = view.currentDrawable, let buffer = commands?.makeCommandBuffer() else { return }
        let size = view.drawableSize
        var image = Render.image(next).oriented(orientation)
        let scale = max(size.width / image.extent.width, size.height / image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let area = CGRect(origin: .zero, size: size)
        let shift = CGAffineTransform(translationX: area.midX - image.extent.midX, y: area.midY - image.extent.midY)
        image = image.transformed(by: shift).cropped(to: area)

        let signal = image
        if let lut { image = lut.applyRaw(image) }
        frame += 1
        if options.histogram, frame % 6 == 0 { histogram(image, context) }
        if options.waveform, frame % 6 == 3, let made = Waveform.make(image, context) { onWaveform?(made) }
        if options.grain > 0 { image = Grain.apply(image, amount: options.grain, seed: frame) }
        if options.falseColor { image = FalseColor.apply(gray(signal), log: options.log) }
        if options.peaking { image = peaking(signal, over: image) }
        if let level = options.zebra { image = zebra(signal, over: image, level: level) }

        let target = CIRenderDestination(width: Int(size.width), height: Int(size.height), pixelFormat: view.colorPixelFormat,
                                         commandBuffer: buffer) { drawable.texture }
        do {
            _ = try context.startTask(toRender: image.cropped(to: area), to: target)
        } catch {
            lock.lock(); failure = error.localizedDescription; lock.unlock()
            return
        }
        buffer.addCompletedHandler { [weak self] done in
            guard let self else { return }
            self.lock.lock()
            if let error = done.error { self.failure = error.localizedDescription } else { self.drawn += 1 }
            let first = self.drawn == 1 && done.error == nil
            self.lock.unlock()
            if first { DispatchQueue.main.async { self.onFirstFrame?() } }
        }
        buffer.present(drawable)
        buffer.commit()
    }

    private func gray(_ image: CIImage) -> CIImage {
        let w = CIVector(x: 0.2126, y: 0.7152, z: 0.0722, w: 0)
        return image.applyingFilter("CIColorMatrix", parameters: ["inputRVector": w, "inputGVector": w, "inputBVector": w])
    }

    private func peaking(_ signal: CIImage, over image: CIImage) -> CIImage {
        // Le log est peu contrasté, il faut donc plus de gain pour voir les contours.
        let mask = gray(signal).applyingFilter("CIEdges", parameters: ["inputIntensity": options.log ? 9 : 4])
            .applyingFilter("CIColorThreshold", parameters: ["inputThreshold": 0.45])
        let color = CIImage(color: CIColor(red: 1, green: 0.2, blue: 0.1)).cropped(to: image.extent)
        return color.applyingFilter("CIBlendWithMask", parameters: ["inputBackgroundImage": image, "inputMaskImage": mask]).cropped(to: image.extent)
    }

    private func zebra(_ signal: CIImage, over image: CIImage, level: Float) -> CIImage {
        guard let stripes = CIFilter(name: "CIStripesGenerator", parameters: [
            "inputColor0": CIColor.black, "inputColor1": CIColor.white, "inputWidth": 8, "inputSharpness": 1])?.outputImage else { return image }
        let mask = gray(signal).applyingFilter("CIColorThreshold", parameters: ["inputThreshold": level])
        let lines = stripes.transformed(by: CGAffineTransform(rotationAngle: .pi / 4)).cropped(to: image.extent)
        return lines.applyingFilter("CIBlendWithMask", parameters: ["inputBackgroundImage": image, "inputMaskImage": mask]).cropped(to: image.extent)
    }

    private func histogram(_ image: CIImage, _ context: CIContext) {
        let small = image.transformed(by: CGAffineTransform(scaleX: 0.2, y: 0.2))
        let count = 64
        let output = small.applyingFilter("CIAreaHistogram", parameters: [
            "inputExtent": CIVector(cgRect: small.extent), "inputCount": count, "inputScale": 1])
        var bins = [SIMD4<Float>](repeating: .zero, count: count)
        context.render(output, toBitmap: &bins, rowBytes: count * MemoryLayout<SIMD4<Float>>.stride,
                       bounds: CGRect(x: 0, y: 0, width: count, height: 1), format: .RGBAf, colorSpace: nil)
        // Les bords sont ignorés pour l'échelle : un noir bouché écraserait tout le reste.
        let peak = bins[1..<(count - 1)].map { max($0.x, max($0.y, $0.z)) }.max() ?? 0
        guard peak > 0 else { return }
        onHistogram?(bins.map { SIMD3(min($0.x / peak, 1), min($0.y / peak, 1), min($0.z / peak, 1)) })
    }
}

/// L'aperçu système d'Apple est dessous, notre rendu (LUT, zebra, peaking) dessus.
/// Si notre rendu échoue, on voit quand même l'image de la caméra.
final class PreviewContainer: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    let metal: MTKView

    init(camera: Camera) {
        let renderer = camera.preview
        metal = MTKView(frame: .zero, device: renderer.device)
        super.init(frame: .zero)
        backgroundColor = .black
        if let system = layer as? AVCaptureVideoPreviewLayer {
            system.videoGravity = .resizeAspectFill
            self.camera = camera
            // Brancher la session fait tourner la boucle d'événements : interdit pendant une mise en page SwiftUI.
            DispatchQueue.main.async { [weak self] in
                system.session = camera.session
                camera.attach(system)
                self?.reportGeometry()
            }
        }
        metal.framebufferOnly = false
        metal.preferredFramesPerSecond = 60
        metal.colorPixelFormat = .bgra8Unorm
        metal.alpha = renderer.stats.drawn > 0 ? 1 : 0
        metal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        metal.delegate = renderer
        addSubview(metal)
        renderer.onFirstFrame = { [weak self] in self?.metal.alpha = 1 }
    }
    required init?(coder: NSCoder) { nil }

    private weak var camera: Camera?
    private var geometry: NSKeyValueObservation?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        geometry = window?.windowScene?.observe(\.effectiveGeometry, options: [.initial, .new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.reportGeometry() }
        }
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        DispatchQueue.main.async { [weak self] in self?.reportGeometry() }
    }
    /// Toujours appelé après la mise en page en cours, pour ne pas modifier l'état pendant un rendu.
    private func reportGeometry() {
        guard let scene = window?.windowScene else { return }
        let large = traitCollection.horizontalSizeClass == .regular && traitCollection.verticalSizeClass == .regular
        let orientation = scene.effectiveGeometry.interfaceOrientation
        camera?.interfaceChanged(orientation, large: large)
    }
}

struct PreviewView: UIViewRepresentable {
    let camera: Camera
    let wideGamut: Bool

    /// Cadre jetable : SwiftUI en crée un par disposition, et l'unique aperçu passe de l'un à l'autre.
    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            subviews.first?.frame = bounds
        }
    }

    func makeUIView(context: Context) -> Host {
        let host = Host()
        host.addSubview(camera.screen)
        return host
    }

    func updateUIView(_ view: Host, context: Context) {
        (camera.screen.metal.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: wideGamut ? CGColorSpace.displayP3 : CGColorSpace.itur_709)
    }
}

#if targetEnvironment(simulator)
extension PreviewRenderer {
    /// Fausse caméra pour vérifier l'affichage dans le simulateur.
    func startDemo() {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1440, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        guard let made else { return }
        let area = CGRect(x: 0, y: 0, width: 1440, height: 1080)
        let gradient = CIImage(color: CIColor(red: 0.2, green: 0.5, blue: 0.9)).cropped(to: area)
        let spot = CIImage(color: CIColor(red: 0.95, green: 0.6, blue: 0.2)).cropped(to: CGRect(x: 200, y: 200, width: 500, height: 400))
        CIContext().render(spot.composited(over: gradient), to: made)
        Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.push(made) }
        if ProcessInfo.processInfo.environment["MYCAM_TEST"] == "fusion" { DispatchQueue.global().async { Fusion.selfTest(); SelfTest.run() } }
    }
}
#endif
