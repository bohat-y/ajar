import AppKit

// Two local panels, one owned moving scene. An ordinary drag in the
// source drives the second panel. No transition timer or screen access.
private final class CropView: NSView {
    let board: Board
    var crop = grid
    var changed: ((CGRect) -> Void)?
    private var anchor: CGPoint?
    private var selection: CGRect = .zero
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(_ board: Board) {
        self.board = board
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !bounds.isEmpty, !crop.isEmpty, let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.clip(to: bounds)
        context.scaleBy(x: bounds.width/crop.width,y: bounds.height/crop.height)
        context.translateBy(x: -crop.minX,y: -crop.minY)
        board.paint(showStatus: false)
        context.restoreGState()
        if changed != nil && !selection.isEmpty {
            let shade = NSBezierPath(rect: bounds)
            shade.appendRect(selection)
            shade.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.35).setFill()
            shade.fill()
            NSColor.cyan.setStroke()
            let line = NSBezierPath(rect: selection)
            line.lineWidth = 2
            line.stroke()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard changed != nil else { return }
        anchor = convert(event.locationInWindow,from: nil)
        selection = .zero
        changed?(.zero)
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let a = anchor else { return }
        let p = convert(event.locationInWindow,from: nil)
        let box = CGRect(x: a.x,y: a.y,width: p.x-a.x,height: p.y-a.y).standardized.intersection(bounds)
        selection = box
        // The source is flipped. Convert to AppKit y-up for the same
        // inward rounding that the host uses on real display selections.
        let up = CGRect(x: box.minX,y: bounds.height-box.maxY,width: box.width,height: box.height)
        changed?(LiveRectangle.crop(up,in: bounds,scale: 1) ?? .zero)
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        anchor = nil
    }
}

@main
final class PortalPreview: NSObject, NSApplicationDelegate {
    private let board = Board(frame: grid.insetBy(dx: -32,dy: -32))
    private lazy var source = CropView(board)
    private lazy var viewer = CropView(board)
    private var host: NSPanel!
    private var guest: NSPanel!
    private let title = NSTextField(labelWithString: "")
    private var area = CGRect.zero
    private let glow = ResizeGlow()

    static func main() {
        let app = NSApplication.shared
        let owner = PortalPreview()
        if CommandLine.arguments.contains("--check") { owner.check(); return }
        guard CGMainDisplayID() != 0, !NSScreen.screens.isEmpty else {
            print("Run make portal-preview in an Aqua desktop session.")
            exit(2)
        }
        app.setActivationPolicy(.accessory)
        app.delegate = owner
        withExtendedLifetime(owner) { app.run() }
    }

    private func configure(_ desktop: CGRect, offscreen: Bool) {
        let w = min(640,floor((desktop.width-60)/2))
        let h = min(400,floor(desktop.height-120))
        let x = floor(desktop.midX-w-12), y = floor(desktop.midY-h/2)
        area = CGRect(x: x+w+24,y: y,width: w,height: h+LiveRectangle.bar)
        let rect = CGRect(x: x,y: y,width: w,height: h+40)
        let style: NSWindow.StyleMask = [.borderless,.nonactivatingPanel]
        host = NSPanel(contentRect: rect,styleMask: style,backing: .buffered,defer: offscreen)
        guest = NSPanel(contentRect: area,styleMask: style,backing: .buffered,defer: offscreen)
        for panel in [host!,guest!] {
            panel.level = .floating
            panel.hidesOnDeactivate = false
        }
        board.peerName = "PREVIEW"
        source.frame = CGRect(x: 0,y: 0,width: w,height: h)
        source.crop = CGRect(origin: grid.origin,size: source.bounds.size)
        let hint = NSTextField(labelWithString: "Host • Draw a live rectangle on the grid")
        hint.frame = CGRect(x: 12,y: h+10,width: w-100,height: 20)
        let close = NSButton(title: "Close",target: self,action: #selector(stop))
        close.frame = CGRect(x: w-86,y: h+4,width: 78,height: 32)
        for view in [source,hint,close] { host.contentView!.addSubview(view) }
        guest.contentView!.addSubview(viewer)
        guest.contentView!.addSubview(title)
        title.lineBreakMode = .byTruncatingTail
        source.changed = { [weak self] rect in
            guard let self else { return }
            if rect.isEmpty { self.glow.stop(); self.guest.orderOut(nil); return }
            let frame = LiveRectangle.frame(rect.size,in: self.area)
            self.guest.setFrame(frame,display: false,animate: false)
            self.viewer.frame = CGRect(origin: .zero,size: rect.size)
            self.viewer.crop = rect.offsetBy(dx: grid.minX,dy: grid.minY)
            self.viewer.needsDisplay = true
            self.title.frame = CGRect(x: 8,y: rect.height+6,width: max(0,rect.width-16),height: 20)
            self.title.stringValue = "VM • \(Int(rect.width)) × \(Int(rect.height))"
            if !offscreen {
                if !self.guest.isVisible { self.guest.orderFrontRegardless() }
                self.glow.track(self.viewer.frame,in: self.guest)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.screens[0]
        configure(screen.visibleFrame,offscreen: false)
        host.orderFrontRegardless()
        let tick = Timer(timeInterval: 1.0/60,repeats: true) { [weak self] _ in
            self?.board.ticks += 1
            self?.source.needsDisplay = true
            self?.viewer.needsDisplay = true
        }
        RunLoop.main.add(tick,forMode: .common)
    }

    // Exercise the real event handlers and both NSPanel frames before
    // mouse-up, even on a builder without a WindowServer connection.
    private func check() {
        let root = CALayer()
        for i in 0...120 {
            let rect = CGRect(x: 0,y: 0,width: 40+i*3,height: 100+i*2)
            glow.place(rect,in: root)
            precondition(glow.last == rect && root.sublayers?.count == 1)
        }
        let light = root.sublayers!.first!
        precondition(light.sublayers?.count == 6 && light.opacity == 0)
        precondition(light.animation(forKey: "opacity")?.duration == ResizeGlow.fade)
        light.removeAllAnimations()
        glow.place(glow.last,in: root)
        precondition(light.animationKeys()?.isEmpty != false)
        let small = CGRect(x: 0,y: 0,width: 120,height: 80)
        glow.place(small,in: root)
        precondition(light.frame == small && light.animation(forKey: "opacity") != nil)
        glow.stop()
        precondition(light.superlayer == nil)
        print("PASS resize uses one layer tree, two particle emitters, idle fade, shrink and cleanup")
        configure(CGRect(x: 0,y: 0,width: 1440,height: 900),offscreen: true)
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type,location: CGPoint(x: x,y: 400-y),modifierFlags: [],timestamp: 1,
                windowNumber: 0,context: nil,eventNumber: 1,clickCount: 1,pressure: 1)!
        }
        source.mouseDown(with: mouse(.leftMouseDown,80,40))
        for (x,y) in [(160,104),(500,350),(270,240),(50,20)] {
            source.mouseDragged(with: mouse(.leftMouseDragged,CGFloat(x),CGFloat(y)))
            let size = CGSize(width: abs(x-80),height: abs(y-40))
            precondition(guest.frame == LiveRectangle.frame(size,in: area))
            precondition(viewer.crop.size == size && viewer.crop.minX == grid.minX+CGFloat(min(x,80)))
        }
        source.mouseUp(with: mouse(.leftMouseUp,480,320))
        precondition(viewer.crop == CGRect(x: 112,y: 72,width: 400,height: 280))
        print("PASS two offscreen AppKit panels grow, shrink and reverse during real drag events before release")
    }
    @objc private func stop() { NSApp.terminate(nil) }
}
