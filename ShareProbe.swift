import AppKit
import MetalKit
import ScreenCaptureKit

private final class CropWorker {
    private let queue = DispatchQueue(label: "portal.encode",qos: .userInteractive)
    private var cropper: MetalCrop?

    func encode(_ frame: Frame, pixels: CGRect, number: Int, points: CGSize,
                done: @escaping (Result<(VideoStamp,Data),Error>) -> Void) {
        queue.async { [self] in
            let result = Result { () throws -> (VideoStamp,Data) in
                if cropper == nil {
                    guard let device = MTLCreateSystemDefaultDevice() else { throw PeerError("no GPU") }
                    cropper = try MetalCrop(device,crop: pixels)
                }
                return try cropper!.encode(frame,crop: pixels,number: number,points: points)
            }
            DispatchQueue.main.async { done(result) }
        }
    }
}

// Reuse the audited picker, SCWindow stream, target validation, AX actions
// and cursor overlay. No local mirror, no event posting and no input until
// the viewer acknowledges its first presented frame.
final class ShareProbe: Probe {
    private var link = LocalLink(source: true)
    private var vm: VMRegion?
    private var pickers: [Cover] = []
    private var guest: Bool { args[1] == "vm-join" }
    private var duplex: Bool { guest || args[1] == "vm-duplex" }
    private var allDisplays: Bool { args[1].hasPrefix("vm-") && args[2] == "auto" }
    private var exchange = VMExchange()
    private var shareButton: NSButton?
    private var reportedOverlap = false
    private var waitingForScreen = false
    private var idleRefresh = VMIdleRefresh()
    private var loggedRefresh = false
    override var excludeUTM: Bool { vm != nil && !guest }
    override var display: Bool { vm != nil }
    override var reaching: Bool { vm == nil }
    private var ticket: Rendezvous?
    private var pair: LivePair?
    private var viewer: PortalViewer?
    private var performance: VMPerformance?
    private var drawing: LiveDrawing?
    private var drawingViewer: DrawingViewer?
    private var armed = false
    private var lastActive: Bool?
    private var joinTimer: Timer?
    private let worker = CropWorker()
    private var gate = InputGate()
    private var lastDropLog = -Double.infinity
    private var waitingForPresentation = false
    private var latest: (Frame,CGRect)?
    private var viewerLaunch: Process?
    private var sent = 0, bytes = 0
    private var lastReport = 0.0
    private var firstPixelRect: CGRect?
    var invitationDirectory: URL?
    private let build = Bundle.main.bundleURL.deletingLastPathComponent()
    private var logs: URL { build.deletingLastPathComponent().appendingPathComponent("logs") }

    override var sharing: Bool { true }
    override var requiredProfile: AppProfile? {
        guard let pair else { return nil }
        return pair.seat == .a ? .safari : .textEdit
    }
    override var incomingFrame: CGRect? { viewer?.visibleFrame }
    override var aligned: Bool {
        guard !stopping, !waitingForScreen, link.joined, gate.displayed > 0 else { return false }
        return gate.pending.map { CACurrentMediaTime()-$0 < 0.5 } ?? true
    }

    override func applicationDidFinishLaunching(_ notification: Notification) {
        startSession()
    }

