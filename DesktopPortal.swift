import AppKit
import MetalKit
import ScreenCaptureKit

private final class DesktopBar: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

@main
final class DesktopPortal: NSObject, NSApplicationDelegate {
    private let child = Process()
    private let events = Pipe()
    private let meter = Capture()
    private var screen: NSScreen!
    private var displayID: CGDirectDisplayID = 0
    private var panel: NSPanel!
    private var cursor: CursorOverlay!
    private var renderer: Renderer!
    private var stream: SCStream?
    private var began = 0.0
    private var timer: Timer?
    private var stopping = false
    private let label = NSTextField(labelWithString: "")
    private var angle: CGFloat = 0
    private var latest: Frame?
    private var presented: Fit?
    private var lastStamp = 0.0
    private var gesture = DesktopGesture()
    private var statusText = ""

    static func main() {
        setbuf(stdout,nil)
        signal(SIGPIPE,SIG_IGN)
        guard CGMainDisplayID() != 0 else { print("No accessible display. Run in an Aqua desktop session."); exit(2) }
        let app = NSApplication.shared
        let controller = DesktopPortal()
        app.delegate = controller
        app.setActivationPolicy(.regular)
        withExtendedLifetime(controller) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let index = Int(CommandLine.arguments.last ?? ""), NSScreen.screens.indices.contains(index),
              let device = MTLCreateSystemDefaultDevice(),
              let renderer = Renderer(device,meter: meter,verify: false) else {
            print("desktop unavailable • check SCREEN and Metal"); NSApp.terminate(nil); return
        }
        self.renderer = renderer
        screen = NSScreen.screens[index]
        guard let id = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value else {
            print("desktop missing display ID"); NSApp.terminate(nil); return
        }
        displayID = id
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Show all of display \(index) in a local portal?"
        alert.informativeText = "\(screen.localizedName) • \(Int(screen.frame.width)) × \(Int(screen.frame.height)) points\n\nAll visible apps on this display may appear. Only Receiver’s slider and text accept drags. No audio, recording or network. Click Stop to end."
        alert.addButton(withTitle: "Show Display")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.layout()
        alert.window.setFrameOrigin(CGPoint(x: screen.frame.midX-alert.window.frame.width/2,
                                           y: screen.frame.midY-alert.window.frame.height/2))
        guard alert.runModal() == .alertFirstButtonReturn else {
            print("desktop cancelled"); NSApp.terminate(nil); return
        }
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            print("desktop screen capture unavailable • rerun make desktop after allowing DesktopPortal")
            let help = NSAlert()
            help.messageText = "Allow screen capture for DesktopPortal"
            help.informativeText = "Enable DesktopPortal in System Settings → Privacy & Security → Screen & System Audio Recording, then rerun make desktop. Leave Portal’s permissions unchanged."
            help.addButton(withTitle: "Quit")
            help.runModal()
            NSApp.terminate(nil)
            return
        }
        guard NSScreen.screens.indices.contains(index), NSScreen.screens[index] == screen else {
            print("desktop display changed during selection"); NSApp.terminate(nil); return
        }
        print("desktop display",index,"id",id,"frame",screen.frame,"backing",screen.backingScaleFactor)
        showPanel()
        NotificationCenter.default.addObserver(self,selector: #selector(displayChanged),
            name: NSApplication.didChangeScreenParametersNotification,object: nil)
        child.executableURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("Receiver.app/Contents/MacOS/Receiver")
        child.arguments = [String(index),"-","desktop"]
        child.standardInput = events
        child.standardOutput = FileHandle.standardOutput
        child.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.stop("Receiver exited") }
        }
        do { try child.run() } catch { stop("Receiver failed \(error)"); return }
        Task { @MainActor in
            do { try await self.start() } catch { self.stop(error.localizedDescription) }
        }
    }

    private func showPanel() {
        let area = screen.visibleFrame
        let width = min(area.width-24, min(940,max(480,area.width-610)))
        let height = min(area.height-80,round(width*screen.frame.height/screen.frame.width))
        let rect = CGRect(x: area.maxX-width-16,y: area.midY-height/2-18,width: width,height: height+36)
        panel = NSPanel(contentRect: rect,styleMask: [.borderless,.nonactivatingPanel],
                        backing: .buffered,defer: false)
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.acceptsMouseMovedEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        panel.backgroundColor = .black
        let root = panel.contentView!
        renderer.view.frame = CGRect(x: 0,y: 0,width: width,height: height)
        root.addSubview(renderer.view)
        let bar = DesktopBar(frame: CGRect(x: 0,y: height,width: width,height: 36))
        root.addSubview(bar)
        label.frame = CGRect(x: 12,y: 8,width: width-175,height: 20)
        label.textColor = .white
        label.font = .systemFont(ofSize: 13,weight: .medium)
        label.stringValue = "●  Starting local display…"
        bar.addSubview(label)
        func button(_ title: String, _ x: CGFloat, _ action: Selector) {
            let b = NSButton(title: title,target: self,action: action)
            b.frame = CGRect(x: x,y: 2,width: 74,height: 32)
            bar.addSubview(b)
        }
        button("+10°",width-155,#selector(rotateStep))
        button("Stop",width-80,#selector(stopButton))
        cursor = CursorOverlay()
        renderer.view.turn = { [weak self] in self?.turn($0) }
        renderer.view.appPointer = { [weak self] in self?.pointer($0,$1) }
        renderer.onPresent = { [weak self] stamp,fit,_ in
            guard let self, !self.stopping, self.latest != nil, stamp >= self.lastStamp,
                  fit.angle == self.angle else { return }
            self.lastStamp = stamp
            self.presented = fit
        }
        panel.orderFrontRegardless()
    }

    @MainActor private func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly: false)
        guard !stopping else { return }
        guard let monitor = content.displays.first(where: { $0.displayID == displayID }),
              let me = content.applications.first(where: { $0.processID == getpid() })
        else { stop("display or portal exclusion missing"); return }
        // Leave sourceRect unset. Exclude both the portal and its arrow.
        let filter = SCContentFilter(display: monitor,excludingApplications: [me],exceptingWindows: [])
        filter.includeMenuBar = true
        let scale = CGFloat(filter.pointPixelScale)
        let cfg = SCStreamConfiguration()
        cfg.width = Int((screen.frame.width*scale).rounded())
        cfg.height = Int((screen.frame.height*scale).rounded())
        cfg.queueDepth = 5
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1,timescale: 60)
        cfg.showsCursor = false
        cfg.capturesAudio = false
        print("desktop filter",filter.contentRect,scale,"request",cfg.width,cfg.height,"drawable",renderer.view.drawableSize)
        meter.consume = { [weak self] in self?.consume($0,$1) }
        meter.failure = { [weak self] in self?.stop($0) }
        let s = SCStream(filter: filter,configuration: cfg,delegate: meter)
        try s.addStreamOutput(meter,type: .screen,sampleHandlerQueue: DispatchQueue(label: "desktop.video"))
        stream = s
        began = CACurrentMediaTime()
        try await s.startCapture()
        guard !stopping else { return }
        let poll = Timer(timeInterval: 0.1,repeats: true) { [weak self] _ in self?.refresh() }
        timer = poll
        RunLoop.main.add(poll,forMode: .common)
    }

    private func consume(_ status: SCFrameStatus, _ frame: Frame?) {
        guard !stopping else { return }
        if status == .stopped { stop("stream stopped"); return }
        guard let frame else {
            latest = nil
            presented = nil
            release()
            return
        }
        if latest?.size != frame.size {
            print("buffer",frame.size,"contentRect",frame.rect,"scaleFactor",frame.backing,"contentScale",frame.scale)
        }
        guard abs(frame.size.width-screen.frame.width*frame.backing) <= 1,
              abs(frame.size.height-screen.frame.height*frame.backing) <= 1 else {
            stop("unexpected display geometry"); return
        }
        latest = frame
        draw(frame,redraw: false)
    }

    private func draw(_ frame: Frame, redraw: Bool) {
        let fit = Fit(view: renderer.view.bounds.size,source: screen.frame.size,angle: angle)
        renderer.show(frame,CGRect(origin: .zero,size: frame.size),fit,redraw: redraw)
    }

    private var active: Bool {
        child.isRunning && NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier
    }

    private var live: Bool { presented != nil && meter.responsive(at: CACurrentMediaTime()) }

    private func refresh() {
        if presented == nil, let latest { draw(latest,redraw: true) }
        let ready = active
        let state = live ? (ready ? "Receiver active" : "View only") : "Waiting for frames"
        if !live { release() }
        if let held = gesture.held, (!ready || cursor.hitWindow(at: held.tip) != held.window ||
            NSEvent.pressedMouseButtons & 1 == 0) { release() }
        if state != statusText {
            print("desktop state",state)
            statusText = state
        }
        label.stringValue = "●  Local display   \(Int((angle*180 / .pi).rounded()))°   ·   \(state)"
    }

    private func pointer(_ event: NSEvent, _ location: CGPoint?) {
        guard !stopping, live, let location, let fit = presented,
              let tip = desktopTip(location,fit: fit,screen: screen.frame),
              !panel.frame.contains(tip) else { release(); return }
        cursor.show(tip)
        let phase: DesktopInput.Phase
        switch event.type {
        case .leftMouseDown: phase = .down
        case .leftMouseDragged: phase = .drag
        case .leftMouseUp: phase = .up
        default: return
        }
        // Resolve ownership on press only. During tracking, check the topmost
        // window here and let Receiver revalidate its frame for every packet.
        let hit = cursor.hitWindow(at: tip)
        if phase == .down {
            guard active, let target = AppWindow.visible().first(where: {
                $0.pid == child.processIdentifier && $0.layer == 0 && Int($0.id) == hit && $0.frame.contains(tip)
            }) else {
                print("desktop view only at press")
                sendInput(gesture.release())
                return
            }
            sendInput(gesture.next(phase,tip: tip,window: hit,frame: target.frame))
        } else if active, let held = gesture.held, held.window == hit {
            sendInput(gesture.next(phase,tip: tip,window: hit,frame: held.frame))
        } else {
            sendInput(gesture.release())
        }
    }

    private func sendInput(_ input: DesktopInput?) {
        guard let input else { return }
        if input.phase != .drag {
            print("desktop input",input.phase.rawValue,input.number,"window",input.window,"tip",input.tip,
                  "degrees",angle*180 / .pi,"host",CACurrentMediaTime())
        }
        send(input,to: events.fileHandleForWriting)
    }

    private func release() {
        sendInput(gesture.release())
        cursor.show(nil)
    }

    private func turn(_ delta: CGFloat) {
        release()
        angle = (angle+delta).truncatingRemainder(dividingBy: 2 * .pi)
        presented = nil
        if let latest { draw(latest,redraw: true) }
    }

    @objc private func rotateStep() { turn(.pi/18) }
    @objc private func stopButton() { stop("user") }
    @objc private func displayChanged() { stop("display layout changed") }

    private func stop(_ reason: String) {
        guard !stopping else { return }
        stopping = true
        print("desktop stop",reason)
        timer?.invalidate()
        release()
        events.fileHandleForWriting.closeFile()
        panel.orderOut(nil)
        latest = nil
        if began > 0 { meter.report(since: began) }
        guard let stream else { NSApp.terminate(nil); return }
        stream.stopCapture { _ in DispatchQueue.main.async { NSApp.terminate(nil) } }
        DispatchQueue.main.asyncAfter(deadline: .now()+2) { NSApp.terminate(nil) }
    }
}
