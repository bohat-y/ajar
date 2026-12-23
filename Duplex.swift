import AppKit
import MetalKit

// Two instances of this app run with different seats. Each is a source
// on one authenticated-by-ticket loopback connection and viewer on another.
@main
final class Duplex: NSObject, NSApplicationDelegate, NSWindowDelegate {
    enum Mode: String { case manual, bot, verify }
    private let seat: Seat, mode: Mode, directory: URL
    private let screen: NSScreen
    private let split: Bool
    private let started = CACurrentMediaTime()
    private let board = Board()
    private let meter = Capture()
    private let video: DuplexVideo
    private let renderer: Renderer
    private let outgoing = LocalLink(source: true)
    private var ticket: Rendezvous?
    private var incoming: LocalLink?
    private var share = BoardShare()
    private var viewing = true, ending = false
    private var received = 0, displayed = 0, sequence = 0
    private var latest: (Int,Frame)?
    private var fit: Fit?, angle: CGFloat
    private var pressed = false, inside = false
    private var lastDraw = 0.0, nextStep = 0.0, sentAt = 0.0
    private var stepsSent = 0, stepsSeen = 0
    private var verified = false, peerVerified = false
    private var worstReturn: CGFloat = 0
    private var window: NSPanel!
    private let shareLabel = NSTextField(labelWithString: "")
    private let viewLabel = NSTextField(labelWithString: "")
    private let revoke = NSButton()
    private let rotate = NSButton()
    private var scripted: Bool { mode == .verify || (mode == .bot && seat == .b) }

    static func main() {
        signal(SIGPIPE,SIG_IGN)
        setbuf(stdout,nil)
        let args = CommandLine.arguments
        guard args.count == 6, let seat = Seat(rawValue: args[1]), let mode = Mode(rawValue: args[2]),
              let index = Int(args[3]), CGMainDisplayID() != 0, NSScreen.screens.indices.contains(index)
        else { print("FAIL check SCREEN and SECOND with make host in a desktop session"); exit(2) }
        let app = NSApplication.shared
        do {
            let peer = try Duplex(seat,mode,NSScreen.screens[index],args[4] == "split",URL(fileURLWithPath: args[5]))
            app.setActivationPolicy(.accessory)
            app.delegate = peer
            withExtendedLifetime(peer) { app.run() }
        } catch { print("FAIL",error); exit(2) }
    }

    private init(_ seat: Seat, _ mode: Mode, _ screen: NSScreen, _ split: Bool, _ directory: URL) throws {
        self.seat = seat
        self.mode = mode
        self.screen = screen
        self.split = split
        self.directory = directory
        angle = seat.angle
        video = try DuplexVideo()
        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = Renderer(device,meter: meter,verify: mode == .verify)
        else { throw PeerError("need Metal and the portal shader library") }
        self.renderer = renderer
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("Duplex",seat.rawValue,mode.rawValue,"pid",getpid(),"screen",screen.frame,"scale",screen.backingScaleFactor)
        buildWindow()
        outgoing.onEnd = { [weak self] in self?.lostSource($0) }
        outgoing.onMessage = { [weak self] message,_ in try self?.sourceMessage(message) }
        outgoing.onJoin = { [weak self] in
            guard let self else { return }
            self.revoke.isEnabled = self.mode != .verify
            self.shareLabel.stringValue = "●   \(self.seat.rawValue)   Sharing with \(self.seat.other.rawValue)"
        }
        do {
            try outgoing.listen { [weak self] info in
                guard let self else { return }
                self.ticket = try Rendezvous(publish: info,at: self.path(self.seat))
            }
        } catch { fail(error); return }
        let timer = Timer(timeInterval: 1/30,repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer,forMode: .common)
    }

    private func path(_ id: Seat) -> String { directory.appendingPathComponent(id.rawValue+".ticket").path }

