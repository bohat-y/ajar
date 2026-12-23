import AppKit
import MetalKit

private final class ViewerBar: NSView {
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
}

private final class ViewerPanel: NSPanel {
    var editingAllowed = false
    override var canBecomeKey: Bool { editingAllowed || super.canBecomeKey }
}

private final class DecodeWorker {
    private let queue = DispatchQueue(label: "portal.decode",qos: .userInteractive)
    private var decoder: PortalDecoder?
    func decode(_ stamp: VideoStamp, _ body: Data, done: @escaping (Result<Frame,Error>) -> Void) {
        queue.async { [self] in
            let result = Result { () throws -> Frame in
                if decoder == nil { decoder = try PortalDecoder(stamp) }
                let pixel = try decoder!.decode(stamp,body)
                return Frame(pixel: pixel,received: stamp.received,
                    rect: CGRect(origin: .zero,size: stamp.points),backing: 1,scale: 1)
            }
            DispatchQueue.main.async { done(result) }
        }
    }
}

#if !PEER_SOURCE
@main
#endif
final class PortalViewer: NSObject, NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate {
    private let meter = Capture()
    private let worker = DecodeWorker()
    private let label = NSTextField(labelWithString: "Waiting for a shared crop…")
    private var link: LocalLink!
    private var renderer: Renderer!
    private var panel: NSPanel!
    private var initialPanelSize: CGSize?
    private let glow = ResizeGlow()
    private var latest: (Int,Frame)?
    private var angle: CGFloat = 0
    private var fit: Fit?
    private var received = 0, displayed = 0, sequence = 0
    private var holding = false, hovering = false, stopping = false
    private var missingButtonSince: Double?
    private var pendingHover: (uv: CGPoint, sent: Double, frame: Int)?
    private var hoverScheduled = false
    private var lastHover = -Double.infinity
    private var started = 0.0, lastDraw = 0.0
    private var timer: Timer?
    private var pair: LivePair?
    private var vm: VMInvite?
    private var videoView: VMVideoView?
    private var watch = VMDisplayWatch()
    private var drawAttempts = 0
    private var lastTrace = 0.0
    private let logStart = CACurrentMediaTime()
    private let logQueue = DispatchQueue(label: "portal.viewer.log")
    private var report: FileHandle?
    private var duplex: Bool { vm?.duplex == true }
    private var guest: Bool { duplex || Bundle.main.bundleIdentifier == "local.portalprobe.VMViewer" }
    private var other = "Host"
    private var grant: VMGrant?
    private let draft = NSTextField()
    private let insertButton = NSButton()
    private var edit = VMEditState()
    private let testButton = NSButton()
    private var testStarted: Double?
    private(set) var lastGesture: Double?
    private var level: VMLogLevel { vm?.logging ?? .info }
    private func note(_ line: String, _ detail: VMLogLevel = .info) {
        guard detail == .info || (detail == .debug && level.detailed) || level == .trace else { return }
        let ms = Int((CACurrentMediaTime()-logStart)*1000)
        if duplex { print("VM \(ms)ms [\(detail.rawValue)] incoming",line); return }
        guard let report else { return }
        let data = Data("\(ms)ms [\(detail.rawValue)] \(line)\n".utf8)
        logQueue.async { try? report.write(contentsOf: data) }
    }
    private var active = false
    private let focus = NSButton()
    var onReady: (() -> Void)?
    var onEnd: ((String) -> Void)?
    var connected: Bool { link?.joined == true }
    var hasImage: Bool { displayed > 0 }
    func windowNumber(covering point: CGPoint) -> Int? {
        guard let panel, panel.isVisible, panel.isOnActiveSpace, panel.frame.contains(point),
              panel.windowNumber > 0 else { return nil }
        return panel.windowNumber
    }

    var visibleFrame: CGRect? { panel?.isVisible == true ? panel.frame : nil }

