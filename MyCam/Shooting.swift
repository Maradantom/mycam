import SwiftUI

/// Bouton rond qui choisit ce que fait le déclencheur.
struct DriveMenu: View {
    @EnvironmentObject var camera: Camera

    var body: some View {
        let s = camera.settings
        let photo = s.mode == .photo
        Menu {
            if photo {
                Picker("Déclenchement", selection: $camera.settings.drive) {
                    ForEach(Drive.allCases) { Label($0.label, systemImage: $0.icon).tag($0) }
                }
            } else {
                Picker("Rythme", selection: $camera.settings.rhythm) {
                    ForEach(Rhythm.allCases) { Label($0.label, systemImage: $0.icon).tag($0) }
                }
            }
            Picker("Retardateur", selection: $camera.settings.timer) {
                Text("Sans retardateur").tag(0); Text("2 secondes").tag(2); Text("5 secondes").tag(5); Text("10 secondes").tag(10)
            }
            if camera.multiTaken > 0 { Button("Recommencer l'exposition multiple", role: .destructive) { camera.resetMulti() } }
        } label: {
            Image(systemName: photo ? s.drive.icon : s.rhythm.icon).font(.system(size: 18)).frame(width: 46, height: 46)
                .modifier(Chip(active: photo ? s.drive != .single : s.rhythm != .normal, look: s.buttonLook))
        }
        .accessibilityLabel("Déclenchement")
        .disabled(camera.busy || camera.recording)
    }
}

/// Préréglages C1, C2 et C3, comme sur la molette d'un boîtier.
struct PresetMenu: View {
    @EnvironmentObject var camera: Camera
    @State private var saved = 0

    var body: some View {
        Menu {
            Section("Rappeler") {
                ForEach(1...3, id: \.self) { n in
                    Button(Camera.hasPreset(n) ? "C\(n)" : "C\(n) (vide)") { camera.loadPreset(n) }.disabled(!Camera.hasPreset(n))
                }
            }
            Section("Enregistrer les réglages actuels") {
                ForEach(1...3, id: \.self) { n in
                    Button("Dans C\(n)", systemImage: "square.and.arrow.down") { camera.savePreset(n); saved += 1 }
                }
            }
        } label: {
            Text("C").frame(width: 28, height: 32).contentShape(Rectangle())
        }
        .id(saved)   // relit quels préréglages sont remplis
        .sensoryFeedback(.success, trigger: saved)
        .accessibilityLabel("Préréglages")
    }
}

/// Deux mises au point mémorisées : appui long pour mémoriser, appui court pour y aller en douceur.
struct FocusRack: View {
    @EnvironmentObject var camera: Camera
    @EnvironmentObject var live: Live

    var body: some View {
        VStack(spacing: 10) {
            point("A", camera.settings.rackA) { camera.settings.rackA = live.focus }
            point("B", camera.settings.rackB) { camera.settings.rackB = live.focus }
        }
    }

    private func point(_ name: String, _ value: Float?, _ store: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Text(name).font(.system(size: 14, weight: .bold))
            Text(value.map { "\(Int($0 * 100))" } ?? "—").font(.system(size: 9)).monospacedDigit()
        }
        .foregroundStyle(value == nil ? .white : Color.amber)
        .frame(width: 40, height: 40).background(.black.opacity(0.5), in: Circle())
        .frame(width: 46, height: 46).contentShape(Rectangle())
        .onTapGesture { if let value { camera.rack(to: value) } else { store() } }
        .onLongPressGesture(minimumDuration: 0.5, perform: store)
        .sensoryFeedback(.success, trigger: value)
        .accessibilityLabel("Mise au point \(name)")
        .accessibilityAddTraits(.isButton)
    }
}

struct WaveformView: View {
    @EnvironmentObject var live: Live
    var body: some View {
        Group {
            if let image = live.waveform {
                Image(decorative: image, scale: 1).resizable()
            } else { Color.clear }
        }
        .frame(width: 128, height: 56).background(.black.opacity(0.5)).allowsHitTesting(false)
    }
}
