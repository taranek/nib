import Cocoa

// MARK: - Overlay window

/// A borderless, transparent, click-through window pinned above everything.
/// It never participates in hit-testing, so the app underneath behaves normally.
final class OverlayWindow: NSWindow {
    init(screenFrame: NSRect) {
        super.init(contentRect: screenFrame,
                   styleMask: .borderless,
                   backing: .buffered,
                   defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar                       // above normal windows
        ignoresMouseEvents = true                // clicks pass straight through
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
    }
}

/// One word highlight: a rect (view coords) and its accent color.
struct Highlight {
    let rect: CGRect
    let color: NSColor
}

/// Draws a soft colored highlight under each flagged word, plus a thin accent
/// line at the baseline — the Grammarly inline look. Coordinates handed in are
/// already converted to this view's (bottom-left origin) space.
final class OverlayView: NSView {
    private var highlights: [Highlight] = []
    private var hint: Hint?
    private var leavingHint: Hint?          // the last hint, while it fades out
    private var hintLeftAt: CFTimeInterval = 0
    private var accepted: [CGRect] = []     // corrected words, green for a moment
    private var acceptedAt: CFTimeInterval = 0
    private var fadeTimer: Timer?

    // Seconds. Only colour and opacity change over time, never position: the
    // app moves its own text, and anything gliding beside it looks out of step.
    private static let greenIn = 0.08, greenHold = 0.4, greenOut = 0.25, hintOut = 0.15

    /// A small label whose bottom-right corner sits at `corner`: the look of the
    /// card's active tab, slightly see-through so it reads on light and dark fields.
    struct Hint {
        let text: String
        let corner: CGPoint

        static let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor(srgbRed: 0.957, green: 0.961, blue: 0.969, alpha: 0.92),
        ]
        static let fill = NSColor(srgbRed: 0.141, green: 0.145, blue: 0.188, alpha: 0.78)
        static let hairline = NSColor(white: 1, alpha: 0.09)
        static let padding = CGSize(width: 8, height: 4)
        static func size(_ text: String) -> CGSize {
            let t = (text as NSString).size(withAttributes: attributes)
            return CGSize(width: ceil(t.width) + 2 * padding.width, height: ceil(t.height) + 2 * padding.height)
        }
    }

    /// Grammar highlights under the flagged words.
    func update(highlights: [Highlight], hint: Hint? = nil) {
        if hint == nil, let old = self.hint {
            leavingHint = old
            hintLeftAt = CACurrentMediaTime()
            startFading()
        } else if hint != nil {
            leavingHint = nil
        }
        self.highlights = highlights
        self.hint = hint
        needsDisplay = true
    }

    /// Where the hint is drawn now, in this view's coordinates.
    var hintBox: NSRect? { hint.map(Self.box) }

    /// Mark words that were just corrected: green, then gone. Empty clears them.
    func show(accepted rects: [CGRect]) {
        if rects.isEmpty, accepted.isEmpty { return }
        accepted.forEach { setNeedsDisplay($0.insetBy(dx: -3, dy: -3)) }
        accepted = rects
        acceptedAt = CACurrentMediaTime()
        if !rects.isEmpty { startFading() }
    }

    private func startFading() {
        guard fadeTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.fadeStep() }
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    private func fadeStep() {
        let now = CACurrentMediaTime()
        // Redraw first, so the last frame clears what the one before it drew.
        accepted.forEach { setNeedsDisplay($0.insetBy(dx: -3, dy: -3)) }
        if let leavingHint { setNeedsDisplay(Self.box(of: leavingHint).insetBy(dx: -2, dy: -2)) }
        if now - acceptedAt >= Self.greenHold + Self.greenOut { accepted = [] }
        if now - hintLeftAt >= Self.hintOut { leavingHint = nil }
        if accepted.isEmpty, leavingHint == nil {
            fadeTimer?.invalidate()
            fadeTimer = nil
        }
    }

