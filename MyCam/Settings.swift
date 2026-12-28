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

/// Ce que fait le déclencheur en photo.
enum Drive: String, Codable, CaseIterable, Identifiable {
    case single, burst, exposure, focus, long, multi
    var id: String { rawValue }
    var label: String {
        switch self {
        case .single: return "Vue par vue"
        case .burst: return "Rafale"
        case .exposure: return "Bracketing d'exposition"
        case .focus: return "Empilement de mise au point"
        case .long: return "Pose longue"
        case .multi: return "Exposition multiple"
        }
    }
    var icon: String {
        switch self {
        case .single: return "camera"
        case .burst: return "square.stack.3d.down.right"
        case .exposure: return "plusminus"
        case .focus: return "square.3.layers.3d"
        case .long: return "water.waves"
        case .multi: return "square.on.square"
        }
    }
}

/// Rythme d'enregistrement en vidéo.
enum Rhythm: String, Codable, CaseIterable, Identifiable {
    case normal, slow, lapse
    var id: String { rawValue }
    var label: String {
        switch self {
        case .normal: return "Vitesse normale"
        case .slow: return "Ralenti"
        case .lapse: return "Accéléré (timelapse)"
        }
    }
    var icon: String {
        switch self {
        case .normal: return "video"
        case .slow: return "tortoise"
        case .lapse: return "hare"
        }
    }
}

enum Stabilizer: String, Codable, CaseIterable, Identifiable {
    case off, standard, cinematic, extended, action
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "Non"
        case .standard: return "Standard"
        case .cinematic: return "Cinéma"
        case .extended: return "Cinéma renforcée"
        case .action: return "Action"
        }
    }
    var mode: AVCaptureVideoStabilizationMode {
        switch self {
        case .off: return .off
        case .standard: return .standard
        case .cinematic: return .cinematic
        case .extended: return .cinematicExtended
        case .action: return .cinematicExtendedEnhanced
        }
    }
}

/// Cadrage. Le sens (vertical ou horizontal) suit l'écran, sauf si on l'inverse.
enum FrameRatio: String, Codable, CaseIterable, Identifiable {
    case native, wide, classic, standard, large, square, univisium, scope
    var id: String { rawValue }
    /// Grand côté divisé par petit côté.
    private var sides: (Double, Double)? {
        switch self {
        case .native: return nil
        case .wide: return (16, 9)
        case .classic: return (3, 2)
        case .standard: return (4, 3)
        case .large: return (5, 4)
        case .square: return (1, 1)
        case .univisium: return (2, 1)
        case .scope: return (2.39, 1)
        }
    }
    var value: Double? { sides.map { $0.0 / $0.1 } }
    func label(vertical: Bool) -> String {
        guard let sides else { return "Plein capteur" }
        func text(_ v: Double) -> String { v == v.rounded() ? "\(Int(v))" : String(v).replacingOccurrences(of: ".", with: ",") }
        return vertical ? "\(text(sides.1)):\(text(sides.0))" : "\(text(sides.0)):\(text(sides.1))"
    }
}

enum ButtonLook: String, Codable, CaseIterable, Identifiable {
    case filled, glass, outline, clear
    var id: String { rawValue }
    var label: String {
        switch self {
        case .filled: return "Pleins"
        case .glass: return "Verre"
        case .outline: return "Contour"
        case .clear: return "Transparents"
        }
    }
}

/// Tous les réglages, sauvegardés entre deux lancements. `nil` veut dire AUTO.
struct Settings: Codable, Equatable {
    var mode: CaptureMode = .photo
    var lensID = ""
    var zoom: Double = 1
    // Cadrage et rotation
    var photoRatio: FrameRatio = .native
    var videoRatio: FrameRatio = .native
    var ratioFlipped = false
    var lockedOrientation: Int?   // UIInterfaceOrientation, nil = rotation automatique
    // Apparence
    var accent: UInt32 = 0xFFB021
    var buttonLook: ButtonLook = .filled
    var tintedShutter = false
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
    var drive: Drive = .single
    var burstCount = 10
    var longSeconds = 4
    var longTrails = false
    var multiCount = 2
    var multiBlend: Blend = .average
    var focusMerge = true
    var straighten = false
    var grain: Float = 0
    var watermark = ""
    var bracketCount = 3
    var bracketStep: Float = 1
    var bracketMerge = true
    var bracketKeep = true
    var intervalShots = 1
    var intervalSeconds = 5
    // Vidéo
    var uhd = true
    var fps = 25
    var codec: VideoCodec = .hevc
    var color: VideoColor = .standard
    var stabilizer: Stabilizer = .off
    var rhythm: Rhythm = .normal
    var slowFPS = 120
    var lapseSeconds: Double = 1
    var micID = ""
    var toFolder = false
    // Bascule de point
    var rack = false
    var rackSeconds: Double = 1.5
    var rackA: Float?
    var rackB: Float?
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
    var falseColor = false
    var waveform = false

    /// Cadence du capteur : en ralenti, elle est bien plus haute que celle du fichier.
    var rate: Int { rhythm == .slow ? slowFPS : fps }
    var isLog: Bool { mode == .video && color.isLog }
    var ratio: FrameRatio { mode == .photo ? photoRatio : videoRatio }

    /// Largeur divisée par hauteur, telle qu'affichée. `upright` : l'écran montre l'image à la verticale.
    func displayRatio(upright: Bool) -> Double {
        guard let value = ratio.value else {
            let sensor = mode == .photo ? 4.0 / 3 : 16.0 / 9
            return upright ? 1 / sensor : sensor
        }
        return upright != ratioFlipped ? 1 / value : value
    }

    static func load(_ key: String = "settings") -> Settings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let base = try? JSONEncoder().encode(Settings()),
              var all = (try? JSONSerialization.jsonObject(with: base)) as? [String: Any] else { return Settings() }
        // Les réglages ajoutés par une mise à jour prennent leur valeur d'origine, les autres sont gardés.
        all.merge(saved) { _, kept in kept }
        guard let merged = try? JSONSerialization.data(withJSONObject: all),
              let value = try? JSONDecoder().decode(Settings.self, from: merged) else { return Settings() }
        return value
    }
    func save(_ key: String = "settings") {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: key) }
    }
    /// Vrai si le changement impose de reconfigurer la session, et pas seulement un réglage.
    func needsReconfiguration(from old: Settings) -> Bool {
        mode != old.mode || lensID != old.lensID || uhd != old.uhd || fps != old.fps
            || codec != old.codec || color != old.color || stabilizer != old.stabilizer
            || rhythm != old.rhythm || slowFPS != old.slowFPS || micID != old.micID || (drive == .long) != (old.drive == .long)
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
