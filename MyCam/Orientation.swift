import CoreMotion
import UIKit

/// Tourne l'interface selon la position réelle de l'iPhone, même si le verrou d'iOS est actif,
/// et la fige quand Tom verrouille ou pendant un enregistrement.
@MainActor final class Orientation {
    static let shared = Orientation()
    /// Lu par AppDelegate : seule position autorisée sur un iPhone classique.
    private(set) var current: UIInterfaceOrientation = .portrait
    var onChange: ((UIInterfaceOrientation) -> Void)?
    var frozen = false
    private(set) var gravity: SIMD3<Double>?

    private let motion = CMMotionManager()
    private var candidate: UIInterfaceOrientation = .portrait
    private var steady = 0

    func start(from saved: UIInterfaceOrientation?) {
        if let saved { apply(saved) }
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        motion.deviceMotionUpdateInterval = 0.1
        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let g = data?.gravity else { return }
            MainActor.assumeIsolated {
                self?.gravity = SIMD3(g.x, g.y, g.z)
                self?.update(g.x, g.y, g.z)
            }
        }
    }

    func stop() { motion.stopDeviceMotionUpdates() }

    private func update(_ x: Double, _ y: Double, _ z: Double) {
        guard !frozen, abs(z) < 0.85, let seen = Self.position(x, y) else { steady = 0; return }
        if seen == candidate { steady += 1 } else { candidate = seen; steady = 0 }
        if steady >= 3, seen != current { apply(seen) }
    }

    /// Gravité vers interface, avec une marge pour ne pas hésiter en diagonale.
    static func position(_ x: Double, _ y: Double) -> UIInterfaceOrientation? {
        if abs(x) > abs(y) + 0.25 { return x < 0 ? .landscapeRight : .landscapeLeft }
        if -y > abs(x) + 0.25 { return .portrait }
        return nil
    }

    static func mask(_ orientation: UIInterfaceOrientation) -> UIInterfaceOrientationMask {
        switch orientation {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return .portrait
        }
    }

    private func apply(_ orientation: UIInterfaceOrientation) {
        current = orientation
        onChange?(orientation)
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                var top = window.rootViewController
                while let controller = top {
                    controller.setNeedsUpdateOfSupportedInterfaceOrientations()
                    top = controller.presentedViewController
                }
            }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: Self.mask(orientation))) { _ in }
        }
    }
}
