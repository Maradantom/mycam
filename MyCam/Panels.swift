import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @EnvironmentObject var camera: Camera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                framing
                if camera.settings.mode == .photo { photo } else { video }
                Section("Aides à la visée") {
                    Toggle("Grille des tiers", isOn: $camera.settings.grid)
                    Toggle("Niveau", isOn: $camera.settings.level)
                    Toggle("Histogramme", isOn: $camera.settings.histogram)
                    Toggle("Focus peaking", isOn: $camera.settings.peaking)
                    Toggle("Zebra", isOn: $camera.settings.zebra)
                    if camera.settings.zebra {
                        Stepper("Seuil : \(Int((camera.settings.zebraLevel * 100).rounded())) %", value: $camera.settings.zebraLevel, in: 0.5...1, step: 0.05)
                    }
                }
                appearance
            }
            .navigationTitle("Réglages").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var framing: some View {
        Section {
            Picker("Format d'image", selection: camera.settings.mode == .photo ? $camera.settings.photoRatio : $camera.settings.videoRatio) {
                ForEach(FrameRatio.allCases) { Text($0.label(vertical: camera.upright != camera.settings.ratioFlipped)).tag($0) }
            }
            if camera.settings.ratio.value != nil { Toggle("Inverser le sens", isOn: $camera.settings.ratioFlipped) }
        } header: { Text("Cadrage") } footer: {
            if camera.settings.mode == .photo, camera.settings.photoFormat != .heif {
                Text("Le RAW garde toute l'image du capteur. Seul le HEIF est recadré.")
            }
        }
    }

    private var appearance: some View {
        Section("Apparence") {
            HStack(spacing: 10) {
                ForEach(Theme.presets, id: \.self) { hex in
                    Button { camera.settings.accent = hex } label: {
                        Circle().fill(Color(hex: hex)).frame(width: 26, height: 26)
                            .overlay(Circle().stroke(.white, lineWidth: camera.settings.accent == hex ? 2 : 0).padding(-3))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 4)
            ColorPicker("Autre couleur", selection: Binding(get: { Color(hex: camera.settings.accent) }, set: { camera.settings.accent = $0.hex }),
                        supportsOpacity: false)
            Picker("Boutons", selection: $camera.settings.buttonLook) {
                ForEach(ButtonLook.allCases) { Text($0.label).tag($0) }
            }
            Toggle("Déclencheur de la même couleur", isOn: $camera.settings.tintedShutter)
        }
    }

    @ViewBuilder private var photo: some View {
        Section {
            Picker("Format", selection: $camera.settings.photoFormat) {
                ForEach(camera.caps.photoFormats) { Text($0.label).tag($0) }
            }
            if camera.caps.fullResolution, !camera.settings.photoFormat.isBayer {
                Toggle("Pleine résolution", isOn: $camera.settings.fullResolution)
            }
        } header: { Text("Photo") } footer: {
            Text("RAW : données brutes du capteur. ProRAW : RAW avec le traitement multi-images d'Apple.")
        }
        Section {
            Picker("Type", selection: $camera.settings.bracket) {
                ForEach(Bracket.allCases) { Text($0.label).tag($0) }
            }
            if camera.settings.bracket != .off {
                Picker("Nombre de vues", selection: $camera.settings.bracketCount) {
                    ForEach([3, 5, 7, 9], id: \.self) { Text("\($0)").tag($0) }
                }
            }
            if camera.settings.bracket == .exposure {
                Picker("Écart", selection: $camera.settings.bracketStep) {
                    Text("0,5 EV").tag(Float(0.5)); Text("1 EV").tag(Float(1)); Text("2 EV").tag(Float(2)); Text("3 EV").tag(Float(3))
                }
                Toggle("Fusionner en une image HDR", isOn: $camera.settings.bracketMerge)
                if camera.settings.bracketMerge { Toggle("Garder aussi chaque exposition", isOn: $camera.settings.bracketKeep) }
            }
        } header: { Text("Bracketing") } footer: {
            if camera.settings.bracket == .exposure, camera.settings.bracketMerge {
                Text("Tiens l'iPhone le plus stable possible. Un sujet qui bouge peut apparaître en double.")
            }
        }
        Section("Déclenchement") {
            Picker("Retardateur", selection: $camera.settings.timer) {
                Text("Non").tag(0); Text("2 s").tag(2); Text("5 s").tag(5); Text("10 s").tag(10)
            }
            Stepper(camera.settings.intervalShots == 1 ? "Intervallomètre : non" : "Intervallomètre : \(camera.settings.intervalShots) vues",
                    value: $camera.settings.intervalShots, in: 1...500)
            if camera.settings.intervalShots > 1 {
                Stepper("Toutes les \(camera.settings.intervalSeconds) s", value: $camera.settings.intervalSeconds, in: 1...120)
            }
        }
    }

    private var video: some View {
        Section {
            Picker("Définition", selection: $camera.settings.uhd) { Text("4K").tag(true); Text("HD 1080p").tag(false) }
            Picker("Images par seconde", selection: $camera.settings.fps) {
                ForEach(camera.caps.fps, id: \.self) { Text("\($0)").tag($0) }
            }
            Picker("Couleur", selection: $camera.settings.color) {
                ForEach(camera.caps.colors) { Text($0.label).tag($0) }
            }
            Picker("Codec", selection: $camera.settings.codec) {
                ForEach(camera.caps.codecs) { Text($0.label).tag($0) }
            }
            Toggle("Stabilisation", isOn: $camera.settings.stabilization)
            Button("Obturateur à 180° (1/\(camera.settings.fps * 2))") { camera.settings.shutter = 1 / Double(camera.settings.fps * 2) }
        } header: { Text("Vidéo") } footer: {
            Text("Seuls les formats pris en charge par cet iPhone et cet objectif sont proposés.")
        }
    }
}

struct LUTPicker: View {
    @EnvironmentObject var luts: LUTStore
    @Binding var selection: String?
    @State private var importing = false
    @State private var error: String?

    var body: some View {
        Section("LUT") {
            row("Aucune", id: nil)
            ForEach(luts.luts) { lut in
                row(lut.name, id: lut.id)
                    .deleteDisabled(!lut.isImported)
            }
            .onDelete { offsets in
                for lut in offsets.map({ luts.luts[$0] }) {
                    if selection == lut.id { selection = nil }
                    luts.delete(lut)
                }
            }
            Button("Importer un fichier .cube") { importing = true }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "cube") ?? .data, .data], allowsMultipleSelection: true) { result in
            do { for url in try result.get() { try luts.add(url) } } catch { self.error = error.localizedDescription }
        }
        .alert("Import impossible", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func row(_ name: String, id: String?) -> some View {
        Button { selection = id } label: {
            HStack {
                Text(name).foregroundStyle(.white)
                Spacer()
                if selection == id { Image(systemName: "checkmark") }
            }
        }
    }
}

/// Le calcul d'une LUT est lourd : on ne valide l'intensité qu'au relâchement.
struct IntensitySlider: View {
    @Binding var value: Float
    @State private var draft: Float = 1
    var body: some View {
        VStack(alignment: .leading) {
            Text("Intensité : \(Int(draft * 100)) %")
            Slider(value: $draft, in: 0...1) { editing in if !editing { value = draft } }
        }
        .onAppear { draft = value }
    }
}

struct LUTView: View {
    @EnvironmentObject var camera: Camera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Voir la LUT dans le viseur", isOn: $camera.settings.lutPreview)
                    Toggle("Incruster dans le fichier", isOn: $camera.settings.lutBake)
                    IntensitySlider(value: $camera.settings.lutIntensity)
                } footer: {
                    Text(camera.settings.lutBake
                         ? "La LUT est définitive dans la vidéo ou le HEIF. Un fichier RAW reste toujours neutre."
                         : "Le fichier reste neutre. Tu appliques la LUT plus tard dans Développer ou au montage.")
                }
                LUTPicker(selection: $camera.settings.lutID)
            }
            .navigationTitle("LUT").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}