    private static func box(of hint: Hint) -> NSRect {
        let size = Hint.size(hint.text)
        return NSRect(x: (hint.corner.x - size.width).rounded(), y: hint.corner.y.rounded(),
                      width: size.width, height: size.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.set()
        dirtyRect.fill()

        for h in highlights { draw(h, opacity: 1) }

        let now = CACurrentMediaTime()
        if !accepted.isEmpty {
            let t = now - acceptedAt
            let opacity = min(t / Self.greenIn, 1)
                * (1 - min(max((t - Self.greenHold) / Self.greenOut, 0), 1))
            for rect in accepted { draw(Highlight(rect: rect, color: .systemGreen), opacity: opacity) }
        }

        if let hint {
            draw(hint, opacity: 1)
        } else if let leavingHint {
            draw(leavingHint, opacity: max(1 - (now - hintLeftAt) / Self.hintOut, 0))
        }
    }

    private func draw(_ h: Highlight, opacity: CGFloat) {
        let box = h.rect.insetBy(dx: -1, dy: -1)
        h.color.withAlphaComponent(0.16 * opacity).setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()

        // Accent underline hugging the baseline.
        h.color.withAlphaComponent(0.9 * opacity).setStroke()
        let line = NSBezierPath()
        line.lineWidth = 2
        line.move(to: NSPoint(x: box.minX + 1, y: box.minY + 0.5))
        line.line(to: NSPoint(x: box.maxX - 1, y: box.minY + 0.5))
        line.stroke()
    }

    private func draw(_ hint: Hint, opacity: CGFloat) {
        let box = Self.box(of: hint)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current?.cgContext.setAlpha(opacity)
        Hint.fill.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        Hint.hairline.setStroke()
        NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5).stroke()
        (hint.text as NSString).draw(at: NSPoint(x: box.minX + Hint.padding.width,
                                                 y: box.minY + Hint.padding.height),
                                     withAttributes: Hint.attributes)
    }
}

// MARK: - "Don't show again"

/// The one clickable part of the hint. The overlay lets every click through, so
/// this is its own small panel, shown beside the hint while the pointer is there.
final class HintDismissPanel: NSPanel {
    private static let label = "Don't show again"
    private let button: Button

    init(onClick: @escaping () -> Void) {
        let size = OverlayView.Hint.size(Self.label)
        button = Button(frame: NSRect(origin: .zero, size: size))
        super.init(contentRect: button.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .statusBar
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        button.onClick = onClick
        contentView = button
    }

    /// Show, hide or move the button for a hint at `hint` (screen coordinates).
    func update(hint: NSRect?, pointer: NSPoint) {
        guard let hint else { return orderOut(nil) }
        // Left of the hint, or right of it at the screen's left edge.
        var spot = NSRect(x: hint.minX - frame.width - 4, y: hint.minY, width: frame.width, height: frame.height)
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(hint) }), spot.minX < screen.frame.minX {
            spot.origin.x = hint.maxX + 4
        }
        // The button only counts once it's up, so it never opens from its own spot.
        let zone = isVisible ? hint.union(spot) : hint
        guard zone.insetBy(dx: -4, dy: -4).contains(pointer) else { return orderOut(nil) }
        if frame != spot { setFrame(spot, display: true) }
        if !isVisible { orderFrontRegardless() }
    }

    private final class Button: NSView {
        var onClick: (() -> Void)?
        private var hovered = false { didSet { needsDisplay = true } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            addTrackingArea(NSTrackingArea(rect: .zero,
                                           options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                           owner: self))
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(HintDismissPanel.label)
        }
        required init?(coder: NSCoder) { fatalError("not used") }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseEntered(with event: NSEvent) { hovered = true }
        override func mouseExited(with event: NSEvent) { hovered = false }
        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
        }
        override func accessibilityPerformPress() -> Bool { onClick?(); return true }

        override func draw(_ dirtyRect: NSRect) {
            typealias Hint = OverlayView.Hint
            Hint.fill.withAlphaComponent(hovered ? 0.95 : 0.78).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
            NSColor(white: 1, alpha: hovered ? 0.22 : 0.09).setStroke()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5.5, yRadius: 5.5).stroke()
            (HintDismissPanel.label as NSString).draw(
                at: NSPoint(x: Hint.padding.width, y: Hint.padding.height), withAttributes: Hint.attributes)
        }
    }
}
