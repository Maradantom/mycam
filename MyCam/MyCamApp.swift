import SwiftUI

/// Position choisie par Orientation sur les iPhone classiques, toutes sur un grand écran comme celui du Duo ouvert.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let traits = window?.traitCollection, traits.horizontalSizeClass == .regular, traits.verticalSizeClass == .regular { return .all }
        return Orientation.mask(Orientation.shared.current)
    }
}

@main
struct MyCamApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var luts: LUTStore
    @StateObject private var camera: Camera
    @State private var launching = true

    init() {
        let store = LUTStore()
        _luts = StateObject(wrappedValue: store)
        _camera = StateObject(wrappedValue: Camera(luts: store))
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .modifier(TestSize())
                .environmentObject(camera)
                .environmentObject(camera.live)
                .environmentObject(luts)
                .overlay { if launching { LaunchView { launching = false } } }
                .preferredColorScheme(.dark)
                .tint(Color.amber)
        }
    }
}

/// Dans le simulateur, MYCAM_SIZE=669x951 affiche l'interface à la taille d'un autre écran.
struct TestSize: ViewModifier {
    func body(content: Content) -> some View {
        #if targetEnvironment(simulator)
        let parts = (ProcessInfo.processInfo.environment["MYCAM_SIZE"] ?? "").split(separator: "x").compactMap { Double($0) }
        if parts.count == 2 {
            GeometryReader { geo in
                let scale = min(geo.size.width / parts[0], geo.size.height / parts[1])
                content.frame(width: parts[0], height: parts[1]).border(.gray)
                    .scaleEffect(scale).position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
        } else { content }
        #else
        content
        #endif
    }
}
