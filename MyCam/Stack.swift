import CoreImage
import CoreVideo
import Metal

/// Additionne les images du capteur en lumière linéaire, pour la pose longue. À n'utiliser que depuis la file des données.
final class FrameStack {
    private let device: MTLDevice
    private let commands: MTLCommandQueue
    private let gather, resolve: MTLComputePipelineState
    private let trails: Bool
    private var cache: CVMetalTextureCache?
    private var sum: MTLTexture?
    private(set) var count = 0

    /// `trails` garde le plus lumineux de chaque instant (filés de lumière), sinon c'est la moyenne (eau lisse).
    init(trails: Bool) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else {
            throw LUTError("Pose longue impossible : pas de processeur graphique.")
        }
        self.device = device
        self.commands = commands
        self.trails = trails
        let library = try device.makeLibrary(source: Self.source, options: nil)
        guard let a = library.makeFunction(name: "gather"), let b = library.makeFunction(name: "resolve") else { throw LUTError("Pose longue impossible.") }
        gather = try device.makeComputePipelineState(function: a)
        resolve = try device.makeComputePipelineState(function: b)
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat) -> MTLTexture? {
        guard let cache else { return nil }
        let planar = CVPixelBufferIsPlanar(buffer)
        let w = planar ? CVPixelBufferGetWidthOfPlane(buffer, plane) : CVPixelBufferGetWidth(buffer)
        let h = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : CVPixelBufferGetHeight(buffer)
        var made: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, buffer, nil, format, w, h, plane, &made)
        return made.flatMap(CVMetalTextureGetTexture)
    }

    private func run(_ state: MTLComputePipelineState, _ textures: [MTLTexture], _ values: [Float], size: MTLTexture) {
        guard let buffer = commands.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else { return }
        encoder.setComputePipelineState(state)
        for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
        encoder.setBytes(values, length: values.count * 4, index: 0)
        let w = state.threadExecutionWidth
        encoder.dispatchThreads(MTLSize(width: size.width, height: size.height, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: w, height: max(1, state.maxTotalThreadsPerThreadgroup / w), depth: 1))
        encoder.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
    }

    func add(_ frame: CVPixelBuffer) {
        let type = CVPixelBufferGetPixelFormatType(frame)
        let full = type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard full || type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              let y = texture(frame, plane: 0, .r8Unorm), let c = texture(frame, plane: 1, .rg8Unorm) else { return }
        if sum == nil {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: y.width, height: y.height, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            sum = device.makeTexture(descriptor: d)
        }
        guard let sum, sum.width == y.width, sum.height == y.height else { return }
        let matrix = CVBufferCopyAttachment(frame, kCVImageBufferYCbCrMatrixKey, nil) as? String
        let old = matrix == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        let mode: Float = count == 0 ? 0 : (trails ? 2 : 1)
        run(gather, [y, c, sum], [old ? 0.299 : 0.2126, old ? 0.114 : 0.0722, full ? 1 : 0, mode], size: sum)
        count += 1
    }

    func result() -> CIImage? {
        guard let sum, count > 0 else { return nil }
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, sum.width, sum.height, kCVPixelFormatType_64RGBAHalf,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        guard let output = made, let target = texture(output, plane: 0, .rgba16Float), let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        run(resolve, [sum, target], [trails ? 1 : 1 / Float(count)], size: sum)
        return CIImage(cvPixelBuffer: output, options: [.colorSpace: space])
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void gather(texture2d<float, access::read> luma [[texture(0)]], texture2d<float, access::sample> chroma [[texture(1)]],
                       texture2d<float, access::read_write> sum [[texture(2)]], constant float *v [[buffer(0)]],
                       uint2 g [[thread_position_in_grid]]) {
        constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
        float y = luma.read(g).r;
        float2 c = chroma.sample(s, (float2(g) + 0.5) / float2(luma.get_width(), luma.get_height())).rg - 128.0 / 255.0;
        if (v[2] < 0.5) { y = (y - 16.0 / 255.0) * 255.0 / 219.0; c *= 255.0 / 224.0; }
        float kr = v[0], kb = v[1], kg = 1.0 - kr - kb;
        float r = y + 2.0 * (1.0 - kr) * c.y;
        float b = y + 2.0 * (1.0 - kb) * c.x;
        float3 rgb = clamp(float3(r, (y - kr * r - kb * b) / kg, b), 0.0, 1.0);
        rgb = pow(rgb, 2.2);
        if (v[3] > 1.5) rgb = max(rgb, sum.read(g).rgb);
        else if (v[3] > 0.5) rgb += sum.read(g).rgb;
        sum.write(float4(rgb, 1), g);
    }
    kernel void resolve(texture2d<float, access::read> sum [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                        constant float *v [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {
        dst.write(float4(pow(clamp(sum.read(g).rgb * v[0], 0.0, 1.0), 1.0 / 2.2), 1), g);
    }
    """
}

/// Mélange de plusieurs photos : exposition multiple.
enum Blend: String, Codable, CaseIterable, Identifiable {
    case average, lighten, screen
    var id: String { rawValue }
    var label: String {
        switch self {
        case .average: return "Moyenne"
        case .lighten: return "Éclaircir"
        case .screen: return "Superposition"
        }
    }

    func merge(_ images: [CIImage]) -> CIImage? {
        guard var out = images.first else { return nil }
        let extent = out.extent, properties = out.properties
        for (i, image) in images.enumerated().dropFirst() {
            // Les photos peuvent avoir été prises avec un autre objectif : on les ramène à la même taille.
            let fitted = image.transformed(by: CGAffineTransform(scaleX: extent.width / image.extent.width, y: extent.height / image.extent.height))
            switch self {
            case .average:
                out = fitted.applyingFilter("CIMix", parameters: ["inputBackgroundImage": out, "inputAmount": 1 / Double(i + 1)])
            case .lighten: out = fitted.applyingFilter("CILightenBlendMode", parameters: ["inputBackgroundImage": out])
            case .screen: out = fitted.applyingFilter("CIScreenBlendMode", parameters: ["inputBackgroundImage": out])
            }
        }
        return out.cropped(to: extent).settingProperties(properties)
    }
}
