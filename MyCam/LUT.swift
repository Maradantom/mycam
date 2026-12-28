import CoreImage
import CoreVideo
import Foundation

struct LUTError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Table 3D, rouge en premier, comme dans un fichier .cube.
struct CubeTable {
    var size: Int
    var values: [SIMD3<Float>]
    var domainMin = SIMD3<Float>(repeating: 0)
    var domainMax = SIMD3<Float>(repeating: 1)

    static func parse(_ text: String) throws -> CubeTable {
        var table = CubeTable(size: 0, values: [])
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("TITLE") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if line.hasPrefix("LUT_1D_SIZE") { throw LUTError("C'est une LUT 1D. Il faut une LUT 3D (.cube).") }
            if line.hasPrefix("LUT_3D_SIZE") {
                table.size = Int(parts.last ?? "") ?? 0
                continue
            }
            let numbers = parts.compactMap { Float($0) }
            if line.hasPrefix("DOMAIN_MIN"), numbers.count == 3 {
                table.domainMin = SIMD3(numbers[0], numbers[1], numbers[2])
            } else if line.hasPrefix("DOMAIN_MAX"), numbers.count == 3 {
                table.domainMax = SIMD3(numbers[0], numbers[1], numbers[2])
            } else if numbers.count == 3, parts.count == 3 {
                table.values.append(SIMD3(numbers[0], numbers[1], numbers[2]))
            }
        }
        guard table.size >= 2, table.size <= 129,
              table.values.count == table.size * table.size * table.size else {
            throw LUTError("Ce fichier .cube est incomplet ou illisible.")
        }
        return table
    }

    /// Interpolation trilinéaire.
    func sample(_ color: SIMD3<Float>) -> SIMD3<Float> {
        let zero = SIMD3<Float>(repeating: 0), one = SIMD3<Float>(repeating: 1)
        let unit = ((color - domainMin) / (domainMax - domainMin)).clamped(lowerBound: zero, upperBound: one)
        let p = unit * Float(size - 1)
        let r0 = min(Int(p.x), size - 2), g0 = min(Int(p.y), size - 2), b0 = min(Int(p.z), size - 2)
        let fr = p.x - Float(r0), fg = p.y - Float(g0), fb = p.z - Float(b0)
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> { values[r + size * (g + size * b)] }
        func mix(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> { a + (b - a) * t }
        let c00 = mix(at(r0, g0, b0), at(r0 + 1, g0, b0), fr)
        let c10 = mix(at(r0, g0 + 1, b0), at(r0 + 1, g0 + 1, b0), fr)
        let c01 = mix(at(r0, g0, b0 + 1), at(r0 + 1, g0, b0 + 1), fr)
        let c11 = mix(at(r0, g0 + 1, b0 + 1), at(r0 + 1, g0 + 1, b0 + 1), fr)
        return mix(mix(c00, c10, fg), mix(c01, c11, fg), fb)
    }
}

enum AppleLog {
    /// Courbe Apple Log vers lumière linéaire (constantes du livre blanc Apple).
    static func linear(_ p: Float) -> Float {
        let r0: Float = -0.05641088, rt: Float = 0.01, c: Float = 47.28711236
        let beta: Float = 0.00964052, gamma: Float = 0.08550479, delta: Float = 0.69336945
        let pt = c * (rt - r0) * (rt - r0)
        if p >= pt { return pow(2, (p - delta) / gamma) - beta }
        if p >= 0 { return (p / c).squareRoot() + r0 }
        return r0
    }

    /// Conversion simple vers Rec.709 : gamut BT.2020 vers 709, hautes lumières compressées, gamma.
    static func toRec709(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let l = SIMD3<Float>(linear(v.x), linear(v.y), linear(v.z))
        let r = 1.6605 * l.x - 0.5876 * l.y - 0.0728 * l.z
        let g = -0.1246 * l.x + 1.1329 * l.y - 0.0083 * l.z
        let b = -0.0182 * l.x - 0.1006 * l.y + 1.1187 * l.z
        return SIMD3(display(r), display(g), display(b))
    }

    private static func display(_ x: Float) -> Float {
        let v = max(x, 0)
        let knee: Float = 0.5
        let toned = v <= knee ? v : knee + (1 - knee) * (1 - exp(-(v - knee) / (1 - knee)))
        return toned < 0.018 ? 4.5 * toned : 1.099 * pow(toned, 0.45) - 0.099
    }
}