    private func tick() {
        guard !ending else { return }
        let now = CACurrentMediaTime()
        if mode == .verify && now-started > 30 { fail(PeerError("automated drag timed out")); return }
        if now-started > 12 && ((share.live && !outgoing.joined) || (viewing && !verified && incoming?.joined != true)) {
            fail(PeerError("peer did not join")); return
        }
        if incoming == nil, viewing, let other = try? Rendezvous.read(path(seat.other)) {
            guard other.session != outgoing.session else { fail(PeerError("duplicate session")); return }
            let link = LocalLink(source: false,session: other.session)
            incoming = link
            link.onEnd = { [weak self] in self?.lostView($0) }
            link.onMessage = { [weak self] in try self?.viewerMessage($0,$1) }
            link.connect(port: other.port)
        }
        if viewing, (displayed < received || fit == nil), now-lastDraw > 0.18 { draw(redraw: true) }
        if !scripted && pressed && NSEvent.pressedMouseButtons & 1 == 0 { cancelPointer() }
        board.ticks += 1
        board.needsDisplay = true
        guard outgoing.joined, let number = share.beginFrame(now: now) else { return }
        do {
            try video.encode(board,number: number,now: now) { [weak self] result in
                guard let self, self.share.live, !self.ending, self.outgoing.joined else { return }
                switch result {
                case .success(let (frame,data)): self.outgoing.send(.video(frame),video: data)
                case .failure(let error): self.fail(error)
                }
            }
        } catch { fail(error) }
    }

    private func sourceMessage(_ message: PeerMessage) throws {
        guard share.live, !ending else { return }
        switch message {
        case .presented(let n):
            guard share.acknowledge(n) else { throw PeerError("unexpected acknowledgement") }
        case .pointer(let event):
            let accepted = share.handle(event,at: CACurrentMediaTime(),localHeld: board.localHeld,pointer: &board.pointer)
            if !accepted {
                let reason = board.localHeld ? "localHeld" : share.gate.rejection?.rawValue ?? "unsupported"
                meter.count("rejected." + reason)
            }
            board.hover = share.hover
            board.needsDisplay = true
            if mode == .verify {
                guard accepted else { throw PeerError("scripted event rejected") }
                let error = try seat.other.markerError(board.pointer,phase: event.phase,index: stepsSeen)
                stepsSeen += 1
                print("source",seat.rawValue,stepsSeen,event.phase.rawValue,"errorPx",error)
            }
        default: throw PeerError("unexpected source message")
        }
    }

    private func viewerMessage(_ message: PeerMessage, _ body: Data) throws {
        guard viewing, !ending, !verified else { return }
        guard case .video(let frame) = message, received == displayed, frame.number == received+1,
              frame.points == grid.size, frame.width == Int(grid.width), frame.height == Int(grid.height)
        else { throw PeerError("unexpected board frame") }
        received = frame.number
        video.decode(frame,body) { [weak self] result in
            guard let self, !self.ending, self.viewing, !self.verified else { return }
            switch result {
            case .success(let image):
                self.meter.count("decoded")
                self.latest = (frame.number,image)
                self.draw(redraw: false)
            case .failure(let error): self.fail(error)
            }
        }
    }

    private func draw(redraw: Bool) {
        guard viewing, !ending, !verified, let (number,image) = latest else { return }
        let mapping = Fit(view: renderer.view.bounds.size,source: grid.size,angle: angle)
        lastDraw = CACurrentMediaTime()
        let step = stepsSent
        if mode == .verify && step > 0 { renderer.testPoint = seat.route[step-1].view }
        renderer.onPresent = { [weak self] _,presented,observation in
            guard let self, self.viewing, !self.ending, !self.verified,
                  self.angle == presented.angle, number >= self.displayed else { return }
            if self.fit == nil {
                let degrees = Int((self.angle*180 / .pi).rounded())
                self.viewLabel.stringValue = "Portal to \(self.seat.other.rawValue)   ·   \(degrees)°   ·   " +
                    (self.scripted ? "Automatic drag" : "Drag here")
                print("presenting",self.seat.other.rawValue,"degrees",degrees)
            }
            self.fit = presented
            guard number > self.displayed else { return }
            self.displayed = number
            self.incoming?.send(.presented(number))
            if self.scripted && step == self.stepsSent {
                do { try self.advance(presented,image.received,observation) }
                catch { self.fail(error) }
            }
        }
        renderer.show(image,image.rect,mapping,redraw: redraw)
    }

