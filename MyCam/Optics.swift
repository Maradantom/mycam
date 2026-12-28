import CoreImage
import CoreVideo
import UIKit
import simd

/// Redresse une image comme si l'iPhone avait été tenu parfaitement droit.
enum Perspective {
    /// `up` : direction du haut du monde, vue depuis l'image (droite, haut, devant). `focal` en pixels.
    static func correct(_ image: CIImage, up: SIMD3<Double>, yaw: Double = 0, focal f: Double) -> CIImage {
        let ahead = SIMD3<Double>(0, 0, 1)
        guard length(up) > 0.1, f > 1 else { return image }
        let u = normalize(up)
        // Au-delà, l'image serait trop déformée pour rester utilisable.
        guard abs(u.z) < sin(35 * .pi / 180), u.y > 0.5, abs(atan2(u.x, u.y)) < 20 * .pi / 180 else { return image }
        var forward = normalize(ahead - dot(ahead, u) * u)
        var right = cross(u, forward)
        if yaw != 0 {
            let old = forward
            forward = cos(yaw) * old + sin(yaw) * right
            right = cos(yaw) * right - sin(yaw) * old
        }
        let e = image.extent
        let w = Double(e.width), h = Double(e.height)
        func project(_ x: Double, _ y: Double) -> SIMD2<Double> {
            let d = SIMD3(x, y, f)
            let z = max(dot(d, forward), f * 0.05)
            return SIMD2(dot(d, right), dot(d, u)) * f / z
        }
        func inside(_ x: Double, _ y: Double) -> Bool {
            let d = x * right + y * u + f * forward
            guard d.z > 0 else { return false }
            return abs(d.x / d.z * f) <= w / 2 && abs(d.y / d.z * f) <= h / 2
        }
        let tl = project(-w / 2, h / 2), tr = project(w / 2, h / 2), bl = project(-w / 2, -h / 2), br = project(w / 2, -h / 2)
        // Plus grand cadre de même format qui tient dans l'image redressée.
        let low = min(bl.y, br.y), high = max(tl.y, tr.y), middle = project(0, 0)
        var best = 0.0, centre = middle
        for i in 0...40 {
            let y = low + (high - low) * Double(i) / 40
            var a = 0.0, b = 2.0
            for _ in 0..<18 {
                let s = (a + b) / 2
                let ok = [-1.0, 1].allSatisfy { sx in [-1.0, 1].allSatisfy { sy in inside(middle.x + sx * s * w / 2, y + sy * s * h / 2) } }
                if ok { a = s } else { b = s }
            }
            if a > best { best = a; centre = SIMD2(middle.x, y) }
        }
        guard best > 0.2 else { return image }
        func v(_ p: SIMD2<Double>) -> CIVector { CIVector(x: p.x, y: p.y) }
        let warped = image.applyingFilter("CIPerspectiveTransform", parameters: [
            "inputTopLeft": v(tl), "inputTopRight": v(tr), "inputBottomLeft": v(bl), "inputBottomRight": v(br)])
        let width = (w * best).rounded(.down), height = (h * best).rounded(.down)
        let area = CGRect(x: (centre.x - width / 2).rounded(), y: (centre.y - height / 2).rounded(), width: width, height: height)
        return warped.cropped(to: area).transformed(by: CGAffineTransform(translationX: -area.minX, y: -area.minY)).settingProperties(image.properties)
    }

    /// Haut du monde dans le repère de l'image, d'après la gravité et la position de l'interface.
    static func up(gravity g: SIMD3<Double>, interface: UIInterfaceOrientation) -> SIMD3<Double> {
        switch interface {
        case .landscapeRight: return SIMD3(g.y, -g.x, g.z)
        case .landscapeLeft: return SIMD3(-g.y, g.x, g.z)
        case .portraitUpsideDown: return SIMD3(g.x, g.y, g.z)
        default: return SIMD3(-g.x, -g.y, g.z)
        }
    }

    /// Même chose à partir de curseurs, en degrés.
    static func up(vertical: Double, rotation: Double) -> SIMD3<Double> {
        let v = vertical * .pi / 180, r = rotation * .pi / 180
        return SIMD3(sin(r) * cos(v), cos(r) * cos(v), sin(v))
    }
}

/// Grain argentique : bruit monochrome doux, plus visible dans les tons moyens.
enum Grain {
    private static let noise: CIImage? = CIFilter(name: "CIRandomGenerator")?.outputImage

    static func apply(_ image: CIImage, amount: Float, seed: Int = 0) -> CIImage {
        guard amount > 0, let noise else { return image }
        let size = max(1, max(image.extent.width, image.extent.height) / 1800)
        let gain = CGFloat(amount) * 0.6
        let row = CIVector(x: gain, y: 0, z: 0, w: 0)
        let shift = CGFloat((seed * 131) % 1000)
        let gray = noise.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": row, "inputGVector": row, "inputBVector": row, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0.5 - gain / 2, y: 0.5 - gain / 2, z: 0.5 - gain / 2, w: 1)])
            .transformed(by: CGAffineTransform(translationX: shift, y: shift * 0.7).scaledBy(x: size, y: size))
            .cropped(to: image.extent)
        return gray.applyingFilter("CISoftLightBlendMode", parameters: ["inputBackgroundImage": image]).cropped(to: image.extent)
    }
}

