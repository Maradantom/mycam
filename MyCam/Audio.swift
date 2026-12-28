import AVFoundation

/// Choix du micro. Chaîne vide : iOS choisit tout seul.
enum Microphones {
    struct Choice: Identifiable, Hashable { let id: String; let name: String }

    static func list() -> [Choice] {
        let audio = AVAudioSession.sharedInstance()
        if audio.category != .playAndRecord { try? prepare(audio) }
        return (audio.availableInputs ?? []).flatMap { port -> [Choice] in
            guard let sources = port.dataSources, sources.count > 1 else { return [Choice(id: port.uid, name: port.portName)] }
            return sources.map { Choice(id: "\(port.uid)|\($0.dataSourceID)", name: "\(port.portName) (\($0.dataSourceName))") }
        }
    }

    private static func prepare(_ audio: AVAudioSession) throws {
        try audio.setCategory(.playAndRecord, mode: .videoRecording, options: [.allowBluetoothHFP, .mixWithOthers])
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
    }

    /// Renvoie faux si ce micro n'est plus branché.
    static func use(_ id: String) -> Bool {
        let audio = AVAudioSession.sharedInstance()
        let parts = id.split(separator: "|", maxSplits: 1).map(String.init)
        do {
            try prepare(audio)
            try audio.setActive(true)
            guard let port = audio.availableInputs?.first(where: { $0.uid == parts.first }) else { return false }
            if parts.count > 1, let source = port.dataSources?.first(where: { "\($0.dataSourceID)" == parts[1] }) { try port.setPreferredDataSource(source) }
            try audio.setPreferredInput(port)
            return true
        } catch { return false }
    }
}

/// Dossier d'enregistrement choisi dans Fichiers, par exemple un SSD branché en USB-C.
enum ExternalFolder {
    private static let key = "dossierVideo"

    static var url: URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        return try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
    }
    static var name: String? { url?.lastPathComponent }

    static func choose(_ url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        UserDefaults.standard.set(try url.bookmarkData(), forKey: key)
    }
}