    #if !PEER_SOURCE
    static func main() {
        signal(SIGPIPE,SIG_IGN)
        setbuf(stdout,nil)
        dup2(STDOUT_FILENO,STDERR_FILENO)
        guard CGMainDisplayID() != 0, !NSScreen.screens.isEmpty else { print("No Aqua display"); exit(2) }
        let app = NSApplication.shared
        let viewer = PortalViewer()
        app.setActivationPolicy(viewer.guest ? .regular : .accessory)
        app.delegate = viewer
        withExtendedLifetime(viewer) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if guest {
            NSApp.activate()
            let picker = NSOpenPanel()
            picker.title = "Portal • Join the host"
            picker.message = "Choose the matching Portal-XXXXXX.invite in VMShare. Connection, frame and gesture diagnostics go to that folder. Trace mode includes sampled portal coordinates."
            picker.prompt = "Join"
            picker.directoryURL = URL(fileURLWithPath: "/Volumes/My Shared Files/VMShare")
            guard picker.runModal() == .OK, let url = picker.url, let screen = NSScreen.screens.first
            else { NSApp.terminate(nil); return }
            do {
                let invite = try VMInvite.read(url)
                vm = invite
                let path = url.deletingLastPathComponent().appendingPathComponent("portal-viewer-\(UUID().uuidString).log")
                let fd = open(path.path,O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,0o600)
                if fd >= 0 { report = FileHandle(fileDescriptor: fd,closeOnDealloc: true) }
                note("joining \(invite.code) viewer=2 log=\(level.rawValue)")
                try connect(invite.ticket,screen: screen)
                label.stringValue = "Connecting to host \(invite.code)…"
                panel.orderFrontRegardless()
            } catch { stop("Open a fresh invitation from the host") }
            return
        }
        let args = CommandLine.arguments
        guard args.count == 3, args[1] == "viewer", let index = Int(args[2]), NSScreen.screens.indices.contains(index)
        else { stop("Need an Aqua display"); return }
        let root = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        do {
            let ticket = try Rendezvous.read(root.appendingPathComponent("logs/peer.ticket").path)
            try connect(ticket,screen: NSScreen.screens[index])
        } catch { stop("viewer setup failed \(error)") }
    }
    #endif

    // Both endpoints already own a connected LocalLink in VM duplex mode.
    // ShareProbe retains the transport callbacks, including disconnect.
    func attach(_ channel: LocalLink, invite: VMInvite, host: Bool, grant: VMGrant,
                screen: NSScreen, avoiding patch: CGRect, placement: LiveRectangle.Placement? = nil) throws {
        guard channel.joined, invite.duplex, channel.session == invite.ticket.session else {
            throw PeerError("viewer has no two-way session")
        }
        vm = invite
        other = host ? "Guest" : "Host"
        self.grant = grant
        angle = placement == nil ? (host ? -.pi/18 : .pi/18) : 0
        try prepare(screen,avoiding: patch)
        link = channel
        label.stringValue = "Waiting for \(other.lowercased()) video…"
        testButton.isEnabled = false
        if let placement {
            let header: CGFloat = grant == .control ? 80 : 40
            let rect = placement.panel(header: header)
            panel.setFrame(rect,display: false,animate: false)
            // Small selections still need room for controls. Leave any
            // extra area below/right of the original video until resized.
            renderer.view.frame = placement.viewport(header: header)
            initialPanelSize = rect.size
            note("anchored preview image=\(placement.image) panel=\(panel.frame)")
        }
        panel.orderFrontRegardless()
        note("attached peer=\(other) mode=\(grant.rawValue)")
    }

    private func prepare(_ screen: NSScreen, avoiding patch: CGRect? = nil) throws {
        guard link == nil, let device = MTLCreateSystemDefaultDevice(),
              let renderer = Renderer(device,meter: meter,verify: false)
        else { throw PeerError("need Metal and viewer shaders") }
        self.renderer = renderer
        note("screen \(screen.frame) scale \(screen.backingScaleFactor) GPU \(device.name)",.debug)
        print("peer viewer pid",getpid(),"display",screen.frame)
        configurePanel(screen,avoiding: patch)
    }

