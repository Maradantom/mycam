import AVFoundation
import SwiftUI
import VideoToolbox

struct Lens: Identifiable, Equatable {
    let id: String
    let factor: Double   // par rapport au grand-angle : 0.5, 1, 3...
    let device: AVCaptureDevice
}

/// Valeurs qui changent en continu, séparées pour ne pas redessiner toute l'interface.
final class Live: ObservableObject {
    @Published var iso: Float = 0
    @Published var shutter: Double = 0
    @Published var aperture: Float = 0
    @Published var offset: Float = 0
    @Published var kelvin: Float = 0
    @Published var focus: Float = 0
    @Published var audioLevel: Float = 0
    @Published var histogram: [SIMD3<Float>] = []
    @Published var waveform: CGImage?
    @Published var recordedSeconds = 0
}

/// Ce que l'iPhone sait faire avec l'objectif et le mode en cours.
struct Capabilities: Equatable {
    var isos: [Float] = []
    var shutters: [Double] = []
    var apertures: [Float] = []
    var manualFocus = false
    var photoFormats: [PhotoFormat] = [.heif]
    var fullResolution = false
    var fps: [Int] = [30]
    var colors: [VideoColor] = [.standard]
    var codecs: [VideoCodec] = [.hevc]
    var stabilizers: [Stabilizer] = [.off]
    /// Focale divisée par le grand côté du capteur, sans zoom.
    var focal = 0.72
}

/// Chaque état est réservé à une file précise (indiquée plus bas), d'où `@unchecked Sendable`.
final class Camera: NSObject, ObservableObject, @unchecked Sendable {
    @Published var settings: Settings { didSet { Theme.accent = settings.accent; settingsChanged(from: oldValue) } }
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var caps = Capabilities()
    @Published private(set) var busy = false
    @Published private(set) var recording = false
    @Published private(set) var countdown = 0
    @Published private(set) var progress = ""
    @Published private(set) var denied = false
    @Published var message: String?
    /// Exposition et mise au point mémorisées.
    @Published private(set) var held = false
    /// Exposition multiple en cours : dernière vue en transparence.
    @Published private(set) var ghost: UIImage?
    @Published private(set) var multiTaken = 0
    private var multiShots: [Data] = []
    /// Affiché dans le viseur si aucune image n'arrive.
    @Published private(set) var diagnostic: String?
    /// 90 ou 270 quand l'image est verticale à l'écran.
    @Published private(set) var previewAngle: CGFloat = 90
    @Published private(set) var interface: UIInterfaceOrientation = .portrait
    var upright: Bool { Int(previewAngle.rounded()) % 180 != 0 }

    let live = Live()
    let preview = PreviewRenderer()