    func startSession() {
        pair = LivePair(args)
        guard (pair != nil || (args.count == 3 && args[1] != "duplex-live") ||
               (args.count == 4 && ["vm-source","vm-duplex"].contains(args[1]))),
              let index = allDisplays ? NSScreen.screens.firstIndex(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? 0 : Int(args[2]),
              NSScreen.screens.indices.contains(index),
              MTLCreateSystemDefaultDevice() != nil else { stop("Need a display and Metal"); return }
        screen = NSScreen.screens[index]
        if args[1].hasPrefix("vm-") {
            do {
                let invite: VMInvite
                if guest {
                    guard let ticket = try VMGuest.join() else { NSApp.terminate(nil); return }
                    invite = ticket
                } else {
                    let level = args.count == 4 ? VMLogLevel(rawValue: args[3]) ?? .info : .info
                    invite = try VMInvite.fresh(logging: level,duplex: duplex)
                }
                let region = VMRegion(invite: invite)
                region.moveLive = { [weak self] in
                    guard let self, self.aligned, !self.duplex || self.exchange.sharing else { return false }
                    return self.meter.responsive(at: CACurrentMediaTime())
                }
                vm = region
                link = LocalLink(source: !guest,vm: invite)
                region.viewerAt = { [weak self] point in self?.viewer?.windowNumber(covering: point) }
                region.debug("initial display=\(index) mode=\(args[2]) displays=\(NSScreen.screens.count)")
                NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                    object: nil,queue: .main) { [weak self] _ in
                    guard let self, !self.stopping else { return }
                    self.vm?.debug("host Space changed • selecting=\(!self.pickers.isEmpty) sharing=\(self.stream != nil)")
                    if self.armed || self.drawing?.live == true {
                        self.armed = false
                        self.drawing?.stop()
                        self.drawHint("Space changed • preview stopped • L arms the next drag")
                    }
                }
            } catch {
                if guest { VMGuest.showError("\(error)\nAsk the host to create a fresh invitation.") }
                stop("VM invitation failed"); return
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                object: nil,queue: .main) { [weak self] _ in
            self?.endSession("display layout changed")
        }
        if pair == nil && vm == nil { NSApp.activate() }
        DispatchQueue.main.async { [self] in
            if vm != nil {
                guard ReachAccess.check("VM setup").capture else { stop("VM requires screen capture access"); return }
            } else if let pair {
                print("live seat",pair.seat.rawValue,"source",pair.seat.app,"viewing",pair.seat.other.app)
                guard requiredAccess("setup") == nil else {
                    stop("Access unavailable • check this signed copy with make loopback")
                    return
                }
            } else if !prepareReach() { stop("setup cancelled"); return }
            showPanel()
            link.onEnd = { [weak self] in self?.endSession($0) }
            link.onJoin = { [weak self] in
                guard let self, !self.stopping else { return }
                if self.pair != nil { self.pickerIfReady(); return }
                print("peer viewer joined • waiting for user selection")
                self.vm?.retire()
                self.panel?.orderOut(nil)
                self.select()
            }
            link.onMessage = { [weak self] message,body in
                guard let self else { return }
                if self.duplex { try self.handleExchange(message,body) }
                else { try self.handle(message) }
            }
            if guest, let vm {
                label.stringValue = "Joining host \(vm.invite.code)…"
                link.connect(port: vm.invite.ticket.port)
                return
            }
            do {
                try link.listen { [weak self] info in
                    guard let self, !self.stopping else { return }
                    if let vm = self.vm {
                        try vm.publish(info,in: self.invitationDirectory ?? self.build.appendingPathComponent("VMShare"))
                        self.label.stringValue = "Open Portal-\(vm.invite.code).invite in " + (self.duplex ? VMGuest.appName : "VMViewer")
                        DispatchQueue.main.asyncAfter(deadline: .now()+180) { [weak self] in
                            guard let self, !self.link.joined else { return }
                            self.stop("VM invitation expired")
                        }
                        return
                    }
                    if let pair = self.pair {
                        self.ticket = try Rendezvous(publish: info,at: self.logs.appendingPathComponent(pair.ticket(pair.seat)).path)
                        self.joinOtherSeat(pair)
                        return
                    }
                    self.ticket = try Rendezvous(publish: info,at: self.logs.appendingPathComponent("peer.ticket").path)
                    print("peer listening on IPv4 loopback • run make viewer")
                    if self.args[1] == "loopback" { try self.launchViewer() }
                }
            } catch {
                #if AJAR
                VMGuest.showError("Check the UTM network and the selected shared folder.\n\(error)")
                #endif
                stop("listener error \(error)")
            }
        }
    }

    override func select() {
        guard let vm else { super.select(); return }
        meter.logTransitions = vm.invite.logging == .trace
        performance = VMPerformance()
        let peer = guest ? "host" : "VM"
        let roles = vm.invite.drawingRoles(guest: guest,negotiated: link.liveDrawing)
        if duplex { print("VM drawing capabilities send=\(roles.send) receive=\(roles.receive) interactive=\(link.interactivePreview) continuous=\(link.continuousPreview)") }
        if roles.receive { drawingViewer = DrawingViewer(link,peer: guest ? "Host" : "VM") }
        if roles.send {
            drawing = LiveDrawing(link,excludeUTM: excludeUTM)
            drawing?.onFailure = { [weak self] _ in
                if self?.exchange.waiting != nil {
                    self?.label.stringValue = "Preview stopped • waiting for other Mac"
                } else { self?.drawHint("Live preview stopped • check logs • draw privately or press L to retry") }
            }
        }
        // Put the picker on the visible Spaces before taking keyboard focus.
        // The display under the pointer can change while the VM connects.
        if allDisplays, let current = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) {
            screen = current
        }
        for (index,display) in NSScreen.screens.enumerated() where allDisplays || display == screen {
            let w = Cover(contentRect: display.frame,styleMask: .borderless,backing: .buffered,defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
            let view = Selection(frame: CGRect(origin: .zero,size: display.frame.size))
            let hint = duplex ? "Draw a screen area with TextEdit or Safari" : "Draw here"
            let caption = "\(guest ? "Guest" : "Host") \(vm.invite.code) • Display \(index) • \(hint) • " +
                (guest ? "apps behind the portal are included" : "apps behind UTM are included") + " • Esc cancels"
            let behind = guest ? "includes content behind Portal" : "includes content behind UTM"
            view.caption = drawing == nil ? caption : "L shares the next drag live with \(peer) • normal drag stays private • \(behind) • Esc cancels"
            if drawing != nil {
                view.toggleLive = { [weak self,weak view] in
                    guard let self, let view else { return }
                    if self.drawing?.live == true {
                        self.drawing?.stop()
                        self.armed = false
                    } else if view.start == nil { self.armed.toggle() }
                    else {
                        self.drawHint("Private selection • release, then press L before the next drag")
                        print("VM drawing L ignored during private drag")
                        return
                    }
                    if self.armed { self.drawing?.prepare(on: self.screen) }
                    else { self.drawing?.releasePreparation() }
                    print("VM drawing armed=\(self.armed)")
                    self.drawHint(self.armed ? "LIVE ARMED • next drag streams immediately to \(peer) • \(behind) • L disarms • Esc cancels" :
                        "Private selection • L to share next drag live • Esc cancels")
                }
                view.changed = { [weak self,weak w] rect in
                    guard let self, self.cover === w else { return }
                    self.drawingViewer?.picking(rect)
                    self.drawing?.update(rect)
                }
            }
            view.started = { [weak self,weak w] in
                guard let self, let w else { return }
                self.drawing?.stop()
                self.drawingViewer?.picking(.zero)
                for other in self.pickers where other != w {
                    if let v = other.contentView as? Selection {
                        v.box = .zero
                        v.clearChoices()
                        v.windowOutline = nil
                        v.caption = "Draw here to switch displays • Esc cancels"
                        v.needsDisplay = true
                    }
                }
                self.screen = display
                self.cover = w
                if self.armed {
                    self.armed = false
                    self.drawing?.begin(on: display)
                    self.drawHint("● LIVE TO \(peer.uppercased()) • drag to resize • L stops preview • Esc ends session")
                } else if self.drawing != nil {
                    (w.contentView as? Selection)?.caption = "Private selection • L to share next drag live • Esc cancels"
                }
                w.makeKeyAndOrderFront(nil)
                w.makeFirstResponder(w.contentView)
                print("VM picker display=\(index) frame=\(display.frame) visible=\(display.visibleFrame) scale=\(display.backingScaleFactor)")
            }
            view.finish = { [weak self,weak w] rect in
                guard let self, let w, self.cover === w else { return }
                self.choose(rect)
            }
            view.approveMove = { [weak self,weak w] in
                guard let self, let w, self.cover === w else { return }
                self.confirmVM(.move)
            }
            view.approveText = { [weak self,weak w] in
                guard let self, let w, self.cover === w else { return }
                self.confirmVM(.text)
            }
            if duplex {
                view.approveControl = { [weak self,weak w] in
                    guard let self, let w, self.cover === w else { return }
                    self.confirmVM(.control)
                }
            }
            w.contentView = view
            pickers.append(w)
            w.orderFrontRegardless()
            w.makeFirstResponder(view)
            if display == screen { cover = w }
        }
        NSApp.activate()
        cover?.makeKeyAndOrderFront(nil)
        if let cover { cover.makeFirstResponder(cover.contentView) }
        // Guest capture setup took several seconds on the first drag.
        // Overlap it with picking, before any pixels have been requested.
        if guest { drawing?.prepare(on: screen) }
    }

    private func drawHint(_ text: String) {
        for picker in pickers {
            guard let view = picker.contentView as? Selection else { continue }
            view.caption = text
            view.needsDisplay = true
        }
    }

    override func choose(_ manual: CGRect?) {
        guard let vm, let view = cover?.contentView as? Selection else { super.choose(manual); return }
        if let manual {
            let rounded = drawing?.live == true ? LiveRectangle.crop(manual,in: screen.frame,scale: screen.backingScaleFactor) : nil
            let rect = rounded.map { VMRegion.hostBounds($0,display: screen.frame) } ?? manual
            let (caption,outline) = vm.pick(rect,screen: screen)
            if duplex {
                let frames = vm.controlWindows.compactMap { view.window?.convertFromScreen($0.frame) }
                view.showChoices(scope: vm.controlScope,windows: frames,webPress: vm.offersWebPress)
                print("VM picker choices • control windows=\(frames.count) • C control, P pointer")
            }
            view.caption = caption
            if drawing?.live == true {
                if rounded != nil {
                    view.caption = "● LIVE TO \(guest ? "HOST" : "VM") • L stops preview • C or P confirms • redraw privately • Esc cancels"
                } else {
                    drawing?.stop()
                    view.caption = "Preview stopped • draw at least 16 pt within one display and the codec limits"
                }
            }
            view.windowOutline = outline.flatMap { view.window?.convertFromScreen($0) }
            view.needsDisplay = true
        }
        else { confirmVM(.pointer) }
    }

    private func confirmVM(_ mode: VMRegion.Mode) {
        guard let vm, let cover, !stopping, link.joined, stream == nil else { return }
        guard let crop = vm.approve(mode,screen: screen) else {
            drawing?.stop()
            if let view = cover.contentView as? Selection {
                view.caption = vm.label + " • Redraw or press Esc"
                view.needsDisplay = true
            }
            NSSound.beep()
            return
        }
        selectedCrop = crop
        let keepPreview = drawing?.canContinue(crop) == true
        drawing?.releasePreparation()
        armed = false
        cursor = CursorOverlay()
        if mode == .control {
            vm.editStatus = { [weak self] seq,status in
                guard let self, self.exchange.sharing, !self.stopping else { return }
                self.link.send(.editStatus(seq,status))
            }
        }
        if mode.allowsText, let cursor, let panel {
            vm.prepareText(meter: meter,cursor: cursor,panel: panel) { [weak self] in
                guard let self else { return false }
                return self.aligned && self.meter.responsive(at: CACurrentMediaTime())
            }
        }
        drawingViewer?.releasePicker()
        for picker in pickers { picker.orderOut(nil) }
        pickers.removeAll()
        if duplex {
            do {
                let notice = try exchange.choose(mode,continuing: keepPreview)
                if exchange.waiting == nil { drawing?.stop(confirmed: true) }
                link.send(notice)
                guard link.joined, !stopping else { return }
                print("VM duplex local approved",mode.rawValue)
                showPanel()
                label.stringValue = exchange.waiting == nil ? "Approved • waiting for other Mac" : "● LIVE • waiting for other Mac"
                if exchange.waiting != nil { print("VM drawing continues after approval • view only") }
                try startExchangeIfReady()
            } catch { stop("two-way setup failed \(error)") }
            return
        }
        drawing?.stop(confirmed: true)
        startSharing(cover)
    }

    private func startSharing(_ cover: Cover) {
        begin(cover)
        let timer = Timer(timeInterval: 0.1,target: self,selector: #selector(refreshTarget(_:)),userInfo: nil,repeats: true)
        windowPoll = timer
        RunLoop.main.add(timer,forMode: .common)
    }

    private func startExchangeIfReady() throws {
        if let grant = try exchange.finishWaiting() {
            drawing?.stop(confirmed: true)
            link.send(grant)
        }
        guard exchange.ready, !stopping, viewer == nil, let cover, let vm, let remote = exchange.remote else { return }
        let incoming = PortalViewer()
        try incoming.attach(link,invite: vm.invite,host: !guest,grant: remote,screen: screen,avoiding: vm.bounds,
                            placement: drawingViewer?.placement)
        // Keep the last preview above the incoming panel through decode,
        // including the guest's Metal-to-AVFoundation fallback.
        incoming.onReady = { [weak self] in
            guard let self, self.drawingViewer?.hasPreview == true else { return }
            self.drawingViewer?.clear()
            print("VM drawing replaced by first interactive picture")
        }
        incoming.onEnd = { [weak self] reason in self?.endSession(reason) }
        viewer = incoming
        shareButton?.title = "Stop sharing"
        print("VM duplex both approved • starting local capture and remote viewer")
        startSharing(cover)
    }

    private func handleExchange(_ message: PeerMessage, _ body: Data) throws {
        // A negotiated preview is valid only before its sender's final grant.
        // No preview message can approve a crop or drive the input gate.
        switch message {
        case .selectionReady:
            guard link.continuousPreview, drawingViewer?.hasPreview == true else {
                throw PeerError("unexpected live approval")
            }
            try exchange.noteSelection()
            try startExchangeIfReady()
            return
        case .drawingSize(let id,let size):
            guard link.interactivePreview, let drawingViewer, exchange.remote == nil else { throw PeerError("unexpected preview geometry") }
            if !drawingViewer.hasPreview { drawingViewer.picker = pickers.first { $0.screen == screen } }
            try drawingViewer.resize(id,size,on: screen)
            return
        case .drawing(let id,let size,let stamp):
            guard let drawingViewer, exchange.remote == nil else { throw PeerError("unexpected live rectangle") }
            if !drawingViewer.hasPreview { drawingViewer.picker = pickers.first { $0.screen == screen } }
            try drawingViewer.receive(id,size,stamp,body,on: screen)
            return
        case .clearDrawing(let id):
            guard let drawingViewer, exchange.remote == nil else { throw PeerError("unexpected live stop") }
            try drawingViewer.clear(id)
            return
        case .drawn(let id,let n):
            guard let drawing else { throw PeerError("unexpected preview reply") }
            try drawing.acknowledge(id,n)
            return
        default: break
        }
        switch try exchange.receive(message) {
        case .consent:
            if let remote = exchange.remote { print("VM duplex remote approved",remote.rawValue) }
            try startExchangeIfReady()
        case .viewer:
            guard let viewer else { throw PeerError("missing two-way viewer") }
            try viewer.receive(message,body)
        case .source: try handle(message)
        case .discard: break // outstanding ack or input after local Stop sharing
        case .blankViewer:
            drawingViewer?.clear()
            print("VM duplex remote stopped sharing • local continues",exchange.sharing)
            viewer?.onEnd = nil
            viewer?.stop("remote stopped sharing")
            viewer = nil
            shareButton?.title = "End session"
            if exchange.finished { endSession("both stopped sharing") }
        }
    }

    private func joinOtherSeat(_ pair: LivePair) {
        let path = logs.appendingPathComponent(pair.ticket(pair.seat.other)).path
        let deadline = CACurrentMediaTime()+15
        let timer = Timer(timeInterval: 0.1,repeats: true) { [weak self] timer in
            guard let self, !self.stopping else { timer.invalidate(); return }
            if self.link.joined && self.viewer?.connected == true { timer.invalidate(); return }
            guard CACurrentMediaTime() < deadline else { self.stop("live peer did not join"); return }
            guard self.viewer == nil, let other = try? Rendezvous.read(path) else { return }
            guard other.session != self.link.session else { self.stop("duplicate session"); return }
            let viewer = PortalViewer()
            self.viewer = viewer
            viewer.onReady = { [weak self] in self?.pickerIfReady() }
            viewer.onEnd = { [weak self] in self?.viewerEnded($0) }
            do { try viewer.connect(other,screen: self.screen,pair: pair) }
            catch { self.stop("viewer failed \(error)") }
        }
        joinTimer = timer
        RunLoop.main.add(timer,forMode: .common)
    }

    private func pickerIfReady() {
        guard !stopping, let viewer, link.joined, viewer.connected else { return }
        joinTimer?.invalidate()
        ticket = nil
        guard pair?.beginPicker(connected: true,firstImage: viewer.hasImage) == true else { return }
        print("live picker ready")
        panel?.orderOut(nil)
        select()
    }

    private func launchViewer() throws {
        let p = Process()
        let log = logs.appendingPathComponent("viewer-\(Int(Date().timeIntervalSince1970))-\(getpid()).log")
        guard FileManager.default.createFile(atPath: log.path,contents: nil,attributes: [.posixPermissions: 0o600])
        else { throw PeerError("cannot create viewer log") }
        print("peer viewer log",log.path)
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n","-g","-W","--stdout",log.path,build.appendingPathComponent("PortalViewer.app").path,
                       "--args","viewer",args[2]]
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.stop("viewer closed or failed to start") }
        }
        viewerLaunch = p
        try p.run()
    }

    override func showPanel() {
        let area = screen.visibleFrame
        if let panel {
            label.stringValue = "● \(sourceName) • starting capture"
            if let vm {
                let size = panel.frame.size
                let origins = [area.minX+12,area.maxX-size.width-12].flatMap { x in
                    [area.maxY-size.height-12,area.minY+12].map { CGPoint(x: x,y: $0) }
                }
                panel.setFrameOrigin(origins.first { !CGRect(origin: $0,size: size).intersects(vm.bounds) } ?? origins[0])
            }
            if let patch = candidate?.1, panel.frame.intersects(patch) {
                panel.setFrameOrigin(CGPoint(x: panel.frame.minX,y: pair == nil ? area.minY+12 : area.midY-22))
            }
            panel.orderFrontRegardless()
            return
        }
        let rect = pair?.barFrame(in: area) ?? CGRect(x: area.minX+12,y: area.maxY-56,width: duplex ? 470 : 425,height: 44)
        let w = NSPanel(contentRect: rect,styleMask: [.borderless,.nonactivatingPanel],backing: .buffered,defer: false)
        w.level = duplex ? .statusBar : .floating
        w.isFloatingPanel = true
        w.hidesOnDeactivate = false
        w.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        let bar = Bar(frame: CGRect(origin: .zero,size: rect.size))
        let button = NSButton(title: duplex ? "Cancel" : "Stop",target: self,action: #selector(stopButtonPressed))
        button.frame = CGRect(x: 340,y: 6,width: duplex ? 124 : 80,height: 32)
        shareButton = button
        label.frame = CGRect(x: 12,y: 12,width: 325,height: 20)
        label.textColor = .systemRed
        label.stringValue = args[1] == "loopback" ? "Starting local viewer…" : "Waiting for make viewer…"
        if vm != nil { label.stringValue = "Preparing VM invitation…" }
        if let pair {
            button.title = "Stop " + pair.seat.rawValue
            label.stringValue = sourceName + (pair.seat == .b ? " • waiting for A" : " • connecting")
        }
        label.font = .systemFont(ofSize: 13,weight: .medium)
        bar.addSubview(label)
        bar.addSubview(button)
        w.contentView = bar
        panel = w
        w.orderFrontRegardless()
    }

    private var sourceName: String {
        if vm != nil { return "Sharing with VM" }
        return pair.map { "\($0.seat.rawValue) • \($0.seat.app)" } ?? "Sharing locally"
    }

    override func showReach(_ message: String) {
        super.showReach(message)
        label.stringValue = "● " + sourceName + "  •  " + message.replacingOccurrences(of: "0° • ",with: "")
    }

    override func deliver(_ frame: Frame, _ pixels: CGRect) {
        guard link.joined, !stopping else { return }
        if let firstPixelRect, pixels != firstPixelRect { stop("crop changed, select again"); return }
        firstPixelRect = pixels
        if latest != nil { meter.count("peer.replaced") }
        latest = (frame,pixels)
        pump()
    }

    // No disk or CPU image conversion. This reuses the already consented
    // display filter, including self/UTM exclusions, and normal video gate.
    private func refreshQuietDisplay(now: Double) {
        guard duplex, exchange.sharing, link.joined, let displayCapture, let pixels = firstPixelRect,
              latest == nil, displayCapture.config.sourceRect == selectedCrop,
              let request = idleRefresh.begin(now: now,idle: meter.idleSignal,gate: gate) else { return }
        meter.count("vm.refresh.request")
        let points = selectedCrop.size, scale = CGFloat(displayCapture.filter.pointPixelScale)
        SCScreenshotManager.captureSampleBuffer(contentFilter: displayCapture.filter,
            configuration: displayCapture.config) { [weak self] sample,error in
            let frame = sample.flatMap { Frame.refresh($0,pixels: pixels.size,points: points,
                                                      backing: scale,received: CACurrentMediaTime()) }
            let code = (error as NSError?)?.code
            DispatchQueue.main.async {
                guard let self, !self.stopping, self.exchange.sharing, self.link.joined,
                      self.idleRefresh.inFlight == request else { return }
                let idle = self.meter.idleSignal
                if idle == request.signal {
                    if let code { self.vm?.warn("Checking capture","idle refresh failed code=\(code)") }
                    else if frame == nil { self.vm?.warn("Checking capture","invalid idle refresh buffer") }
                }
                guard self.idleRefresh.complete(request,now: CACurrentMediaTime(),idle: idle,
                                                gate: self.gate,valid: frame != nil && code == nil), let frame else { return }
                self.meter.count("vm.refresh.sent")
                self.deliver(frame,pixels)
            }
        }
    }

    private func pump() {
        guard !stopping, gate.pending == nil, let (frame,pixels) = latest else { return }
        latest = nil
        gate.submitted(now: CACurrentMediaTime())
        worker.encode(frame,pixels: pixels,number: gate.displayed+1,points: selectedCrop.size) { [weak self] result in
            guard let self, !self.stopping, self.link.joined else { return }
            switch result {
            case .success(let (stamp,data)):
                let now = CACurrentMediaTime()
                let freshRefresh = self.idleRefresh.submitted.map {
                    $0.frame == stamp.number && now-$0.started < 1 && self.meter.idleSignal == $0.signal
                } ?? false
                guard (self.vm != nil || self.refreshWindowList()), freshRefresh || self.meter.responsive(at: now)
                else { self.stop("source lost while encoding"); return }
                self.sent += 1
                self.bytes += data.count
                self.link.send(.video(stamp),video: data)
            case .failure(let error): self.stop("encode failed \(error)")
            }
        }
    }

    private func handle(_ message: PeerMessage) throws {
        guard !stopping else { return }
        guard stream != nil else { throw PeerError("no approved crop") }
        switch message {
        case .presented(let frame):
            guard frame == sent, gate.acknowledge(frame) else { throw PeerError("unexpected presentation") }
            if waitingForPresentation {
                waitingForPresentation = false
                print("VM duplex viewer caught up • fresh gestures required")
            }
            if let refresh = idleRefresh.acknowledge(frame,now: CACurrentMediaTime()),
               meter.confirmIdle(refresh.signal,requested: refresh.started) {
                meter.count("vm.refresh.ack")
                if !loggedRefresh {
                    loggedRefresh = true
                    print("VM duplex idle refresh acknowledged • frame",frame)
                }
            }
            // The viewer already inverted rotation and removed margins. Map
            // these UVs in the source crop's own unrotated coordinate space.
            presented = Fit(view: selectedCrop.size,source: selectedCrop.size,angle: 0)
            if frame == 1 {
                print(vm == nil ? "peer first presentation acknowledged" : "VM first viewer acknowledgement")
                if vm == nil { reportFocus(); updateCursor() }
            }
            pump()
        case .pointer(let input):
            guard input.phase != .context || (duplex && link.interactivePreview && exchange.local == .control) else {
                throw PeerError("context menu requires local control approval")
            }
            guard input.phase != .insert || (duplex && exchange.local == .control) else {
                throw PeerError("insertion requires local control approval")
            }
            let now = CACurrentMediaTime()
            let live = aligned && meter.responsive(at: now)
            if vm?.moving == true, gate.discardLateMotion(input,now: now,live: live) {
                meter.count("move.lateSkipped")
                return
            }
            guard gate.accept(input,now: now,live: live) else {
                meter.count("peer.rejected")
                meter.count("rejected." + (gate.rejection?.rawValue ?? "unknown"))
                // Collapse cascades after a rejected down. Counters retain
                // every lost event, including drag samples between warnings.
                if let vm, input.phase != .hover, input.phase != .drag || now-lastDropLog >= 0.25 {
                    if input.phase == .drag { lastDropLog = now }
                    vm.warn("Input rejected", "phase=\(input.phase.rawValue) seq=\(input.sequence) frame=\(input.frame) reason=\(gate.rejection?.rawValue ?? "unknown")")
                    if input.phase == .context || input.phase == .insert || input.phase == .up { vm.editStatus?(input.sequence,.blocked) }
                }
                cancelPeer("stale or invalid pointer")
                return
            }
            guard input.phase != .cancel else {
                if let vm { vm.pointerLeft(); cursor?.show(nil) }
                else { cancelPeer("viewer cancelled") }
                return
            }
            if let vm, let cursor, let panel {
                guard input.phase != .focus else { throw PeerError("no VM activation") }
                if input.phase == .down || input.phase == .up || input.phase == .context {
                    vm.debug("input \(input.phase.rawValue) seq=\(input.sequence) remainingMs=\(Int(1000*(0.250-(now-input.sent))))")
                }
                meter.count("vm." + input.phase.rawValue)
                vm.handle(input,screen: screen,cursor: cursor,panel: panel)
                return
            }
            guard let session = autoSession else { throw PeerError("no approved target") }
            if input.phase == .focus {
                guard pair != nil else { throw PeerError("no live pair") }
                cancelPeer("focus button")
                guard refreshWindowList(), let target, let app = reachApp, !app.isTerminated,
                      app.processIdentifier == target.pid, PortalGesture.unique(target,in: stack),
                      panel?.isOnActiveSpace == true, panel?.occlusionState.contains(.visible) == true,
                      AXIsProcessTrusted(), CACurrentMediaTime()-input.sent <= 0.25 else { return }
                print("live focus requested",target.id,"accepted",app.activate(options: []))
                return
            }
            if input.phase == .down || input.phase == .up {
                if pair != nil { print("live received",input.phase.rawValue,"sequence",input.sequence,"frame",input.frame) }
                guard refreshWindowList() else { return }
            }
            hoverPoint = point(input.uv,in: CGRect(origin: .zero,size: selectedCrop.size))
            guard let destination = updateCursor() else {
                if input.phase != .hover { meter.count("peer.blocked") }
                gate.cancel()
                return
            }
            let type: NSEvent.EventType
            switch input.phase {
            case .hover,.cancel,.focus,.insert,.context: return
            case .down: type = .leftMouseDown
            case .drag: type = .leftMouseDragged
            case .up: type = .leftMouseUp
            }
            meter.count("peer." + input.phase.rawValue)
            autoInput(.init(type: type,point: destination,received: input.sent),
                      session: session,option: input.option)
        default: throw PeerError("unexpected source packet")
        }
    }

    private func reportFocus() {
        guard pair != nil, gate.displayed > 0, let target, !stopping else { return }
        let active = reachApp?.isActive == true &&
            NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid
        guard active != lastActive else { return }
        lastActive = active
        if !active { cancelPeer("source lost focus") }
        print("live app active",active,"window",target.id)
        link.send(.active(active))
    }

    private func cancelPeer(_ reason: String) {
        vm?.cancel()
        gate.cancel()
        endReach(reason)
        hoverPoint = nil
        cursor?.show(nil)
    }

    // Mouse buttons on the source Mac cannot describe the viewer's drag.
    override func refreshTarget(_ timer: Timer) {
        guard !stopping, vm != nil || refreshWindowList() else { return }
        let now = CACurrentMediaTime()
        if began > 0 && now-began > 5 && firstPixelRect == nil {
            stop("no valid crop received • check capture metadata")
            return
        }
        if began > 0 && now-began > 3 {
            refreshQuietDisplay(now: now)
            let age = meter.signalAge(at: now)
            let health = VMStreamHealth.check(age: age,recovering: duplex && gate.displayed > 0)
            if health == .stalled || (health == .waiting && !duplex) {
                if duplex { print("VM [error] capture heartbeat lost • gap seconds",age ?? -1) }
                if duplex && exchange.sharing && exchange.viewing && viewer?.hasImage == true {
                    withdrawShare("screen stream stalled")
                } else { stop("screen stream stalled") }
                return
            }
            if (health == .waiting) != waitingForScreen {
                waitingForScreen = health == .waiting
                if waitingForScreen {
                    cancelPeer("capture heartbeat missing")
                    print("VM [warn] waiting for capture heartbeat • input paused • gap seconds",age ?? -1)
                } else {
                    print("VM duplex capture heartbeat recovered • input resumed")
                }
            }
        }
        let delay = gate.pending.map { now-$0 } ?? 0
        if delay > (duplex ? VMStreamHealth.recoveryLimit : 5) {
            if duplex && exchange.sharing && exchange.viewing && viewer?.hasImage == true {
                withdrawShare("viewer presentation stalled")
            } else { stop("viewer presentation stalled") }
            return
        }
        if duplex && delay >= 0.5 && !waitingForPresentation {
            waitingForPresentation = true
            cancelPeer("stalled presentation")
            print("VM [warn] waiting for viewer • input paused")
        }
        if let vm {
            if now-vm.lastPointer > 1 { cursor?.show(nil) }
            if !reportedOverlap, let sent = viewer?.lastGesture, now-sent < 0.25, now-vm.lastPointer < 0.25 {
                reportedOverlap = true
                print("VM duplex sent and mapped pointer activity within 250 ms")
            }
            let side = duplex ? (guest ? "Guest" : "Host") : "VM"
            let badge = exchange.local == .control ? " • Control" : ""
            let state = waitingForScreen ? "Capture paused • input off" :
                waitingForPresentation ? "Viewer delayed • input off" : (gate.displayed > 0 ? vm.label : "Starting…")
            label.stringValue = "● \(side) \(vm.invite.code)\(badge) • " + state
        } else {
            if !AXIsProcessTrusted() { stop("Accessibility access lost"); return }
            if presented != nil { reportFocus(); updateCursor() }
        }
        if began > 0 && now-lastReport >= 5 {
            guard CGPreflightScreenCaptureAccess() else { stop("screen capture access lost"); return }
            print("peer encoded",sent,"bytes",bytes,vm == nil ? "presented" : "acknowledged",gate.displayed,"events",gate.sequence)
            meter.report(since: began)
            lastReport = now
        }
    }

    override func blank(_ reason: String) {
        if firstPixelRect != nil { stop("capture interrupted • \(reason)") }
        else { print("peer awaiting first image",reason) }
    }

    private func disconnect() {
        performance = nil
        drawing?.stop()
        drawing?.releasePreparation()
        drawingViewer?.clear()
        idleRefresh = VMIdleRefresh()
        vm?.cancel()
        for picker in pickers { picker.orderOut(nil) }
        pickers.removeAll()
        vm?.retire()
        joinTimer?.invalidate()
        viewer?.onEnd = nil
        viewer?.stop("session ended")
        ticket = nil
        latest = nil
        link.onEnd = nil
        link.finish("source stopped")
    }

    // A silent local source must not tear down the healthy reverse direction.
    // Revocation and capture timeout use the same existing protocol message.
    private func withdrawShare(_ reason: String) {
        do {
            let message = try exchange.withdraw()
            idleRefresh = VMIdleRefresh()
            vm?.cancel()
            gate.cancel()
            latest = nil
            cursor?.show(nil)
            link.send(message)
            print("VM duplex revoked local share • viewer continues •",reason)
            super.stop(reason)
        } catch { endSession("could not revoke sharing") }
    }

    override func stopButtonPressed() {
        if duplex {
            guard exchange.sharing, exchange.viewing, !stopping else { endSession("user stop"); return }
            withdrawShare("local sharing stopped")
            return
        }
        guard pair?.viewing == true, gate.displayed > 0, viewer?.hasImage == true, !stopping
        else { stop("user stop"); return }
        pair?.revoke()
        latest = nil
        link.onEnd = nil
        link.send(.stop)
        print("live revoked",sourceName,"presented",gate.displayed,"viewer continues")
        super.stop("local sharing stopped")
    }

    override func captureEnded() {
        if duplex && exchange.localStopped && exchange.viewing && link.joined { return }
        if pair?.sharing == false && pair?.viewing == true { return }
        super.captureEnded()
    }

    // The local capture can already have been stopped independently.
    // A disconnect or End both still tears down the remaining viewer.
    private func endSession(_ reason: String) {
        if duplex && stopping {
            print("VM duplex session ended",reason)
            disconnect()
            NSApp.terminate(nil)
        } else {
            if guest && !link.joined && vm != nil && !exchange.ready && reason != "user stop" {
                for picker in pickers { picker.orderOut(nil) }
                panel?.orderOut(nil)
                VMGuest.showError(reason)
            }
            stop(reason)
        }
    }

    private func viewerEnded(_ reason: String) {
        if reason == "peer stopped", pair?.pickerStarted == true, gate.displayed > 0 {
            pair?.peerRevoked()
            print("live peer revoked • local share still active",!stopping)
            if pair?.finished == true { NSApp.terminate(nil) }
        } else if stopping { NSApp.terminate(nil) }
        else { stop(reason) }
    }

    override func stop(_ message: String) {
        guard !stopping else { return }
        if vm != nil, !["user stop","viewer stop","peer stopped","peer disconnected"].contains(message) {
            print("VM [error] session ended",message)
        }
        print("peer final encoded",sent,"bytes",bytes,vm == nil ? "presented" : "acknowledged",gate.displayed,"events",gate.sequence)
        disconnect()
        super.stop(message)
    }

    override func applicationWillTerminate(_ notification: Notification) {
        disconnect()
        super.applicationWillTerminate(notification)
        VMGuest.finishLog()
    }
}
