import CoreImage
import MetalKit
import SwiftUI

/// Affiche le flux avec LUT, zebra et focus peaking, et calcule l'histogramme.
final class PreviewRenderer: NSObject, MTKViewDelegate {
    struct Options { var log = false; var zebra: Float?; var peaking = false; var histogram = true }

    let device = MTLCreateSystemDefaultDevice()
    var options = Options()
    var onHistogram: (([SIMD3<Float>]) -> Void)?

    private lazy var commands = device?.makeCommandQueue()
    private lazy var context: CIContext? = device.map {
        CIContext(mtlDevice: $0, options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    }
    private var lut: CubeFilter?
    private var lutKey = ""
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var frame = 0

    func setLUT(_ make: (() -> CubeFilter)?, key: String) {
        guard key != lutKey else { return }
        lutKey = key
        lut = make?()
    }

    func push(_ buffer: CVPixelBuffer) {
        lock.lock(); latest = buffer; lock.unlock()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        lock.lock()
        let pending = latest
        latest = nil
        lock.unlock()
        guard let next = pending, let context, let drawable = view.currentDrawable, let buffer = commands?.makeCommandBuffer() else { return }
        let size = view.drawableSize
        var image = Render.image(next).oriented(.right)
        let scale = max(size.width / image.extent.width, size.height / image.extent.height)
        image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let area = CGRect(origin: .zero, size: size)
        let shift = CGAffineTransform(translationX: area.midX - image.extent.midX, y: area.midY - image.extent.midY)
        image = image.transformed(by: shift).cropped(to: area)

        let signal = image
        if let lut { image = lut.applyRaw(image) }
        frame += 1
        if options.histogram, frame % 6 == 0 { histogram(image, context) }
        if options.peaking { image = peaking(signal, over: image) }
        if let level = options.zebra { image = zebra(signal, over: image, level: level) }

        let target = CIRenderDestination(width: Int(size.width), height: Int(size.height), pixelFormat: view.colorPixelFormat,
                                         commandBuffer: buffer) { drawable.texture }
        _ = try? context.startTask(toRender: image.cropped(to: area), to: target)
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

struct PreviewView: UIViewRepresentable {
    let renderer: PreviewRenderer
    let wideGamut: Bool

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: renderer.device)
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 60
        view.colorPixelFormat = .bgra8Unorm
        view.backgroundColor = .black
        view.delegate = renderer
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: wideGamut ? CGColorSpace.displayP3 : CGColorSpace.itur_709)
    }
}