    func connect(_ ticket: LocalTicket, screen: NSScreen, pair: LivePair? = nil) throws {
        self.pair = pair
        angle = pair?.seat.angle ?? (guest ? .pi/18 : 0)
        try prepare(screen)
        let channel = LocalLink(source: false,session: ticket.session,vm: vm)
        link = channel
        channel.onEnd = { [weak self] in self?.stop($0) }
        channel.onJoin = { [weak self] in
            print("peer joined • waiting for source consent")
            if let self, let vm = self.vm {
                self.note("TLS joined • waiting for source")
                self.label.stringValue = "Connected \(vm.code) • select a region on the host"
            }
            self?.onReady?()
        }
        channel.onMessage = { [weak self] message,body in
            try self?.receive(message,body)
        }
        channel.connect(port: ticket.port)
    }

    func receive(_ message: PeerMessage, _ body: Data) throws {
        guard !stopping else { return }
        if case .editStatus(let seq,let status) = message, duplex, grant == .control {
            guard edit.receive(status,sequence: seq,now: CACurrentMediaTime()) else { return }
            note("editor \(status.rawValue) seq=\(seq)")
            switch status {
            case .caret: showEdit("Type here and press Return to insert once")
            case .selected: showEdit("Selection verified • click for a caret to type")
            case .moved: showEdit("Move verified • click in the editor to type")
            case .menuSent: showEdit("Menu requested • check the shared page")
            case .pressSent: showEdit("Press sent • check the page for a change")
            case .readOnly: showEdit("Selection only • editor does not allow insertion")
            case .inserted: showEdit("Insertion verified • click in the editor to type again")
            case .unverified: showEdit("Check the original editor before trying again")
            case .blocked: showEdit("Blocked • check window, focus and shared area")
            }
            return
        }
        if case .active(let value) = message, pair != nil, hasImage {
            if !value { cancel() }
            active = value
            updateTitle()
            return
        }
        guard case .video(let frame) = message, received == displayed, frame.number == received+1
        else { throw PeerError("unordered video") }
        received = frame.number
        if frame.number == 1 { note("first video bytes=\(body.count) points=\(frame.points)",.debug) }
        // Host and guest uptimes have different origins.
        let stamp = vm == nil ? frame : VideoStamp(number: frame.number,received: CACurrentMediaTime(),
            width: frame.width,height: frame.height,points: frame.points,sps: frame.sps,pps: frame.pps)
        worker.decode(stamp,body) { [weak self] result in self?.decoded(stamp,result) }
    }

