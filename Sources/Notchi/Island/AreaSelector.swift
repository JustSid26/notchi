import AppKit

/// Drag out part of the screen for Claude. Notchi draws this itself (not macOS's ⌘⇧4
/// crosshair, which screen shares show), so like the island it's hidden from Meet, Zoom and
/// recordings while "Hide from screen sharing" is on. The system cursor isn't changed, so in a
/// share it just moves like normal; the guide lines and the box are only on your screen.
final class AreaSelector {
    static let shared = AreaSelector()

    private var panel: SelectPanel?
    private var done: ((CGRect?, NSScreen) -> Void)?

    var isActive: Bool { panel != nil }

    /// Calls `done` with the box in screen coordinates (bottom-left origin), or nil for Esc,
    /// a right-click or a plain click.
    func begin(_ done: @escaping (CGRect?, NSScreen) -> Void) {
        guard panel == nil else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main
        else { return }
        self.done = done
        let p = SelectPanel(screen: screen) { [weak self] rect in self?.finish(rect, screen) }
        panel = p
        p.orderFrontRegardless()
        p.makeKey()
    }

    private func finish(_ rect: CGRect?, _ screen: NSScreen) {
        panel?.orderOut(nil)
        panel = nil
        let d = done
        done = nil
        d?(rect, screen)
    }
}

private final class SelectPanel: NSPanel {
    init(screen: NSScreen, onFinish: @escaping (CGRect?) -> Void) {
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovable = false
        hidesOnDeactivate = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        CapturePrivacy.apply(to: self)
        let view = SelectView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.screenOrigin = screen.frame.origin
        view.onFinish = onFinish
        contentView = view
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class SelectView: NSView {
    var screenOrigin = CGPoint.zero
    var onFinish: ((CGRect?) -> Void)?
    private var start: CGPoint?
    private var current: CGPoint?
    private var finished = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        current = window.map { $0.convertPoint(fromScreen: NSEvent.mouseLocation) }
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    private var selection: CGRect? {
        guard let s = start, let c = current else { return nil }
        return CGRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(s.x - c.x), height: abs(s.y - c.y))
    }

    override func mouseMoved(with event: NSEvent) { current = convert(event.locationInWindow, from: nil); needsDisplay = true }
    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        current = start
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) { current = convert(event.locationInWindow, from: nil); needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        current = convert(event.locationInWindow, from: nil)
        guard let r = selection, r.width >= 8, r.height >= 8 else { return finish(nil) }
        finish(r.offsetBy(dx: screenOrigin.x, dy: screenOrigin.y))
    }
    override func rightMouseDown(with event: NSEvent) { finish(nil) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish(nil) } else { super.keyDown(with: event) }   // Esc
    }

    private func finish(_ rect: CGRect?) {
        guard !finished else { return }
        finished = true
        onFinish?(rect)
    }

    override func draw(_ dirtyRect: NSRect) {
        let dim = NSColor.black.withAlphaComponent(0.18)
        if let r = selection, r.width > 0, r.height > 0 {
            // Dim everything but the box.
            let path = NSBezierPath(rect: bounds)
            path.appendRect(r)
            path.windingRule = .evenOdd
            dim.setFill()
            path.fill()
            let border = NSBezierPath(rect: r.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1.5
            NSColor.white.withAlphaComponent(0.9).setStroke()
            border.stroke()
            label("\(Int(r.width)) × \(Int(r.height))", at: CGPoint(x: r.maxX - 4, y: r.minY - 20), alignRight: true)
        } else {
            dim.setFill()
            bounds.fill()
            if let c = current {
                // Guide lines in place of a crosshair cursor (which would show in a share).
                NSColor.white.withAlphaComponent(0.55).setStroke()
                let lines = NSBezierPath()
                lines.move(to: CGPoint(x: bounds.minX, y: c.y)); lines.line(to: CGPoint(x: bounds.maxX, y: c.y))
                lines.move(to: CGPoint(x: c.x, y: bounds.minY)); lines.line(to: CGPoint(x: c.x, y: bounds.maxY))
                lines.lineWidth = 0.75
                lines.setLineDash([4, 4], count: 2, phase: 0)
                lines.stroke()
            }
            label("Drag over what Claude should see  ·  Esc to cancel",
                  at: CGPoint(x: bounds.midX, y: bounds.maxY - 90), centered: true)
        }
    }

    private func label(_ text: String, at p: CGPoint, alignRight: Bool = false, centered: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let s = NSAttributedString(string: text, attributes: attrs)
        let size = s.size()
        var origin = p
        if alignRight { origin.x -= size.width }
        if centered { origin.x -= size.width / 2 }
        let bg = NSRect(x: origin.x - 8, y: origin.y - 4, width: size.width + 16, height: size.height + 8)
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: bg, xRadius: 7, yRadius: 7).fill()
        s.draw(at: origin)
    }
}
