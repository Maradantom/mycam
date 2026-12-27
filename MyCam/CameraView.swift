import AVKit
import CoreMotion
import SwiftUI

extension Color {
    static let amber = Color(red: 1, green: 0.69, blue: 0.13)
    static let panel = Color(white: 0.11)
}

enum Param: String, CaseIterable, Identifiable {
    case iso = "ISO", shutter = "VIT", aperture = "OUV", ev = "EV", wb = "BB", tint = "TEINTE", focus = "MAP"
    var id: String { rawValue }
}

struct CameraView: View {
    @EnvironmentObject var camera: Camera
    @EnvironmentObject var luts: LUTStore
    @Environment(\.scenePhase) private var phase
    @State private var param: Param? = .iso
    @State private var showSettings = false
    @State private var showLUTs = false
    @State private var showEditor = false
    @State private var focusPoint: CGPoint?

    private var s: Settings { camera.settings }
    private var locked: Bool { camera.busy || camera.recording }

    /// Disposition choisie d'après la place disponible, jamais d'après le modèle d'iPhone.
    private enum Arrangement {
        case tall      // iPhone classique, écran intérieur du Duo en vertical
        case squat     // écran trapu : iPhone SE, écran extérieur du Duo
        case side      // plus large que haut : écran intérieur du Duo en horizontal

        init(_ size: CGSize) {
            if size.width > size.height { self = .side }
            else if size.width < 600, size.width / max(size.height, 1) > 0.56 { self = .squat }
            else { self = .tall }
        }
    }

