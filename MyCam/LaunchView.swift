import SwiftUI

/// Animation de lancement : le diaphragme de l'icône se ferme, puis s'ouvre en grand sur le viseur.
struct LaunchView: View {
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start = Date()
    private let close = 0.55, hold = 0.12, open = 0.75

    var body: some View {
        TimelineView(.animation) { timeline in
            Canvas { context, size in draw(context, size, timeline.date.timeIntervalSince(start)) }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { start = Date() }
        .task {
            if reduceMotion { done(); return }
            try? await Task.sleep(nanoseconds: UInt64((close + hold) * 1_000_000_000))
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            try? await Task.sleep(nanoseconds: UInt64(open * 1_000_000_000))
            done()
        }
    }

    private func ease(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        return t * t * (3 - 2 * t)
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, _ time: Double) {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let reach = hypot(size.width, size.height)
        let closing = ease(time / close)
        let raw = min(max((time - close - hold) / open, 0), 1)
        let opening = raw * raw * raw
        let hole = 38 - 34 * closing + reach * 0.75 * opening
        let disc = 92 + reach * 1.6 * opening
        let angle = Double.pi / 3 * closing + Double.pi / 2 * ease(raw)

        let points: [CGPoint] = (0..<6).map { i in
            let a = angle + Double(i) * .pi / 3
            return CGPoint(x: center.x + hole * cos(a), y: center.y + hole * sin(a))
        }
        var hexagon = Path()
        hexagon.addLines(points)
        hexagon.closeSubpath()

        // Tout est noir autour de l'ouverture, qui laisse voir le viseur dès qu'elle s'agrandit.
        var background = Path(CGRect(origin: .zero, size: size))
        if raw > 0 { background.addPath(hexagon) }
        context.fill(background, with: .color(.black), style: FillStyle(eoFill: true))

        var blades = Path(ellipseIn: CGRect(x: center.x - disc, y: center.y - disc, width: disc * 2, height: disc * 2))
        blades.addPath(hexagon)
        let fade = ease(raw * 3)   // les lames passent de l'ambre au graphite en s'ouvrant
        let color = Color(red: 1 - 0.9 * fade, green: 0.69 - 0.59 * fade, blue: 0.13 - 0.02 * fade)
        var layer = context
        layer.opacity = ease(time / 0.2)
        layer.fill(blades, with: .color(color), style: FillStyle(eoFill: true))

        var edges = Path()
        for i in 0..<6 {
            let a = points[i], b = points[(i + 1) % 6]
            let length = max(hypot(b.x - a.x, b.y - a.y), 0.001)
            edges.move(to: a)
            edges.addLine(to: CGPoint(x: a.x + (b.x - a.x) / length * disc * 1.2, y: a.y + (b.y - a.y) / length * disc * 1.2))
        }
        let line = Color(red: fade, green: 0.69 * fade, blue: 0.13 * fade)
        var clipped = layer
        clipped.clip(to: blades, style: FillStyle(eoFill: true))
        clipped.stroke(edges, with: .color(line), lineWidth: 5 - 3 * fade)
    }
}
