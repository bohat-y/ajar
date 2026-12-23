import AppKit

// The receiver's own queue includes events consumed inside AppKit's
// tracking loops, which can run until mouse-up inside super.sendEvent.
final class ReceiverApplication: NSApplication {
    weak var probe: Receiver?
    override var currentEvent: NSEvent? {
        let original = super.currentEvent
        guard let original, let route = probe?.window?.trackingRoute,
              route.matches(original) else { return original }
        return route.event
    }

    override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                            inMode mode: RunLoop.Mode, dequeue flag: Bool) -> NSEvent? {
        guard let event = super.nextEvent(matching: mask,until: expiration,inMode: mode,dequeue: flag)
        else { return nil }
        return probe?.receiveMouse(event,dequeue: flag) ?? event
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, probe?.mode != "desktop" || event.windowNumber == probe?.window?.windowNumber {
            probe?.stats.appDown()
            print("receiver dispatch down",event.eventNumber,"window",event.windowNumber,
                  "local",event.locationInWindow)
        }
        super.sendEvent(event)
    }
}

final class ReceiverWindow: NSWindow {
    weak var probe: Receiver?
    private var trackingNumber: Int?
    var trackingRoute: ControlRoute? {
        guard let trackingNumber, let route = probe?.drag.current,
              route.event.eventNumber == trackingNumber else { return nil }
        return route
    }

    // During one routed control call, a poll of this window should see
    // the same local pointer as the most recent event in its tracking loop.
    // This never moves the system cursor or changes NSEvent.mouseLocation.
    override var mouseLocationOutsideOfEventStream: NSPoint {
        trackingRoute?.event.locationInWindow ?? super.mouseLocationOutsideOfEventStream
    }

    override func sendEvent(_ event: NSEvent) {
        guard let probe, [.leftMouseDown,.leftMouseDragged,.leftMouseUp].contains(event.type)
        else { super.sendEvent(event); return }
        let route = probe.mode == "routed" || probe.mode == "desktop" ? probe.drag.takeRoute(for: event) : nil
        let down = event.type == .leftMouseDown
        if down { probe.stats.routedDown() }
        let before = probe.stats
        let inside = frame.contains(NSEvent.mouseLocation)
        if down {
            print("receiver window down",event.eventNumber,"window",windowNumber,"key",isKeyWindow,
                  "local",event.locationInWindow,"route",route?.target.description ?? "window")
        }
        if let route {
            let view = probe.controls[route.target]
            guard view.window === self else { return }
            let previous = trackingNumber
            trackingNumber = route.event.eventNumber
            defer { trackingNumber = previous }
            if down {
                if view.acceptsFirstResponder { makeFirstResponder(view) }
                print("receiver route down",event.eventNumber,"to",view === probe.slider ? "slider" : "text",
                      "local",route.event.locationInWindow)
            }
            // Do not call super for this event as well. The control owns
            // tracking and may fetch the entire drag before returning.
            route.deliver(to: view)
        } else {
            super.sendEvent(event)
        }
        guard down else { return }
        // Standard controls may track a whole drag before this call returns.
        // A single slider action can also come from a click on the track.
        print("receiver tracking",probe.session ? "session" : "direct",event.eventNumber,
              "cursorInside",inside,"drag",probe.stats.drag-before.drag,"up",probe.stats.up-before.up,
              "sliderChanges",probe.stats.sliderChanges-before.sliderChanges,
              "textChanges",probe.stats.textChanges-before.textChanges,"host",CACurrentMediaTime())
    }
}

// Record entry into the real control implementations in all three modes.
// Neither subclass computes a value, a character index or a selection.
final class ReceiverSlider: NSSlider {
    override func mouseDown(with event: NSEvent) {
        print("receiver handler slider",event.eventNumber,"local",event.locationInWindow)
        super.mouseDown(with: event)
    }
}

final class ReceiverText: NSTextView {
    override func mouseDown(with event: NSEvent) {
        print("receiver handler text",event.eventNumber,"local",event.locationInWindow)
        super.mouseDown(with: event)
    }
}

