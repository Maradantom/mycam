import AVFoundation

/// Ouverture variable (iPhone 18 Pro, iOS 27). Sur les autres iPhone, l'ouverture est fixe.
/// Compilé seulement avec Xcode 27 ou plus récent.
enum Aperture {
    static func stops(_ device: AVCaptureDevice) -> [Float] {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            let format = device.activeFormat
            guard format.minLensAperture < format.maxLensAperture else { return [] }
            return format.recommendedLensApertureStops.map { Float($0) }
        }
        #endif
        return []
    }

    /// Renvoie false si l'API ou la combinaison n'est pas prise en charge. L'appareil doit être verrouillé.
    static func set(_ device: AVCaptureDevice, aperture: Float?, duration: CMTime?, iso: Float?) -> Bool {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            let format = device.activeFormat
            guard format.minLensAperture < format.maxLensAperture else { return false }
            let f = aperture ?? AVCaptureDevice.autoLensAperture
            let t = duration ?? AVCaptureDevice.autoExposureDuration
            let i = iso ?? AVCaptureDevice.autoISO
            guard format.supportsExposureModeCustom(lensAperture: f, duration: t, iso: i) else { return false }
            device.setExposureModeCustom(lensAperture: f, duration: t, iso: i, completionHandler: nil)
            return true
        }
        #endif
        return false
    }
}
