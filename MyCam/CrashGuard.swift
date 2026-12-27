import Foundation

/// Évite de replanter en boucle : si le dernier démarrage a échoué, l'app repart avec les réglages d'origine.
enum CrashGuard {
    private static let starting = "demarrageEnCours"
    private static let reason = "dernierPlantage"

    /// Renvoie la cause si la dernière session s'est mal terminée.
    static func begin() -> (atLaunch: Bool, detail: String)? {
        let defaults = UserDefaults.standard
        let failed = defaults.bool(forKey: starting)
        let detail = defaults.string(forKey: reason)
        defaults.removeObject(forKey: reason)
        defaults.set(true, forKey: starting)
        NSSetUncaughtExceptionHandler { exception in
            UserDefaults.standard.set("\(exception.name.rawValue) : \(exception.reason ?? "")", forKey: "dernierPlantage")
            UserDefaults.standard.synchronize()
        }
        return failed || detail != nil ? (failed, detail ?? "Cause inconnue") : nil
    }

    static func end() { UserDefaults.standard.set(false, forKey: starting) }
}
