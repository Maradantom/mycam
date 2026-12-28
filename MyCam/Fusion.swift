import CoreImage
import Metal
import Vision
import simd

/// Fusionne plusieurs expositions en une seule image (méthode de Mertens : pyramides laplaciennes).
/// Chaque zone vient surtout de la vue où elle est bien exposée. Aucun fichier HDR intermédiaire.
enum Fusion {
    /// Au-delà, la mémoire nécessaire devient risquée sur un téléphone.
    static let maxPixels = 16_000_000.0

    private struct Engine {
        let device: MTLDevice
        let commands: MTLCommandQueue
        let context: CIContext
        let weigh, sharp, down, add, base, collapse, top: MTLComputePipelineState
    }

    private static func makeEngine() throws -> Engine {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else {
            throw LUTError("Fusion impossible : pas de processeur graphique.")
        }
        // Compilé au lancement de la fusion : évite de dépendre de l'outil Metal de Xcode.
        let library = try device.makeLibrary(source: source, options: nil)
        func pipeline(_ name: String) throws -> MTLComputePipelineState {
            guard let function = library.makeFunction(name: name) else { throw LUTError("Fusion impossible (\(name)).") }
            return try device.makeComputePipelineState(function: function)
        }
        return Engine(device: device, commands: commands, context: CIContext(mtlDevice: device, options: [.cacheIntermediates: false]),
                      weigh: try pipeline("weigh"), sharp: try pipeline("sharp"), down: try pipeline("down"), add: try pipeline("add"),
                      base: try pipeline("base"), collapse: try pipeline("collapse"), top: try pipeline("top"))
    }