    // Only the guest pointer is scripted. It uses the actual presented fit,
    // the same wire sender and the same input gate as physical mouse input.
    private func advance(_ fit: Fit, _ timestamp: Double, _ observation: DragCheck.Observation?) throws {
        let now = CACurrentMediaTime()
        if nextStep == 0 { nextStep = now + 1 }
        guard now >= nextStep, timestamp > sentAt else { return }
        if stepsSent > 0 && mode == .verify {
            let step = seat.route[stepsSent-1]
            // Source coordinates are checked by the other process. Here only
            // the measured centroid and held/released ring on the drawable count.
            guard let observation, let error = DragCheck.returnedError(step: step,backing: 1,
                  observation: observation,fit: fit,expectedAngle: seat.angle), error <= 2
            else { throw PeerError("wrong returned marker or ring at step \(stepsSent)") }
            worstReturn = max(worstReturn,error)
            print("returned",seat.other.rawValue,stepsSent,"errorPx",error)
        }
        if stepsSent == seat.route.count {
            if mode == .verify {
                verified = true
                incoming?.send(.stop)
                finishIfReady()
                return
            }
            stepsSent = 0
        }
        let (phase,uv) = try seat.aim(stepsSent,through: fit)
        sendPointer(phase,uv)
        stepsSent += 1
        sentAt = now
        nextStep = now + (phase == .up ? 0.85 : 0.5)
    }

    private func sendPointer(_ phase: RemotePointer.Phase,_ uv: CGPoint) {
        guard viewing, !ending, incoming?.joined == true, displayed > 0 else { return }
        sequence += 1
        incoming?.send(.pointer(.init(frame: displayed,sequence: sequence,phase: phase,uv: uv,
                                     option: false,sent: CACurrentMediaTime())))
    }

    private func cancelPointer() {
        if inside || pressed { sendPointer(.cancel,.zero) }
        inside = false
        pressed = false
    }

    private func pointer(_ event: NSEvent, _ location: CGPoint?) {
        guard !scripted else { return }
        guard viewing, let fit, fit.angle == angle, let location, let uv = fit.inverse(location)
        else { cancelPointer(); return }
        inside = true
        switch event.type {
        case .mouseEntered,.mouseMoved: if !pressed { sendPointer(.hover,uv) }
        case .leftMouseDown: pressed = true; sendPointer(.down,uv)
        case .leftMouseDragged: if pressed { sendPointer(.drag,uv) }
        case .leftMouseUp: if pressed { pressed = false; sendPointer(.up,uv) }
        default: break
        }
    }

    private func turn(_ delta: CGFloat) {
        guard viewing, !scripted else { return }
        cancelPointer()
        angle += delta
        fit = nil
        draw(redraw: true)
    }

    @objc private func step() { turn(.pi/18) }

    @objc private func stopSharing() {
        guard share.live else { return }
        share.stop(&board.pointer)
        board.hover = nil
        shareLabel.stringValue = "Board \(seat.rawValue)   ·   Local only"
        revoke.isEnabled = false
        outgoing.send(.stop)
        print("stopped sharing",seat.rawValue,"viewing",viewing)
        finishIfReady()
    }

    private func lostSource(_ reason: String) {
        guard !ending, share.live else { return }
        if mode == .verify && reason == "peer stopped" && stepsSeen == seat.other.route.count {
            peerVerified = true
            share.stop(&board.pointer)
            finishIfReady()
        } else { disconnected(reason) }
    }

    private func lostView(_ reason: String) {
        guard !ending else { return }
        if mode == .verify && verified { finishIfReady(); return }
        guard mode != .verify && reason == "peer stopped" else { disconnected(reason); return }
        viewing = false
        latest = nil
        fit = nil
        renderer.view.isHidden = true
        rotate.isEnabled = false
        viewLabel.stringValue = "\(seat.other.rawValue) stopped sharing"
        print("peer stopped sharing","outbound remains active",share.live)
        finishIfReady()
    }

    private func finishIfReady() {
        // Let the remote source consume our Stop before closing our end.
        if mode == .verify && verified && peerVerified && incoming?.closed == true {
            print("PASS duplex",seat.rawValue,"source steps",stepsSeen,"returned steps",stepsSent,"max returned px",worstReturn)
            finish()
        } else if mode != .verify && !share.live && !viewing { finish() }
    }

