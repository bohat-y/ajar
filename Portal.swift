import AppKit
import MetalKit
import ScreenCaptureKit

final class Cover: NSWindow { override var canBecomeKey: Bool { true } }
final class Bar: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

#if !AJAR
@main
#endif
class Probe: NSObject, NSApplicationDelegate {
    // Double-clicking the signed copy in the VM opens a guest join dialog.
    // A listener can only be started with an explicit host command.
    #if PEER_SOURCE
    static let launchArgs = CommandLine.arguments.count == 1
        ? [CommandLine.arguments[0],"vm-join","auto"] : CommandLine.arguments
    #else
    static let launchArgs = CommandLine.arguments
    #endif
    let args: [String]
    override convenience init() { self.init(arguments: Probe.launchArgs) }
    init(arguments: [String]) {
        args = arguments
        super.init()
    }
    let child = Process(), events = Pipe(), reports = Pipe()
    let meter = Capture()
    let label = NSTextField(labelWithString: "Starting…")
    var renderer: Renderer!
    var screen: NSScreen!
    var source: Health?
    var cover: Cover?
    var panel: NSPanel?
    var stream: SCStream?
    // Reuse the exact crop and exclusions for an idle display refresh.
    private(set) var displayCapture: (filter: SCContentFilter, config: SCStreamConfiguration)?
    var display: Bool { args[1] == "display" }
    var sharing: Bool { false }
    var excludeUTM: Bool { sharing }
    var requiredProfile: AppProfile? { nil }
    var incomingFrame: CGRect? { nil }
    var aligned: Bool { presented?.view == renderer.view.bounds.size }
    var autoMode: Bool { args[1] == "auto" || sharing }
    var autoSession: AutoSession?
    var reaching: Bool { args[1] == "reach" || autoMode }
    var appMode: Bool { args[1] == "app" || reaching }
    var reach = Reach()
    var reachApp: NSRunningApplication?
    var textInput: TextInput?
    var textFeedback = "Select text"
    var reachStatus = ""
    var verifying: Bool { args[1] == "window" && args.contains("verify") }
    var candidate: (AppWindow,CGRect)?
    var target: AppWindow?
    var stack = [AppWindow]()
    var cursor: CursorOverlay?
    var hoverPoint: CGPoint?
    var cached: (Frame,CGRect)?
    var windowPoll: Timer?
    var sentAt = 0.0
    var firstPresentation: Double?
    var failedSteps = [Int]()
    var lastObservation: DragCheck.Observation?
    var maxSourceError: CGFloat = 0, maxReturnError: CGFloat = 0
    var selectedCrop = CGRect.zero
    var angle: CGFloat = 0
    var presented: Fit?
    var invalidThrough = 0.0
    var dragging = false, stopping = false
    var seq = 0
    var began = 0.0, lastFrame = 0.0, lastHealth = 0.0
    var metadata = ""

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let mode = launchArgs.dropFirst().first ?? ""
        // The VM writes through a shared mount. Flush once per diagnostic
        // line instead of issuing a write for each argument of print().
        if mode == "vm-join" { setlinebuf(stdout) } else { setbuf(stdout,nil) }
        #if PEER_SOURCE
        guard ["source","loopback","duplex-live","vm-source","vm-duplex","vm-join"].contains(mode),
              Bundle.main.bundleIdentifier == "local.portalprobe.PortalSource" else { exit(2) }
        if mode != "vm-join" { dup2(STDOUT_FILENO,STDERR_FILENO) }
        print("Run",mode,"source pid",getpid(),"path",Bundle.main.bundlePath)
        #else
        if (mode == "auto") != (Bundle.main.bundleIdentifier == "local.portalprobe.AutoPortal") {
            print("Use make auto for the automatic portal"); exit(2)
        }
        if mode == "reach" || mode == "auto" {
            // LaunchServices directs stdout to the owner-only file from make.
            dup2(STDOUT_FILENO,STDERR_FILENO)
            print("Run reach",Date(),"bundle",Bundle.main.bundleIdentifier ?? "unknown",
                  "pid",getpid(),"path",Bundle.main.bundlePath)
        }
        #endif
        guard CGMainDisplayID() != 0, !NSScreen.screens.isEmpty else {
            print("No accessible display. Run in an Aqua desktop session.")
            exit(2)
        }
        let app = NSApplication.shared
        #if PEER_SOURCE
        let probe = ShareProbe()
        #else
        let probe = Probe()
        #endif
        app.setActivationPolicy(mode.hasPrefix("vm-") && mode != "vm-join" ? .accessory : .regular)
        app.delegate = probe
        withExtendedLifetime(probe) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard args.count >= 2, ["app","reach","auto","display","window"].contains(args[1]),
              let idx = Int(args.count > 2 ? args[2] : "0"), NSScreen.screens.indices.contains(idx),
              let device = MTLCreateSystemDefaultDevice(),
              let renderer = Renderer(device,meter: meter,verify: verifying)
        else { print("Need app|reach|window|display [screen index], an Aqua display, Metal and default.metallib"); exit(2) }
        screen = NSScreen.screens[idx]
        self.renderer = renderer
        print("selection screen",screen.frame,screen.backingScaleFactor,"mode",args[1])
        let timer = Timer(timeInterval: 1,repeats: true) { [self] _ in check() }
        RunLoop.main.add(timer, forMode: .common)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                object: nil, queue: .main) { [self] _ in stop("display layout changed") }
        if reaching {
            NSApp.activate()
            DispatchQueue.main.async { [self] in
                if prepareReach() && !stopping { select() }
                else { stop("reach stopped before selection") }
            }
            return
        }
        if appMode { select(); return }
        child.executableURL = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("Grid.app/Contents/MacOS/Grid")
        child.arguments = (verifying ? ["verify"] : []) + [String(idx)]
        child.standardInput = events
        child.standardOutput = reports
        do { try child.run() } catch { print(error); exit(2) }
        receive(Health.self, from: reports.fileHandleForReading) { [self] h in
            guard let h, source == nil || source?.id == h.id else { stop("source closed or replaced"); return }
            if source?.frame.size != h.frame.size || source?.scale != h.scale || source?.mini != h.mini {
                if !display { blank("Waiting for source") }
            }
            source = h
            lastHealth = CACurrentMediaTime()
            if cover == nil && panel == nil && !stopping { select() }
        }
    }

    // No capture, active target, or input while System Settings is open.
    // A request can return false before the user has finished responding.
    func prepareReach() -> Bool {
        var asked = Set<ReachAccess.Missing>()
        let name = sharing ? "PortalSource" : autoMode ? "AutoPortal" : "Portal"
        let command = sharing ? "make \(args[1])" : autoMode ? "make auto" : "make reach"
        while !stopping, let missing = requiredAccess("setup") {
            let retry = asked.contains(missing)
            let alert = NSAlert()
            alert.messageText = "\(name) needs \(missing.rawValue) access"
            let purpose = sharing
                ? "Share one cropped Safari or TextEdit window with the local viewer. After confirmation the viewer can select text, press supported web controls and move the window. Only PortalSource needs this access. Keep AutoPortal’s settings unchanged."
                : autoMode
                ? "This local test captures one confirmed Safari or TextEdit window. Clicking a text area may focus it. You can select text, activate Safari links and buttons, or move the window. Leave existing apps’ permissions unchanged."
                : missing == .post
                ? "Reach controls the text selection in TextEdit or sends mouse events to another window you confirm."
                : "Reach needs screen capture to display the window you confirm."
            alert.informativeText = purpose + "\n\nIn System Settings → Privacy & Security → \(missing.rawValue), enable \(name) for this test. If it’s missing, use Show in Finder to locate this copy.\n\nAfter changing access, check again or quit and rerun \(command) if macOS requires it. No session has started."
            alert.addButton(withTitle: retry ? "Check Again" : "Request Access")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.addButton(withTitle: "Show in Finder")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if asked.insert(missing).inserted {
                    let result: Bool
                    if missing == .capture { result = CGRequestScreenCaptureAccess() }
                    else if autoMode {
                        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                        result = AXIsProcessTrustedWithOptions([key:true] as CFDictionary)
                    } else { result = CGRequestPostEventAccess() }
                    print("reach request",missing.rawValue,"returned",result)
                }
            case .alertThirdButtonReturn:
                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            default:
                print("reach setup cancelled at",missing.rawValue)
                return false
            }
        }
        return !stopping
    }

    func requiredAccess(_ stage: String) -> ReachAccess.Missing? {
        let access = ReachAccess.check(stage)
        guard autoMode else { return access.missing }
        if !access.trusted { return .post }
        return access.capture ? nil : .capture
    }

    func select() {
        let w = Cover(contentRect: screen.frame,styleMask: .borderless,backing: .buffered,defer: false)
        w.backgroundColor = .clear
        w.isOpaque = false
        w.level = .screenSaver
        let v = Selection(frame: CGRect(origin: .zero,size: screen.frame.size))
        v.caption = (display ? "FIXED • includes other apps" : "WINDOW • Grid only") +
            "   Draw to start local capture   /   Return for exact grid   /   Esc cancels"
        if verifying {
            v.caption = "Return to capture Grid and test a +10° drag automatically   /   Esc cancels"
        }
        if appMode {
            v.caption = reaching
                ? "REACH • Draw inside one test window to interact   /   Esc cancels"
                : "Draw inside one visible app window   /   Return to confirm   /   Esc cancels"
            if autoMode { v.caption = "AUTO • Draw inside Safari or TextEdit   /   Esc cancels" }
            if sharing { v.caption = "LOCAL VIEWER • Draw inside Safari or TextEdit   /   Esc cancels" }
            if let requiredProfile {
                let source = requiredProfile == .safari ? "A  •  Safari" : "B  •  TextEdit"
                v.caption = "\(source)   /   Draw inside this app to share a crop   /   Esc ends both"
            }
        }
        w.contentView = v
        v.finish = { [self] in choose($0) }
        cover = w
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(v)
    }

    func choose(_ manual: CGRect?) {
        if appMode { chooseApp(manual); return }
        guard let h = source, let cover else { return }
        if verifying && manual != nil { NSSound.beep(); return }
        let patch = manual ?? CGRect(x: h.content.minX+grid.minX, y: h.content.maxY-grid.maxY,
                                     width: grid.width,height: grid.height)
        guard screen.frame.contains(patch), let crop = selected(patch,in: display ? screen.frame : h.content)
        else { NSSound.beep(); print("Select inside one display and, for window mode, inside Grid content"); return }
        selectedCrop = crop
        if verifying { angle = DragCheck.angle }
        print("selected", crop, "source", h)
        begin(cover)
    }

    func chooseApp(_ manual: CGRect?) {
        guard let cover, let view = cover.contentView as? Selection else { return }
        func reject(_ reason: String) {
            print("picker rejected",reason)
            candidate = nil
            view.windowOutline = nil
            view.caption = reason + "   /   Redraw or Esc"
            view.needsDisplay = true
            NSSound.beep()
        }
        guard let rect = manual ?? candidate?.1 else {
            print("picker Return without valid selection")
            NSSound.beep()
            return
        }
        guard screen.frame.contains(rect) else { reject("Select inside one display"); return }
        if incomingFrame?.intersects(rect) == true { reject("Keep the crop clear of the portal"); return }
        let windows = AppWindow.visible()
        let hits = windows.filter { $0.frame.intersects(rect) }
        let visibleHits = AppWindow.cursorStack(hits, desktops: [screen.visibleFrame])
        print("picker", manual == nil ? "confirm" : "draw", "rect",rect,"windows",windows.count,
              "intersecting layers",hits.prefix(10).map(\.layer),
              "display overlays",hits.count-visibleHits.count)
        if let front = hits.first(where: { $0.layer == 0 }) {
            print("picker first normal",front.id,"frame",front.frame,"contains crop",front.frame.contains(rect))
        }
        let win: AppWindow
        switch AppWindow.pick(rect,from: windows) {
        case .failure(let reason): reject(reason.rawValue); return
        case .success(let match): win = match
        }
        guard let app = NSRunningApplication(processIdentifier: win.pid),
              let name = app.localizedName ?? app.bundleIdentifier else {
            reject("Could not identify the selected app")
            return
        }
        let profile = AppProfile(rawValue: app.bundleIdentifier ?? "")
        if let requiredProfile, profile != requiredProfile {
            reject(requiredProfile == .safari ? "A requires Safari" : "B requires TextEdit")
            return
        }
        if autoMode && profile == nil {
            reject("Choose Safari or TextEdit")
            return
        }
        let identity = win.diagnostic(name: app.localizedName,bundle: app.bundleIdentifier)
        let useText = autoMode || (reaching && app.bundleIdentifier == "com.apple.TextEdit" && !args.contains("events"))
        if manual != nil {
            candidate = (win, rect)
            view.windowOutline = cover.convertFromScreen(win.frame)
            let action = autoMode ? (profile == .safari
                ? "capture, focus text, select, press web controls or move this window"
                : "capture, focus text, select or move this window") :
                useText ? "capture and control the caret and selection" :
                (reaching ? "activate, capture and send moves, clicks and drags" : "capture the cyan area")
            view.caption = "\(name)   /   Return to \(action)   /   Redraw or Esc"
            if sharing {
                view.caption = "\(name)   /   Return to share the cyan area and allow local control (text, controls, window moves)   /   Esc cancels"
            }
            view.needsDisplay = true
            print("source candidate",identity)
            return
        }
        guard candidate?.0 == win,
              let crop = selected(rect, in: win.frame) else {
            reject("Selected window changed")
            return
        }
        target = win
        if autoMode, let profile {
            autoSession = AutoSession(pid: win.pid,profile: profile)
            textFeedback = AutoSession.hint
        }
        if useText { prepareText(pid: win.pid) }
        stack = AppWindow.cursorStack(windows, desktops: NSScreen.screens.map(\.visibleFrame))
        selectedCrop = crop
        cursor = CursorOverlay()
        print("source confirmed",identity,"crop",crop)
        begin(cover)
    }

    func prepareText(pid: pid_t, editor: AXUIElement? = nil) {
        let doc = AXTextDocument(pid: pid,profile: autoSession?.ax.profile,expected: editor)
        textInput = TextInput(doc,meter: meter,baseline: !autoMode && args.contains("baseline"),
                              valid: { [weak self] in self?.validTextPoint($0) == true },
                              feedback: { [weak self] in self?.reportText($0,$1) })
    }

    func begin(_ cover: Cover) {
        cover.orderOut(nil)
        self.cover = nil
        showPanel()
        if reaching {
            if let missing = requiredAccess("confirmed") {
                stop("reach lost \(missing.rawValue) access. Relaunch the test.")
                return
            }
            guard let target, let app = NSRunningApplication(processIdentifier: target.pid),
                  !app.isTerminated else { stop("Selected application quit"); return }
            if textInput != nil && !AXIsProcessTrusted() {
                stop("reach text requires Accessibility for Portal. Enable it and rerun make reach.")
                return
            }
            reachApp = app
            if autoMode { print("auto input AX only, no event posting") }
            else if let textInput {
                print("reach input TextEdit AX selection",textInput.baseline ? "baseline" : "async")
            } else { print("reach input PID mouse events") }
            print("reach permission granted, requesting activation",app.activate(options: []))
        } else if !CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess() {
            stop("Allow Screen Recording for the responsible app and relaunch")
            return
        }
        Task { @MainActor in
            do { try await self.start() } catch { self.stop(String(describing: error)) }
        }
    }

    func showPanel() {
        let area = screen.visibleFrame
        let w = NSPanel(contentRect: CGRect(x: area.maxX-544,y: area.midY-200,width: 520,height: 400),
                        styleMask: [.borderless,.nonactivatingPanel], backing: .buffered, defer: false)
        w.level = .floating
        if let (_,patch) = candidate {
            // Prefer a corner that leaves the approved patch unobstructed.
            let origins = [area.maxX-532,area.minX+12].flatMap { x in
                [area.maxY-412,area.minY+12].map { y in CGPoint(x:x,y:y) }
            }
            func overlap(_ origin: CGPoint) -> CGFloat {
                let part = CGRect(origin: origin,size: w.frame.size).intersection(patch)
                return part.isNull ? 0 : part.width*part.height
            }
            if let best = origins.min(by: { overlap($0) < overlap($1) }) { w.setFrameOrigin(best) }
        }
        w.isFloatingPanel = true
        w.hidesOnDeactivate = false
        w.becomesKeyOnlyIfNeeded = true
        w.collectionBehavior = args.contains("plain") ? [] : [.canJoinAllSpaces,.fullScreenAuxiliary]
        if args.contains("join") { w.collectionBehavior.insert(.canJoinAllApplications) }
        let bar = Bar(frame: CGRect(x: 0,y: 360,width: 520,height: 40))
        let stopButton = NSButton(title: "Stop",target: self,action: #selector(stopButtonPressed))
        let rotateButton = NSButton(title: "+10°",target: self,action: #selector(step))
        rotateButton.isEnabled = !verifying
        stopButton.frame = CGRect(x: 432,y: 4,width: 84,height: 32)
        rotateButton.frame = CGRect(x: 350,y: 4,width: 80,height: 32)
        label.frame = CGRect(x: 10,y: 10,width: 275,height: 20)
        label.textColor = .systemRed
        label.stringValue = "Starting local capture"
        for v in [stopButton,rotateButton,label] { bar.addSubview(v) }
        w.contentView!.addSubview(bar)
        w.contentView!.addSubview(renderer.view)
        if autoMode { configureAuto(w,bar: bar,rotate: rotateButton,stop: stopButton) }
        renderer.onPresent = { [weak self] start, fit, observation in
            guard let self, !self.stopping, start > max(self.invalidThrough,self.lastFrame) else { return }
            if self.autoMode && fit.view != self.renderer.view.bounds.size { return }
            let changed = self.presented?.angle != fit.angle
            if changed {
                print("presenting", self.args[1], "degrees", fit.angle*180 / .pi, "host", start)
            }
            self.lastFrame = start
            self.presented = fit
            if self.appMode && (changed || self.textInput?.baseline != false) { self.updateCursor() }
            if self.reaching { return }
            if self.verifying {
                self.verifyDrag(start: start, fit: fit, observation: observation)
                return
            }
            self.label.stringValue = "● LOCAL  \(self.args[1])  \(Int((fit.angle*180 / .pi).rounded()))°"
        }
        if !verifying {
            if appMode {
                w.acceptsMouseMovedEvents = true
                renderer.view.appPointer = { [weak self] in self?.appInput($0,$1) }
            } else {
                renderer.view.pointer = { [weak self] in self?.input($0,$1) }
            }
            renderer.view.turn = { [weak self] in self?.turn($0) }
        }
        panel = w
        w.orderFrontRegardless()
        print("panel flags",w.collectionBehavior.rawValue,"drag blank part of bar to move")
    }

    func refreshWindowList() -> Bool {
        guard let target, !stopping else { return false }
        stack = AppWindow.cursorStack(AppWindow.visible(), desktops: NSScreen.screens.map(\.visibleFrame))
        guard let current = target.tracked(in: stack) else {
            stop("App window left this desktop, closed or resized")
            return false
        }
        if current != target { endReach("source moved") }
        self.target = current
        return true
    }

    @objc func refreshTarget(_ timer: Timer) {
        guard refreshWindowList() else { return }
        if (reach.held != nil || textInput?.held == true || autoSession?.pending != nil) &&
            NSEvent.pressedMouseButtons & 1 == 0 {
            endReach("button released")
        }
        // A static app may never send another sample after a skipped first
        // presentation or a busy GPU during a gesture. Retry the latest fit.
        if panel?.occlusionState.contains(.visible) == true, presented?.angle != angle,
           let (frame,_) = cached, CACurrentMediaTime()-frame.received > 0.1 {
            redrawApp()
        }
        updateCursor()
    }

    func appInput(_ event: NSEvent, _ p: CGPoint?) {
        let type = event.type
        let received = CACurrentMediaTime()
        let age = textInput == nil ? nil : ProcessInfo.processInfo.systemUptime-event.timestamp
        hoverPoint = p
        guard reaching else { updateCursor(); return }
        // Never synthesize motion from a renderer callback, tracking-area
        // update or timer. Only real input in the portal can initiate a post.
        // The async path uses the 100 ms snapshot for pointer motion. Keep
        // the point hit test on every event and refresh again before a write.
        if textInput?.baseline != false || type == .leftMouseDown || type == .leftMouseUp {
            guard refreshWindowList() else { return }
        }
        let destination = updateCursor()
        if type == .mouseEntered { return }
        if type == .leftMouseDown, destination == nil {
            print("reach refused down",reachStatus)
            NSSound.beep()
        }
        if let autoSession {
            if let destination {
                autoInput(.init(type: type,point: destination,received: received,age: age),
                          session: autoSession,option: event.modifierFlags.contains(.option))
            }
            return
        }
        if let textInput {
            if let destination {
                textInput.submit(.init(type: type,point: destination,received: received,age: age))
            }
            return
        }
        reach.handle(type,at: destination,send: postReach)
    }

    // Called on main immediately before each asynchronous selection write.
    // Use the event's point, including when a release is followed by a move.
    func validTextPoint(_ point: ReachPoint) -> Bool {
        guard refreshWindowList(), target == point.window,
              let panel, panel.isOnActiveSpace, panel.occlusionState.contains(.visible),
              !panel.frame.contains(point.tip), incomingFrame?.contains(point.tip) != true, presented?.angle == angle,
              reachApp?.isActive == true,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == point.window.pid,
              meter.responsive(at: CACurrentMediaTime()),
              stack.first(where: { $0.frame.contains(point.tip) }) == point.window,
              cursor?.hitWindow(at: point.tip) == Int(point.window.id)
        else { return false }
        if autoMode {
            guard aligned, AXIsProcessTrusted(),
                  PortalGesture.unique(point.window,in: stack) else { return false }
        }
        return true
    }

    func reportText(_ event: TextInput.Event, _ outcome: TextInput.Outcome) {
        switch outcome {
        case .success(nil): return
        case .success(let change?):
            let count = change.after.length
            textFeedback = count == 0 ? "Caret \(change.after.location)" : "\(count) selected"
            if event.type != .leftMouseDragged {
                print("reach text",event.type == .leftMouseDown ? "down" : "up",
                      "before",change.before,"readback",change.after,"degrees",angle*180 / .pi)
            }
        case .failure(let error):
            autoSession?.pending = nil
            textFeedback = (error as? TextFailure)?.hint ?? "Text failed • see log"
            print("reach text blocked",error,"window",event.point.window.id)
            meter.count("text.blocked")
            NSSound.beep()
        }
        if hoverPoint.flatMap({ presented?.inverse($0) }) != nil {
            showReach("\(Int((angle*180 / .pi).rounded()))° • \(textFeedback)")
        }
    }

    func showReach(_ message: String) {
        if reachStatus != message {
            reachStatus = message
            if textInput?.held != true { print("reach state",message,"sourceActive=\(reachApp?.isActive == true)") }
        }
        let title = (autoMode ? "● " : "● REACH  ") + message
        if label.stringValue != title { label.stringValue = title }
    }

    @discardableResult
    func updateCursor() -> ReachPoint? {
        func blocked(_ why: String, outside: Bool = false) -> ReachPoint? {
            if textInput != nil { textFeedback = autoMode ? AutoSession.hint : "Select text" }
            if reaching && !stopping && presented != nil { showReach(why) }
            cursor?.show(nil)
            // A valid release inside the crop may still be in the AX queue
            // when the user moves away. The write rechecks its own location.
            if !outside || autoSession?.pending != nil || textInput?.held != false { endReach(why) }
            return nil
        }
        guard !stopping, let fit = presented, let target, let panel,
              panel.isOnActiveSpace, panel.occlusionState.contains(.visible)
        else { return blocked("Waiting for visible portal") }
        let degrees = Int((fit.angle*180 / .pi).rounded())
        let active = reaching ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil
        let focused = reachApp?.isActive == true && active == target.pid
        if reaching {
            if !focused && requiredProfile == nil { return blocked("Click source to focus") }
            guard meter.responsive(at: CACurrentMediaTime()) else { return blocked("Paused • no samples") }
            guard fit.angle == angle else { return blocked("Rotating…") }
            if autoMode && !aligned { return blocked("Waiting for portal…") }
        }
        guard let p = hoverPoint, fit.inverse(p) != nil else {
            if reaching && !focused { return blocked("Preview • use Focus in viewer") }
            return blocked("\(degrees)° • " + (autoMode ? AutoSession.hint : "enter image"),outside: true)
        }
        guard let tip = target.destination(p, fit: fit, crop: selectedCrop, stack: stack),
              !panel.frame.contains(tip), incomingFrame?.contains(tip) != true,
              NSScreen.screens.contains(where: { $0.frame.contains(tip) })
        else { return blocked("Uncover source point") }
        guard reaching else { cursor?.show(tip); return nil }
        let hit = cursor?.hitWindow(at: tip) ?? 0
        if !focused && requiredProfile != nil && hit == Int(target.id) {
            // Preview the remote hotspot, but never construct a writable point
            // while another app owns focus.
            endReach("preview only")
            showReach("Preview • use Focus in viewer")
            cursor?.show(tip)
            return nil
        }
        guard let top = NSScreen.screens.first?.frame.maxY,
              let point = ReachPoint(tip,window: target,crop: selectedCrop,primaryTop: top,
                                     activePID: active,hit: hit)
        else { return blocked("Blocked • hit window \(hit)") }
        showReach("\(degrees)° • " + (textInput == nil ? "mouse enabled" : textFeedback))
        cursor?.show(tip)
        return point
    }

    func postReach(_ input: ReachEvent) -> Bool {
        let w = input.position.window
        guard !autoMode, let app = reachApp, !app.isTerminated, app.processIdentifier == w.pid,
              target?.id == w.id, stack.contains(where: { $0.id == w.id && $0.pid == w.pid }),
              CGPreflightPostEventAccess(), let event = input.makeEvent() else {
            print("reach post unavailable",input.type.rawValue,"check permission and target")
            meter.count("reach.failed")
            DispatchQueue.main.async { [weak self] in self?.stop("Reach stopped. Check Accessibility and the selected window.") }
            return false
        }
        // One PID only. Never fall back to a global event tap.
        event.postToPid(w.pid)
        switch input.type {
        case .mouseMoved: meter.count("reach.move")
        case .leftMouseDragged: meter.count("reach.drag")
        default:
            let phase = input.type == .leftMouseDown ? "down" : "up"
            print("reach posted",phase,input.number,"window",w.id,"local",input.position.local,
                  "degrees",angle*180 / .pi)
            meter.count("reach." + phase)
        }
        return true
    }

    func endReach(_ reason: String) {
        if autoSession?.pending != nil {
            print("auto cancelled",reason)
            autoSession?.pending = nil
        }
        if textInput?.cancel() == true {
            print("reach text ending drag",reason)
        }
        guard reach.held != nil else { return }
        print("reach ending drag",reason)
        reach.release(send: postReach)
    }

    func turn(_ delta: CGFloat) {
        endReach("rotation")
        angle += delta
        redrawApp()
    }

    func redrawApp() {
        if let (frame,pixels) = cached {
            let fit = Fit(view: renderer.view.bounds.size,source: selectedCrop.size,angle: angle)
            renderer.show(frame,pixels,fit,redraw: true)
        }
    }

    @objc func step() { turn(.pi/18) }
    @objc func stopButtonPressed() { stop("user stop") }

    @MainActor static func displayFilter(_ content: SCShareableContent, screen: NSScreen, excludeUTM: Bool) throws -> SCContentFilter {
        let id = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value
        guard let monitor = content.displays.first(where: { $0.displayID == id }),
              let me = content.applications.first(where: { $0.processID == getpid() })
        else { throw NSError(domain: "Portal display or exclusion unavailable",code: 1) }
        var excluded = [me]
        if excludeUTM {
            let guests = content.applications.filter { $0.bundleIdentifier == "com.utmapp.UTM" }
            guard !guests.isEmpty else { throw NSError(domain: "UTM missing from capture exclusions",code: 2) }
            excluded += guests
        }
        return SCContentFilter(display: monitor, excludingApplications: excluded, exceptingWindows: [])
    }

    @MainActor func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly: false)
        guard !stopping else { return }
        let filter: SCContentFilter
        let cfg = SCStreamConfiguration()
        let size: CGSize
        if display {
            filter = try Self.displayFilter(content,screen: screen,excludeUTM: excludeUTM)
            cfg.sourceRect = selectedCrop
            size = selectedCrop.size
        } else {
            let id = target?.id ?? source?.id
            let pid = target?.pid ?? child.processIdentifier
            guard let win = content.windows.first(where: {
                $0.windowID == id && $0.owningApplication?.processID == pid
            }) else { stop("Selected window missing or unavailable"); return }
            if let target {
                guard win.frame.size == target.frame.size,
                      target.tracked(in: AppWindow.visible()) != nil else {
                    stop("Window changed before capture"); return
                }
                let poll = Timer(timeInterval: 0.1,target: self,selector: #selector(refreshTarget(_:)),
                                 userInfo: nil,repeats: true)
                windowPoll = poll
                RunLoop.main.add(poll, forMode: .common)
            }
            filter = SCContentFilter(desktopIndependentWindow: win)
            cfg.ignoreShadowsSingleWindow = true
            cfg.includeChildWindows = false
            cfg.scalesToFit = true
            cfg.preservesAspectRatio = true
            size = win.frame.size
            print("SCWindow",win.frame)
        }
        let scale = CGFloat(filter.pointPixelScale)
        cfg.width = Int((size.width*scale).rounded())
        cfg.height = Int((size.height*scale).rounded())
        cfg.queueDepth = 5
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.minimumFrameInterval = CMTime(value: 1,timescale: 60)
        cfg.showsCursor = false
        cfg.capturesAudio = false
        print("filter",filter.contentRect,scale,"request",cfg.width,cfg.height,"drawable",renderer?.view.drawableSize ?? .zero)
        meter.consume = { [weak self] in self?.consume($0,$1) }
        meter.failure = { [weak self] in self?.stop($0) }
        let s = SCStream(filter: filter,configuration: cfg,delegate: meter)
        try s.addStreamOutput(meter,type: .screen,sampleHandlerQueue: DispatchQueue(label: "portal.video"))
        stream = s
        if display && sharing { displayCapture = (filter,cfg) }
        began = CACurrentMediaTime()
        try await s.startCapture()
    }

    func consume(_ status: SCFrameStatus, _ frame: Frame?) {
        if stopping { return }
        if status == .stopped { stop("stream stopped"); return }
        guard let frame else { blank("No complete image • \(status.rawValue)"); return }
        if textInput != nil { meter.receivedOnMain(at: CACurrentMediaTime(),since: frame.received) }
        let description = "buffer \(frame.size) contentRect \(frame.rect) scaleFactor \(frame.backing) contentScale \(frame.scale)"
        if description != metadata { print(description); metadata = description }
        let pixels: CGRect
        if display {
            guard frame.size == CGSize(width: selectedCrop.width*frame.backing,height: selectedCrop.height*frame.backing)
            else { blank("Display scale mismatch"); meter.count("geometry"); return }
            pixels = CGRect(origin: .zero,size: frame.size)
        } else if let target {
            guard let valid = pixelCrop(selectedCrop, full: target.frame.size, rect: frame.rect,
                                        backing: frame.backing, contentScale: frame.scale, buffer: frame.size)
            else { blank("Check app geometry"); meter.count("geometry"); return }
            pixels = valid
            if !sharing { cached = (frame,pixels) }
        } else {
            guard let h = source else { return }
            let offset = local(h.content,in: h.frame)
            let r = selectedCrop.offsetBy(dx: offset.minX, dy: offset.minY)
            guard !h.mini, frame.backing == h.scale,
                  offset.contains(r),
                  let valid = pixelCrop(r, full: h.frame.size, rect: frame.rect, backing: frame.backing,
                                        contentScale: frame.scale, buffer: frame.size)
            else { blank(h.mini ? "Minimized" : "Check geometry"); meter.count("geometry"); return }
            pixels = valid
        }
        deliver(frame,pixels)
    }

    func deliver(_ frame: Frame, _ pixels: CGRect) {
        let fit = Fit(view: renderer.view.bounds.size,source: selectedCrop.size,angle: angle)
        renderer.view.isHidden = false
        renderer.show(frame,pixels,fit)
    }

    func blank(_ reason: String) {
        endReach("blank")
        cached = nil
        hoverPoint = nil
        cursor?.show(nil)
        if verifying && dragging { stop("VERIFY FAIL interrupted drag • " + reason); return }
        if label.stringValue != "● LOCAL • " + reason {
            print("blank", reason, "host", CACurrentMediaTime())
        }
        if dragging { input(.cancel,.zero) }
        invalidThrough = CACurrentMediaTime()
        presented = nil
        lastFrame = 0
        renderer.view.isHidden = true
        label.stringValue = "● LOCAL • " + reason
    }

    // Supply scripted view points to the exact same inverse mapping and pipe
    // used by real mouse events. Record failed image checks without hiding the
    // remaining movements. Every step must pass for the run to succeed.
    func verifyDrag(start: Double, fit: Fit, observation: DragCheck.Observation?) {
        guard let h = source, selectedCrop == grid, fit.angle == DragCheck.angle else {
            stop("VERIFY FAIL changed test geometry"); return
        }
        guard h.localEvents == 0 else { stop("VERIFY FAIL manual input in Grid"); return }
        let steps = DragCheck.steps
        if seq == 0 {
            let now = CACurrentMediaTime()
            let first = firstPresentation ?? now
            firstPresentation = first
            let remaining = DragCheck.countdown - (now - first)
            if remaining > 0 {
                label.stringValue = "● LOCAL  +10°  Starting in \(Int(ceil(remaining)))…"
                return
            }
        } else {
            guard start >= sentAt + DragCheck.hold else { return }
            lastObservation = observation
            guard h.applied == seq, let marker = h.testMarker, let observation else { return }
            let step = steps[seq-1]
            print("VERIFY step",seq,step.phase.rawValue,"Grid",marker,"pink/ring pixels",
                  observation.sums.z,observation.sums.w,"pixelsPerPoint",observation.pixelsPerPoint)
            if let errors = DragCheck.errors(step: step, marker: marker, backing: h.scale,
                                             observation: observation, fit: fit) {
                maxSourceError = max(maxSourceError, errors.source)
                maxReturnError = max(maxReturnError, errors.returned)
                print("VERIFY sourcePx",errors.source,"returnedPx",errors.returned)
                if errors.source > 0.01 || errors.returned > 2 { failedSteps.append(seq) }
            } else {
                print("VERIFY marker or ring mismatch at step",seq)
                failedSteps.append(seq)
            }
            if seq == steps.count {
                if !failedSteps.isEmpty {
                    stop("VERIFY FAIL check steps \(failedSteps)"); return
                }
                stop(String(format: "VERIFY PASS +10° max source %.4f px, returned %.3f px",
                            maxSourceError,maxReturnError))
                return
            }
        }
        let next = steps[seq]
        lastObservation = nil
        renderer.testPoint = next.view
        sentAt = CACurrentMediaTime()
        label.stringValue = "● LOCAL  +10°  \(seq+1)/\(steps.count)  \(DragCheck.labels[seq])"
        print("VERIFY sending",seq+1,DragCheck.labels[seq],"host",sentAt)
        input(next.phase,next.view)
    }

    func input(_ phase: Input.Phase, _ p: CGPoint) {
        guard !display, dragging || phase == .down else { return }
        let uv = presented?.inverse(p)
        let valid = uv != nil && CACurrentMediaTime()-lastFrame < 1 && phase != .cancel && !stopping
        if !valid && !dragging {
            meter.count("rejectedDown")
            return
        }
        dragging = valid && phase != .up
        seq += 1
        let sent: Input.Phase = valid ? phase : .cancel
        meter.count("input." + sent.rawValue)
        if sent != .drag { print("input", seq, sent.rawValue, "host", CACurrentMediaTime()) }
        send(Input(seq: seq,phase: sent,crop: selectedCrop,uv: uv ?? .zero),
             to: events.fileHandleForWriting)
    }

    func check() {
        guard began > 0, !stopping else { return }
        let now = CACurrentMediaTime()
        if appMode {
            if lastFrame == 0 && now-began > 2 && label.stringValue.hasPrefix("Starting") {
                label.stringValue = "● LOCAL • waiting for app image"
            }
            if !reaching, let frame = cached?.0, now-frame.received > 1, let fit = presented {
                label.stringValue = "● LOCAL  app  \(Int((fit.angle*180 / .pi).rounded()))°  •  last frame"
            }
            meter.report(since: began)
            if args.contains("timed") && now-began >= 60 { stop("timed run") }
            return
        }
        guard let h = source else { return }
        if verifying && now - max(sentAt,firstPresentation ?? began) > 5 {
            if let o = lastObservation {
                print("VERIFY drawable pink/cyan pixels",o.sums.z,o.sums.w,"pixelsPerPoint",o.pixelsPerPoint)
            } else { print("VERIFY no measured presentation for current step") }
            stop("VERIFY FAIL timeout • sent \(seq), Grid acknowledged \(h.applied)")
            return
        }
        if now-lastHealth > 3 { stop("source heartbeat missing"); return }
        if lastFrame > 0 && now-lastFrame >= 1 { blank("Stale • no new frame") }
        if lastFrame == 0 && now-began > 2 && label.stringValue.hasPrefix("Starting") {
            label.stringValue = "● LOCAL • waiting for presentation"
        }
        print("health", h,"portal active/key/visible/onSpace",NSApp.isActive,panel?.isKeyWindow == true,
              panel?.occlusionState.contains(.visible) == true,panel?.isOnActiveSpace == true,"sent",seq)
        meter.report(since: began)
        if args.contains("timed") && now-began >= 60 { stop("timed run") }
    }

    func applicationWillTerminate(_ notification: Notification) {
        endReach("application quit")
    }

    func stop(_ message: String) {
        if stopping { return }
        stopping = true
        displayCapture = nil
        endReach("stop")
        windowPoll?.invalidate()
        cursor?.show(nil)
        cached = nil
        print(message)
        panel?.orderOut(nil)
        cover?.orderOut(nil)
        try? events.fileHandleForWriting.close()
        if began > 0 {
            if textInput != nil { print(meter.latencyReport()) }
            meter.report(since: began)
        }
        guard let stream else { captureEnded(); return }
        stream.stopCapture { error in
            DispatchQueue.main.async {
                if let error {
                    print("stop",error)
                    NSApp.terminate(nil)
                    return
                }
                self.stream = nil
                self.captureEnded()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now()+2) { [weak self] in
            if self?.stream != nil { NSApp.terminate(nil) }
        }
    }

    func captureEnded() { NSApp.terminate(nil) }
}