    var body: some View {
        GeometryReader { geo in
            switch Arrangement(geo.size) {
            case .tall:
                VStack(spacing: 0) {
                    StatusBar()
                    viewfinder
                    adjustments.padding(.vertical, 8)
                    controls(picker: true).frame(maxWidth: 520)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .squat:
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        HStack(spacing: 0) { StatusBar(); modePicker.frame(width: 130).padding(.trailing, 12) }
                        viewfinder
                        Spacer(minLength: 0)
                    }
                    VStack(spacing: 6) {
                        adjustments
                        controls(picker: false)
                    }
                    .padding(.top, 10)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .center).ignoresSafeArea())
                }
            case .side:
                HStack(spacing: 0) {
                    viewfinder
                    VStack(spacing: 0) {
                        StatusBar()
                        Spacer(minLength: 0)
                        adjustments
                        Spacer(minLength: 0)
                        controls(picker: true)
                    }
                    .frame(width: min(max(geo.size.width * 0.36, 300), 380))
                    .padding(.vertical, 8)
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.start()
        }
        .onChange(of: phase) { old, new in
            if new == .background { camera.stop() }
            if new == .active, old != .active { camera.start() }
        }
        .onCameraCaptureEvent { event in
            if event.phase == .ended { camera.shutterPressed() }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .sheet(isPresented: $showLUTs) { LUTView() }
        .fullScreenCover(isPresented: $showEditor) { EditorView() }
        .alert("MyCam", isPresented: Binding(get: { camera.message != nil }, set: { if !$0 { camera.message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(camera.message ?? "") }
    }

    private var adjustments: some View {
        VStack(spacing: 8) {
            ParamStrip(selection: $param)
            if let param {
                ParamDial(param: param).id(param.id + s.lensID + s.mode.rawValue).frame(height: 54)
            }
        }
        .disabled(camera.busy)
    }

    private var modePicker: some View {
        Picker("Mode", selection: $camera.settings.mode) {
            Text("Photo").tag(CaptureMode.photo)
            Text("Vidéo").tag(CaptureMode.video)
        }
        .pickerStyle(.segmented).disabled(locked)
    }

    private var frameRatio: CGFloat {
        let long: CGFloat = s.mode == .photo ? 4 / 3 : 16 / 9
        let upright = Int(camera.previewAngle.rounded()) % 180 != 0
        return upright ? 1 / long : long
    }

    private var viewfinder: some View {
        PreviewView(camera: camera, wideGamut: s.mode == .photo)
            .overlay { if s.grid { GridLines() } }
            .overlay { if s.level { LevelLine() } }
            .overlay(alignment: .topLeading) { if s.histogram { HistogramView().padding(10) } }
            .overlay(alignment: .topTrailing) { if s.mode == .video { AudioMeter().padding(10) } }
            .overlay {
                ZStack {
                    Color.clear.contentShape(Rectangle())
                        .onTapGesture { point in
                            camera.focus(at: point)
                            focusPoint = point
                            Task {
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                if focusPoint == point { focusPoint = nil }
                            }
                        }
                    if let focusPoint {
                        Rectangle().stroke(Color.amber, lineWidth: 1.5).frame(width: 70, height: 70)
                            .position(focusPoint).allowsHitTesting(false)
                    }
                }
            }
            .overlay { feedback }
            .overlay(alignment: .top) { lensPicker.padding(.top, 8) }
            .aspectRatio(frameRatio, contentMode: .fit)
            .clipped()
            .overlay { if camera.recording { Rectangle().stroke(.red, lineWidth: 3) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var feedback: some View {
        if camera.denied {
            VStack(spacing: 12) {
                Text("MyCam n'a pas accès à la caméra.")
                Button("Ouvrir Réglages") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }.buttonStyle(.borderedProminent)
            }
        } else if let text = camera.diagnostic {
            Text(text).font(.caption.monospaced()).padding(12)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 10)).padding(16)
        } else if camera.countdown > 0 {
            Text("\(camera.countdown)").font(.system(size: 110, weight: .thin)).monospacedDigit()
        } else if !camera.progress.isEmpty {
            Text(camera.progress).font(.headline.monospacedDigit())
                .padding(.horizontal, 14).padding(.vertical, 8).background(.black.opacity(0.7), in: Capsule())
        }
    }

    private var lensPicker: some View {
        HStack(spacing: 6) {
            ForEach(camera.lenses) { lens in
                Button(lens.label) { camera.settings.lensID = lens.id }
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(lens.id == s.lensID ? Color.amber : .white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.55), in: Circle())
            }
        }
        .disabled(locked)
    }

    private func controls(picker: Bool) -> some View {
        VStack(spacing: 14) {
            HStack {
                RoundButton(icon: "photo.on.rectangle", label: "Développer") { showEditor = true }
                Spacer()
                RoundButton(icon: "camera.filters", label: "LUT", active: s.lutID != nil) { showLUTs = true }
                Spacer()
                shutter
                Spacer()
                RoundButton(icon: "square.stack.3d.up", label: "Bracketing", active: s.bracket != .off && s.mode == .photo) {
                    let all = Bracket.allCases
                    let index = all.firstIndex(of: s.bracket) ?? 0
                    camera.settings.bracket = all[(index + 1) % all.count]
                }
                .disabled(s.mode == .video)
                Spacer()
                RoundButton(icon: "slider.horizontal.3", label: "Réglages") { showSettings = true }
            }
            if picker { modePicker.frame(width: 200) }
        }
        .padding(.horizontal, 16).padding(.bottom, 8)
        .animation(.none, value: camera.recording)
    }

    private var shutter: some View {
        Button { camera.shutterPressed() } label: {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 74, height: 74)
                if s.mode == .video {
                    RoundedRectangle(cornerRadius: camera.recording ? 6 : 30).fill(.red)
                        .frame(width: camera.recording ? 30 : 60, height: camera.recording ? 30 : 60)
                } else if camera.busy {
                    RoundedRectangle(cornerRadius: 6).fill(.white).frame(width: 28, height: 28)
                } else {
                    Circle().fill(.white).frame(width: 60, height: 60)
                }
            }
        }
        .accessibilityLabel(locked ? "Arrêter" : "Déclencher")
        .sensoryFeedback(.impact, trigger: camera.busy)
    }
}

struct RoundButton: View {
    let icon: String
    let label: String
    var active = false
    let action: () -> Void
    @EnvironmentObject var camera: Camera

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 18)).frame(width: 46, height: 46)
                .foregroundStyle(active ? Color.black : .white)
                .background(active ? Color.amber : .panel, in: Circle())
        }
        .accessibilityLabel(label)
        .disabled(camera.busy || camera.recording)
    }
}

struct StatusBar: View {
    @EnvironmentObject var camera: Camera
    @EnvironmentObject var live: Live
    @EnvironmentObject var luts: LUTStore