struct LUT: Identifiable {
    enum Kind {
        case look((SIMD3<Float>) -> SIMD3<Float>)   // agit sur une image déjà en Rec.709
        case file(CubeTable)                          // .cube importé, appliqué tel quel
    }
    let id: String
    let name: String
    let kind: Kind
    var isImported: Bool { if case .file = kind { return true } else { return false } }

    /// Table RGBA prête pour Core Image.
    func cube(log: Bool, intensity: Float) -> (size: Int, data: Data) {
        let size: Int
        if case .file(let table) = kind { size = min(max(table.size, 33), 64) } else { size = 33 }
        var out: [Float] = []
        out.reserveCapacity(size * size * size * 4)
        let scale = 1 / Float(size - 1)
        for b in 0..<size {
            for g in 0..<size {
                for r in 0..<size {
                    let input = SIMD3<Float>(Float(r), Float(g), Float(b)) * scale
                    let base: SIMD3<Float>
                    let full: SIMD3<Float>
                    switch kind {
                    case .look(let transform):
                        base = log ? AppleLog.toRec709(input) : input
                        full = transform(base)
                    case .file(let table):
                        base = input
                        full = table.sample(input)
                    }
                    let mixed = base + (full - base) * intensity
                    out.append(min(max(mixed.x, 0), 1))
                    out.append(min(max(mixed.y, 0), 1))
                    out.append(min(max(mixed.z, 0), 1))
                    out.append(1)
                }
            }
        }
        return (size, out.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

enum Looks {
    private static func luma(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }
    private static func curve(_ x: Float, _ amount: Float) -> Float {
        let v = min(max(x, 0), 1)
        return v + (v * v * (3 - 2 * v) - v) * amount
    }
    private static func grade(_ c: SIMD3<Float>, contrast: Float, saturation: Float,
                              shadows: SIMD3<Float>, highlights: SIMD3<Float>, lift: Float = 0) -> SIMD3<Float> {
        var v = SIMD3<Float>(curve(c.x, contrast), curve(c.y, contrast), curve(c.z, contrast))
        let y = luma(v)
        let gray = SIMD3<Float>(repeating: y)
        v = gray + (v - gray) * saturation
        v += shadows * (1 - y) * (1 - y) + highlights * y * y
        return v * (1 - lift) + SIMD3<Float>(repeating: lift)
    }

    static let all: [LUT] = [
        LUT(id: "neutre", name: "Neutre Rec.709", kind: .look { $0 }),
        LUT(id: "cinema", name: "Cinéma", kind: .look {
            grade($0, contrast: 0.6, saturation: 0.95, shadows: SIMD3(-0.03, 0.01, 0.045), highlights: SIMD3(0.04, 0.01, -0.04)) }),
        LUT(id: "pellicule", name: "Pellicule douce", kind: .look {
            grade($0, contrast: 0.25, saturation: 0.85, shadows: SIMD3(0.01, 0.01, 0.02), highlights: SIMD3(0.03, 0.015, -0.02), lift: 0.045) }),
        LUT(id: "archi", name: "Archi claire", kind: .look {
            grade($0 * 1.06, contrast: 0.2, saturation: 0.9, shadows: SIMD3(0, 0.005, 0.01), highlights: SIMD3(0, 0, 0)) }),
        LUT(id: "chaud", name: "Argentique chaud", kind: .look {
            grade($0, contrast: 0.35, saturation: 1.05, shadows: SIMD3(0.015, 0.005, -0.01), highlights: SIMD3(0.05, 0.02, -0.045), lift: 0.03) }),
        LUT(id: "froid", name: "Argentique froid", kind: .look {
            grade($0, contrast: 0.35, saturation: 0.9, shadows: SIMD3(-0.015, 0.01, 0.03), highlights: SIMD3(-0.02, 0.01, 0.02), lift: 0.03) }),
        LUT(id: "diapo", name: "Diapositive", kind: .look {
            grade($0, contrast: 0.85, saturation: 1.3, shadows: SIMD3(-0.01, -0.005, 0.01), highlights: SIMD3(0.01, 0.005, -0.01)) }),
        LUT(id: "fane", name: "Tirage fané", kind: .look {
            grade($0, contrast: 0.05, saturation: 0.65, shadows: SIMD3(0.03, 0.015, 0.03), highlights: SIMD3(0.02, 0.01, -0.05), lift: 0.09) }),
        LUT(id: "nbdur", name: "Noir et blanc dur", kind: .look {
            grade($0, contrast: 1, saturation: 0, shadows: SIMD3(-0.03, -0.03, -0.03), highlights: SIMD3(0.03, 0.03, 0.03)) }),
        LUT(id: "nb", name: "Noir et blanc", kind: .look {
            grade($0, contrast: 0.7, saturation: 0, shadows: SIMD3(0, 0, 0), highlights: SIMD3(0, 0, 0)) }),
    ]
}

/// LUT intégrées et .cube importés, rangés dans Documents/LUTs.
final class LUTStore: ObservableObject {
    @Published private(set) var luts: [LUT] = Looks.all
    private let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LUTs", isDirectory: true)

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        reload()
    }

    func lut(_ id: String?) -> LUT? { luts.first { $0.id == id } }

    func reload() {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let imported: [LUT] = files.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  let table = try? CubeTable.parse(text) else { return nil }
            return LUT(id: "file:" + url.lastPathComponent, name: url.deletingPathExtension().lastPathComponent, kind: .file(table))
        }
        luts = Looks.all + imported
    }

    func add(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw LUTError("Fichier illisible.")
        }
        _ = try CubeTable.parse(text)
        let target = folder.appendingPathComponent(url.deletingPathExtension().lastPathComponent + ".cube")
        try Data(text.utf8).write(to: target, options: .atomic)
        reload()
    }