@main
final class Receiver: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextViewDelegate {
    let slider = ReceiverSlider(value: 25,minValue: 0,maxValue: 100,target: nil,action: nil)
    let value = NSTextField(labelWithString: "25")
    let text = ReceiverText()
    var controls: [NSView] { [slider,text] }
    let launch = NSButton(title: "Open Portal",target: nil,action: nil)
    private let heading = NSTextField(labelWithString: "AppKit input test")
    private var desktopReady: Bool?
    let guide = NSTextField(labelWithString: "Try both controls here first.")
    var window: ReceiverWindow!
    var stats = Delivery(slider: 25,selection: NSRange(location: 0,length: 0))
    var session = false
    let opener = Process()
    let portal = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Portal.app")
    let mode = CommandLine.arguments.last ?? "raw"
    var sender: NSRunningApplication?
    var drag = ReceiverDrag()
    private var queued = [NSEvent]()
    private var pressed: (number: Int, point: CGPoint)?
    private let allowMove = NSButton(checkboxWithTitle: "Allow title-bar drags from portal",target: nil,action: nil)
    private var titleDrag: ReceiverTitleDrag?

    static func main() {
        setbuf(stdout,nil)
        guard CGMainDisplayID() != 0 else { print("No accessible display. Run in an Aqua desktop session."); exit(2) }
        guard let app = ReceiverApplication.shared as? ReceiverApplication else {
            print("Could not observe the application queue"); exit(2)
        }
        let receiver = Receiver()
        app.probe = receiver
        app.delegate = receiver
        app.setActivationPolicy(.regular)
        withExtendedLifetime(receiver) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        guard args.count == 4, let index = Int(args[1]), NSScreen.screens.indices.contains(index) else {
            print("Run make native with a valid SCREEN index"); exit(2)
        }
        let desktop = NSScreen.screens[index].visibleFrame
        let frame = CGRect(x: desktop.minX+28,y: desktop.midY-157,width: 530,height: 314)
        window = ReceiverWindow(contentRect: frame,styleMask: [.titled,.closable],
                                backing: .buffered,defer: false)
        window.title = "Receiver • " + (mode == "routed" ? "Direct control routing" :
                        mode == "corrected" ? "Corrected mouse coordinates" : "Raw mouse events")
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.delegate = self
        window.probe = self
        let root = window.contentView!
        func place(_ view: NSView, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            view.frame = CGRect(x: x,y: y,width: w,height: h)
            root.addSubview(view)
        }
        heading.font = .systemFont(ofSize: mode == "desktop" ? 15 : 19,weight: .semibold)
        place(heading,22,266,358,26)
        guide.textColor = .secondaryLabelColor
        place(guide,22,241,358,22)
        launch.target = self
        launch.action = #selector(openPortal)
        place(launch,382,251,130,36)
        let card = NSBox()
        card.boxType = .custom
        card.borderWidth = 2
        card.borderColor = .systemBlue
        card.cornerRadius = 12
        card.fillColor = .controlBackgroundColor
        place(card,20,20,490,206)
        place(NSTextField(labelWithString: "Drag the slider"),40,180,250,20)
        value.font = .monospacedDigitSystemFont(ofSize: 22,weight: .medium)
        value.alignment = .right
        place(value,420,173,68,31)
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        place(slider,39,139,452,28)
        place(NSTextField(labelWithString: "Select a word"),40,91,330,20)
        place(text,39,38,452,45)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.drawsBackground = false
        text.string = "One   Two   Three   Four"
        text.font = .systemFont(ofSize: 28,weight: .medium)
        text.textColor = .labelColor
        text.delegate = self
        if mode == "desktop" {
            session = true
            window.title = "Receiver • Full display"
            guide.isHidden = true
            place(allowMove,22,241,358,22)
            allowMove.target = self
            allowMove.action = #selector(movementChanged)
            launch.title = "End test"
            launch.action = #selector(endTest)
            receive(DesktopInput.self,from: .standardInput,tracking: .eventTracking) { [weak self] input in
                guard let input else { NSApp.terminate(nil); return }
                self?.enqueue(input)
            }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        updateDesktopFocus()
        print("receiver ready pid",getpid(),"window",window.windowNumber,"mode",mode,
              "frame",window.frame,
              "slider",slider.frame,"text",text.frame,"host",CACurrentMediaTime())
    }

    // Identify the launched Portal bundle, not just a nonzero source PID.
    // Never change a physical mouse event or one from a different program.
    func isPortal(_ source: Int64) -> Bool {
        guard session, opener.isRunning, source > 0, let pid = pid_t(exactly: source) else { return false }
        if let sender { return !sender.isTerminated && sender.processIdentifier == pid }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "local.portalprobe.Portal",
              app.bundleURL?.resolvingSymlinksInPath().path == portal.resolvingSymlinksInPath().path
        else { return false }
        sender = app
        print("receiver sender matched",pid)
        return true
    }

    @objc func endTest() { NSApp.terminate(nil) }

    @objc func movementChanged() {
        titleDrag = nil
        print("receiver desktop allow moving",allowMove.state == .on)
    }

    // The full-display sender accepts only a foreground Receiver. Show the
    // recovery step in both the original window and its captured image.
    private func updateDesktopFocus() {
        guard mode == "desktop", let window else { return }
        let ready = NSApp.isActive && window.isKeyWindow
        guard desktopReady != ready else { return }
        desktopReady = ready
        if !ready { titleDrag = nil }
        heading.stringValue = ready ? "Try +10°, then drag the slider in the portal" :
            "Click the original Receiver to resume input"
        heading.textColor = ready ? .labelColor : .systemOrange
        print("receiver desktop focus",ready ? "ready" : "paused","host",CACurrentMediaTime())
    }

    func windowDidResignKey(_ notification: Notification) { updateDesktopFocus() }
    func windowDidBecomeKey(_ notification: Notification) { updateDesktopFocus() }
    func applicationDidBecomeActive(_ notification: Notification) { updateDesktopFocus() }
    func applicationDidResignActive(_ notification: Notification) { updateDesktopFocus() }

    // Queue only gestures beginning on our two opt-in controls. An AppKit
    // tracking loop may dequeue the drag and up inside the down handler.
    private func enqueue(_ input: DesktopInput) {
        let valid = NSApp.isActive && window.isKeyWindow && window.isOnActiveSpace
        if var move = titleDrag {
            guard valid, allowMove.state == .on, window.screen?.visibleFrame == move.area,
                  let origin = move.origin(input,window: window.windowNumber,frame: window.frame) else {
                titleDrag = nil
                print("receiver desktop move cancelled",input.number)
                return
            }
            if window.frame.origin != origin { window.setFrameOrigin(origin) }
            move.expected = window.frame
            titleDrag = input.phase == .up ? nil : move
            if input.phase == .up { print("receiver desktop move end",input.number,window.frame) }
            return
        }
        let local = valid ? input.local(window: window.windowNumber,frame: window.frame) : nil
        let p: CGPoint
        let type: NSEvent.EventType
        if input.phase == .down {
            if valid, pressed == nil, let area = window.screen?.visibleFrame,
               let move = ReceiverTitleDrag(input,window: window.windowNumber,frame: window.frame,
                    contentTop: window.contentLayoutRect.maxY,visible: area,enabled: allowMove.state == .on) {
                titleDrag = move
                print("receiver desktop move begin",input.number,window.frame)
                return
            }
            guard pressed == nil, let local,
                  controls.contains(where: { $0.convert($0.bounds,to: nil).contains(local) }) else {
                print("receiver desktop rejected down",input.number,"active",valid,
                      "local",local ?? .zero,"allowMove",allowMove.state == .on)
                return
            }
            p = local
            type = .leftMouseDown
        } else {
            guard let pressed, pressed.number == input.number else { return }
            p = local ?? pressed.point
            type = local == nil ? .leftMouseUp : input.type
        }
        guard let event = NSEvent.mouseEvent(with: type,location: p,modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,windowNumber: window.windowNumber,
            context: nil,eventNumber: input.number,clickCount: 1,pressure: type == .leftMouseUp ? 0 : 1)
        else { return }
        pressed = type == .leftMouseUp ? nil : (input.number,p)
        if queued.count >= 256 { print("receiver desktop queue stalled"); endTest(); return }
        queued.append(event)
        NSApp.postEvent(event,atStart: false)
    }

    func receiveMouse(_ event: NSEvent, dequeue: Bool) -> NSEvent {
        guard let window, let content = window.contentView,
              mode != "desktop" || event.windowNumber == window.windowNumber,
              [.mouseMoved,.leftMouseDown,.leftMouseDragged,.leftMouseUp].contains(event.type) else { return event }
        let cg = event.cgEvent
        let source = cg?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1
        let index = queued.firstIndex {
            $0 === event || ($0.timestamp == event.timestamp && $0.eventNumber == event.eventNumber &&
                $0.type == event.type && $0.windowNumber == event.windowNumber &&
                $0.locationInWindow == event.locationInWindow)
        }
        if dequeue, let index {
            // Discard any older drag samples coalesced by the event queue.
            queued.removeSubrange(...index)
        }
        let projected = index != nil ? event.locationInWindow : cg.map { window.convertPoint(fromScreen: $0.unflippedLocation) }
        var delivered = event
        if mode != "raw", event.type != .mouseMoved, let projected, index != nil || isPortal(source) {
            // A peek must return the same coordinates without advancing state.
            var next = drag
            delivered = next.process(event,projected: projected,window: window.windowNumber,
                                     content: content.convert(content.bounds,to: nil),
                                     controls: controls.map { $0.convert($0.bounds,to: nil) },
                                     active: NSApp.isActive && window.isKeyWindow && window.isOnActiveSpace,
                                     fromPipe: index != nil)
            if dequeue { drag = next }
        }
        guard dequeue, let kind = stats.dequeued(event,window: window.windowNumber,
                                                  inside: window.frame.contains(NSEvent.mouseLocation))
        else { return delivered }
        let p = delivered.locationInWindow
        let region = event.windowNumber != window.windowNumber ? "other" :
            slider.frame.contains(p) ? "slider" : text.frame.contains(p) ? "text" : "background"
        print("receiver queue",kind,event.eventNumber,"window",event.windowNumber,"sourcePID",source,
              "local",event.locationInWindow,"quartz",cg?.location ?? .zero,
              "projected",projected ?? .zero,"queuePoint",p,"region",region,
              "repaired",delivered !== event,"active",NSApp.isActive,"key",window.isKeyWindow,
              "cursorInside",window.frame.contains(NSEvent.mouseLocation),"host",CACurrentMediaTime())
        return delivered
    }

    @objc func sliderChanged() {
        let n = Int(slider.doubleValue.rounded())
        guard n != stats.slider else { return }
        stats.sliderAction(n)
        value.stringValue = String(n)
        print("receiver slider",n,"host",CACurrentMediaTime())
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        let range = text.selectedRange()
        stats.selectionChanged(range)
        print("receiver selection",range,"host",CACurrentMediaTime())
    }

    @objc func openPortal() {
        guard !session else { return }
        launch.isEnabled = false
        // Let the launch button's own tracking loop finish before counting.
        DispatchQueue.main.async { [self] in
            print("receiver direct",stats.summary)
            stats = Delivery(slider: Int(slider.doubleValue.rounded()),selection: text.selectedRange())
            session = true
            guide.stringValue = "Crop the blue box and press Return."
            let args = CommandLine.arguments
            opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            opener.arguments = ["-n","-W","--stdout",args[2],portal.path,"--args","reach",args[1],"events"]
            opener.terminationHandler = { process in
                DispatchQueue.main.async {
                    print("receiver launcher exit",process.terminationStatus)
                    NSApp.terminate(nil)
                }
            }
            print("receiver session begin",stats.summary,"host",CACurrentMediaTime())
            do { try opener.run() }
            catch { print("receiver launch failed",error); NSApp.terminate(nil) }
        }
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        print(session ? "receiver session end" : "receiver direct",stats.summary,
              "repaired",drag.repaired,"rejected",drag.rejected)
    }
}
