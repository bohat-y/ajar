import AppKit

// Window server order is front to back. Use AppKit global points everywhere
// after this boundary. Do not retain or log other applications' window titles.
struct AppWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let layer: Int
    let frame: CGRect

    // Called for a selected candidate or a portal pointer hit. Window titles may contain
    // document names or URLs. A window number identifies it within the run.
    func diagnostic(name: String?, bundle: String?) -> String {
        let label = String(reflecting: name ?? "unknown")
        let identifier = String(reflecting: bundle ?? "unknown")
        return "app=\(label) bundle=\(identifier) pid=\(pid) window=\(id) frame=\(frame)"
    }

    static func visible() -> [AppWindow] {
        guard let top = NSScreen.screens.first?.frame.maxY,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String:Any]]
        else { return [] }
        return rows.compactMap { row in
            guard let id = row[kCGWindowNumber as String] as? UInt32,
                  let pid = row[kCGWindowOwnerPID as String] as? Int32, pid != getpid(),
                  let layer = row[kCGWindowLayer as String] as? Int,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), !rect.isEmpty,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
            return AppWindow(id: id, pid: pid, layer: layer, frame: flip(rect, top: top))
        }
    }

    static func flip(_ rect: CGRect, top: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: top-rect.maxY, width: rect.width, height: rect.height)
    }

    enum Rejection: String, Error {
        case small = "Draw a rectangle at least 8 points wide and tall"
        case missing = "No ordinary app window here"
        case overlap = "Keep the whole rectangle inside one visible window"
    }

    // Recording and other system overlays can be above every ordinary window.
    // Resolve the first normal window, then check containment. Don't skip a
    // partially overlapping normal window to select a different app behind it.
    static func pick(_ rect: CGRect, from stack: [AppWindow]) -> Result<AppWindow,Rejection> {
        guard rect.width >= 8, rect.height >= 8 else { return .failure(.small) }
        guard let w = stack.first(where: { $0.layer == 0 && $0.frame.intersects(rect) })
        else { return .failure(.missing) }
        guard w.frame.contains(rect) else { return .failure(.overlap) }
        return .success(w)
    }

    // A display-wide overlay's bounding rectangle doesn't establish which
    // pixels are covered. Keep ordinary windows and smaller floating blockers.
    static func cursorStack(_ windows: [AppWindow], desktops: [CGRect]) -> [AppWindow] {
        windows.filter { window in
            window.layer == 0 || !desktops.contains(where: { window.frame.contains($0) })
        }
    }

    func tracked(in stack: [AppWindow]) -> AppWindow? {
        stack.first { $0.id == id && $0.pid == pid && $0.layer == layer && $0.frame.size == frame.size }
    }

    func destination(_ p: CGPoint, fit: Fit, crop: CGRect, stack: [AppWindow]) -> CGPoint? {
        guard let uv = fit.inverse(p), let current = tracked(in: stack) else { return nil }
        let offset = point(uv, in: crop)
        let tip = CGPoint(x: current.frame.minX + offset.x, y: current.frame.maxY - offset.y)
        guard stack.first(where: { $0.frame.contains(tip) }) == current else { return nil }
        return tip
    }
}

// This cursor belongs to the probe. It does not become key, handle clicks,
// or change the system pointer. The path's first vertex is the hotspot.
private final class Arrow: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath()
        path.move(to: CGPoint(x: 3, y: 3))
        for p in [CGPoint(x: 4,y: 25), CGPoint(x: 10,y: 19), CGPoint(x: 15,y: 30),
                  CGPoint(x: 20,y: 28), CGPoint(x: 15,y: 17), CGPoint(x: 24,y: 17)] {
            path.line(to: p)
        }
        path.close()
        path.lineJoinStyle = .round
        path.lineWidth = 4
        NSColor.black.setStroke()
        path.stroke()
        NSColor.cyan.setFill()
        path.fill()
        path.lineWidth = 1
        NSColor.white.setStroke()
        path.stroke()
    }
}

final class CursorOverlay {
    private let panel: NSPanel
    private var lastTip: CGPoint?
    init() {
        let rect = CGRect(x: 0,y: 0,width: 28,height: 34)
        panel = NSPanel(contentRect: rect, styleMask: [.borderless,.nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.contentView = Arrow(frame: rect)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.transient,.ignoresCycle]
    }

    // The local hit stack must match the portal-excluded stream. Only skip
    // these exact two owned windows. The first other window always wins.
    static func sourceHit(arrow: Int?, viewer: Int?, below: (Int) -> Int) -> Int {
        var top = 0
        for _ in 0..<3 {
            let hit = below(top)
            guard hit > 0, hit != top else { return 0 }
            if hit != arrow && hit != viewer { return hit }
            top = hit
        }
        return 0
    }

    func hitWindow(at tip: CGPoint, excluding viewer: Int? = nil) -> Int {
        Self.sourceHit(arrow: panel.isVisible ? panel.windowNumber : nil,viewer: viewer) {
            NSWindow.windowNumber(at: tip,belowWindowWithWindowNumber: $0)
        }
    }

    func show(_ tip: CGPoint?) {
        guard tip != lastTip else { return }
        if (lastTip == nil) != (tip == nil) { print("app cursor",tip == nil ? "hidden" : "shown") }
        lastTip = tip
        guard let tip else {
            if panel.isVisible { panel.orderOut(nil) }
            return
        }
        panel.setFrameTopLeftPoint(CGPoint(x: tip.x-3,y: tip.y+3))
        if !panel.isVisible { panel.orderFrontRegardless() }
    }
}
