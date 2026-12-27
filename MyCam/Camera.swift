import AVFoundation
import SwiftUI
import VideoToolbox

struct Lens: Identifiable, Equatable {
    let id: String
    let label: String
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
}

/// Chaque état est réservé à une file précise (indiquée plus bas), d'où `@unchecked Sendable`.
final class Camera: NSObject, ObservableObject, @unchecked Sendable {
    @Published var settings: Settings { didSet { settingsChanged(from: oldValue) } }
    @Published private(set) var lenses: [Lens] = []
    @Published private(set) var caps = Capabilities()
    @Published private(set) var busy = false
    @Published private(set) var recording = false
    @Published private(set) var countdown = 0
    @Published private(set) var progress = ""
    @Published private(set) var denied = false
    @Published var message: String?
    /// Affiché dans le viseur si aucune image n'arrive.
    @Published private(set) var diagnostic: String?
    /// 90 ou 270 quand l'image est verticale à l'écran.
    @Published private(set) var previewAngle: CGFloat = 90

    let live = Live()
    let preview = PreviewRenderer()

    private let luts: LUTStore
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "mycam.session")
    private let dataQueue = DispatchQueue(label: "mycam.data", qos: .userInteractive)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let audioOutput = AVCaptureAudioDataOutput()

    // Utilisés uniquement sur `queue`
    private var cur: Settings
    private var device: AVCaptureDevice?
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var sequencing = false
    private var nativeExposure = false
    private var ticker: DispatchSourceTimer?
    private var startedAt = Date()
    private var sessionError = "aucune"
    private var interruption = "non"
    private var delegates: [Int64: PhotoDelegate] = [:]

    // Utilisés uniquement sur `dataQueue`
    private var recorder: Recorder?
    private var audioTick = 0

    // Utilisés uniquement sur le fil principal
    private weak var previewLayer: AVCaptureVideoPreviewLayer?
    private var previewDevice: AVCaptureDevice?
    private var previewRotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: NSKeyValueObservation?

    private var task: Task<Void, Never>?
    private var clock: Timer?

    init(luts: LUTStore) {
        self.luts = luts
        let crash = CrashGuard.begin()
        let saved = crash?.atLaunch == true ? Settings() : Settings.load()
        settings = saved
        cur = saved
        super.init()
        if let crash {
            saved.save()
            message = (crash.atLaunch ? "MyCam s'est fermée au dernier démarrage. Les réglages ont été remis à zéro."
                                      : "MyCam s'est fermée pendant son utilisation.") + "\n\n" + crash.detail
        }
        preview.onHistogram = { [weak self] in self?.live.histogram = $0 }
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
            let label: String
            switch type {
            case .builtInUltraWideCamera: label = "0,5×"
            case .builtInWideAngleCamera: label = "1×"
            default: label = "\(Int(ratio.rounded()))×"
            }
            return Lens(id: d.uniqueID, label: label, device: d)
        }
        if !lenses.contains(where: { $0.id == settings.lensID }) {
            settings.lensID = (lenses.first { $0.device.deviceType == .builtInWideAngleCamera } ?? lenses.first)?.id ?? ""
        }
    }

    // MARK: Changements de réglages

    private func settingsChanged(from old: Settings) {
        guard settings != old else { return }
        settings.save()
        updateFilters()
        let new = settings
        queue.async {
            self.cur = new
            guard self.session.isRunning, !self.sequencing else { return }
            if new.needsReconfiguration(from: old) { self.configure() } else { self.applyControls() }
        }
    }

    func updateFilters() {
        let s = settings
        preview.options = .init(log: s.isLog, zebra: s.zebra ? s.zebraLevel : nil, peaking: s.peaking, histogram: s.histogram)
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
            if let videoInput { session.removeInput(videoInput) }
            videoInput = nil
            if let input = try? AVCaptureDeviceInput(device: d), session.canAddInput(input) {
                session.addInput(input)
                videoInput = input
            }
            rotation = AVCaptureDevice.RotationCoordinator(device: d, previewLayer: nil)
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
        videoOutput.deliversPreviewSizedOutputBuffers = true
        usePixelFormat([kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        photoOutput.isAppleProRAWEnabled = photoOutput.isAppleProRAWSupported && cur.photoFormat.isProRAW
        let sizes = d.activeFormat.supportedMaxPhotoDimensions
        if let largest = sizes.max(by: { Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height) }) {
            photoOutput.maxPhotoDimensions = largest
        }
        if !availablePhotoFormats().contains(cur.photoFormat) { cur.photoFormat = .heif }
    }

    private func configureVideoFormat(_ d: AVCaptureDevice) {
        if bestFormat(d, cur) == nil {
            let options = colors(d)
            if !options.contains(cur.color) { cur.color = .standard }
            let rates = frameRates(d, cur)
            if !rates.contains(cur.fps) { cur.fps = rates.contains(30) ? 30 : (rates.first ?? 30) }
        }
        guard let format = bestFormat(d, cur) else { return }
        d.activeFormat = format
        let duration = CMTime(value: 1, timescale: CMTimeScale(cur.fps))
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
            connection.preferredVideoStabilizationMode = cur.stabilization ? .standard : .off
        }
        if !availableCodecs().contains(cur.codec) { cur.codec = .hevc }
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
        let candidates = matching(d, uhd: s.uhd, color: s.color).filter { supports($0, fps: s.fps) }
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
        if cur.mode == .video { longest = min(longest, 1 / Double(cur.fps)) }
        return (shortest...max(shortest, longest), format.minISO...format.maxISO)
    }

    private func publishCapabilities(_ d: AVCaptureDevice) {
        let limit = limits(d)
        var c = Capabilities()
        c.isos = Stops.iso.filter { limit.isos.contains($0) }
        c.shutters = Stops.shutter.filter { $0 >= limit.durations.lowerBound && $0 <= limit.durations.upperBound * 1.001 }
        c.apertures = Aperture.stops(d)
        c.manualFocus = d.isLockingFocusWithCustomLensPositionSupported
        if cur.mode == .photo {
            c.photoFormats = availablePhotoFormats()
            c.fullResolution = d.activeFormat.supportedMaxPhotoDimensions.contains { Int($0.width) * Int($0.height) > 20_000_000 }
        } else {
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
        applyExposure(d)
        applyWhiteBalance(d)
        applyFocus(d)
    }

    private func applyExposure(_ d: AVCaptureDevice) {
        let limit = limits(d)
        d.setExposureTargetBias(min(max(cur.ev, d.minExposureTargetBias), d.maxExposureTargetBias), completionHandler: nil)
        nativeExposure = false
        if cur.iso == nil, cur.shutter == nil, cur.aperture == nil {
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
        if let focus = cur.focus, d.isLockingFocusWithCustomLensPositionSupported {
            d.setFocusModeLocked(lensPosition: min(max(focus, 0), 1), completionHandler: nil)
        } else if d.isFocusModeSupported(.continuousAutoFocus) {
            d.focusMode = .continuousAutoFocus
        }
    }

    // MARK: Orientation de l'aperçu (fil principal)

    func attach(_ layer: AVCaptureVideoPreviewLayer) {
        previewLayer = layer
        DispatchQueue.main.async { self.trackPreviewRotation() }
    }

    /// Le système donne l'angle voulu selon l'écran utilisé (intérieur ou extérieur) et sa position.
    private func trackPreviewRotation() {
        guard let device = previewDevice, let layer = previewLayer else { return }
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
        guard onlyOneAuto, !nativeExposure, !sequencing, abs(offset) > 0.1, !d.isAdjustingExposure,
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
            Format : \(size.map { "\($0.width)x\($0.height)" } ?? "aucun"), \(cur.mode.rawValue), \(cur.fps) i/s
            """
        }
        DispatchQueue.main.async { if self.diagnostic != text { self.diagnostic = text } }
    }

    // MARK: Déclencheur

    @MainActor func shutterPressed() {
        if settings.mode == .video { toggleRecording(); return }
        if busy { task?.cancel(); return }
        busy = true
        let s = settings
        task = Task { @MainActor in
            await runPhotoSequence(s)
            busy = false
            countdown = 0
            progress = ""
        }
    }

    @MainActor private func runPhotoSequence(_ s: Settings) async {
        for left in stride(from: s.timer, to: 0, by: -1) {
            countdown = left
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
        }
        countdown = 0
        let total = max(1, s.intervalShots)
        for shot in 1...total {
            if Task.isCancelled { return }
            let began = Date()
            if total > 1 { progress = "\(shot)/\(total)" }
            do {
                switch s.bracket {
                case .off: try await takeAndSave(s)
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

    @MainActor private func exposureBracket(_ s: Settings) async throws {
        await beginSequence()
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
                try await takeAndSave(s)
            }
        } catch {
            await endSequence()
            throw error
        }
        await endSequence()
    }

    /// De la distance actuelle jusqu'à l'infini, pour l'empilement de mise au point.
    @MainActor private func focusBracket(_ s: Settings) async throws {
        guard caps.manualFocus else { throw LUTError("Cet objectif a une mise au point fixe.") }
        await beginSequence()
        do {
            let start = await onQueue { self.device?.lensPosition ?? 0 }
            let count = max(2, s.bracketCount)
            for index in 0..<count where !Task.isCancelled {
                progress = "\(index + 1)/\(count)  MAP"
                await lockFocus(start + (1 - start) * Float(index) / Float(count - 1))
                try await takeAndSave(s)
            }
        } catch {
            await endSequence()
            throw error
        }
        await endSequence()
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

    private func takeAndSave(_ s: Settings) async throws {
        let shot = try await capture(s)
        var processed = shot.processed
        if s.lutBake, let data = processed, let lut = luts.lut(s.lutID) {
            processed = Self.bake(lut, intensity: s.lutIntensity, into: data) ?? data
        }
        try await Library.savePhoto(raw: shot.raw, processed: processed)
    }

    private static func bake(_ lut: LUT, intensity: Float, into data: Data) -> Data? {
        guard let image = CIImage(data: data, options: [.applyOrientationProperty: true]),
              let space = CGColorSpace(name: CGColorSpace.displayP3) else { return nil }
        let result = CubeFilter(lut, log: false, intensity: intensity).applyManaged(image)
        return Render.photoContext.heifRepresentation(of: result.settingProperties(image.properties), format: .RGBA8, colorSpace: space)
    }

    private func capture(_ s: Settings) async throws -> (raw: Data?, processed: Data?) {
        try await withCheckedThrowingContinuation { c in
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
                let manual = s.iso != nil || s.shutter != nil || s.aperture != nil || s.bracket == .exposure
                request.photoQualityPrioritization = manual || s.photoFormat != .heif ? .speed : .balanced
                if s.fullResolution, !s.photoFormat.isBayer { request.maxPhotoDimensions = self.photoOutput.maxPhotoDimensions }
                if let angle = self.rotation?.videoRotationAngleForHorizonLevelCapture,
                   connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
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
                recorder.finish { result in
                    Task { @MainActor in
                        do {
                            try await Library.saveVideo(result.get())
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
        let s = settings
        let lut = s.lutBake ? luts.lut(s.lutID) : nil
        queue.async {
            do {
                let recorder = try self.makeRecorder(s, lut: lut)
                self.dataQueue.async { self.recorder = recorder }
                DispatchQueue.main.async {
                    self.busy = false
                    self.recording = true
                    self.live.recordedSeconds = 0
                    self.clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.live.recordedSeconds += 1 }
                }
            } catch {
                DispatchQueue.main.async { self.busy = false }
                self.report(error.localizedDescription)
            }
        }
    }

    private func makeRecorder(_ s: Settings, lut: LUT?) throws -> Recorder {
        guard let d = device else { throw LUTError("Caméra indisponible.") }
        let size = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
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
        let angle = rotation?.videoRotationAngleForHorizonLevelCapture ?? 90
        let filter = lut.map { CubeFilter($0, log: cur.color.isLog, intensity: s.lutIntensity) }
        return try Recorder(settings: output, size: CGSize(width: Int(size.width), height: Int(size.height)), tenBit: tenBit,
                            transform: CGAffineTransform(rotationAngle: angle * .pi / 180), filter: filter)
    }

    private func report(_ text: String) { DispatchQueue.main.async { self.message = text } }
}

extension Camera: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            if let buffer = CMSampleBufferGetImageBuffer(sample) { preview.push(buffer) }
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