    private func configurePanel(_ screen: NSScreen, avoiding patch: CGRect?) {
        let area = screen.visibleFrame
        let rect = patch.map { VMExchange.viewerFrame(in: area,avoiding: $0) } ??
            pair?.viewerFrame(in: area) ?? CGRect(x: area.maxX-692,y: area.midY-210,width: 680,height: 420)
        let w = ViewerPanel(contentRect: rect,styleMask: [.borderless,.nonactivatingPanel,.resizable],
                        backing: .buffered,defer: false)
        w.editingAllowed = grant == .control
        w.isFloatingPanel = true
        w.level = .floating
        w.hidesOnDeactivate = false
        w.becomesKeyOnlyIfNeeded = true
        w.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        w.contentMinSize = CGSize(width: duplex ? 500 : 440,height: 240)
        w.acceptsMouseMovedEvents = true
        let header: CGFloat = grant == .control ? 80 : 40
        let content = w.contentView!
        let bar = ViewerBar(frame: CGRect(x: 0,y: rect.height-40,width: rect.width,height: 40))
        bar.autoresizingMask = [.width,.minYMargin]
        label.frame = CGRect(x: 14,y: 10,width: rect.width-(duplex ? 320 : pair == nil ? 200 : 290),height: 20)
        label.autoresizingMask = .width
        label.textColor = .systemTeal
        label.font = .systemFont(ofSize: 13,weight: .medium)
        let rotate = NSButton(title: "+10°",target: self,action: #selector(step))
        let stop = NSButton(title: pair == nil && !duplex ? "Stop" : "End both",target: self,action: #selector(finish))
        rotate.frame = CGRect(x: rect.width-178,y: 4,width: 78,height: 32)
        stop.frame = CGRect(x: rect.width-96,y: 4,width: 88,height: 32)
        if duplex {
            testButton.title = "Test pointer"
            testButton.target = self
            testButton.action = #selector(toggleTest)
            testButton.bezelStyle = .rounded
            testButton.frame = CGRect(x: rect.width-296,y: 4,width: 116,height: 32)
            testButton.autoresizingMask = .minXMargin
            testButton.toolTip = "Send hover only for 15 seconds. Manual input takes over."
            bar.addSubview(testButton)
        }
        if pair != nil {
            focus.title = "Focus"
            focus.target = self
            focus.action = #selector(requestFocus)
            focus.bezelStyle = .rounded
            focus.frame = CGRect(x: rect.width-266,y: 4,width: 84,height: 32)
            focus.autoresizingMask = .minXMargin
            bar.addSubview(focus)
        }
        rotate.autoresizingMask = .minXMargin
        stop.autoresizingMask = .minXMargin
        for item in [label,rotate,stop] { bar.addSubview(item) }
        let view = renderer.view
        if grant == .control {
            draft.frame = CGRect(x: 12,y: rect.height-72,width: rect.width-122,height: 26)
            draft.autoresizingMask = [.width,.minYMargin]
            draft.usesSingleLineMode = true
            draft.isEditable = true
            draft.isSelectable = true
            draft.delegate = self
            insertButton.title = "Insert"
            insertButton.bezelStyle = .rounded
            insertButton.target = self
            insertButton.action = #selector(commitDraft)
            insertButton.frame = CGRect(x: rect.width-104,y: rect.height-74,width: 96,height: 30)
            insertButton.autoresizingMask = [.minXMargin,.minYMargin]
            content.addSubview(draft)
            content.addSubview(insertButton)
            showEdit("Click a letter in a shared editor to enable typing")
        }
        view.frame = CGRect(x: 0,y: 0,width: rect.width,height: rect.height-header)
        view.autoresizingMask = [.width,.height]
        view.turn = { [weak self] in self?.turn($0) }
        view.appPointer = { [weak self] in self?.pointer($0,$1) }
        content.addSubview(view)
        content.addSubview(bar)
        w.delegate = self
        panel = w
        // Retry static frames as well. If the VM reports no usable drawable
        // presentation after two retries, move that same buffer to AVFoundation.
        let timer = Timer(timeInterval: 0.1,repeats: true) { [weak self] _ in
            guard let self, !self.stopping, self.latest != nil else { return }
            // AppKit may still have the release queued after a VM stall.
            if self.holding && NSEvent.pressedMouseButtons & 1 == 0 {
                let now = CACurrentMediaTime()
                if let since = self.missingButtonSince {
                    if now-since >= 0.25 { self.cancel() }
                } else { self.missingButtonSince = now }
            } else { self.missingButtonSince = nil }
            if let expiry = self.edit.expires, CACurrentMediaTime() >= expiry {
                self.edit.reset()
                self.showEdit("Caret expired • click in the editor again")
            }
            self.tickTest()
            if self.guest, self.videoView == nil,
               self.watch.needsFallback(now: CACurrentMediaTime(),visible: self.canDisplay) {
                self.note("no usable Metal presentation after \(self.drawAttempts) attempts • switching to video layer")
                self.cancel()
                self.fit = nil
                self.videoView = VMVideoView(over: self.renderer.view)
                self.draw(redraw: true)
            } else if self.fit == nil || self.received != self.displayed,
               CACurrentMediaTime()-self.lastDraw > 0.15 { self.draw(redraw: true) }
        }
        self.timer = timer
        RunLoop.main.add(timer,forMode: .common)
    }

    private func decoded(_ stamp: VideoStamp, _ result: Result<Frame,Error>) {
        guard !stopping else { return }
        switch result {
        case .failure(let error): stop("decode failed \(error)")
        case .success(let frame):
            if started == 0 {
                started = stamp.received
                print("peer decoded BGRA",frame.size,"points",stamp.points)
                note("decoded \(stamp.width)x\(stamp.height) pixels")
                panel.orderFrontRegardless()
            }
            latest = (stamp.number,frame)
            drawAttempts = 0
            meter.count("decoded")
            draw(redraw: false)
        }
    }

    private var canDisplay: Bool {
        panel.isVisible && panel.isOnActiveSpace && panel.occlusionState.contains(.visible) &&
            !renderer.view.isHidden && !renderer.view.bounds.isEmpty
    }

    private func draw(redraw: Bool) {
        guard !stopping, let (number,image) = latest else { return }
        lastDraw = CACurrentMediaTime()
        let mapping = Fit(view: renderer.view.bounds.size,source: image.rect.size,angle: angle)
        drawAttempts += 1
        if guest {
            watch.submitted(now: lastDraw)
            if level.detailed && (number == 1 || drawAttempts > 1) {
                note("draw frame=\(number) try=\(drawAttempts) visible=\(canDisplay) onSpace=\(panel.isOnActiveSpace) occlusion=\(panel.occlusionState.rawValue) view=\(mapping.view) drawable=\(renderer.view.drawableSize)",.debug)
                if let videoView { note(videoView.statusSummary,.debug) }
            }
        }
        if let videoView {
            videoView.show(image,number: number,fit: mapping,ready: { [weak self] in
                self?.accept(number,mapping,metal: false)
            },failed: { [weak self] in self?.stop($0) })
            return
        }
        renderer.diagnostic = nil
        if guest && level.detailed && (number == 1 || drawAttempts > 1) {
            renderer.diagnostic = { [weak self] message in
                self?.note("Metal frame=\(number) \(message)",.debug)
            }
        }
        renderer.onPresent = { [weak self] _,presented,_ in self?.accept(number,presented,metal: true) }
        renderer.show(image,CGRect(origin: .zero,size: image.size),mapping,redraw: redraw)
    }

    private func accept(_ number: Int, _ mapping: Fit, metal: Bool) {
        guard !stopping, number == latest?.0, number == received,
              metal == (videoView == nil) else { return }
        guard mapping.angle == angle, mapping.view == renderer.view.bounds.size, !guest || canDisplay else {
            note("ignored callback frame=\(number) visible=\(canDisplay) angleMatch=\(mapping.angle == angle) sizeMatch=\(mapping.view == renderer.view.bounds.size)",.debug)
            return
        }
        watch.accepted()
        if fit == nil {
            updateTitle()
            print("peer presenting",number,"degrees",Int((angle*180 / .pi).rounded()),"view",mapping.view)
        }
        fit = mapping
        guard number > displayed else { return }
        displayed = number
        if duplex && number == 1 {
            testButton.isEnabled = true
        }
        // Existing wire name. In VM mode this is a flow-control acknowledgement.
        // Only Renderer records actual Metal presentation times.
        link.send(.presented(number))
        if number == 1 || number.isMultiple(of: 60) {
            note("\(metal ? "Metal presented" : "video layer ready") frame=\(number) events=\(sequence)")
        }
        if number == 1 { onReady?() }
        if number.isMultiple(of: 120) { meter.report(since: started) }
    }

    private func updateTitle() {
        let degrees = Int((angle*180 / .pi).rounded())
        if let vm {
            if let grant {
                let full = "\(other) \(degrees)° • \(grant.instruction)"
                label.stringValue = label.frame.width < 225 && grant == .control ? "\(other) • Click / ⌥ move" : full
                label.toolTip = grant == .control && link?.interactivePreview == true ? full + " • Right-click for Safari menus" : full
                label.textColor = grant == .pointer ? .systemOrange : .systemTeal
            } else {
                label.stringValue = "\(other) \(vm.code)  \(degrees)°   •   \(videoView == nil ? "Metal" : "Video")   •   ⌥ drag if approved"
            }
            note("viewer degrees \(degrees)")
        } else if let pair {
            label.stringValue = "\(pair.seat.rawValue) → \(pair.seat.other.app)  \(degrees)°  •  " +
                (active ? "Active" : "Preview")
            label.textColor = active ? .systemGreen : .systemOrange
            focus.isEnabled = !active
        } else {
            label.stringValue = "● Local viewer   \(degrees)°   •   ⌥ drag to move source"
        }
    }

    @objc private func requestFocus() {
        guard pair != nil, !active, !holding, fit != nil else { return }
        cancel()
        emit(.focus)
    }

    private func showEdit(_ hint: String) {
        guard grant == .control else { return }
        if !edit.enabled { draft.abortEditing(); draft.stringValue = "" }
        draft.placeholderString = hint
        draft.isEnabled = edit.enabled
        insertButton.isEnabled = edit.enabled
    }

    // Only an explicit Return in this field or the Insert button sends text.
    // Leaving the field, typing elsewhere and other keys never send a line.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === draft, selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        commitDraft()
        return true
    }

    @objc private func commitDraft() {
        guard grant == .control, !stopping, !holding, canDisplay, fit != nil, link?.joined == true else { return }
        let text = draft.currentEditor()?.string ?? draft.stringValue
        guard let insertion = edit.prepare(text,sequence: sequence+1,now: CACurrentMediaTime()) else {
            NSSound.beep()
            label.stringValue = "Enter one line • 1–256 UTF-8 bytes"
            return
        }
        showEdit("Sent • check the original editor")
        updateTitle()
        emit(.insert,insertion: insertion)
    }

    // Keep hover traffic from queueing behind video on a slow VM. A
    // press, drag, release or cancellation always supersedes the queued hover.
    private func hover(_ uv: CGPoint, age: Double) {
        let now = CACurrentMediaTime()
        let delay = 1.0/30-(now-lastHover)
        if delay <= 0 {
            lastHover = now
            emit(.hover,uv: uv,age: age)
            return
        }
        pendingHover = (uv,now-max(0,age),displayed)
        guard !hoverScheduled else { return }
        hoverScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now()+delay) { [weak self] in
            guard let self else { return }
            self.hoverScheduled = false
            guard let event = self.pendingHover else { return }
            self.pendingHover = nil
            let now = CACurrentMediaTime()
            guard !self.holding, self.hovering, self.displayed == event.frame, now-event.sent < 0.25 else { return }
            self.lastHover = now
            self.emit(.hover,uv: event.uv,age: now-event.sent)
        }
    }