    var body: some View {
        let s = camera.settings
        HStack(spacing: 10) {
            if s.mode == .photo {
                Text(s.photoFormat.label)
                if s.fullResolution, !s.photoFormat.isBayer { Text("48 MP") }
                if s.bracket == .exposure { Text("AEB \(s.bracketCount)×" + String(format: "%.1f", s.bracketStep)).foregroundStyle(Color.amber) }
                if s.bracket == .focus { Text("MAP ×\(s.bracketCount)").foregroundStyle(Color.amber) }
                if s.timer > 0 { Label("\(s.timer)s", systemImage: "timer") }
            } else {
                if camera.recording {
                    Text(String(format: "● %02d:%02d", live.recordedSeconds / 60, live.recordedSeconds % 60)).foregroundStyle(.red)
                }
                Text("\(s.uhd ? "4K" : "HD") \(s.fps)")
                Text(s.codec.label)
                Text(s.color.label).foregroundStyle(s.color.isLog ? Color.amber : .white)
            }
            Spacer(minLength: 0)
            if let lut = luts.lut(s.lutID) {
                Text(s.lutBake ? "LUT incrustée" : "LUT \(lut.name)").foregroundStyle(s.lutBake ? Color.red : Color.amber)
            }
        }
        .font(.caption.weight(.medium).monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7)
        .padding(.horizontal, 16).frame(height: 32)
    }
}

// MARK: Réglages d'exposition

