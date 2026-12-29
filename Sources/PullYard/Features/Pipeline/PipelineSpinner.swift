import AppKit
import SwiftUI

/// The turning ring of a working task in the Agents column. Core Animation turns it: in this list a
/// SwiftUI repeat gets mixed up with the row's own animations and the moving part disappears.
struct PipelineSpinner: NSViewRepresentable {
    let color: Color
    var size: CGFloat = 12
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> PipelineSpinnerView { PipelineSpinnerView() }

    func updateNSView(_ view: PipelineSpinnerView, context: Context) {
        view.show(color: NSColor(color), size: size, turning: !reduceMotion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PipelineSpinnerView, context: Context) -> CGSize? {
        CGSize(width: size, height: size)
    }
}

final class PipelineSpinnerView: NSView {
    let arc = CAShapeLayer()
    private let ring = CAShapeLayer()
    private var color = NSColor.labelColor
    private var turning = true

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for shape in [ring, arc] {
            shape.fillColor = nil
            shape.lineWidth = 2
            shape.lineCap = .round
            layer?.addSublayer(shape)
        }
        arc.strokeEnd = 0.3
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    /// Animations are dropped when the view leaves its window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        turn()
    }

    func show(color: NSColor, size: CGFloat, turning: Bool) {
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        self.color = color
        self.turning = turning
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if arc.bounds != rect {
            for shape in [ring, arc] {
                shape.bounds = rect
                shape.position = CGPoint(x: rect.midX, y: rect.midY)
                shape.path = CGPath(ellipseIn: rect.insetBy(dx: 1, dy: 1), transform: nil)
            }
        }
        paint()
        CATransaction.commit()
        turn()
    }

    private func paint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.strokeColor = color.withAlphaComponent(0.28).cgColor
            arc.strokeColor = color.cgColor
        }
    }

    private func turn() {
        guard window != nil, turning else { return arc.removeAnimation(forKey: "turn") }
        // Already turning: starting over would make it jump.
        guard arc.animation(forKey: "turn") == nil else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * Double.pi
        spin.duration = 1
        spin.repeatCount = .infinity
        spin.isRemovedOnCompletion = false
        arc.add(spin, forKey: "turn")
    }
}
