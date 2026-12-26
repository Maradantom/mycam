import AVFoundation

enum CaptureMode: String, Codable { case photo, video }

enum PhotoFormat: String, Codable, CaseIterable, Identifiable {
    case heif, bayer, bayerHeif, proRAW, proRAWHeif
    var id: String { rawValue }
    var label: String {
        switch self {
        case .heif: return "HEIF"
        case .bayer: return "RAW"
        case .bayerHeif: return "RAW + HEIF"
        case .proRAW: return "ProRAW"
        case .proRAWHeif: return "ProRAW + HEIF"
        }
    }
    var isBayer: Bool { self == .bayer || self == .bayerHeif }
    var isProRAW: Bool { self == .proRAW || self == .proRAWHeif }
    var hasHeif: Bool { self == .heif || self == .bayerHeif || self == .proRAWHeif }
}

enum VideoColor: String, Codable, CaseIterable, Identifiable {
    case standard, log, log2
    var id: String { rawValue }
    var label: String {
        switch self {
        case .standard: return "Rec.709"
        case .log: return "Apple Log"
        case .log2: return "Apple Log 2"
        }
    }
    var isLog: Bool { self != .standard }
}

enum VideoCodec: String, Codable, CaseIterable, Identifiable {
    case hevc, proResProxy, proResLT, proRes, proResHQ
    var id: String { rawValue }
    var label: String {
        switch self {
        case .hevc: return "HEVC"
        case .proResProxy: return "ProRes Proxy"
        case .proResLT: return "ProRes LT"
        case .proRes: return "ProRes 422"
        case .proResHQ: return "ProRes HQ"
        }
    }
    var av: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .proResProxy: return .proRes422Proxy
        case .proResLT: return .proRes422LT
        case .proRes: return .proRes422
        case .proResHQ: return .proRes422HQ
        }
    }
    var isProRes: Bool { self != .hevc }
}

enum Bracket: String, Codable, CaseIterable, Identifiable {
    case off, exposure, focus
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Non"
        case .exposure: return "Exposition"
        case .focus: return "Mise au point"
        }
    }
}

/// Tous les réglages, sauvegardés entre deux lancements. `nil` veut dire AUTO.
struct Settings: Codable, Equatable {
    var mode: CaptureMode = .photo
    var lensID = ""
    // Exposition et optique
    var iso: Float?
    var shutter: Double?
    var aperture: Float?
    var ev: Float = 0
    var kelvin: Float?
    var tint: Float = 0
    var focus: Float?
    // Photo
    var photoFormat: PhotoFormat = .heif
    var fullResolution = false
    var timer = 0
    var bracket: Bracket = .off
    var bracketCount = 3
    var bracketStep: Float = 1
    var intervalShots = 1
    var intervalSeconds = 5
    // Vidéo
    var uhd = true
    var fps = 25
    var codec: VideoCodec = .hevc
    var color: VideoColor = .standard
    var stabilization = false
    // LUT
    var lutID: String?
    var lutIntensity: Float = 1
    var lutPreview = true
    var lutBake = false
    // Aides à la prise de vue
    var grid = true
    var level = true
    var histogram = true
    var zebra = false
    var zebraLevel: Float = 0.95
    var peaking = false

    var isLog: Bool { mode == .video && color.isLog }

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: "settings"),
              let value = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return value
    }
    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: "settings") }
    }
    /// Vrai si le changement impose de reconfigurer la session, et pas seulement un réglage.
    func needsReconfiguration(from old: Settings) -> Bool {
        mode != old.mode || lensID != old.lensID || uhd != old.uhd || fps != old.fps
            || codec != old.codec || color != old.color || stabilization != old.stabilization
            || photoFormat != old.photoFormat || fullResolution != old.fullResolution
    }
}

/// Valeurs par tiers de diaph et calculs d'exposition.
enum Stops {
    static let iso: [Float] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800,
                               1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
    static let denominators: [Double] = [1, 2, 3, 4, 5, 6, 8, 10, 13, 15, 20, 24, 25, 30, 40, 48, 50, 60, 80, 96,
                                         100, 120, 125, 160, 200, 240, 250, 320, 400, 500, 640, 800, 1000, 1250,
                                         1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12000]
    static let shutter: [Double] = denominators.map { 1 / $0 }

    static func shutterLabel(_ seconds: Double) -> String {
        guard seconds > 0 else { return "—" }
        if seconds >= 0.95 { return String(format: "%.0f s", seconds) }
        return "1/\(Int((1 / seconds).rounded()))"
    }

    /// Décale une exposition de `ev`. La vitesse bouge d'abord, l'ISO absorbe ce qui dépasse.
    static func shifted(duration: Double, iso: Float, ev: Float,
                        durations: ClosedRange<Double>, isos: ClosedRange<Float>) -> (duration: Double, iso: Float) {
        let wanted = duration * pow(2, Double(ev))
        let time = min(max(wanted, durations.lowerBound), durations.upperBound)
        let rest = Float(wanted / time)
        return (time, min(max(iso * rest, isos.lowerBound), isos.upperBound))
    }

    /// 3 vues à 1 EV donnent 0, -1, +1.
    static func bracketOffsets(count: Int, step: Float) -> [Float] {
        var result: [Float] = [0]
        var n = 1
        while result.count < count {
            result.append(-Float(n) * step)
            if result.count < count { result.append(Float(n) * step) }
            n += 1
        }
        return result
    }
}