    func delete(_ lut: LUT) {
        guard lut.id.hasPrefix("file:") else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(String(lut.id.dropFirst(5))))
        reload()
    }
}

/// Applique une LUT. Une instance par file d'exécution : un CIFilter ne se partage pas entre threads.
final class CubeFilter {
    private let size: Int
    private let data: Data
    private let raw = CIFilter(name: "CIColorCube")
    private let managed = CIFilter(name: "CIColorCubeWithColorSpace")

    init(_ lut: LUT, log: Bool, intensity: Float) {
        (size, data) = lut.cube(log: log, intensity: intensity)
        for filter in [raw, managed] {
            filter?.setValue(size, forKey: "inputCubeDimension")
            filter?.setValue(data, forKey: "inputCubeData")
        }
        managed?.setValue(CGColorSpace(name: CGColorSpace.sRGB), forKey: "inputColorSpace")
    }

    /// Sur les valeurs codées du signal vidéo (contexte sans gestion des couleurs).
    func applyRaw(_ image: CIImage) -> CIImage {
        raw?.setValue(image, forKey: kCIInputImageKey)
        return raw?.outputImage ?? image
    }
    /// Sur une photo, avec gestion des couleurs.
    func applyManaged(_ image: CIImage) -> CIImage {
        managed?.setValue(image, forKey: kCIInputImageKey)
        return managed?.outputImage ?? image
    }
}

enum Render {
    /// Sans gestion des couleurs : une LUT log doit recevoir le signal brut.
    static let rawContext = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])
    static let photoContext = CIContext()

    static func image(_ buffer: CVPixelBuffer) -> CIImage {
        CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
    }

    static func tagRec709(_ buffer: CVPixelBuffer) {
        CVBufferRemoveAllAttachments(buffer)
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }

    /// `crop` est exprimé dans le sens du capteur. Sans LUT, les étiquettes de couleur (log compris) sont conservées.
    static func bake(_ input: CVPixelBuffer, into output: CVPixelBuffer, with filter: CubeFilter?, crop: CGRect? = nil,
                     grain: Float = 0, seed: Int = 0) {
        if filter != nil { tagRec709(output) } else {
            CVBufferRemoveAllAttachments(output)
            CVBufferPropagateAttachments(input, output)
            CVBufferRemoveAttachment(output, kCVImageBufferCleanApertureKey)
        }
        var source = image(input)
        if let crop {
            source = source.cropped(to: crop).transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
        }
        let graded = Grain.apply(filter?.applyRaw(source) ?? source, amount: grain, seed: seed)
        rawContext.render(graded, to: output, bounds: source.extent, colorSpace: nil)
    }

    /// Plus grand rectangle centré de ce rapport, en coordonnées paires (exigé par les codecs vidéo).
    static func centered(_ ratio: Double, in size: CGSize) -> CGRect {
        var w = Double(size.width), h = Double(size.height)
        if w / h > ratio { w = h * ratio } else { h = w / ratio }
        let width = (w / 4).rounded(.down) * 4, height = (h / 4).rounded(.down) * 4
        let x = ((Double(size.width) - width) / 4).rounded(.down) * 2, y = ((Double(size.height) - height) / 4).rounded(.down) * 2
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
