#if targetEnvironment(simulator)
import AVFoundation
import CoreImage

/// Vérifie les moteurs photo et vidéo sans caméra. Résultats dans le journal et dans Documents/fonctions.jpg.
enum SelfTest {
    nonisolated(unsafe) private static var done = false

    static func run() {
        if done { return }
        done = true
        let context = CIContext()
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let area = CGRect(x: 0, y: 0, width: 1200, height: 900)
        var results: [CIImage] = []
        let checks = CIFilter(name: "CICheckerboardGenerator", parameters: ["inputColor0": CIColor(red: 0.85, green: 0.8, blue: 0.7),
            "inputColor1": CIColor(red: 0.2, green: 0.25, blue: 0.35), "inputWidth": 24, "inputSharpness": 1])!.outputImage!.cropped(to: area)
        let marks = [CGRect(x: 130, y: 180, width: 90, height: 60), CGRect(x: 830, y: 610, width: 130, height: 40), CGRect(x: 420, y: 700, width: 50, height: 110),
                     CGRect(x: 960, y: 150, width: 70, height: 130)]
        let scene = marks.reduce(checks) { CIImage(color: CIColor(red: 0.9, green: 0.2, blue: 0.15)).cropped(to: $1).composited(over: $0) }
        func difference(_ a: CIImage, _ b: CIImage) -> Float {
            var v = [Float](repeating: 0, count: 4)
            let inner = area.insetBy(dx: 60, dy: 60)
            let d = a.applyingFilter("CIDifferenceBlendMode", parameters: ["inputBackgroundImage": b])
                .applyingFilter("CIAreaAverage", parameters: ["inputExtent": CIVector(cgRect: inner)])
            context.render(d, toBitmap: &v, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
            return (v[0] + v[1] + v[2]) / 3
        }
        do {
            // Mise au point : moitié gauche nette, puis moitié droite nette avec un cadrage 1 % plus serré.
            let soft = scene.clampedToExtent().applyingGaussianBlur(sigma: 6).cropped(to: area)
            let left = scene.cropped(to: CGRect(x: 0, y: 0, width: 600, height: 900)).composited(over: soft)
            let right = scene.cropped(to: CGRect(x: 600, y: 0, width: 600, height: 900)).composited(over: soft)
                .transformed(by: CGAffineTransform(translationX: 600, y: 450).scaledBy(x: 1.01, y: 1.01).translatedBy(x: -600, y: -450)).cropped(to: area)
            let merged = try Fusion.merge([left, right], evs: [0, 0], focus: true)
            print("FUSION mise au point : ecart avant", difference(left, scene), difference(right, scene), "apres", difference(merged, scene))
            results.append(merged)
        } catch { print("FUSION ECHEC mise au point", error) }
        do {
            // Pose longue : un point lumineux traverse un fond gris.
            for trails in [false, true] {
                let stack = try FrameStack(trails: trails)
                for i in 0..<12 {
                    let dot = CIImage(color: .white).cropped(to: CGRect(x: 60 + i * 90, y: 400, width: 80, height: 80))
                    let frame = dot.composited(over: CIImage(color: CIColor(red: 0.5, green: 0.3, blue: 0.2)).cropped(to: area))
                    guard let b = buffer(frame, 1200, 900) else { continue }
                    stack.add(b)
                }
                guard let out = stack.result() else { throw LUTError("vide") }
                var v = [UInt8](repeating: 0, count: 4)
                context.render(out, toBitmap: &v, rowBytes: 4, bounds: CGRect(x: 600, y: 100, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
                print("FUSION pose longue", trails ? "filés" : "moyenne", stack.count, "images, fond attendu 128 77 51 :", v[0], v[1], v[2])
                results.append(out)
            }
        } catch { print("FUSION ECHEC pose longue", error) }
        // Façade vue en contre-plongée de 15° : les montants convergent, puis doivent redevenir verticaux.
        let f = 860.0, tilt = 15 * Double.pi / 180
        var facade = CIImage(color: CIColor(red: 0.75, green: 0.8, blue: 0.9)).cropped(to: area)
        for k in -5...5 {
            for n in 0..<180 {
                let py = Double(n * 5) - 450
                // Point du monde (X, Y, 1) vu à cette hauteur de l'image.
                let y = (py / f * cos(tilt) + sin(tilt)) / (cos(tilt) - py / f * sin(tilt))
                let px = Double(k) * 0.11 / (y * sin(tilt) + cos(tilt)) * f
                facade = CIImage(color: CIColor(red: 0.1, green: 0.15, blue: 0.3)).cropped(to: CGRect(x: 600 + px - 5, y: py + 450, width: 10, height: 5)).composited(over: facade)
            }
        }
        if let cg = context.createCGImage(facade, from: area) {
            let flat = CIImage(cgImage: cg)
            results.append(flat)
            let up = Perspective.up(vertical: 15, rotation: 0)
            let fixed = Perspective.correct(flat, up: up, focal: f)
            print("FUSION perspective", fixed.extent)
            results.append(fixed)
        }
        let recipe = Recipe(ratio: 1, lut: Looks.all.first { $0.id == "chaud" }, grain: 0.6, watermark: "© Tom Maradan")
        results.append(recipe.develop(scene))
        results.append(FalseColor.apply(CIImage(cgImage: context.createCGImage(ramp(area), from: area)!), log: false))
        if let wave = Waveform.make(ramp(area), Render.rawContext) { results.append(CIImage(cgImage: wave)) }
        if let double = Blend.average.merge([scene, facade.cropped(to: area)]) { results.append(double) }
        var sheet = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 1640, height: 620))
        for (i, image) in results.prefix(10).enumerated() {
            let scale = min(320 / image.extent.width, 300 / image.extent.height)
            let small = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY)).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            sheet = small.transformed(by: CGAffineTransform(translationX: CGFloat(i % 5) * 328, y: i < 5 ? 312 : 4)).composited(over: sheet)
        }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("fonctions.jpg")
        try? context.jpegRepresentation(of: sheet, colorSpace: space)?.write(to: url)
        for (name, pace) in [("normal", Recorder.Pace.normal), ("ralenti x4", .slow(4)), ("accelere", .lapse(interval: 0.5, fps: 25))] { video(name, pace) }
    }

    private static func ramp(_ area: CGRect) -> CIImage {
        CIFilter(name: "CILinearGradient", parameters: ["inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: area.width, y: 0),
            "inputColor0": CIColor.black, "inputColor1": CIColor.white])!.outputImage!.cropped(to: area)
    }

    private static func buffer(_ image: CIImage, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [String: Any](), kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &made)
        guard let made else { return nil }
        Render.tagRec709(made)
        Render.rawContext.render(image, to: made)
        return made
    }

    /// Deux secondes à 30 i/s : durée attendue 2 s, 8 s, puis 4 images à 25 i/s.
    private static func video(_ name: String, _ pace: Recorder.Pace) {
        do {
            let size = CGSize(width: 1280, height: 720)
            let recorder = try Recorder(settings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1280, AVVideoHeightKey: 720], size: size,
                                        format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, transform: .identity, filter: nil,
                                        crop: CGRect(origin: .zero, size: size), grain: 0.3, pace: pace)
            for i in 0..<60 {
                if let b = buffer(ramp(CGRect(origin: .zero, size: size)), 1280, 720) { recorder.append(b, at: CMTime(value: CMTimeValue(3000 + i), timescale: 30)) }
                Thread.sleep(forTimeInterval: 0.03)
            }
            let wait = DispatchSemaphore(value: 0)
            let frames = recorder.frames, dropped = recorder.dropped
            recorder.finish { result in
                Task {
                    do {
                        let duration = try await AVURLAsset(url: result.get()).load(.duration).seconds
                        print("FUSION video \(name) : \(duration) s, \(frames) images, \(dropped) perdues")
                    } catch { print("FUSION ECHEC video \(name) \(error)") }
                    wait.signal()
                }
            }
            wait.wait()
        } catch { print("FUSION ECHEC video \(name) \(error)") }
    }
}
#endif
