import SwiftUI

@main
struct MyCamApp: App {
    @StateObject private var luts: LUTStore
    @StateObject private var camera: Camera

    init() {
        let store = LUTStore()
        _luts = StateObject(wrappedValue: store)
        _camera = StateObject(wrappedValue: Camera(luts: store))
    }

    var body: some Scene {
        WindowGroup {
            CameraView()
                .environmentObject(camera)
                .environmentObject(camera.live)
                .environmentObject(luts)
                .preferredColorScheme(.dark)
                .tint(Color.amber)
        }
    }
}