    private func disconnected(_ reason: String) {
        if mode == .verify || !reason.contains("disconnected") { fail(PeerError(reason)) }
        else { print(reason); finish() }
    }

    private func fail(_ error: Error) { print("FAIL",seat.rawValue,error); finish() }

    @objc private func finish() {
        guard !ending else { return }
        ending = true
        print("end",seat.rawValue,"outbound",share.gate.displayed,"inbound",displayed,
              "pointersSent",sequence,"pointersReceived",share.gate.sequence,"rejected",share.rejected)
        meter.report(since: started)
        share.stop(&board.pointer)
        ticket = nil
        outgoing.finish("end")
        incoming?.finish("end")
        NSApp.terminate(nil)
    }

    func windowWillClose(_ notification: Notification) { finish() }
    func windowDidChangeOcclusionState(_ notification: Notification) {
        if !scripted && window?.occlusionState.contains(.visible) != true { cancelPointer() }
    }
}

private extension Duplex {
    func buildWindow() {
        let area = screen.visibleFrame
        let w: CGFloat = Seat.view.width + 24
        let boardHeight = min(325,max(115,area.height-515))
        let h = boardHeight + 462
        let x = split ? area.midX-w/2 : seat == .a ? max(area.minX,area.midX-w-8) : min(area.maxX-w,area.midX+8)
        let rect = CGRect(x: x.rounded(),y: (area.midY-h/2-12).rounded(),width: w,height: h)
        let panel = NSPanel(contentRect: rect,styleMask: [.titled,.closable,.nonactivatingPanel],
                            backing: .buffered,defer: false)
        window = panel
        panel.isReleasedWhenClosed = false
        panel.title = "Portal   /   \(seat.rawValue)" + (scripted ? "   ·   Automated" : "")
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.backgroundColor = NSColor(srgbRed: 0.075,green: 0.082,blue: 0.10,alpha: 1)
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.acceptsMouseMovedEvents = true
        panel.delegate = self
        let root = panel.contentView!
        func label(_ field: NSTextField,_ title: String,_ id: Seat,_ y: CGFloat) {
            field.frame = CGRect(x: 18,y: y+4,width: 290,height: 21)
            field.font = .systemFont(ofSize: 14,weight: .semibold)
            field.textColor = id == .a ? .systemTeal : .systemPurple.blended(withFraction: 0.5,of: .white)
            field.stringValue = title
            root.addSubview(field)
        }
        func button(_ item: NSButton,_ title: String,_ selector: Selector,_ x: CGFloat,_ y: CGFloat,_ width: CGFloat) {
            item.frame = CGRect(x: x,y: y,width: width,height: 32)
            item.title = title
            item.bezelStyle = .rounded
            item.target = self
            item.action = selector
            root.addSubview(item)
        }
        label(shareLabel,"Board \(seat.rawValue)   ·   Connecting",seat,h-39)
        label(viewLabel,"Waiting for board \(seat.other.rawValue)…",seat.other,378)
        button(revoke,"Stop sharing",#selector(stopSharing),305,h-39,124)
        revoke.isEnabled = false
        button(NSButton(),"End both",#selector(finish),431,h-39,104)
        button(rotate,"+10°",#selector(step),459,378,76)
        rotate.isEnabled = !scripted
        let boardWidth = boardHeight * grid.width/grid.height
        board.frame = CGRect(x: (w-boardWidth)/2,y: 418,width: boardWidth,height: boardHeight)
        board.bounds = grid
        board.peerName = seat.rawValue
        board.onLocalDown = { [weak self] in
            guard let self else { return }
            self.share.interrupt(&self.board.pointer)
            self.board.hover = nil
        }
        root.addSubview(board)
        renderer.view.frame = CGRect(origin: CGPoint(x: 12,y: 12),size: Seat.view)
        renderer.view.turn = { [weak self] in self?.turn($0) }
        renderer.view.appPointer = { [weak self] in self?.pointer($0,$1) }
        root.addSubview(renderer.view)
        panel.orderFrontRegardless()
    }
}