    /// `evs` : décalage d'exposition de chaque image. La première sert de référence pour l'alignement.
    static func merge(_ inputs: [CIImage], evs: [Float], focus: Bool = false) throws -> CIImage {
        guard let first = inputs.first, inputs.count == evs.count, inputs.count > 1,
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { throw LUTError("Pas assez d'images à fusionner.") }
        let engine = try makeEngine()
        let pixels = Double(first.extent.width * first.extent.height)
        let scale = min(1, (maxPixels / max(pixels, 1)).squareRoot())
        let normalized = inputs.map { normalize($0, scale: scale) }
        let width = Int(normalized[0].extent.width), height = Int(normalized[0].extent.height)
        guard width > 64, height > 64 else { throw LUTError("Images trop petites pour la fusion.") }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        let ready = normalized.map { $0.clampedToExtent().cropped(to: area) }
        let images = focus ? register(ready, context: engine.context) : align(ready, evs: evs, context: engine.context)

        var sizes = [(width, height)]
        while min(sizes.last!.0, sizes.last!.1) > 16, sizes.count < 11 {
            sizes.append(((sizes.last!.0 + 1) / 2, (sizes.last!.1 + 1) / 2))
        }
        func texture(_ level: Int) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: sizes[level].0, height: sizes[level].1, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite, .renderTarget]
            d.storageMode = .private
            guard let t = engine.device.makeTexture(descriptor: d) else { throw LUTError("Mémoire insuffisante pour la fusion.") }
            return t
        }
        let levels = sizes.indices
        let loaded = try texture(0)
        let pyramid = try levels.map { try texture($0) }
        var sum = try levels.map { try texture($0) }
        var next = try levels.map { try texture($0) }

        func run(_ work: (MTLComputeCommandEncoder) -> Void) throws {
            guard let buffer = engine.commands.makeCommandBuffer(), let encoder = buffer.makeComputeCommandEncoder() else {
                throw LUTError("Fusion interrompue.")
            }
            work(encoder)
            encoder.endEncoding()
            buffer.commit()
            buffer.waitUntilCompleted()
            if let error = buffer.error { throw error }
        }
        func dispatch(_ encoder: MTLComputeCommandEncoder, _ state: MTLComputePipelineState, _ textures: [MTLTexture]) {
            encoder.setComputePipelineState(state)
            for (i, t) in textures.enumerated() { encoder.setTexture(t, index: i) }
            let target = textures[textures.count - 1]
            let w = state.threadExecutionWidth
            encoder.dispatchThreads(MTLSize(width: target.width, height: target.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: w, height: max(1, state.maxTotalThreadsPerThreadgroup / w), depth: 1))
        }

        for (index, image) in images.enumerated() {
            try autoreleasepool {
                engine.context.render(image, to: loaded, commandBuffer: nil, bounds: area, colorSpace: space)
                try run { encoder in
                    dispatch(encoder, focus ? engine.sharp : engine.weigh, [loaded, pyramid[0]])
                    for l in levels.dropFirst() { dispatch(encoder, engine.down, [pyramid[l - 1], pyramid[l]]) }
                    for l in levels {
                        let last = l == levels.last
                        if index == 0 {
                            // Première image : rien à additionner.
                            dispatch(encoder, engine.base, [pyramid[l], pyramid[last ? l : l + 1], next[l]])
                        } else {
                            dispatch(encoder, engine.add, [pyramid[l], pyramid[last ? l : l + 1], sum[l], next[l]])
                        }
                    }
                }
                swap(&sum, &next)
            }
        }
        // Reconstruction, du plus petit niveau vers la pleine taille. `next` sert de résultat.
        try run { encoder in
            for l in levels.reversed() {
                if l == levels.last { dispatch(encoder, engine.top, [sum[l], next[l]]) }
                else { dispatch(encoder, engine.collapse, [sum[l], next[l + 1], next[l]]) }
            }
        }
        guard let result = CIImage(mtlTexture: next[0], options: [.colorSpace: space]) else { throw LUTError("Fusion interrompue.") }
        return result.settingProperties(first.properties)
    }

    private static func normalize(_ image: CIImage, scale: Double) -> CIImage {
        let moved = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        guard scale < 1 else { return moved }
        return moved.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": scale, "inputAspectRatio": 1])
    }

    /// Compense les petits mouvements entre les vues, à main levée.
    private static func align(_ images: [CIImage], evs: [Float], context: CIContext) -> [CIImage] {
        let extent = images[0].extent
        let small = min(1, 900 / max(extent.width, extent.height))
        func reduced(_ i: Int) -> CGImage? {
            let even = images[i].applyingFilter("CIExposureAdjust", parameters: ["inputEV": -evs[i]])
                .transformed(by: CGAffineTransform(scaleX: small, y: small))
            return context.createCGImage(even, from: even.extent.integral)
        }
        guard let reference = reduced(0) else { return images }
        return images.indices.map { i in
            guard i > 0, let other = reduced(i) else { return images[i] }
            let request = VNTranslationalImageRegistrationRequest(targetedCGImage: other)
            guard (try? VNImageRequestHandler(cgImage: reference).perform([request])) != nil,
                  let shift = request.results?.first?.alignmentTransform else { return images[i] }
            let x = shift.tx / small, y = shift.ty / small
            // Un décalage énorme veut dire que la recherche s'est trompée.
            guard abs(x) < extent.width * 0.05, abs(y) < extent.height * 0.05, abs(x) + abs(y) > 0.5 else { return images[i] }
            return images[i].clampedToExtent().transformed(by: CGAffineTransform(translationX: x, y: y)).cropped(to: extent)
        }
    }

    /// Changer la mise au point change aussi un peu le cadrage : on recale taille et position.
    private static func register(_ images: [CIImage], context: CIContext) -> [CIImage] {
        let extent = images[0].extent
        let small = min(1, 1200 / max(extent.width, extent.height))
        func reduced(_ image: CIImage) -> CGImage? {
            let i = image.transformed(by: CGAffineTransform(scaleX: small, y: small))
            return context.createCGImage(i, from: i.extent.integral)
        }
        guard let reference = reduced(images[0]) else { return images }
        return images.indices.map { i in
            guard i > 0, let other = reduced(images[i]) else { return images[i] }
            let request = VNHomographicImageRegistrationRequest(targetedCGImage: other)
            guard (try? VNImageRequestHandler(cgImage: reference).perform([request])) != nil,
                  let h = request.results?.first?.warpTransform else { return images[i] }
            func move(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                let p = h * SIMD3<Float>(Float(x * small), Float(y * small), 1)
                return CGPoint(x: CGFloat(p.x / p.z) / small, y: CGFloat(p.y / p.z) / small)
            }
            let w = extent.width, t = extent.height
            let from = [CGPoint(x: 0, y: t), CGPoint(x: w, y: t), .zero, CGPoint(x: w, y: 0)]
            let to = from.map { move($0.x, $0.y) }
            guard zip(from, to).allSatisfy({ hypot($0.x - $1.x, $0.y - $1.y) < w * 0.08 }) else { return images[i] }
            func v(_ p: CGPoint) -> CIVector { CIVector(x: p.x, y: p.y) }
            return images[i].applyingFilter("CIPerspectiveTransform", parameters: [
                "inputTopLeft": v(to[0]), "inputTopRight": v(to[1]), "inputBottomLeft": v(to[2]), "inputBottomRight": v(to[3])])
                .composited(over: images[0]).cropped(to: extent)
        }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
    static float gray(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    static float3 up(texture2d<float, access::sample> t, uint2 p) { return t.sample(lin, float2(p) * 0.5 + 0.5, level(0)).rgb; }

    // Poids : contraste local, saturation, bonne exposition. Rangé dans le canal alpha.
    kernel void weigh(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                      uint2 g [[thread_position_in_grid]]) {
        float2 p = float2(g) + 0.5;
        float3 c = clamp(src.sample(lin, p, level(0)).rgb, 0.0, 1.0);
        float n = 0;
        n += gray(clamp(src.sample(lin, p + float2(1, 0), level(0)).rgb, 0.0, 1.0));
        n += gray(clamp(src.sample(lin, p - float2(1, 0), level(0)).rgb, 0.0, 1.0));
        n += gray(clamp(src.sample(lin, p + float2(0, 1), level(0)).rgb, 0.0, 1.0));
        n += gray(clamp(src.sample(lin, p - float2(0, 1), level(0)).rgb, 0.0, 1.0));
        float contrast = min(abs(4.0 * gray(c) - n), 1.0);
        float m = (c.r + c.g + c.b) / 3.0;
        float saturation = sqrt(((c.r - m) * (c.r - m) + (c.g - m) * (c.g - m) + (c.b - m) * (c.b - m)) / 3.0);
        float3 e = exp(-12.5 * (c - 0.5) * (c - 0.5));
        float w = (contrast + 0.05) * (saturation + 0.1) * e.r * e.g * e.b * 40.0 + 0.001;
        dst.write(float4(c, w), g);
    }
    // Empilement de mise au point : le poids est la netteté autour du pixel.
    kernel void sharp(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                      uint2 g [[thread_position_in_grid]]) {
        float2 p = float2(g) + 0.5;
        float e = 0;
        for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
            float2 q = p + float2(x, y) * 2.0;
            float l = 4.0 * gray(src.sample(lin, q, level(0)).rgb);
            l -= gray(src.sample(lin, q + float2(1, 0), level(0)).rgb) + gray(src.sample(lin, q - float2(1, 0), level(0)).rgb);
            l -= gray(src.sample(lin, q + float2(0, 1), level(0)).rgb) + gray(src.sample(lin, q - float2(0, 1), level(0)).rgb);
            e += abs(l);
        }
        e /= 25.0;
        dst.write(float4(clamp(src.sample(lin, p, level(0)).rgb, 0.0, 1.0), min(e * e * 400.0, 50.0) + 0.0005), g);
    }
    kernel void down(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                     uint2 g [[thread_position_in_grid]]) {
        const float k[5] = {0.0625, 0.25, 0.375, 0.25, 0.0625};
        int2 top = int2(src.get_width(), src.get_height()) - 1;
        float4 v = 0;
        for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++)
            v += src.read(uint2(clamp(int2(g) * 2 + int2(x, y), int2(0), top))) * k[x + 2] * k[y + 2];
        dst.write(v, g);
    }
    static float4 band(texture2d<float, access::sample> fine, texture2d<float, access::sample> coarse, uint2 g) {
        float4 f = fine.sample(lin, float2(g) + 0.5, level(0));
        float3 l = coarse.get_width() == fine.get_width() ? f.rgb : f.rgb - up(coarse, g);
        return float4(l * f.a, f.a);
    }
    kernel void base(texture2d<float, access::sample> fine [[texture(0)]], texture2d<float, access::sample> coarse [[texture(1)]],
                     texture2d<float, access::write> dst [[texture(2)]], uint2 g [[thread_position_in_grid]]) {
        dst.write(band(fine, coarse, g), g);
    }
    kernel void add(texture2d<float, access::sample> fine [[texture(0)]], texture2d<float, access::sample> coarse [[texture(1)]],
                    texture2d<float, access::read> sum [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                    uint2 g [[thread_position_in_grid]]) {
        dst.write(sum.read(g) + band(fine, coarse, g), g);
    }
    kernel void top(texture2d<float, access::read> sum [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                    uint2 g [[thread_position_in_grid]]) {
        float4 s = sum.read(g);
        dst.write(float4(s.rgb / max(s.a, 1e-5), 1), g);
    }
    kernel void collapse(texture2d<float, access::read> sum [[texture(0)]], texture2d<float, access::sample> coarse [[texture(1)]],
                         texture2d<float, access::write> dst [[texture(2)]], uint2 g [[thread_position_in_grid]]) {
        float4 s = sum.read(g);
        dst.write(float4(clamp(s.rgb / max(s.a, 1e-5) + up(coarse, g), -0.5, 1.5), 1), g);
    }
    """
}

#if targetEnvironment(simulator)
extension Fusion {
    /// Scène de synthèse très contrastée, trois expositions, dont une décalée. Résultat dans Documents/fusion.jpg.
    static func selfTest() {
        let size = CGRect(x: 0, y: 0, width: 1200, height: 900)
        func block(_ v: CGFloat, _ r: CGRect) -> CIImage { CIImage(color: CIColor(red: v, green: v * 0.9, blue: v * 0.8)).cropped(to: r) }
        let checks = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputColor0": CIColor(red: 1, green: 1, blue: 1),
            "inputColor1": CIColor(red: 0.55, green: 0.6, blue: 0.7), "inputWidth": 45, "inputSharpness": 1])!.outputImage!.cropped(to: size)
        // À gauche l'ombre (-3 EV), au centre le normal, à droite la lumière (+3 EV) ; repère blanc en haut à gauche.
        func scene(_ ev: Float, _ dx: CGFloat, _ dy: CGFloat) -> CIImage {
            var out = CIImage(color: .black).cropped(to: size)
            for (n, offset) in [Float(-3), 0, 2.5].enumerated() {
                let part = checks.applyingFilter("CIExposureAdjust", parameters: ["inputEV": offset + ev - 1])
                    .applyingFilter("CIColorClamp").cropped(to: CGRect(x: CGFloat(n) * 400, y: 0, width: 400, height: 900))
                out = part.composited(over: out)
            }
            out = block(0.9, CGRect(x: 40, y: 780, width: 80, height: 80)).composited(over: out)
            return out.clampedToExtent().transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: size)
        }
        let evs: [Float] = [0, -2, 2]
        let shots = [scene(0, 0, 0), scene(-2, 9, -6), scene(2, 0, 0)]
        do {
            let began = Date()
            let fused = try merge(shots, evs: evs)
            let context = CIContext()
            func spread(_ image: CIImage, _ x: CGFloat) -> Float {   // écart entre cases claires et sombres
                var a = [Float](repeating: 0, count: 4), b = a
                let r = CGRect(x: x, y: 300, width: 300, height: 300)
                context.render(image.applyingFilter("CIAreaMaximum", parameters: ["inputExtent": CIVector(cgRect: r)]), toBitmap: &a, rowBytes: 16,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                context.render(image.applyingFilter("CIAreaMinimum", parameters: ["inputExtent": CIVector(cgRect: r)]), toBitmap: &b, rowBytes: 16,
                               bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
                return a[0] - b[0]
            }
            let zones: [CGFloat] = [50, 450, 850]
            print("FUSION ok \(fused.extent) en \(Date().timeIntervalSince(began)) s")
            print("FUSION detail normal", zones.map { spread(shots[0], $0) }, "fusion", zones.map { spread(fused, $0) })
            var sheet = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 4800, height: 900))
            for (n, image) in (shots + [fused]).enumerated() {
                sheet = image.transformed(by: CGAffineTransform(translationX: CGFloat(n) * 1200, y: 0)).composited(over: sheet)
            }
            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("fusion.jpg")
            try context.jpegRepresentation(of: sheet.transformed(by: CGAffineTransform(scaleX: 0.3, y: 0.3)),
                                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)?.write(to: url)
        } catch { print("FUSION ECHEC \(error)") }
    }
}
#endif