    private func emit(_ phase: RemotePointer.Phase, uv: CGPoint = .zero, option: Bool = false,
                      age: Double = 0, insertion: VMInsertion? = nil) {
        pendingHover = nil
        guard !stopping, link?.joined == true, displayed > 0 else { return }
        sequence += 1
        if grant == .control {
            if phase == .down {
                edit.reset()
                showEdit(option ? "Drag to move the window live" : "Click in a shared editor to type")
            }
            if phase == .context { showEdit("Requesting context menu…") }
            if phase == .up || phase == .context { edit.released(sequence) }
        }
        if grant == .pointer && phase == .down { label.stringValue = "\(other) allowed pointer only" }
        let now = CACurrentMediaTime()
        if duplex && phase != .cancel { lastGesture = now }
        if level == .trace && (phase == .up || phase == .down || now-lastTrace >= 0.1) {
            note("pointer \(sequence) \(phase.rawValue) frame=\(displayed) uv=\(uv) angle=\(angle*180 / .pi)",.trace)
            lastTrace = now
        }
        if phase == .down || phase == .up || phase == .context {
            note("event \(phase.rawValue) \(sequence) option \(option) frame \(displayed) queuedMs=\(Int(max(0,age)*1000))")
        }
        if let pair, phase == .down || phase == .up {
            print("live gesture to",pair.seat.other.app,phase.rawValue,"sequence",sequence,
                  "frame",displayed,"viewer degrees",angle*180 / .pi)
        }
        link.send(.pointer(.init(frame: displayed,sequence: sequence,phase: phase,uv: uv,
                                 option: option,sent: CACurrentMediaTime()-max(0,age),insertion: insertion,
                                 wantsPressReceipt: grant == .control && phase == .up ? true : nil)))
        meter.count("sent." + phase.rawValue)
    }