enum Watermark {
    static func apply(_ image: CIImage, text: String) -> CIImage {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return image }
        let unit = min(image.extent.width, image.extent.height)
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.6)
        shadow.shadowBlurRadius = unit * 0.006
        let line = NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: unit * 0.028, weight: .medium),
            .foregroundColor: UIColor.white.withAlphaComponent(0.85), .shadow: shadow])
        let margin = unit * 0.012
        var size = line.size()
        size.width = min(ceil(size.width), image.extent.width * 0.9) + margin * 2
        size.height = ceil(size.height) + margin * 2
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { _ in line.draw(at: CGPoint(x: margin, y: margin)) }
        guard let cg = drawn.cgImage else { return image }
        let label = CIImage(cgImage: cg)
        let gap = unit * 0.02
        return label.transformed(by: CGAffineTransform(translationX: image.extent.maxX - label.extent.width - gap, y: image.extent.minY + gap))
            .composited(over: image).cropped(to: image.extent)
    }
}

/// Tout ce qui s'applique au HEIF après la prise. Le RAW n'est jamais modifié.
struct Recipe {
    var ratio: Double?
    var lut: LUT?
    var intensity: Float = 1
    var grain: Float = 0
    var watermark = ""
    var up: SIMD3<Double>?
    /// Focale divisée par le grand côté de l'image.
    var focal = 0.72

    var isNeutral: Bool { ratio == nil && lut == nil && grain == 0 && watermark.isEmpty && up == nil }

    func develop(_ image: CIImage) -> CIImage {
        var out = image
        if let up { out = Perspective.correct(out, up: up, focal: focal * Double(max(out.extent.width, out.extent.height))) }
        if let ratio {
            let area = Render.centered(ratio, in: out.extent.size).offsetBy(dx: out.extent.minX, dy: out.extent.minY)
            out = out.cropped(to: area).transformed(by: CGAffineTransform(translationX: -area.minX, y: -area.minY))
        }
        if let lut { out = CubeFilter(lut, log: false, intensity: intensity).applyManaged(out) }
        out = Grain.apply(out, amount: grain, seed: Int.random(in: 0..<1000))
        out = Watermark.apply(out, text: watermark)
        return out.settingProperties(image.properties)
    }

    func heif(_ image: CIImage) -> Data? {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        return Render.photoContext.heifRepresentation(of: develop(image), format: .RGBA8, colorSpace: space)
    }

    /// Photo déjà encodée : inchangée si la recette est neutre.
    func apply(to data: Data) -> Data {
        guard !isNeutral, let image = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return data }
        return heif(image) ?? data
    }
}

/// Fausses couleurs : chaque niveau d'exposition a sa teinte.
enum FalseColor {
    private static func gradient(log: Bool) -> CIImage? {
        let grey: ClosedRange<Double> = log ? 0.46...0.51 : 0.38...0.44
        let skin: ClosedRange<Double> = log ? 0.54...0.58 : 0.52...0.57
        let high = log ? 0.86 : 0.94, clip = log ? 0.95 : 0.985
        var bytes: [UInt8] = []
        for i in 0..<256 {
            let v = Double(i) / 255
            let c: (Double, Double, Double)
            if v < 0.02 { c = (0.45, 0.1, 0.65) }
            else if v < 0.09 { c = (0.1, 0.3, 0.95) }
            else if grey.contains(v) { c = (0.2, 0.8, 0.25) }
            else if skin.contains(v) { c = (1, 0.55, 0.65) }
            else if v >= clip { c = (0.95, 0.1, 0.1) }
            else if v >= high { c = (1, 0.88, 0.15) }
            else { c = (v, v, v) }
            bytes += [UInt8(c.0 * 255), UInt8(c.1 * 255), UInt8(c.2 * 255), 255]
        }
        return CIImage(bitmapData: Data(bytes), bytesPerRow: 1024, size: CGSize(width: 256, height: 1), format: .RGBA8, colorSpace: nil)
    }
    private static let video = gradient(log: false), logged = gradient(log: true)

    static func apply(_ gray: CIImage, log: Bool) -> CIImage {
        guard let map = log ? logged : video else { return gray }
        return gray.applyingFilter("CIColorMap", parameters: ["inputGradientImage": map])
    }
}

/// Forme d'onde : la luminosité de chaque colonne de l'image, du noir en bas au blanc en haut.
enum Waveform {
    static let width = 128, height = 64

    static func make(_ image: CIImage, _ context: CIContext) -> CGImage? {
        let rows = 72
        let small = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(width) / image.extent.width, y: CGFloat(rows) / image.extent.height))
        var pixels = [UInt8](repeating: 0, count: width * rows * 4)
        context.render(small, toBitmap: &pixels, rowBytes: width * 4, bounds: CGRect(x: 0, y: 0, width: width, height: rows), format: .RGBA8, colorSpace: nil)
        var hits = [Int](repeating: 0, count: width * height)
        for y in 0..<rows {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let luma = (Int(pixels[i]) * 54 + Int(pixels[i + 1]) * 183 + Int(pixels[i + 2]) * 19) >> 8
                hits[(height - 1 - min(luma, 255) * (height - 1) / 255) * width + x] += 1
            }
        }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        for i in hits.indices where hits[i] > 0 {
            let v = UInt8(min(255, 70 + hits[i] * 28))
            out[i * 4] = v / 2; out[i * 4 + 1] = v; out[i * 4 + 2] = v / 2; out[i * 4 + 3] = v
        }
        guard let data = CGDataProvider(data: Data(out) as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: data,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
