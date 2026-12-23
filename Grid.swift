import AppKit

final class Board: NSView {
    override var isFlipped: Bool { true }
    var ticks = 0, draws = 0
    var pointer = Pointer()
    var paused = false
    var peerName: String?
    var hover: CGPoint?
    var onLocalDown: (() -> Void)?
    private(set) var localHeld = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func moveMarker(_ phase: Input.Phase, _ event: NSEvent) {
        // Board is already flipped, so this is in the same space as the IPC crop.
        if phase == .down { onLocalDown?() }
        localHeld = phase == .down || phase == .drag
        pointer.applyLocal(phase, at: convert(event.locationInWindow, from: nil), bounds: bounds)
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) { moveMarker(.down, event) }
    override func mouseDragged(with event: NSEvent) { moveMarker(.drag, event) }
    override func mouseUp(with event: NSEvent) { moveMarker(.up, event) }

    override func draw(_ dirtyRect: NSRect) {
        draws += 1
        paint()
    }

    // The duplex fixture draws the same owned scene into a fresh buffer.
    // No window capture or copying pixels out of the display.
    func paint(showStatus: Bool = true) {
        NSColor(white: 0.14, alpha: 1).setFill()
        bounds.fill()
        let pixel = 1/(window?.backingScaleFactor ?? 1)
        NSColor.magenta.setFill()
        grid.insetBy(dx: -pixel, dy: -pixel).fill()
        func label(_ text: String, _ x: CGFloat, _ y: CGFloat) {
            (text as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: NSColor.white])
        }
        let corners: [Int:NSColor] = [0:.systemRed, 7:.systemGreen, 32:.systemBlue, 39:.systemOrange]
        for i in 0..<40 {
            let x = grid.minX + CGFloat(i%8)*80, y = grid.minY + CGFloat(i/8)*80
            let light = i.isMultiple(of: 2) != (i/8).isMultiple(of: 2)
            let cell = peerName.map { name in
                let delta: CGFloat = light ? 0.1 : 0
                return NSColor(srgbRed: (name == "A" ? 0.14 : 0.27) + delta,
                               green: (name == "A" ? 0.26 : 0.15) + delta,
                               blue: 0.35 + delta, alpha: 1)
            } ?? NSColor(white: light ? 0.3 : 0.2,alpha: 1)
            (corners[i] ?? cell).setFill()
            CGRect(x: x, y: y, width: 80, height: 80).fill()
            label(String(i+1), x+5, y+5)
            NSColor.white.setFill()
            CGRect(x: x+39, y: y+39, width: 2, height: 2).fill()
        }
        for r in [CGRect(x: grid.minX, y: grid.minY, width: grid.width, height: pixel),
                  CGRect(x: grid.minX, y: grid.maxY-pixel, width: grid.width, height: pixel),
                  CGRect(x: grid.minX, y: grid.minY, width: pixel, height: grid.height),
                  CGRect(x: grid.maxX-pixel, y: grid.minY, width: pixel, height: grid.height)] {
            r.fill()
        }
        if showStatus, let peerName {
            label("BOARD \(peerName)    frame \(ticks)    input \(pointer.seq)", 182, 43)
        } else if showStatus {
            label("tick \(ticks)  draw \(draws)  ipc \(pointer.seq)", 190, 43)
        }
        label("Drag here or in the portal    •    Space toggles animation", 32, 7)
        func dot(_ p: CGPoint, _ radius: CGFloat, _ color: NSColor) {
            color.setFill()
            NSBezierPath(ovalIn: CGRect(x: p.x-radius, y: p.y-radius,
                                        width: 2*radius, height: 2*radius)).fill()
        }
        dot(CGPoint(x: 350 + 235*sin(Double(ticks)*0.041), y: 380), 9, .yellow)
        dot(pointer.marker, 9, .systemPink)
        if let p = pointer.position ?? hover {
            NSColor.cyan.setStroke()
            let ring = NSBezierPath(ovalIn: CGRect(x: p.x-14,y: p.y-14,width: 28,height: 28))
            ring.lineWidth = 4
            ring.stroke()
            dot(p, 2, .cyan)
            if showStatus { label(String(format: "portal x %.2f   y %.2f", p.x, p.y), 220, 403) }
        }
    }
}

#if !DUPLEX
@main
final class GridApp: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let board = Board()
    var window: NSWindow!
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        guard CGMainDisplayID() != 0, !NSScreen.screens.isEmpty else {
            print("No accessible display. Run in an Aqua desktop session.")
            exit(2)
        }
        let app = NSApplication.shared
        let owner = GridApp()
        app.setActivationPolicy(.regular)
        app.delegate = owner
        withExtendedLifetime(owner) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let index = Int(CommandLine.arguments.last ?? ""), NSScreen.screens.indices.contains(index)
        else { exit(2) }
        let screen = NSScreen.screens[index].visibleFrame
        window = NSWindow(contentRect: CGRect(x: screen.minX+24, y: screen.midY-232, width: 704, height: 464),
                          styleMask: [.titled,.closable,.miniaturizable,.resizable], backing: .buffered, defer: false)
        window.title = "Portal test source • close to stop both"
        window.contentView = board
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [self] e in
            if e.keyCode == 49 && !e.isARepeat { board.paused.toggle(); return nil }
            return e
        }
        receive(Input.self, from: .standardInput) { [self] event in
            guard let event else { NSApp.terminate(nil); return }
            board.pointer.apply(event, bounds: board.bounds)
            board.needsDisplay = true
        }
        let clock = Timer(timeInterval: 1/60, repeats: true) { [self] _ in
            if !board.paused { board.ticks += 1; board.needsDisplay = true }
        }
        RunLoop.main.add(clock, forMode: .common)
        let verify = CommandLine.arguments.contains("verify")
        let heartbeat = Timer(timeInterval: 0.25, repeats: true) { [self] _ in
            send(Health(id: UInt32(window.windowNumber), frame: window.frame,
                        content: window.convertToScreen(board.convert(board.bounds, to: nil)),
                        scale: window.backingScaleFactor, mini: window.isMiniaturized,
                        visible: window.occlusionState.contains(.visible), active: NSApp.isActive,
                        onSpace: window.isOnActiveSpace,
                        ticks: board.ticks, draws: board.draws, applied: board.pointer.seq,
                        localEvents: board.pointer.localEvents,
                        testMarker: verify ? board.pointer.marker : nil), to: .standardOutput)
        }
        RunLoop.main.add(heartbeat, forMode: .common)
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}
#endif