    @objc private func toggleTest() {
        guard duplex, hasImage, !holding, !stopping else { return }
        if testStarted != nil { cancel(); return }
        cancel()
        testStarted = CACurrentMediaTime()
        testButton.title = "Stop test"
        note("15s hover test started")
    }

    private func tickTest() {
        guard let testStarted else { return }
        let elapsed = CACurrentMediaTime()-testStarted
        guard canDisplay, let fit, let uv = VMExchange.testPoint(elapsed: elapsed,fit: fit) else {
            cancel()
            return
        }
        hovering = true
        emit(.hover,uv: uv)
    }

    private func cancel() {
        if testStarted != nil {
            testStarted = nil
            testButton.title = "Test pointer"
            note("hover test ended")
        }
        if holding || hovering { emit(.cancel) }
        holding = false
        hovering = false
    }

    private func pointer(_ event: NSEvent, _ location: CGPoint?) {
        if testStarted != nil { cancel() }
        guard let fit, fit.angle == angle, fit.view == renderer.view.bounds.size,
              panel.isOnActiveSpace, panel.occlusionState.contains(.visible),
              let location, let uv = fit.inverse(location) else { cancel(); return }
        if pair != nil && !active && event.type != .mouseMoved && event.type != .mouseEntered {
            cancel()
            return
        }
        let phase: RemotePointer.Phase
        switch event.type {
        case .mouseEntered,.mouseMoved: guard !holding else { return }; phase = .hover
        case .rightMouseDown:
            guard !holding, !event.modifierFlags.contains(.option), grant == .control, link?.interactivePreview == true else { return }
            phase = .context
        case .leftMouseDown: guard !holding else { cancel(); return }; missingButtonSince = nil; holding = true; phase = .down
        case .leftMouseDragged: guard holding else { return }; phase = .drag
        case .leftMouseUp: guard holding else { return }; holding = false; phase = .up
        default: return
        }
        hovering = true
        let age = ProcessInfo.processInfo.systemUptime-event.timestamp
        if duplex && phase == .hover { hover(uv,age: age) }
        else { emit(phase,uv: uv,option: event.modifierFlags.contains(.option),age: age) }
    }

