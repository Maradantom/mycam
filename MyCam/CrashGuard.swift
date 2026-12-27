import Foundation

/// Évite de replanter en boucle au démarrage.
/// Fermer l'app très vite ne compte pas comme un plantage : il faut une erreur enregistrée,
/// ou deux démarrages de suite qui ne vont pas au bout.
enum CrashGuard {
    private static let unfinished = "demarragesInacheves"
    private static let reason = "dernierPlantage"

    /// Renvoie la cause si la dernière session s'est mal terminée.
    static func begin() -> (atLaunch: Bool, detail: String)? {
        let defaults = UserDefaults.standard
        let count = defaults.integer(forKey: unfinished)
        let detail = defaults.string(forKey: reason)
        defaults.removeObject(forKey: reason)
        let reset = count >= 2 || (count >= 1 && detail != nil)
        defaults.set(reset ? 1 : count + 1, forKey: unfinished)
        NSSetUncaughtExceptionHandler { exception in
            UserDefaults.standard.set("\(exception.name.rawValue) : \(exception.reason ?? "")", forKey: "dernierPlantage")
            UserDefaults.standard.synchronize()
        }
        return reset || detail != nil ? (reset, detail ?? "Cause inconnue") : nil
    }

    static func end() { UserDefaults.standard.set(0, forKey: unfinished) }
}