struct ParamStrip: View {
    @EnvironmentObject var camera: Camera
    @EnvironmentObject var live: Live
    @Binding var selection: Param?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Param.allCases) { param in
                    Button { selection = selection == param ? nil : param } label: {
                        VStack(spacing: 3) {
                            Text(param.rawValue).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                            Text(value(param)).font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(isManual(param) ? Color.amber : .white)
                        }
                        .frame(minWidth: 58, minHeight: 46)
                        .background(selection == param ? Color.panel : .clear, in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private func isManual(_ p: Param) -> Bool {
        let s = camera.settings
        switch p {
        case .iso: return s.iso != nil
        case .shutter: return s.shutter != nil
        case .aperture: return s.aperture != nil
        case .ev: return s.ev != 0
        case .wb: return s.kelvin != nil
        case .tint: return s.tint != 0
        case .focus: return s.focus != nil
        }
    }

    private func value(_ p: Param) -> String {
        let s = camera.settings
        switch p {
        case .iso: return "\(Int(s.iso ?? live.iso))"
        case .shutter: return Stops.shutterLabel(s.shutter ?? live.shutter)
        case .aperture: return "ƒ" + String(format: "%.1f", s.aperture ?? live.aperture)
        case .ev:
            // Tout en manuel : on affiche la cellule, comme sur un boîtier.
            let manual = s.iso != nil && s.shutter != nil
            return String(format: "%+.1f", manual ? live.offset : s.ev)
        case .wb: return "\(Int(((s.kelvin ?? live.kelvin) / 50).rounded()) * 50)K"
        case .tint: return String(format: "%+.0f", s.tint)
        case .focus: return "\(Int((s.focus ?? live.focus) * 100))"
        }
    }
}

struct ParamDial: View {
    @EnvironmentObject var camera: Camera
    let param: Param

    var body: some View {
        switch param {
        case .iso:
            autoDial(camera.caps.isos, \.iso) { "\(Int($0))" }
        case .shutter:
            autoDial(camera.caps.shutters, \.shutter, label: Stops.shutterLabel)
        case .aperture:
            if camera.caps.apertures.isEmpty {
                note("L'ouverture de cet objectif est fixe.")
            } else {
                autoDial(camera.caps.apertures, \.aperture) { "ƒ" + String(format: "%.1f", $0) }
            }
        case .ev:
            plainDial(stride(from: -9, through: 9, by: 1).map { Float($0) / 3 }, \.ev) { String(format: "%+.1f", $0) }
        case .wb:
            autoDial(stride(from: 2000, through: 10000, by: 100).map { Float($0) }, \.kelvin) { "\(Int($0))" }
        case .tint:
            if camera.settings.kelvin == nil {
                note("Choisis d'abord une balance des blancs (BB) manuelle.")
            } else {
                plainDial(stride(from: -100, through: 100, by: 5).map { Float($0) }, \.tint) { String(format: "%+.0f", $0) }
            }
        case .focus:
            if camera.caps.manualFocus {
                autoDial(stride(from: 0, through: 100, by: 2).map { Float($0) / 100 }, \.focus) { "\(Int(($0 * 100).rounded()))" }
            } else {
                note("La mise au point de cet objectif est fixe.")
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Molette dont le premier cran est AUTO.
    private func autoDial<T: BinaryFloatingPoint>(_ values: [T], _ path: WritableKeyPath<Settings, T?>, label: @escaping (T) -> String) -> some View {
        Dial(labels: ["AUTO"] + values.map(label), index: Binding(
            get: { camera.settings[keyPath: path].map { nearest(values, $0) + 1 } ?? 0 },
            set: { new in
                guard new <= values.count else { return }
                camera.settings[keyPath: path] = new == 0 ? nil : values[new - 1]
            }))
    }

    private func plainDial<T: BinaryFloatingPoint>(_ values: [T], _ path: WritableKeyPath<Settings, T>, label: @escaping (T) -> String) -> some View {
        Dial(labels: values.map(label), index: Binding(
            get: { nearest(values, camera.settings[keyPath: path]) },
            set: { new in
                guard values.indices.contains(new) else { return }
                camera.settings[keyPath: path] = values[new]
            }))
    }

    private func nearest<T: BinaryFloatingPoint>(_ values: [T], _ target: T) -> Int {
        values.indices.min { abs(values[$0] - target) < abs(values[$1] - target) } ?? 0
    }
}

/// Molette crantée horizontale avec retour haptique.
struct Dial: View {
    let labels: [String]
    @Binding var index: Int
    @State private var position: Int?
    private let step: CGFloat = 62

    var body: some View {
        GeometryReader { geo in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 0) {
                    ForEach(labels.indices, id: \.self) { i in
                        VStack(spacing: 6) {
                            Rectangle().fill(i == index ? Color.amber : Color.gray).frame(width: 2, height: i == index ? 18 : 10)
                                .frame(height: 18, alignment: .bottom)
                            Text(labels[i]).font(.footnote.weight(i == index ? .bold : .regular).monospacedDigit())
                                .foregroundStyle(i == index ? Color.amber : .gray)
                        }
                        .frame(width: step, height: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture { withAnimation { position = i } }
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, max(0, (geo.size.width - step) / 2), for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $position, anchor: .center)
        }
        .onAppear { position = index }
        .onChange(of: position) { _, new in
            if let new, new != index { index = new }
        }
        .sensoryFeedback(.selection, trigger: index)
    }
}

// MARK: Aides à la visée

struct GridLines: View {
    var body: some View {
        GeometryReader { geo in
            Path { path in
                for i in 1...2 {
                    let x = geo.size.width * CGFloat(i) / 3, y = geo.size.height * CGFloat(i) / 3
                    path.move(to: CGPoint(x: x, y: 0)); path.addLine(to: CGPoint(x: x, y: geo.size.height))
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: geo.size.width, y: y))
                }
            }
            .stroke(.white.opacity(0.3), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }
}

final class Motion: ObservableObject {
    @Published var roll = 0.0
    private let manager = CMMotionManager()

    func start() {
        guard manager.isDeviceMotionAvailable else { return }
        manager.deviceMotionUpdateInterval = 1 / 20
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let g = motion?.gravity, abs(g.z) < 0.9 else { return }
            self?.roll = atan2(g.x, -g.y) * 180 / .pi
        }
    }
    func stop() { manager.stopDeviceMotionUpdates() }
}

struct LevelLine: View {
    @StateObject private var motion = Motion()

    var body: some View {
        // Écart au quart de tour le plus proche : marche en portrait comme en paysage.
        let quarter = (motion.roll / 90).rounded() * 90
        let tilt = motion.roll - quarter
        let straight = abs(tilt) < 0.7
        Rectangle().fill(straight ? Color.amber : .white.opacity(0.7)).frame(width: 90, height: 1.5)
            .rotationEffect(.degrees(-motion.roll))
            .allowsHitTesting(false)
            .onAppear { motion.start() }
            .onDisappear { motion.stop() }
    }
}

struct HistogramView: View {
    @EnvironmentObject var live: Live
    var body: some View {
        Canvas { context, size in
            let bins = live.histogram
            guard bins.count > 1 else { return }
            context.blendMode = .plusLighter
            for (channel, color) in [Color.red, .green, .blue].enumerated() {
                var path = Path()
                path.move(to: CGPoint(x: 0, y: size.height))
                for (i, bin) in bins.enumerated() {
                    let x = size.width * CGFloat(i) / CGFloat(bins.count - 1)
                    path.addLine(to: CGPoint(x: x, y: size.height * (1 - CGFloat(bin[channel]))))
                }
                path.addLine(to: CGPoint(x: size.width, y: size.height))
                context.fill(path, with: .color(color.opacity(0.7)))
            }
        }
        .frame(width: 100, height: 46).background(.black.opacity(0.5)).allowsHitTesting(false)
    }
}

struct AudioMeter: View {
    @EnvironmentObject var live: Live
    var body: some View {
        ZStack(alignment: .bottom) {
            Capsule().fill(.black.opacity(0.5))
            Capsule().fill(live.audioLevel > 0.93 ? Color.red : .green).frame(height: 70 * CGFloat(live.audioLevel))
        }
        .frame(width: 6, height: 70).allowsHitTesting(false)
    }
}