    private func turn(_ delta: CGFloat) {
        cancel()
        edit.reset()
        showEdit("Click in the editor to type")
        fit = nil
        angle += delta
        draw(redraw: true)
    }
    func windowDidResize(_ notification: Notification) {
        if let initialPanelSize, panel.frame.size != initialPanelSize {
            self.initialPanelSize = nil
            let header: CGFloat = grant == .control ? 80 : 40
            renderer.view.frame = CGRect(x: 0,y: 0,width: panel.frame.width,height: panel.frame.height-header)
            videoView?.frame = renderer.view.frame
        }
        if duplex, hasImage, !stopping { glow.track(renderer.view.frame,in: panel) }
        turn(0)
    }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if panel?.occlusionState.contains(.visible) != true {
            cancel()
            edit.reset()
            showEdit("Click in the editor to type")
        }
        else { draw(redraw: true) }
    }
    @objc private func step() { turn(.pi/18) }
    @objc private func finish() { stop("viewer stop") }
    func stop(_ message: String) {
        guard !stopping else { return }
        stopping = true
        glow.stop()
        edit.reset()
        showEdit("")
        timer?.invalidate()
        note("ended reason=\(message) received=\(received) acknowledged=\(displayed) events=\(sequence) path=\(videoView == nil ? "Metal" : "video")")
        if let file = report { report = nil; logQueue.async { try? file.close() } }
        print(message,"displayed",displayed,"events",sequence)
        if !duplex { link?.finish("viewer stopped") }
        latest = nil
        panel?.orderOut(nil)
        if started > 0 {
            print(guest ? "VM timing from guest packet receipt to drawable" :
                  "peer timing from source SCK callback to viewer drawable • common host clock")
            meter.report(since: started)
        }
        if let onEnd { onEnd(message) }
        else if pair == nil && !duplex {
            if guest && message != "viewer stop" && !hasImage {
                let alert = NSAlert()
                alert.messageText = "Portal could not start"
                alert.informativeText = message
                alert.runModal()
            }
            NSApp.terminate(nil)
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        if guest {
            if !stopping { note("viewer quit acknowledged=\(displayed) events=\(sequence)") }
            logQueue.sync { try? report?.close() }
        }
        link?.onEnd = nil
        link?.finish("viewer quit")
    }
}