    private let luts: LUTStore
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "mycam.session")
    private let dataQueue = DispatchQueue(label: "mycam.data", qos: .userInteractive)
    private var photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    // Utilisés uniquement sur `queue`
    private var cur: Settings
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var sequencing = false
    private var hold: Hold?
    private var ramp: DispatchSourceTimer?
    private struct Hold { let duration: CMTime; let iso: Float; let focus: Float; let gains: AVCaptureDevice.WhiteBalanceGains }
    private var nativeExposure = false
    private var ticker: DispatchSourceTimer?
    private var startedAt = Date()
    private var sessionError = "aucune"
    private var interruption = "non"
    private var delegates: [Int64: PhotoDelegate] = [:]

    // Utilisés uniquement sur `dataQueue`
    private var recorder: Recorder?
    private var stack: FrameStack?
    private var audioTick = 0

    // Utilisés uniquement sur le fil principal
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var previewDevice: AVCaptureDevice?
    private var previewRotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: NSKeyValueObservation?
    private var largeScreen = false

    private var task: Task<Void, Never>?
    private var clock: Timer?

    init(luts: LUTStore) {
        self.luts = luts
        let crash = CrashGuard.begin()
        let saved = crash?.atLaunch == true ? Settings() : Settings.load()
        settings = saved
        cur = saved
        super.init()
        Theme.accent = saved.accent
        if let crash {
            saved.save()
            message = (crash.atLaunch ? "MyCam s'est fermée au dernier démarrage. Les réglages ont été remis à zéro."
                                      : "MyCam s'est fermée pendant son utilisation.") + "\n\n" + crash.detail
        }
        preview.onHistogram = { [weak self] in self?.live.histogram = $0 }
        preview.onWaveform = { [weak self] in self?.live.waveform = $0 }
        NotificationCenter.default.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            self?.queue.async {
                self?.sessionError = error.map { "\($0.code) \($0.localizedDescription)" } ?? "inconnue"
                self?.session.startRunning()
            }
        }
        NotificationCenter.default.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let reason = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
            self?.queue.async { self?.interruption = reason.map { "raison \($0)" } ?? "oui" }
        }
        NotificationCenter.default.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.queue.async { self?.interruption = "non" }
        }
    }

    // MARK: Démarrage

    func start() {
        #if targetEnvironment(simulator)
        preview.startDemo()
        CrashGuard.end()
        #endif
        Task { @MainActor in
            guard await AVCaptureDevice.requestAccess(for: .video) else { denied = true; CrashGuard.end(); return }
            denied = false
            _ = await AVCaptureDevice.requestAccess(for: .audio)
            _ = await Library.authorize()
            if lenses.isEmpty { discover() }
            let snapshot = settings
            updateFilters()
            queue.async {
                self.cur = snapshot
                self.configure()
                if !self.session.isRunning { self.session.startRunning() }
                self.startedAt = Date()
                self.startTicker()
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { CrashGuard.end() }
            }
        }
    }

    @MainActor func stop() {
        CrashGuard.end()
        if recording { toggleRecording() }
        task?.cancel()
        queue.async {
            self.ticker?.cancel()
            self.ticker = nil
            self.session.stopRunning()
        }
    }

    private func discover() {
        let types: [AVCaptureDevice.DeviceType] = [.builtInUltraWideCamera, .builtInWideAngleCamera, .builtInTelephotoCamera]
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: .back).devices
        let wideFOV = found.first { $0.deviceType == .builtInWideAngleCamera }?.activeFormat.videoFieldOfView ?? 73
        lenses = types.compactMap { type in
            guard let d = found.first(where: { $0.deviceType == type }) else { return nil }
            let ratio = tan(Double(wideFOV) * .pi / 360) / tan(Double(d.activeFormat.videoFieldOfView) * .pi / 360)
            let factor: Double
            switch type {
            case .builtInUltraWideCamera: factor = 0.5
            case .builtInWideAngleCamera: factor = 1
            default: factor = ratio.rounded()
            }
            return Lens(id: d.uniqueID, factor: factor, device: d)
        }
        if !lenses.contains(where: { $0.id == settings.lensID }) {
            settings.lensID = (lenses.first { $0.device.deviceType == .builtInWideAngleCamera } ?? lenses.first)?.id ?? ""
        }
    }

    // MARK: Focales et zoom

    /// Grossissement affiché, zoom compris.
    var magnification: Double { (lenses.first { $0.id == settings.lensID }?.factor ?? 1) * settings.zoom }

    func select(_ lens: Lens) {
        var next = settings
        next.lensID = lens.id
        next.zoom = 1
        settings = next
    }

    // MARK: Préréglages C1, C2, C3

    static func hasPreset(_ n: Int) -> Bool { UserDefaults.standard.data(forKey: "preset\(n)") != nil }
    func savePreset(_ n: Int) { settings.save("preset\(n)") }
    func loadPreset(_ n: Int) {
        guard Self.hasPreset(n), !busy, !recording else { return }
        var next = Settings.load("preset\(n)")
        // L'apparence et le verrou de rotation ne font pas partie du préréglage.
        next.accent = settings.accent
        next.buttonLook = settings.buttonLook
        next.tintedShutter = settings.tintedShutter
        next.lockedOrientation = settings.lockedOrientation
        if !lenses.contains(where: { $0.id == next.lensID }) { next.lensID = settings.lensID }
        settings = next
    }

    // MARK: Mémorisation exposition et mise au point

    func setHold(_ on: Bool) {
        held = on
        queue.async {
            guard let d = self.device else { return }
            self.hold = on ? Hold(duration: d.exposureDuration, iso: d.iso, focus: d.lensPosition, gains: d.deviceWhiteBalanceGains) : nil
            if !self.sequencing { self.applyControls() }
        }
    }

    // MARK: Bascule de point

    /// Va doucement jusqu'à une mise au point mémorisée.
    func rack(to target: Float) {
        let seconds = max(0.1, settings.rackSeconds)
        queue.async {
            self.ramp?.cancel()
            guard let d = self.device, d.isLockingFocusWithCustomLensPositionSupported, !self.sequencing else { return }
            let from = d.lensPosition, began = CACurrentMediaTime()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(16))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                let t = Float(min((CACurrentMediaTime() - began) / seconds, 1))
                let eased = t * t * (3 - 2 * t)
                if self.device === d, (try? d.lockForConfiguration()) != nil {
                    d.setFocusModeLocked(lensPosition: min(max(from + (target - from) * eased, 0), 1), completionHandler: nil)
                    d.unlockForConfiguration()
                }
                if t >= 1 {
                    self.ramp?.cancel()
                    self.ramp = nil
                    DispatchQueue.main.async { self.settings.focus = target }
                }
            }
            self.ramp = timer
            timer.resume()
        }
    }

    func setZoom(_ value: Double) {
        guard !(settings.mode == .photo && settings.photoFormat.isBayer) else { return }
        let next = (min(max(value, 1), 8) * 20).rounded() / 20
        if next != settings.zoom { settings.zoom = next }
    }

    // MARK: Changements de réglages

    private func settingsChanged(from old: Settings) {
        guard settings != old else { return }
        settings.save()
        updateFilters()
        let new = settings
        // Les valeurs mémorisées n'ont plus de sens avec un autre objectif ou un autre mode.
        let release = held && new.needsReconfiguration(from: old)
        if release { held = false }
        queue.async {
            self.cur = new
            if release { self.hold = nil }
            guard self.session.isRunning, !self.sequencing else { return }
            if new.needsReconfiguration(from: old) { self.configure(); return }
            var same = old
            same.zoom = new.zoom
            if same == new { self.applyZoomOnly() } else { self.applyControls() }
        }
    }

    func updateFilters() {
        let s = settings
        preview.options = .init(log: s.isLog, zebra: s.zebra ? s.zebraLevel : nil, peaking: s.peaking, histogram: s.histogram,
                                falseColor: s.falseColor, waveform: s.waveform, grain: s.grain)
        guard s.lutPreview, let lut = luts.lut(s.lutID) else { preview.setLUT(nil, key: ""); return }
        let key = "\(lut.id)|\(s.isLog)|\(s.lutIntensity)"
        preview.setLUT({ CubeFilter(lut, log: s.isLog, intensity: s.lutIntensity) }, key: key)
    }

    // MARK: Session (sur `queue`)

    private func configure() {
        let wanted = cur
        guard let d = AVCaptureDevice(uniqueID: wanted.lensID)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            #if !targetEnvironment(simulator)
            report("Aucune caméra trouvée.")
            #endif
            return
        }
        let photo = wanted.mode == .photo
        session.beginConfiguration()
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if videoInput?.device.uniqueID != d.uniqueID {
            // Une sortie photo neuve : l'ancienne garde des dimensions que le nouvel objectif peut refuser.
            if session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
            photoOutput = AVCapturePhotoOutput()
            if let videoInput { session.removeInput(videoInput) }
            videoInput = nil
            if let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input) {
                session.addInput(input)
                videoInput = input
            } else {
                report("Cet objectif n'a pas pu être activé.")
            }
        }
        device = d
        if !session.outputs.contains(videoOutput), session.canAddOutput(videoOutput) {
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: dataQueue)
            session.addOutput(videoOutput)
        }
        if photo {
            if session.outputs.contains(audioOutput) { session.removeOutput(audioOutput) }
            if let audioInput { session.removeInput(audioInput) }
            audioInput = nil
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) { session.addOutput(photoOutput) }
        } else {
            // Un micro choisi à la main demande de gérer soi-même la session audio.
            session.automaticallyConfiguresApplicationAudioSession = cur.micID.isEmpty
            if !cur.micID.isEmpty, !Microphones.use(cur.micID) {
                cur.micID = ""
                session.automaticallyConfiguresApplicationAudioSession = true
                report("Le micro choisi n'est plus branché. MyCam reprend celui de l'iPhone.")
            }
            if session.outputs.contains(photoOutput) { session.removeOutput(photoOutput) }
            if audioInput == nil, let mic = AVCaptureDevice.default(for: .audio),
               let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
                session.addInput(input)
                audioInput = input
            }
            if !session.outputs.contains(audioOutput), session.canAddOutput(audioOutput) {
                audioOutput.setSampleBufferDelegate(self, queue: dataQueue)
                session.addOutput(audioOutput)
            }
        }
        var locked = false
        if !photo, (try? d.lockForConfiguration()) != nil {
            locked = true
            configureVideoFormat(d)
        }
        session.commitConfiguration()
        if locked { d.unlockForConfiguration() }

        // Certaines capacités ne sont connues qu'une fois la configuration validée.
        session.beginConfiguration()
        if photo { finishPhoto(d) } else { finishVideo(d) }
        session.commitConfiguration()

        applyControls()
        publishCapabilities(d)
        DispatchQueue.main.async {
            self.previewDevice = d
            self.trackPreviewRotation()
            self.setPreviewAngle(self.previewAngle)
        }
        let corrected = cur
        if corrected != wanted {
            DispatchQueue.main.async {
                guard self.settings == wanted else { return }
                self.settings = corrected
            }
        }
    }

    private func finishPhoto(_ d: AVCaptureDevice) {
        if (try? d.lockForConfiguration()) != nil {
            let spaces = d.activeFormat.supportedColorSpaces
            d.activeColorSpace = spaces.contains(.P3_D65) ? .P3_D65 : .sRGB
            d.unlockForConfiguration()
        }
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = cur.drive != .long   // la pose longue a besoin de la pleine définition
        usePixelFormat([kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported && cur.photoFormat.isProRAW
        let sizes = d.activeFormat.supportedMaxPhotoDimensions
        if let largest = sizes.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = largest
        }
        if !availablePhotoFormats().contains(cur.photoFormat) { cur.photoFormat = .heif }
    }

    private func configureVideoFormat(_ d: AVCaptureDevice) {
        // Un ralenti ou un accéléré se lit à 30 images par seconde au plus.
        if cur.rhythm != .normal, cur.fps > 30 { cur.fps = cur.fps % 25 == 0 ? 25 : 30 }
        if cur.rhythm == .slow, bestFormat(d, cur) == nil {
            // Le ralenti n'existe souvent qu'en HD, et rarement en log.
            let changes: [(inout Settings) -> Void] = [{ $0.uhd = false }, { $0.color = .standard }, { $0.slowFPS = 120 }]
            for change in changes where bestFormat(d, cur) == nil { change(&cur) }
            if bestFormat(d, cur) == nil {
                cur.rhythm = .normal
                report("Cet objectif ne sait pas filmer au ralenti.")
            }
        }
        if bestFormat(d, cur) == nil {
            let options = colors(d)
            if !options.contains(cur.color) { cur.color = .standard }
            let rates = frameRates(d, cur)
            if cur.rhythm != .slow, !rates.contains(cur.fps) { cur.fps = rates.contains(30) ? 30 : (rates.first ?? 30) }
        }
        guard let format = bestFormat(d, cur) else { return }
        d.activeFormat = format
        let duration = CMTime(value: 1, timescale: CMTimeScale(cur.rate))
        d.activeVideoMinFrameDuration = duration
        d.activeVideoMaxFrameDuration = duration
        d.activeColorSpace = Self.space(cur.color) ?? .sRGB
    }

    private func finishVideo(_ d: AVCaptureDevice) {
        // Le système lève une exception si on touche à la taille d'aperçu en mode automatique :
        // il faut toujours en sortir avant.
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = false   // pleine définition pour l'enregistrement
        usePixelFormat([CMFormatDescriptionGetMediaSubType(d.activeFormat.formatDescription),
                        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        if let connection = videoOutput.connection(with: .video), connection.isVideoStabilizationSupported {
            if !stabilizers(d).contains(cur.stabilizer) { cur.stabilizer = .off }
            connection.preferredVideoStabilizationMode = cur.stabilizer.mode
        }
        if !availableCodecs().contains(cur.codec) { cur.codec = .hevc }
    }

    private func stabilizers(_ d: AVCaptureDevice) -> [Stabilizer] {
        Stabilizer.allCases.filter { $0 == .off || d.activeFormat.isVideoStabilizationModeSupported($0.mode) }
    }

    private func usePixelFormat(_ wanted: [OSType]) {
        let available = videoOutput.availableVideoPixelFormatTypes
        if let type = wanted.first(where: { available.contains($0) }) {
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(type)]
        }
    }

    private static func space(_ color: VideoColor) -> AVCaptureColorSpace? {
        switch color {
        case .standard: return .sRGB
        case .log: return .appleLog
        case .log2:
            if #available(iOS 26.0, *) { return .appleLog2 }
            return nil
        }
    }

    private func matching(_ d: AVCaptureDevice, uhd: Bool, color: VideoColor) -> [AVCaptureDevice.Format] {
        guard let space = Self.space(color) else { return [] }
        let width: Int32 = uhd ? 3840 : 1920
        let height: Int32 = uhd ? 2160 : 1080
        return d.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return size.width == width && size.height == height && format.supportedColorSpaces.contains(space)
        }
    }

    private func supports(_ format: AVCaptureDevice.Format, fps: Int) -> Bool {
        format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && Double(fps) <= $0.maxFrameRate }
    }

    private func bestFormat(_ d: AVCaptureDevice, _ s: Settings) -> AVCaptureDevice.Format? {
        let ten420 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let ten422 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        let eight = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let order: [OSType]
        if s.codec.isProRes { order = [ten422, ten420, eight] }
        else if s.color.isLog { order = [ten420, ten422] }
        else { order = [eight, ten420] }
        let candidates = matching(d, uhd: s.uhd, color: s.color).filter { supports($0, fps: s.rate) }
        for type in order {
            let same = candidates.filter { CMFormatDescriptionGetMediaSubType($0.formatDescription) == type }
            if let format = same.first(where: { !$0.isVideoBinned }) ?? same.first { return format }
        }
        return candidates.first
    }

    private func frameRates(_ d: AVCaptureDevice, _ s: Settings) -> [Int] {
        let formats = matching(d, uhd: s.uhd, color: s.color)
        return [24, 25, 30, 50, 60, 100, 120, 240].filter { fps in formats.contains { supports($0, fps: fps) } }
    }

    private func colors(_ d: AVCaptureDevice) -> [VideoColor] {
        VideoColor.allCases.filter { !matching(d, uhd: cur.uhd, color: $0).isEmpty }
    }

    private func availableCodecs() -> [VideoCodec] {
        let types = videoOutput.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
        return VideoCodec.allCases.filter { $0 == .hevc || types.contains($0.av) }
    }

    private func rawType(proRAW: Bool) -> OSType? {
        photoOutput.availableRawPhotoPixelFormatTypes.first {
            proRAW ? AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) : AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
        }
    }

    private func availablePhotoFormats() -> [PhotoFormat] {
        PhotoFormat.allCases.filter {
            if $0.isBayer { return rawType(proRAW: false) != nil }
            if $0.isProRAW { return photoOutput.isAppleProRAWSupported }
            return true
        }
    }

    private func limits(_ d: AVCaptureDevice) -> (durations: ClosedRange<Double>, isos: ClosedRange<Float>) {
        let format = d.activeFormat
        let shortest = format.minExposureDuration.seconds
        var longest = format.maxExposureDuration.seconds
        if cur.mode == .video { longest = min(longest, 1 / Double(cur.rate)) }
        return (shortest...max(shortest, longest), format.minISO...format.maxISO)
    }

    private func publishCapabilities(_ d: AVCaptureDevice) {
        let limit = limits(d)
        var c = Capabilities()
        c.isos = Stops.iso.filter { limit.isos.contains($0) }
        c.shutters = Stops.shutter.filter { $0 >= limit.durations.lowerBound && $0 <= limit.durations.upperBound * 1.001 }
        c.apertures = Aperture.stops(d)
        c.manualFocus = d.isLockingFocusWithCustomLensPositionSupported
        let view = Double(d.activeFormat.videoFieldOfView)
        if view > 1, view < 170 { c.focal = 0.5 / tan(view * .pi / 360) }
        if cur.mode == .photo {
            c.photoFormats = availablePhotoFormats()
            c.fullResolution = d.activeFormat.supportedMaxPhotoDimensions.contains { Int($0.width) * Int($0.height) > 20_000_000 }
        } else {
            c.stabilizers = stabilizers(d)
            c.fps = frameRates(d, cur)
            c.colors = colors(d)
            c.codecs = availableCodecs()
        }
        DispatchQueue.main.async { self.caps = c }
    }

    // MARK: Réglages manuels (sur `queue`)

    private func applyControls() {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        applyZoom(d)
        applyExposure(d)
        applyWhiteBalance(d)
        applyFocus(d)
    }

    private func applyZoomOnly() {
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        applyZoom(d)
        d.unlockForConfiguration()
    }

    private func applyZoom(_ d: AVCaptureDevice) {
        // Le RAW brut lève une exception si le capteur est recadré.
        let wanted = cur.mode == .photo && cur.photoFormat.isBayer ? 1 : CGFloat(cur.zoom)
        d.videoZoomFactor = min(max(wanted, d.minAvailableVideoZoomFactor), d.maxAvailableVideoZoomFactor)
    }

    private func applyExposure(_ d: AVCaptureDevice) {
        let limit = limits(d)
        d.setExposureTargetBias(min(max(cur.ev, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
        nativeExposure = false
        if cur.iso == nil, cur.shutter == nil, cur.aperture == nil {
            if let hold, d.isExposureModeSupported(.custom) {
                let shortened = CMTimeMinimum(hold.duration, d.activeFormat.maxExposureDuration)
                d.setExposureModeCustom(duration: CMTimeMaximum(shortened, d.activeFormat.minExposureDuration),
                                        iso: min(max(hold.iso, limit.isos.lowerBound), limit.isos.upperBound), completionHandler: nil)
                return
            }
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            return
        }
        let iso = cur.iso.map { min(max($0, limit.isos.lowerBound), limit.isos.upperBound) }
        let duration = cur.shutter.map { time(min(max($0, limit.durations.lowerBound), limit.durations.upperBound), d) }
        if Aperture.set(d, aperture: cur.aperture, duration: duration, iso: iso) {
            nativeExposure = true
            return
        }
        guard d.isExposureModeSupported(.custom) else { return }
        d.setExposureModeCustom(duration: duration ?? AVCaptureDevice.currentExposureDuration,
                                iso: iso ?? AVCaptureDevice.currentISO, completionHandler: nil)
    }

    /// Convertit des secondes sans sortir des bornes du capteur à cause d'un arrondi.
    private func time(_ seconds: Double, _ d: AVCaptureDevice) -> CMTime {
        let t = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
        return CMTimeMaximum(d.activeFormat.minExposureDuration, CMTimeMinimum(d.activeFormat.maxExposureDuration, t))
    }

    private func applyWhiteBalance(_ d: AVCaptureDevice) {
        if cur.kelvin == nil, let g = hold?.gains, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
           [g.redGain, g.greenGain, g.blueGain].allSatisfy({ $0 >= 1 && $0 <= d.maxWhiteBalanceGain }) {
            d.setWhiteBalanceModeLocked(with: g, completionHandler: nil)
            return
        }
        guard let kelvin = cur.kelvin, d.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            return
        }
        var gains = d.deviceWhiteBalanceGains(for: .init(temperature: kelvin, tint: cur.tint))
        let top = d.maxWhiteBalanceGain
        gains.redGain = min(max(gains.redGain, 1), top)
        gains.greenGain = min(max(gains.greenGain, 1), top)
        gains.blueGain = min(max(gains.blueGain, 1), top)
        d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
    }

    private func applyFocus(_ d: AVCaptureDevice) {
        if let focus = cur.focus ?? hold?.focus, d.isLockingFocusWithCustomLensPositionSupported {
            d.setFocusModeLocked(lensPosition: min(max(focus, 0), 1), completionHandler: nil)
        } else if d.isFocusModeSupported(.continuousAutoFocus) {
            d.focusMode = .continuousAutoFocus
        }
    }

    // MARK: Orientation de l'aperçu (fil principal)

    /// Un seul aperçu pour toute la vie de l'app. En recréer un à chaque rotation faisait planter l'app.
    @MainActor private(set) lazy var screen = PreviewContainer(camera: self)

    func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        DispatchQueue.main.async { self.trackPreviewRotation() }
    }

    /// iPhone classique : l'angle se déduit de la position de l'interface.
    /// Grand écran (Duo ouvert) : le capteur n'est pas forcément orienté comme l'écran, le système donne l'angle.
    func interfaceChanged(_ orientation: UIInterfaceOrientation, large: Bool) {
        if orientation != .unknown, interface != orientation { interface = orientation }
        guard largeScreen != large || !large else { return }
        largeScreen = large
        if large { trackPreviewRotation(); return }
        rotationWatch = nil
        previewRotation = nil
        switch orientation {
        case .landscapeRight: setPreviewAngle(0)
        case .landscapeLeft: setPreviewAngle(180)
        case .portraitUpsideDown: setPreviewAngle(270)
        default: setPreviewAngle(90)
        }
    }

    private func trackPreviewRotation() {
        guard largeScreen, let device = previewDevice, let layer = previewLayer else { return }
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: layer)
        previewRotation = coordinator
        rotationWatch = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] source, _ in
            let angle = source.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async { self?.setPreviewAngle(angle) }
        }
    }

    private func setPreviewAngle(_ angle: CGFloat) {
        if previewAngle != angle { previewAngle = angle }
        preview.angle = angle
        if let connection = previewLayer?.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
    }

    /// Point touché dans l'aperçu.
    func focus(at point: CGPoint) {
        if held { setHold(false) }
        guard let target = previewLayer?.captureDevicePointConverted(fromLayerPoint: point) else { return }
        queue.async {
            guard let d = self.device, !self.sequencing, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if d.isExposurePointOfInterestSupported {
                d.exposurePointOfInterest = target
                if self.cur.iso == nil, self.cur.shutter == nil, self.cur.aperture == nil { d.exposureMode = .continuousAutoExposure }
            }
            if self.cur.focus == nil, d.isFocusPointOfInterestSupported, d.isFocusModeSupported(.autoFocus) {
                d.focusPointOfInterest = target
                d.focusMode = .autoFocus
            }
        }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        ticker = timer
    }

    /// Met à jour les valeurs affichées, et gère les priorités vitesse ou ISO.
    private func tick() {
        diagnose()
        guard let d = device else { return }
        let iso = d.iso, shutter = d.exposureDuration.seconds, aperture = d.lensAperture
        let offset = d.exposureTargetOffset, focus = d.lensPosition
        let g = d.deviceWhiteBalanceGains
        var kelvin: Float = 0
        let top = d.maxWhiteBalanceGain
        if [g.redGain, g.greenGain, g.blueGain].allSatisfy({ $0 >= 1 && $0 <= top }) {
            kelvin = d.temperatureAndTintValues(for: g).temperature
        }
        DispatchQueue.main.async {
            let l = self.live
            l.iso = iso; l.shutter = shutter; l.aperture = aperture
            l.offset = offset; l.kelvin = kelvin; l.focus = focus
        }
        let onlyOneAuto = (cur.iso == nil) != (cur.shutter == nil)
        guard onlyOneAuto, hold == nil, !nativeExposure, !sequencing, abs(offset) > 0.1, !d.isAdjustingExposure,
              (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        let limit = limits(d)
        let factor = pow(2, -offset * 0.5)
        if cur.iso == nil {
            let next = min(max(iso * factor, limit.isos.lowerBound), limit.isos.upperBound)
            d.setExposureModeCustom(duration: AVCaptureDevice.currentExposureDuration, iso: next, completionHandler: nil)
        } else {
            let next = min(max(shutter * Double(factor), limit.durations.lowerBound), limit.durations.upperBound)
            d.setExposureModeCustom(duration: time(next, d), iso: AVCaptureDevice.currentISO, completionHandler: nil)
        }
    }

    /// Sans image au bout de 3 secondes, explique où ça bloque.
    private func diagnose() {
        let stats = preview.stats
        var text: String?
        if stats.drawn == 0, Date().timeIntervalSince(startedAt) > 3 {
            var system = utsname()
            uname(&system)
            let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let size = device.map { CMVideoFormatDescriptionGetDimensions($0.activeFormat.formatDescription) }
            text = """
            Pas d'image. Envoie une capture de cet écran.
            \(model), iOS \(ProcessInfo.processInfo.operatingSystemVersionString)
            Session active : \(session.isRunning ? "oui" : "non"), interrompue : \(interruption)
            Erreur : \(sessionError)
            Images reçues : \(stats.received), affichées : \(stats.drawn)
            Rendu : \(stats.failure ?? "pas d'erreur")
            Format : \(size.map { "\($0.width)x\($0.height)" } ?? "aucun"), \(cur.mode.rawValue), \(cur.rate) i/s
            """
        }
        DispatchQueue.main.async { if self.diagnostic != text { self.diagnostic = text } }
    }

    // MARK: Déclencheur

    @MainActor func shutterPressed() {
        if recording { toggleRecording(); return }
        if busy { task?.cancel(); return }
        let s = settings
        if s.mode == .video, s.timer == 0 { toggleRecording(); return }
        busy = true
        task = Task { @MainActor in
            if await waitTimer(s.timer) {
                if s.mode == .video {
                    busy = false
                    toggleRecording()
                    return
                }
                await runPhotoSequence(s)
            }
            busy = false
            countdown = 0
            progress = ""
        }
    }

    /// Faux si le compte à rebours a été annulé.
    @MainActor private func waitTimer(_ seconds: Int) async -> Bool {
        for left in stride(from: seconds, to: 0, by: -1) {
            countdown = left
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { countdown = 0; return false }
        }
        countdown = 0
        return true
    }

    @MainActor private func runPhotoSequence(_ s: Settings) async {
        let total = max(1, s.intervalShots)
        for shot in 1...total {
            if Task.isCancelled { return }
            let began = Date()
            if total > 1 { progress = "\(shot)/\(total)" }
            do {
                switch s.drive {
                case .single:
                    let shot = try await capture(s)
                    try await save(shot, s)
                case .burst: try await burst(s)
                case .long: try await longExposure(s)
                case .multi: try await multiExposure(s)
                case .exposure: try await exposureBracket(s)
                case .focus: try await focusBracket(s)
                }
            } catch {
                message = error.localizedDescription
                return
            }
            let rest = Double(s.intervalSeconds) - Date().timeIntervalSince(began)
            if shot < total, rest > 0 { try? await Task.sleep(nanoseconds: UInt64(rest * 1_000_000_000)) }
        }
    }

    private func onQueue<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in queue.async { c.resume(returning: work()) } }
    }

    private func beginSequence() async { await onQueue { self.sequencing = true } }
    private func endSequence() async {
        await onQueue {
            self.sequencing = false
            self.applyControls()
        }
    }

    /// Recette appliquée au HEIF. À lire au moment de la prise : elle dépend de l'inclinaison.
    @MainActor private func recipe(_ s: Settings) -> Recipe {
        var r = Recipe(ratio: s.ratio.value == nil ? nil : s.displayRatio(upright: upright),
                       lut: s.lutBake ? luts.lut(s.lutID) : nil, intensity: s.lutIntensity, grain: s.grain, watermark: s.watermark)
        if s.straighten, !largeScreen, let g = Orientation.shared.gravity { r.up = Perspective.up(gravity: g, interface: interface) }
        r.focal = caps.focal * s.zoom
        return r
    }

    /// Enchaîne les photos jusqu'au nombre choisi, ou jusqu'à un second appui. Tout s'enregistre à la fin.
    @MainActor private func burst(_ s: Settings) async throws {
        var shots: [(Shot, Recipe)] = []
        while shots.count < s.burstCount, !Task.isCancelled {
            progress = "Rafale \(shots.count + 1)/\(s.burstCount)"
            let shot = try await capture(s)
            shots.append((shot, recipe(s)))
        }
        for (index, shot) in shots.enumerated() {
            progress = "Enregistrement \(index + 1)/\(shots.count)"
            try await store(shot.0, shot.1)
        }
    }

    /// Additionne les images du capteur pendant plusieurs secondes. Un second appui arrête plus tôt et garde le résultat.
    @MainActor private func longExposure(_ s: Settings) async throws {
        let angle = previewAngle, recipe = self.recipe(s)
        let made = try FrameStack(trails: s.longTrails)
        dataQueue.async { self.stack = made }
        let began = Date()
        while !Task.isCancelled {
            let left = Double(s.longSeconds) - Date().timeIntervalSince(began)
            if left <= 0 { break }
            progress = String(format: "Pose %.0f s", left.rounded(.up))
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        progress = "Développement…"
        let data: Data? = await withCheckedContinuation { c in
            dataQueue.async {
                self.stack = nil
                let image = made.result()
                DispatchQueue.global(qos: .userInitiated).async {
                    c.resume(returning: image.flatMap { recipe.heif(Self.level($0.oriented(PreviewRenderer.orientation(angle)))) })
                }
            }
        }
        guard let data else { throw LUTError("La pose longue n'a reçu aucune image.") }
        try await Library.savePhoto(raw: nil, processed: data)
    }

    private static func level(_ image: CIImage) -> CIImage {
        image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    /// Une vue par appui. La photo est enregistrée quand le compte y est.
    @MainActor private func multiExposure(_ s: Settings) async throws {
        var plain = s
        plain.photoFormat = .heif
        guard let data = try await capture(plain).processed else { throw LUTError("Vue illisible.") }
        multiShots.append(data)
        multiTaken = multiShots.count
        if multiShots.count < s.multiCount {
            ghost = CIImage(data: data, options: [.applyOrientationProperty: true]).flatMap { image in
                let small = image.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
                return Render.photoContext.createCGImage(small, from: small.extent).map { UIImage(cgImage: $0) }
            }
            return
        }
        progress = "Mélange…"
        let shots = multiShots, recipe = self.recipe(s)
        resetMulti()
        let result = await Task.detached(priority: .userInitiated) { () -> Data? in
            let images = shots.compactMap { CIImage(data: $0, options: [.applyOrientationProperty: true]) }
            return s.multiBlend.merge(images).flatMap { recipe.heif($0) }
        }.value
        guard let result else { throw LUTError("Le mélange a échoué.") }
        try await Library.savePhoto(raw: nil, processed: result)
    }

    @MainActor func resetMulti() {
        multiShots = []
        multiTaken = 0
        ghost = nil
    }

    @MainActor private func exposureBracket(_ s: Settings) async throws {
        await beginSequence()
        var shots: [Shot] = []
        var evs: [Float] = []
        do {
            let found = await onQueue { () -> (Double, Float, ClosedRange<Double>, ClosedRange<Float>)? in
                guard let d = self.device else { return nil }
                let limit = self.limits(d)
                return (d.exposureDuration.seconds, d.iso, limit.durations, limit.isos)
            }
            guard let base = found else { throw LUTError("Caméra indisponible.") }
            let offsets = Stops.bracketOffsets(count: s.bracketCount, step: s.bracketStep)
            for (index, ev) in offsets.enumerated() where !Task.isCancelled {
                progress = "\(index + 1)/\(offsets.count)  " + String(format: "%+.1f EV", ev)
                let shot = Stops.shifted(duration: base.0, iso: base.1, ev: ev, durations: base.2, isos: base.3)
                await lockExposure(shot.duration, shot.iso)
                shots.append(try await capture(s))
                evs.append(ev)
            }
        } catch {
            await endSequence()
            throw error
        }
        await endSequence()
        let merging = s.bracketMerge && shots.count > 1
        if !merging || s.bracketKeep {
            for (index, shot) in shots.enumerated() {
                progress = "Enregistrement \(index + 1)/\(shots.count)"
                try await save(shot, s)
            }
        }
        if merging {
            progress = "Fusion HDR…"
            try await merge(shots, evs: evs, s)
        }
    }

    /// Fusionne les vues (HDR ou mise au point), puis applique la même recette qu'à une photo normale.
    @MainActor private func merge(_ shots: [Shot], evs: [Float], focus: Bool = false, _ s: Settings) async throws {
        let recipe = self.recipe(s)
        let data = try await Task.detached(priority: .userInitiated) { () throws -> Data in
            let images = try shots.map { shot -> CIImage in
                if let processed = shot.processed, let image = CIImage(data: processed, options: [.applyOrientationProperty: true]) { return image }
                if let raw = shot.raw, let image = CIRAWFilter(imageData: raw, identifierHint: "com.adobe.raw-image")?.outputImage { return image }
                throw LUTError("Une des vues n'a pas pu être lue.")
            }
            guard let data = recipe.heif(try Fusion.merge(images, evs: evs, focus: focus)) else { throw LUTError("Fusion impossible à enregistrer.") }
            return data
        }.value
        try await Library.savePhoto(raw: nil, processed: data)
    }

    /// De la distance actuelle jusqu'à l'infini.
    @MainActor private func focusBracket(_ s: Settings) async throws {
        guard caps.manualFocus else { throw LUTError("Cet objectif a une mise au point fixe.") }
        await beginSequence()
        var shots: [Shot] = []
        do {
            let start = await onQueue { self.device?.lensPosition ?? 0 }
            let count = max(2, s.bracketCount)
            for index in 0..<count where !Task.isCancelled {
                progress = "\(index + 1)/\(count)  MAP"
                await lockFocus(start + (1 - start) * Float(index) / Float(count - 1))
                shots.append(try await capture(s))
            }
        } catch {
            await endSequence()
            throw error
        }
        await endSequence()
        let merging = s.focusMerge && shots.count > 1
        if !merging || s.bracketKeep {
            for (index, shot) in shots.enumerated() {
                progress = "Enregistrement \(index + 1)/\(shots.count)"
                try await save(shot, s)
            }
        }
        if merging {
            progress = "Empilement…"
            try await merge(shots, evs: shots.map { _ in 0 }, focus: true, s)
        }
    }

    private func lockExposure(_ seconds: Double, _ iso: Float) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let d = self.device, d.isExposureModeSupported(.custom), (try? d.lockForConfiguration()) != nil else { c.resume(); return }
                d.setExposureModeCustom(duration: self.time(seconds, d), iso: iso) { _ in c.resume() }
                d.unlockForConfiguration()
            }
        }
    }

    private func lockFocus(_ position: Float) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async {
                guard let d = self.device, (try? d.lockForConfiguration()) != nil else { c.resume(); return }
                d.setFocusModeLocked(lensPosition: min(max(position, 0), 1)) { _ in c.resume() }
                d.unlockForConfiguration()
            }
        }
    }

    typealias Shot = (raw: Data?, processed: Data?)

    /// Cadrage, LUT, grain et filigrane s'appliquent au HEIF. Le RAW reste entier et neutre.
    @MainActor private func save(_ shot: Shot, _ s: Settings) async throws { try await store(shot, recipe(s)) }

    @MainActor private func store(_ shot: Shot, _ recipe: Recipe) async throws {
        let processed = shot.processed
        let done = await Task.detached(priority: .userInitiated) { processed.map { recipe.apply(to: $0) } }.value
        try await Library.savePhoto(raw: shot.raw, processed: done)
    }

    @MainActor private func capture(_ s: Settings) async throws -> Shot {
        let angle = previewAngle   // la photo est enregistrée dans le sens affiché, même rotation verrouillée
        return try await withCheckedThrowingContinuation { c in
            queue.async {
                guard self.session.isRunning, let connection = self.photoOutput.connection(with: .video) else {
                    c.resume(throwing: LUTError("La caméra n'est pas prête."))
                    return
                }
                let hevc: [String: Any]? = self.photoOutput.availablePhotoCodecTypes.contains(.hevc)
                    ? [AVVideoCodecKey: AVVideoCodecType.hevc] : nil
                let request: AVCapturePhotoSettings
                if s.photoFormat != .heif, let raw = self.rawType(proRAW: s.photoFormat.isProRAW) {
                    request = s.photoFormat.hasHeif
                        ? AVCapturePhotoSettings(rawPixelFormatType: raw, processedFormat: hevc ?? [AVVideoCodecKey: AVVideoCodecType.jpeg])
                        : AVCapturePhotoSettings(rawPixelFormatType: raw)
                } else {
                    request = hevc.map { AVCapturePhotoSettings(format: $0) } ?? AVCapturePhotoSettings()
                }
                // En manuel ou en RAW, pas de fusion d'images : le réglage demandé est respecté.
                let manual = s.iso != nil || s.shutter != nil || s.aperture != nil || s.drive == .exposure || s.drive == .burst
                request.photoQualityPrioritization = manual || s.photoFormat != .heif ? .speed : .balanced
                if s.fullResolution, !s.photoFormat.isBayer { request.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions }
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
                let id = request.uniqueID
                let delegate = PhotoDelegate { [weak self] result in
                    self?.queue.async { self?.delegates[id] = nil }
                    c.resume(with: result)
                }
                self.delegates[id] = delegate
                self.photoOutput.capturePhoto(with: request, delegate: delegate)
            }
        }
    }

    // MARK: Vidéo

    @MainActor func toggleRecording() {
        if recording {
            recording = false
            Orientation.shared.frozen = settings.lockedOrientation != nil
            clock?.invalidate()
            // Laisse le temps de terminer le fichier si l'app passe en arrière-plan.
            let background = UIApplication.shared.beginBackgroundTask()
            dataQueue.async {
                guard let recorder = self.recorder else {
                    DispatchQueue.main.async { UIApplication.shared.endBackgroundTask(background) }
                    return
                }
                self.recorder = nil
                let dropped = recorder.dropped
                let folder = recorder.folderName
                recorder.finish { result in
                    Task { @MainActor in
                        do {
                            let url = try result.get()
                            if let folder { self.message = "Vidéo enregistrée dans « \(folder) »." } else { try await Library.saveVideo(url) }
                            if dropped > 0 { self.message = "Vidéo enregistrée, avec \(dropped) images perdues. Baisse la cadence ou le codec." }
                        } catch { self.message = error.localizedDescription }
                        UIApplication.shared.endBackgroundTask(background)
                    }
                }
            }
            return
        }
        guard !busy else { return }
        busy = true
        Orientation.shared.frozen = true   // pas de rotation en cours de prise
        let s = settings, angle = previewAngle, ratio = settings.ratio.value == nil ? nil : settings.displayRatio(upright: upright)
        let lut = s.lutBake ? luts.lut(s.lutID) : nil
        queue.async {
            do {
                let recorder = try self.makeRecorder(s, lut: lut, angle: angle, ratio: ratio)
                self.dataQueue.async { self.recorder = recorder }
                DispatchQueue.main.async {
                    self.busy = false
                    self.recording = true
                    self.live.recordedSeconds = 0
                    self.clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.live.recordedSeconds += 1 }
                }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    Orientation.shared.frozen = self.settings.lockedOrientation != nil
                }
                self.report(error.localizedDescription)
            }
        }
    }

    private func makeRecorder(_ s: Settings, lut: LUT?, angle: CGFloat, ratio: Double?) throws -> Recorder {
        guard let d = device else { throw LUTError("Caméra indisponible.") }
        let full = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        let sensor = CGSize(width: Int(full.width), height: Int(full.height))
        // Le rapport demandé est celui de l'écran : on le retourne si l'image y est affichée tournée.
        let turned = Int(angle.rounded()) % 180 != 0
        var crop: CGRect? = ratio.map { Render.centered(turned ? 1 / $0 : $0, in: sensor) }
        if let area = crop, area.width >= sensor.width - 4, area.height >= sensor.height - 4 { crop = nil }
        let size = crop?.size ?? sensor
        let recommended: Any? = videoOutput.recommendedVideoSettings(forVideoCodecType: cur.codec.av, assetWriterOutputFileType: .mov)
        var output: [String: Any] = recommended as? [String: Any] ?? [AVVideoCodecKey: cur.codec.av]
        output[AVVideoWidthKey] = Int(size.width)
        output[AVVideoHeightKey] = Int(size.height)
        let tenBit = cur.color.isLog || cur.codec.isProRes
        if tenBit, !cur.codec.isProRes {
            var compression = output[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String
            output[AVVideoCompressionPropertiesKey] = compression
        }
        if lut != nil { output[AVVideoColorPropertiesKey] = Recorder.rec709 }
        let format = cur.codec.isProRes ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            : tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let filter = lut.map { CubeFilter($0, log: cur.color.isLog, intensity: s.lutIntensity) }
        var folder: URL?
        if s.toFolder {
            guard let url = ExternalFolder.url else { throw LUTError("Le dossier d'enregistrement est introuvable. Rebranche le disque ou choisis un autre dossier.") }
            folder = url
        }
        let pace: Recorder.Pace
        switch cur.rhythm {
        case .normal: pace = .normal
        case .slow: pace = .slow(Double(cur.slowFPS) / Double(cur.fps))
        case .lapse: pace = .lapse(interval: s.lapseSeconds, fps: cur.fps)
        }
        return try Recorder(settings: output, size: size, format: format,
                            transform: CGAffineTransform(rotationAngle: angle * .pi / 180), filter: filter, crop: crop,
                            grain: s.grain, pace: pace, folder: folder)
    }

    private func report(_ text: String) { DispatchQueue.main.async { self.message = text } }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            if let buffer = CMSampleBufferGetImageBuffer(sample) { preview.push(buffer) }
            if let stack, let buffer = CMSampleBufferGetImageBuffer(sample) { stack.add(buffer) }
            recorder?.appendVideo(sample)
        } else {
            recorder?.appendAudio(sample)
            audioTick += 1
            if audioTick % 4 == 0, let power = connection.audioChannels.first?.averagePowerLevel {
                let level = min(max((power + 60) / 60, 0), 1)
                DispatchQueue.main.async { self.live.audioLevel = level }
            }
        }
    }
}

final class PhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private var raw: Data?
    private var processed: Data?
    private let done: (Result<(raw: Data?, processed: Data?), Error>) -> Void

    init(done: @escaping (Result<(raw: Data?, processed: Data?), Error>) -> Void) { self.done = done }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        guard error == nil else { return }
        if photo.isRawPhoto { raw = photo.fileDataRepresentation() } else { processed = photo.fileDataRepresentation() }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { done(.failure(error)) }
        else if raw == nil, processed == nil { done(.failure(LUTError("La photo n'a pas pu être traitée."))) }
        else { done(.success((raw: raw, processed: processed))) }
    }
}
