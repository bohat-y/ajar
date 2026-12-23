import AppKit
import Network
import QuartzCore

func vmChecks() throws {
    let vm = try VMInvite.fresh(logging: .trace), other = try VMInvite.fresh()
    let ticket = LocalTicket(port: 54321,session: vm.ticket.session)
    let dir = URL(fileURLWithPath: "build/vm-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir,withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = try vm.publish(ticket,in: dir)
    let read = try VMInvite.read(url)
    precondition(read.logging == .trace && other.logging == .info)
    precondition(read.key == vm.key && other.key != vm.key && read.ticket.port == ticket.port)
    precondition((try? VMInvite.read(url,duplex: true)) == nil)
    let pair = try VMInvite.fresh(logging: .debug,duplex: true)
    let pairedURL = try pair.publish(LocalTicket(port: 54322,session: pair.ticket.session),in: dir)
    let joined = try VMInvite.read(pairedURL,duplex: true)
    precondition(joined.duplex && joined.ticket.session == pair.ticket.session && joined.key == pair.key)
    precondition((try? VMInvite.read(pairedURL)) == nil)
    precondition(joined.offersDrawing == true && read.offersDrawing == nil)
    precondition(joined.offersInteractivePreview == true && read.offersInteractivePreview == nil)
    precondition(joined.continuousPreview == true && read.continuousPreview == nil)
    for guest in [true,false] {
        precondition(joined.drawingRoles(guest: guest,negotiated: true) == (true,true))
        precondition(joined.drawingRoles(guest: guest,negotiated: false) == (false,false))
        precondition(read.drawingRoles(guest: guest,negotiated: true) == (false,false))
    }
    var hostOnly = joined
    hostOnly.acceptsGuestDrawing = nil
    precondition(hostOnly.drawingRoles(guest: true,negotiated: true) == (false,true))
    precondition(hostOnly.drawingRoles(guest: false,negotiated: true) == (true,false))
    print("PASS VM symmetric drawing roles, legacy host-only invitation and no drawing without negotiation")
    let older = VMInvite(version: 2,ticket: joined.ticket,key: joined.key)
    try JSONEncoder().encode(older).write(to: pairedURL)
    precondition((try? VMInvite.read(pairedURL,duplex: true)) == nil)
    print("PASS VM one-way and two-way invitations reject each other")
    precondition((try? vm.publish(ticket,in: dir)) == nil)
    precondition((try? other.publish(ticket,in: dir)) == nil)
    try Data(repeating: 65,count: 1025).write(to: url)
    precondition((try? VMInvite.read(url)) == nil)
    precondition(VMInvite.accepts(IPv4Address("192.168.64.2")!))
    for bad in ["127.0.0.1","192.168.64.1","192.168.64.255","192.168.63.2"] {
        precondition(!VMInvite.accepts(IPv4Address(bad)!))
    }
    print("PASS VM invite isolation, bounded reads, address restrictions")

    var display = VMDisplayWatch()
    display.submitted(now: 1)
    display.submitted(now: 1.4)
    precondition(!display.needsFallback(now: 1.44,visible: true))
    precondition(!display.needsFallback(now: 1.46,visible: false))
    precondition(display.needsFallback(now: 1.46,visible: true))
    display.accepted()
    precondition(!display.needsFallback(now: 2,visible: true))
    display.submitted(now: 3)
    precondition(!display.needsFallback(now: 3.1,visible: true))
    print("PASS VM logging level and presentation timeout across redraws, occlusion and recovery")

    var clock = VMFreshness(), gate = InputGate()
    let id = clock.challenge(now: 900)
    gate.submitted(now: 900)
    precondition(gate.acknowledge(1))
    func packet(_ n: Int, _ age: Double) -> RemotePointer {
        RemotePointer(frame: 1,sequence: n,phase: .hover,uv: CGPoint(x: 0.3,y: 0.8),option: false,sent: age)
    }
    let wire = try Packet(ticket.session,.response(id,packet(1,0.015))).encode()
    let sizes = try Packet.lengths(wire.prefix(8))
    guard case .response(let pulse,let event) = try Packet.decode(wire.dropFirst(8),sizes: sizes,session: ticket.session).0
    else { throw PeerError("lost VM challenge") }
    precondition(gate.accept(clock.received(pulse,event,now: 900.1),now: 900.1,live: true))
    precondition(!gate.accept(clock.received(UUID(),packet(2,0),now: 900.1),now: 900.1,live: true))
    precondition(!gate.accept(clock.received(id,packet(3,0.2),now: 900.1),now: 900.1,live: true))
    precondition(!gate.accept(clock.received(id,packet(4,-1),now: 900.1),now: 900.1,live: true))
    _ = clock.challenge(now: 901)
    precondition(!gate.accept(clock.received(id,packet(5,0),now: 901),now: 901,live: true))
    print("PASS VM event time bounds with unrelated clocks, unknown and expired challenges")

    func dragSample(_ i: Int, _ phase: RemotePointer.Phase, _ sent: Double) -> RemotePointer {
        RemotePointer(frame: 1,sequence: i,phase: phase,uv: CGPoint(x: 0.4,y: 0.7),option: true,sent: sent)
    }
    var motion = InputGate()
    motion.submitted(now: 0)
    precondition(motion.acknowledge(1))
    precondition(motion.accept(dragSample(1,.down,1),now: 1,live: true))
    precondition(!motion.discardLateMotion(dragSample(2,.up,0.8),now: 1.1,live: true))
    precondition(!motion.discardLateMotion(dragSample(2,.drag,0.1),now: 1.1,live: true))
    precondition(!motion.discardLateMotion(dragSample(2,.drag,0),now: 1.1,live: false))
    precondition(!motion.discardLateMotion(dragSample(3,.drag,0),now: 1.1,live: true))
    precondition(motion.discardLateMotion(dragSample(2,.drag,0.8),now: 1.1,live: true))
    precondition(motion.held && motion.sequence == 2)
    var expired = motion
    precondition(!expired.discardLateMotion(dragSample(3,.drag,0.9),now: 1.26,live: true))
    precondition(!expired.accept(dragSample(3,.drag,0.9),now: 1.26,live: true) && !expired.held)
    precondition(motion.accept(dragSample(3,.drag,1.12),now: 1.15,live: true))
    precondition(motion.accept(dragSample(4,.up,1.16),now: 1.18,live: true) && !motion.held)
    precondition(!motion.discardLateMotion(dragSample(5,.drag,0.5),now: 1.19,live: true))
    print("PASS VM late motion skipped only inside a fresh drag, no renewal and no skipped release")

    try continuousPreviewChecks()
    let destination = dir.appendingPathComponent("relay.log")
    let logFD = open(destination.path,O_CREAT | O_EXCL | O_WRONLY,0o600)
    let targetFD = dup(STDOUT_FILENO)
    precondition(logFD >= 0 && targetFD >= 0)
    let relay = try GuestLogRelay(to: FileHandle(fileDescriptor: logFD,closeOnDealloc: true),replacing: targetFD)
    precondition(fcntl(targetFD,F_GETFL) & O_NONBLOCK != 0)
    let testLine = "guest diagnostic\n"
    precondition(testLine.withCString { write(targetFD,$0,strlen($0)) } == testLine.utf8.count)
    relay.finish()
    close(targetFD)
    let receivedLog = try String(contentsOf: destination,encoding: .utf8)
    precondition(receivedLog == testLine)
    print("PASS VM nonblocking guest diagnostics drain and restore the original stream")
    var session = VMExchange()
    let frameOne = VideoStamp(number: 1,received: 100,width: 200,height: 100,points: CGSize(width: 100,height: 50),
                              sps: Data([1]),pps: Data([2]))
    precondition((try? session.receive(.video(frameOne))) == nil)
    precondition((try? session.receive(.grant(.move))) == .consent && !session.ready)
    precondition((try? session.receive(.presented(1))) == nil)
    precondition((try? session.receive(.pointer(packet(1,0)))) == nil)
    precondition((try? session.withdraw()) == nil)
    _ = try session.approve(.pointer)
    precondition(session.ready && session.local == .pointer && session.remote == .move)
    precondition((try? session.approve(.text)) == nil && (try? session.receive(.grant(.text))) == nil)
    precondition((try? session.receive(.video(frameOne))) == .viewer)
    let focus = RemotePointer(frame: 1,sequence: 1,phase: .focus,uv: .zero,option: false,sent: 90)
    precondition((try? session.receive(.pointer(focus))) == nil)
    _ = try session.withdraw()
    precondition((try? session.receive(.pointer(packet(1,0)))) == .discard)
    precondition((try? session.receive(.presented(1))) == .discard)
    precondition((try? session.receive(.video(frameOne))) == .viewer)
    precondition((try? session.receive(.withdraw)) == .blankViewer && session.finished)
    precondition((try? session.receive(.withdraw)) == nil && (try? session.receive(.video(frameOne))) == nil)
    precondition((try? session.approve(.move)) == nil && (try? session.receive(.grant(.pointer))) == nil)
    print("PASS VM both approvals required, no focus or grant changes, late input discarded and two independent stops")

    var first = VMChallenges(), second = VMChallenges()
    guard case .challenge(let local) = first.issue(now: 90), case .challenge(let remote) = second.issue(now: 330)
    else { throw PeerError("no test challenges") }
    let click = RemotePointer(frame: 1,sequence: 1,phase: .down,uv: CGPoint(x: 0.4,y: 0.7),option: false,sent: 330.01)
    precondition((try? first.unwrap(.pointer(click),now: 90.01)) == nil)
    precondition((try? second.wrap(click,now: 330.1)) == nil)
    first.remember(remote)
    second.remember(local)
    let response = try second.wrap(click,now: 330.02)
    guard case .pointer(let valid) = try first.unwrap(response,now: 90.04),
          case .pointer(let wrongWay) = try second.unwrap(response,now: 330.04),
          case .pointer(let stale) = try first.unwrap(response,now: 90.3) else { throw PeerError("missing response") }
    precondition(abs(valid.sent-89.99) < 1e-8 && 330.04-wrongWay.sent > 0.25 && 90.3-stale.sent > 0.25)
    print("PASS VM challenge isolation, missing challenge, raw pointer and stale response rejection")

    let hostSafari = AppWindow(id: 86,pid: 42,layer: 0,frame: CGRect(x: 3413,y: 496,width: 1305,height: 720))
    let oversized = CGRect(x: 3546,y: 433,width: 1034,height: 777)
    for (display,source) in [(CGRect(x: 3008,y: 254,width: 1800,height: 1125),oversized),
                             (CGRect(x: 0,y: 93,width: 2190,height: 1141),CGRect(x: 556,y: 163,width: 1069,height: 865))] {
        let portal = VMExchange.viewerFrame(in: display,avoiding: source)
        precondition(display.contains(portal) && portal.width >= 500 && !portal.intersects(source))
    }
    guard case .failure(.overlap) = AppWindow.pick(oversized,from: [hostSafari]),
          case .success(hostSafari) = AppWindow.pick(oversized.insetBy(dx: 72,dy: 72),from: [hostSafari])
    else { throw PeerError("VM control picker replay") }
    precondition(VMGrant.control.permits("com.apple.Safari") && VMGrant.control.permits("com.apple.TextEdit"))
    precondition(!VMGrant.control.permits("com.apple.finder") && !VMGrant.control.permits(nil))
    precondition(VMGrant.control.selects(option: false) && !VMGrant.control.selects(option: true))
    precondition(VMGrant.control.allowsMove && !VMGrant.text.allowsMove && !VMGrant.move.allowsText)
    precondition(!VMGrant.pointer.allowsMove && !VMGrant.pointer.selects(option: false))
    precondition(VMRegion.exposed(oversized,stack: [hostSafari]) == [hostSafari])
    let adjacent = AppWindow(id: 87,pid: 55,layer: 0,frame: CGRect(x: 3500,y: 350,width: 1020,height: 125))
    let covered = AppWindow(id: 88,pid: 56,layer: 0,frame: CGRect(x: 3510,y: 360,width: 970,height: 112))
    precondition(VMRegion.exposed(oversized,stack: [adjacent,covered,hostSafari]) == [adjacent,hostSafari])
    precondition(VMRegion.resolve(adjacent,at: CGPoint(x: 3750,y: 545),hit: 86,in: [adjacent,hostSafari]) == nil)
    print("PASS VM screen crop 63 pt beyond Safari, two exposed windows, hidden window and drag retarget rejection")
    vmPickerChecks()

    let area = CGRect(x: -1800,y: 50,width: 1800,height: 1050)
    let patch = CGRect(x: -1250,y: 311,width: 400,height: 250)
    let crop = selected(patch,in: area)!
    precondition(crop == CGRect(x: 550,y: 539,width: 400,height: 250))
    precondition(VMRegion.hostBounds(crop,display: area) == patch)
    precondition(selected(patch.offsetBy(dx: 1000,dy: 0),in: area) == nil)
    let fit = Fit(view: CGSize(width: 680,height: 380),source: crop.size,angle: .pi/18)
    let leftPatch = CGRect(x: -1760,y: 120,width: 900,height: 800)
    let incoming = VMExchange.viewerFrame(in: area,avoiding: leftPatch)
    precondition(area.contains(incoming) && !incoming.intersects(leftPatch))
    try liveRectangleChecks(screen: area)
    for angle in [CGFloat.pi/18,-CGFloat.pi/18] {
        let mapping = Fit(view: fit.view,source: crop.size,angle: angle)
        let probe = VMExchange.testPoint(elapsed: 1,fit: mapping)!
        precondition(abs(probe.x-0.5) < 1e-8 && abs(probe.y-0.82) < 1e-8)
        precondition(VMExchange.testPoint(elapsed: 15,fit: mapping) == nil)
    }
    print("PASS VM incoming panel avoids offset crop and rotated hover test ends at 15 seconds")
    let uv = fit.inverse(fit.project(CGPoint(x: 0.25,y: 0.8)))!
    let hit = VMRegion.hostPoint(uv,in: patch)
    precondition(hypot(hit.x+1150,hit.y-361) < 1e-8 && fit.inverse(.zero) == nil)
    print("PASS VM offset display, local crop, rotated pointer, margins and spanning rejection")

    let frame = CGRect(x: -680,y: 75,width: 650,height: 500)
    let from = CGPoint(x: -550,y: 280)
    let to = CGPoint(x: -450,y: 240)
    precondition(VMRegion.destination(frame,from: from,to: to,in: area) == CGPoint(x: -650,y: 50))
    precondition(VMRegion.destination(frame,from: from,to: from,in: area) == nil)
    precondition(VMRegion.destination(frame,from: from,to: .zero,in: area) == nil)
    print("PASS VM window-move bounds, off-display clamping, outside release and click rejection")
    checkWindowDrag()

    // Replay the host geometry from the Finder test. The first move was
    // clamped. A later press hit the same window after a manual resize.
    let usable = CGRect(x: 3008,y: 254,width: 1800,height: 1125)
    let initial = AppWindow(id: 101,pid: 42,layer: 0,frame: CGRect(x: 3008,y: 266,width: 1788,height: 1113))
    let resized = AppWindow(id: 101,pid: 42,layer: 0,frame: CGRect(x: 3036,y: 541,width: 1488,height: 811))
    precondition(VMRegion.destination(initial.frame,from: CGPoint(x: 3391,y: 1310),to: CGPoint(x: 3419,y: 1286),
                                      in: usable) == CGPoint(x: 3020,y: 254))
    let a = CGPoint(x: 3438.302,y: 1324.522), b = CGPoint(x: 3480.701,y: 1293.482)
    let current = VMRegion.resolve(initial,at: a,hit: 101,in: [resized])!
    precondition(current == resized && current != initial)
    precondition(VMRegion.destination(current.frame,from: a,to: b,in: usable) == CGPoint(x: 3078,y: 510))
    let twin = AppWindow(id: 202,pid: 42,layer: 0,frame: resized.frame)
    let otherPID = AppWindow(id: 101,pid: 88,layer: 0,frame: resized.frame)
    precondition(VMRegion.resolve(initial,at: a,hit: 101,in: [resized,twin]) == nil)
    precondition(VMRegion.resolve(initial,at: a,hit: 101,in: [otherPID]) == nil)
    precondition(VMRegion.resolve(initial,at: a,hit: 202,in: [resized]) == nil)
    precondition(VMRegion.resolve(initial,at: a,hit: 101,in: [twin]) == nil)
    precondition(VMRegion.resolve(initial,at: .zero,hit: 101,in: [resized]) == nil)
    func belowOverlays(_ stack: [Int]) -> Int {
        CursorOverlay.sourceHit(arrow: 11,viewer: 12) { above in
            if above == 0 { return stack.first ?? 0 }
            guard let index = stack.firstIndex(of: above), index+1 < stack.count else { return 0 }
            return stack[index+1]
        }
    }
    for ids in [[11,12,101],[12,11,101],[12,101],[11,101],[101,12]] {
        precondition(VMRegion.resolve(initial,at: a,hit: belowOverlays(ids),in: [resized]) == resized)
    }
    for ids in [[11,12,202,101],[12,202,101],[202,12,101],[11,12]] {
        precondition(VMRegion.resolve(initial,at: a,hit: belowOverlays(ids),in: [resized]) == nil)
    }
    precondition(CursorOverlay.sourceHit(arrow: 11,viewer: 12) { _ in 11 } == 0)
    print("PASS VM cursor and viewer in either order, foreign window and missing target still block")
    print("PASS VM Finder drag replay, same-window resize between gestures and wrong target rejection")

    precondition(!VMRegion.Mode.text.permits("com.apple.finder") && !VMRegion.Mode.text.permits(nil))
    precondition(VMRegion.Mode.text.permits("com.apple.TextEdit") && VMRegion.Mode.text.permits("com.apple.Safari"))
    let region = CGRect(x: 3159,y: 1062,width: 572,height: 306)
    func editorPoint(_ x: CGFloat, _ window: AppWindow = resized) -> ReachPoint? {
        let fit = Fit(view: CGSize(width: 680,height: 380),source: region.size,angle: .pi/18)
        let uv = fit.inverse(fit.project(CGPoint(x: x,y: 0.5)))!
        let tip = VMRegion.hostPoint(uv,in: region)
        return ReachPoint(vmTip: tip,window: window,approved: initial,bounds: region,primaryTop: 1692)
    }
    precondition(editorPoint(0.5,twin) == nil && editorPoint(0.5,otherPID) == nil)
    precondition(ReachPoint(vmTip: CGPoint(x: 3100,y: 1200),window: resized,approved: initial,
                            bounds: region,primaryTop: 1692) == nil)
    final class Editor: WebInputDocument {
        var range = NSRange(location: 0,length: 0)
        var focusRequests = 0
        func begin(at point: ReachPoint, validate: () -> Bool) throws -> WebPress? {
            guard validate() else { throw TextFailure("invalid editor") }
            focusRequests += 1
            return nil
        }
        func insertion(at p: ReachPoint, starting: Bool) throws -> (index: Int, count: Int) {
            precondition(abs(p.quartz.y-477) < 1e-8)
            return (Int(((p.quartz.x-3159)/13).rounded()),44)
        }
        func selection() -> NSRange { range }
        func select(_ range: NSRange, validate: () throws -> Void) throws {
            try validate()
            self.range = range
        }
    }
    let editor = Editor()
    var drag = TextDrag()
    _ = try drag.handle(.leftMouseDown,at: editorPoint(0.25)!,in: editor)
    _ = try drag.handle(.leftMouseDragged,at: editorPoint(0.5)!,in: editor)
    _ = try drag.handle(.leftMouseUp,at: editorPoint(0.75)!,in: editor)
    precondition(editor.range == NSRange(location: 11,length: 22) && !drag.held)
    _ = try drag.handle(.leftMouseDown,at: editorPoint(0.25)!,in: editor)
    do {
        _ = try drag.handle(.leftMouseUp,at: editorPoint(0.75,initial)!,in: editor)
        preconditionFailure("accepted a resize during text selection")
    } catch is TextFailure { precondition(!drag.held && editor.range.length == 0) }
    print("PASS VM text profiles, rotated crop to simulated selection and mid-drag resize cancellation")
    try vmEditChecks(editorPoint(0.25)!)
    var allowed = false, verified = 0
    let input = TextInput(editor,meter: Capture(),baseline: false,valid: { _ in allowed },feedback: { event,result in
        if event.type == .leftMouseUp, case .success(let change?) = result { verified = change.after.length }
    })
    func attempt(cancel: Bool = false) {
        input.submit(.init(type: .leftMouseDown,point: editorPoint(0.25)!,received: CACurrentMediaTime()))
        input.submit(.init(type: .leftMouseDragged,point: editorPoint(0.5)!,received: CACurrentMediaTime()))
        input.submit(.init(type: .leftMouseUp,point: editorPoint(0.75)!,received: CACurrentMediaTime()))
        if cancel { input.cancel() }
        let deadline = CACurrentMediaTime()+2
        while input.busy && CACurrentMediaTime() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
        }
        precondition(!input.busy)
    }
    attempt()
    allowed = true
    attempt(cancel: true)
    precondition(editor.focusRequests == 0 && verified == 0)
    attempt()
    precondition(editor.focusRequests == 1 && verified == 22)
    print("PASS VM editor mock focus once on valid down, refused on lost approval and cancelled drag")

    typealias Target = VMSafariText.Target
    precondition(Target.resolve(["AXStaticText","AXGroup","AXWebArea"]) == .page(2))
    precondition(Target.resolve(["AXStaticText","AXLink","AXWebArea"]) == .page(2))
    precondition(Target.resolve(["AXGroup","AXWebArea"]) == .page(1))
    precondition(Target.resolve(["AXWebArea"]) == .page(0))
    precondition(Target.resolve(["AXStaticText","AXTextArea","AXWebArea"]) == .editor(1))
    for role in ["AXTextField","AXSecureTextField","AXButton","AXComboBox","AXImage","AXToolbar"] {
        precondition(Target.resolve(["AXStaticText",role,"AXWebArea"]) == nil)
    }
    precondition(Target.resolve(["AXStaticText","AXGroup"]) == nil)
    for role in ["AXLink","AXButton"] {
        let path = [role,"AXGroup","AXWebArea"]
        precondition(Target.resolve(path,allowPress: true) == .press(0))
        precondition(Target.resolve(["AXStaticText"]+path,allowPress: true) == .press(1))
        precondition(Target.resolve([role,"AXToolbar"],allowPress: true) == nil)
        precondition(Target.resolve([role,"AXSecureTextField","AXWebArea"],allowPress: true) == nil)
        precondition(Target.resolve(path) != .press(0))
    }
    precondition(Target.resolve(["AXTextArea","AXWebArea"],allowPress: true) == .editor(0))
    try vmPressChecks(editorPoint(0.25)!,near: editorPoint(0.255)!,far: editorPoint(0.5)!)
    let line = CGRect(x: 3420,y: 1287,width: 80,height: 40)
    precondition(SafariPageText.rangeMiss(line,in: region,from: a,to: b) == nil)
    precondition(SafariPageText.rangeMiss(.zero,in: region,from: a,to: b) != nil)
    precondition(SafariPageText.rangeMiss(line,in: region,from: CGPoint(x: 3310,y: 1304),to: b) != nil)
    precondition(SafariPageText.rangeMiss(line.insetBy(dx: -300,dy: 0),in: region,from: a,to: b) != nil)
    print("PASS Safari VM page and editor routing, selection-only controls inert, range bounds and whitespace")

    try pageMarkerChecks(region,editorPoint(0.25)!,editorPoint(0.75)!)
}

private func continuousPreviewChecks() throws {
    precondition(VMStreamHealth.check(age: 7,recovering: true) == .waiting)
    precondition(VMStreamHealth.check(age: 7) == .stalled)
    precondition(VMStreamHealth.check(age: nil,recovering: true) == .stalled)
    precondition(VMStreamHealth.check(age: 15,recovering: true) == .stalled)
    var gate = InputGate()
    gate.submitted(now: 0)
    precondition(gate.acknowledge(1))
    gate.submitted(now: 1)
    let recent = RemotePointer(frame: 1,sequence: 1,phase: .down,uv: .zero,option: false,sent: 8)
    precondition(!gate.accept(recent,now: 8,live: true) && gate.rejection == .pending)
    precondition(gate.acknowledge(2))
    let stale = RemotePointer(frame: 2,sequence: 2,phase: .down,uv: .zero,option: false,sent: 1)
    precondition(!gate.accept(stale,now: 8,live: true) && gate.rejection == .expired)
    let fresh = RemotePointer(frame: 2,sequence: 3,phase: .down,uv: .zero,option: false,sent: 8)
    precondition(gate.accept(fresh,now: 8,live: true))
    print("PASS VM seven-second pause rejects input until a new frame and fresh press")
    // The first user can approve while the other side is still selecting.
    // Test either order and two notices crossing on the wire.
    for simultaneous in [false,true] {
        var first = VMExchange(), second = VMExchange()
        guard case .selectionReady = try first.choose(.control,continuing: true) else { preconditionFailure() }
        precondition(first.waiting == .control && first.local == nil && !first.ready)
        precondition((try? first.approve(.control)) == nil)
        precondition((try? first.receive(.presented(1))) == nil)
        if simultaneous {
            guard case .selectionReady = try second.choose(.text,continuing: true) else { preconditionFailure() }
            try first.noteSelection()
        }
        try second.noteSelection()
        precondition((try? second.noteSelection()) == nil && !second.viewing && !second.sharing)
        let grant = try simultaneous ? second.finishWaiting()! : second.choose(.text,continuing: true)
        guard case .consent = try first.receive(grant) else { preconditionFailure() }
        let reply = try first.finishWaiting()!
        guard case .consent = try second.receive(reply) else { preconditionFailure() }
        precondition(first.ready && second.ready && first.remote == .text && second.remote == .control)
        precondition((try? second.finishWaiting()) == nil)
    }
    var legacy = VMExchange()
    guard case .grant(.pointer) = try legacy.choose(.pointer,continuing: false) else { preconditionFailure() }
    let id = UUID()
    for msg in [PeerMessage.continuousHello,.selectionReady] {
        let wire = try Packet(id,msg).encode()
        _ = try Packet.decode(wire.dropFirst(8),sizes: Packet.lengths(wire.prefix(8)),session: id)
        precondition((try? Packet(id,msg).encode(video: Data([1]))) == nil)
    }
    print("PASS VM continuous preview, simultaneous approvals, private and legacy grants, no premature control")
}

private func checkWindowDrag() {
    // Replay the host's offset display and approved Safari frame with an
    // owned offscreen panel in place of another process's AXPosition.
    let area = CGRect(x: 3008,y: 254,width: 1800,height: 1125)
    let rect = CGRect(x: 3437,y: 565,width: 1305,height: 720)
    let window = NSPanel(contentRect: rect,styleMask: .borderless,backing: .buffered,defer: false)
    let initial = AppWindow(id: 45,pid: getpid(),layer: 0,frame: window.frame)
    let crop = CGRect(x: 3474,y: 591,width: 681,height: 606)
    let fit = Fit(view: CGSize(width: 720,height: 500),source: crop.size,angle: .pi/18)
    func p(_ x: CGFloat,_ y: CGFloat) -> CGPoint {
        let q = fit.project(CGPoint(x: x,y: y))
        return VMRegion.hostPoint(fit.inverse(q)!,in: crop)
    }
    let grab = p(0.5,0.5)
    var writes = [CGPoint]()
    var result: (Int?,String?)?
    var covered = false
    var bound = false
    func gesture(status: AXError = .success, applied: Bool = true) -> VMWindowDrag {
        window.setFrame(rect,display: false)
        result = nil
        covered = false
        writes = []
        bound = false
        return VMWindowDrag(initial,at: grab,in: area,bind: {
            DispatchQueue.main.sync { bound = true }
            return { point in
                DispatchQueue.main.sync {
                    writes.append(point)
                    if applied { window.setFrameOrigin(point) }
                }
                return status
            }
        },visible: { _ in
            covered ? nil : AppWindow(id: 45,pid: getpid(),layer: 0,frame: window.frame)
        },finish: { result = ($0,$1) })
    }
    func waitFor(_ condition: () -> Bool) {
        let limit = CACurrentMediaTime()+1
        while !condition() && CACurrentMediaTime() < limit {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
        }
        precondition(condition())
    }
    func send(_ drag: VMWindowDrag, _ point: CGPoint, up: Int? = nil, age: Double = 0) {
        drag.submit(.init(tip: point,sent: CACurrentMediaTime()-age,release: up))
    }
    let drag = gesture()
    drag.prepare()
    waitFor { bound }
    precondition(writes.isEmpty)
    send(drag,p(0.40,0.46))
    waitFor { !writes.isEmpty }
    precondition(!drag.released && result == nil && window.frame.origin == CGPoint(x: 3369,y: 589))
    for i in 1...40 { send(drag,p(0.4+CGFloat(i)*0.004,0.55)) }
    waitFor { writes.count >= 2 }
    precondition(!drag.released && window.frame.origin == CGPoint(x: 3478,y: 535))
    send(drag,grab,up: 43)
    waitFor { result != nil }
    precondition(writes.count == 3 && result?.0 == 43 && result?.1 == nil && window.frame == rect)
    let timedOut = gesture(status: .cannotComplete)
    send(timedOut,p(0.40,0.46),up: 44)
    waitFor { result != nil }
    precondition(writes.count == 1 && result?.0 == 44 && result?.1 == nil && window.frame.origin == writes[0])
    let unchanged = gesture(status: .cannotComplete,applied: false)
    send(unchanged,p(0.40,0.46),up: 45)
    waitFor { result != nil }
    precondition(writes.count == 1 && result?.1 != nil && window.frame == rect)
    print("PASS VM AX timeout accepted only after readback and never replayed")
    let stop = gesture()
    send(stop,p(0.6,0.5)); stop.cancel()
    let occluded = gesture()
    send(occluded,p(0.6,0.5)); covered = true
    waitFor { result != nil }
    precondition(result?.1 != nil && writes.isEmpty)
    let stale = gesture()
    send(stale,p(0.6,0.5),age: 0.3)
    precondition(result?.1 != nil && writes.isEmpty)
    let resized = gesture()
    send(resized,p(0.4,0.5))
    window.setContentSize(CGSize(width: rect.width-20,height: rect.height))
    waitFor { result != nil }
    precondition(result?.1 != nil && writes.isEmpty)
    print("PASS live window follows rotated drag before up, coalesces burst, returns to grab, rejects cancel, coverage, resize and expiry")
}

private func pageMarkerChecks(_ crop: CGRect, _ left: ReachPoint, _ right: ReachPoint) throws {
    // Real CF marker objects, synthetic WebKit attribute answers. Only
    // positions, marker ranges, bounds and lengths are available here.
    var first: UInt8 = 11, last: UInt8 = 33
    let a = AXTextMarkerCreate(nil,&first,1), b = AXTextMarkerCreate(nil,&last,1)
    let pair = AXTextMarkerRangeCreate(nil,a,b)
    var inside = true, samePage = true, readback = true
    var writes = 0
    let page = SafariPageText(bounds: crop,checkPage: { _ in
        if !samePage { throw TextFailure("changed page") }
    },lookup: { name,argument in
        switch name {
        case "AXTextMarkerForPosition":
            var pt = CGPoint.zero
            precondition(AXValueGetValue(argument as! AXValue,.cgPoint,&pt))
            return pt.x < crop.midX ? a : b
        case "AXTextMarkerRangeForUnorderedTextMarkers":
            let endpoints = argument as! [AXTextMarker]
            if CFEqual(endpoints[0],endpoints[1]) { return AXTextMarkerRangeCreate(nil,endpoints[0],endpoints[1]) }
            return pair
        case "AXLengthForTextMarkerRange":
            let r = argument as! AXTextMarkerRange
            return NSNumber(value: CFEqual(AXTextMarkerRangeCopyStartMarker(r),AXTextMarkerRangeCopyEndMarker(r)) ? 0 : 22)
        case "AXBoundsForTextMarkerRange":
            var rect = CGRect(x: left.quartz.x,y: left.quartz.y-8,width: right.quartz.x-left.quartz.x,height: 16)
            if !inside { rect.origin.x -= crop.width }
            return AXValueCreate(.cgRect,&rect)!
        case "AXSelectedTextMarkerRange":
            return readback ? pair : AXTextMarkerRangeCreate(nil,a,a)
        default: preconditionFailure("unexpected AX request \(name)")
        }
    },write: { _ in writes += 1; return .success })
    func apply(_ type: NSEvent.EventType, _ p: ReachPoint) throws -> Int? {
        try page.handle(type,at: p,validate: {})?.after.length
    }
    for (start,end) in [(left,right),(right,left)] {
        _ = try apply(.leftMouseDown,start)
        _ = try apply(.leftMouseDragged,start)
        inside = false
        _ = try apply(.leftMouseDragged,end)
        inside = true
        let actual = try apply(.leftMouseUp,end)
        precondition(actual == 22)
    }
    precondition(writes == 2)
    func reject() throws {
        _ = try apply(.leftMouseDown,left)
        do {
            _ = try apply(.leftMouseUp,right)
            preconditionFailure("accepted invalid page drag")
        } catch is TextFailure { }
    }
    inside = false
    try reject()
    inside = true
    samePage = false
    try reject()
    precondition(writes == 2)
    samePage = true
    readback = false
    try reject()
    precondition(writes == 3)
    print("PASS rotated Safari page markers in both directions without document indexes, crop, page change and readback failure")
}

private func liveRectangleChecks(screen: CGRect) throws {
    _ = NSApplication.shared
    let video = CALayer()
    let surface = DrawingPanel(frame: CGRect(x: -1250,y: 100,width: 256,height: 256),video: video,peer: "Test")
    for size in [CGSize(width: 16,height: 16),CGSize(width: 596,height: 351),CGSize(width: 119,height: 99)] {
        let frame = LiveRectangle.frame(size,in: screen)
        let next = LiveRectangle.backing(for: frame,in: screen,previous: nil)
        let image = CGRect(x: 0,y: next.height-frame.height,width: frame.width,height: frame.height-LiveRectangle.bar)
        surface.place(image,backing: next)
        precondition(surface.ignoresMouseEvents && !surface.hidesOnDeactivate && surface.frame == next)
        precondition(surface.contentView?.layer === surface.root && video.superlayer === surface.root)
        precondition(video.frame.equalTo(image) && surface.root.bounds.contains(image))
        precondition(surface.root.sublayers?.last?.frame.minY == image.maxY)
    }
    let outline = surface.root.sublayers!.first!
    precondition(surface.backgroundColor == .clear && !surface.isOpaque && !video.isOpaque)
    precondition(outline.borderWidth > 0 && outline.backgroundColor == nil && video.backgroundColor == nil)
    surface.videoReady()
    surface.videoReady()
    precondition(outline.superlayer == nil && video.superlayer === surface.root)
    print("PASS VM live preview stays transparent until a picture arrives and removes only its waiting outline")
    precondition(video.superlayer === surface.root && surface.root.sublayers?.count == 2)
    print("PASS VM hosted preview keeps the video and separate title through approval")
    var state = LiveRectangle.Sender()
    // The local red 64 x 64 fixture from VMCheck.swift. Exercise the
    // real compressed sample path without requiring an active AV decoder.
    let redStamp = VideoStamp(number: 1,received: 1,width: 64,height: 64,
        points: CGSize(width: 64,height: 64),
        sps: Data(base64Encoded: "Z01ACuyiE2AiAAADAAIAAAMAZB4kSyw=")!,
        pps: Data(base64Encoded: "aOvjyyA=")!)
    let idr = Data(base64Encoded: "ZYiEACv//tjn8yyTl3q36DTaRLapcOrL2vgZCbdHQlguA1g9ow==")!
    let redBody = withUnsafeBytes(of: UInt32(idr.count).bigEndian) { Data($0) } + idr
    let format = try PortalSamples(redStamp)
    let sample = try format.sample(redStamp,redBody)
    sample.sampleAttachments[0][.displayImmediately] = true
    precondition(sample.isValid && sample.numSamples == 1 && sample.imageBuffer == nil)
    precondition(sample.dataBuffer?.dataLength == redBody.count && sample.formatDescription?.dimensions.width == 64)
    precondition((try? format.sample(redStamp,Data())) == nil)
    print("PASS preview AVCC keyframe packaged without application BGRA decode")
    var backing: CGRect?
    var changes = 0
    for i in 0...360 {
        let w = CGFloat(i <= 260 ? 16+i*3 : 796-(i-260)*6)
        let size = CGSize(width: w,height: w*0.75)
        let frame = LiveRectangle.frame(size,in: screen)
        let next = LiveRectangle.backing(for: frame,in: screen,previous: backing)
        precondition(next.contains(frame) && screen.contains(next) && next.maxY == screen.maxY)
        if next != backing { changes += 1 }
        backing = next
    }
    precondition(changes <= 7)
    precondition(LiveRectangle.previewScale(CGSize(width: 681,height: 606),backing: 2) == 1)
    precondition(LiveRectangle.previewScale(CGSize(width: 140,height: 80),backing: 2) == 2)
    print("PASS 361 preview sizes with",changes,"backing configurations, anchored shrink and Retina resolution policy")
    var layout = LiveRectangle.Layout()
    try layout.update(1,CGSize(width: 100,height: 120))
    try layout.update(1,CGSize(width: 200,height: 300))
    let stale = CGSize(width: 100,height: 120)
    let first = try layout.picture(1,number: 1,capturedSize: stale,interactive: true)
    precondition(first.width == 200 && layout.number == 1)
    precondition((try? layout.picture(1,number: 1,capturedSize: stale,interactive: true)) == nil)
    var legacy = LiveRectangle.Layout()
    precondition((try? legacy.picture(1,number: 1,capturedSize: stale,interactive: false)) == stale)
    precondition((try? layout.update(2,CGSize(width: 200,height: 300))) == nil)
    layout.clear()
    precondition((try? layout.picture(1,number: 1,capturedSize: stale,interactive: true)) == nil)
    precondition((try? layout.update(1,CGSize(width: 200,height: 300))) == nil)
    try layout.update(2,CGSize(width: 270,height: 120))
    precondition((try? Packet(UUID(),.drawingSize(2,.zero)).encode()) == nil)
    print("PASS independent resize dimensions, stale generations, overlap and invalid packet")
    let r = CGRect(x: screen.minX+12.6,y: screen.maxY-130.7,width: 240.8,height: 100.6)
    let cropped = LiveRectangle.crop(r,in: screen,scale: 2)!
    let actual = VMRegion.hostBounds(cropped,display: screen)
    precondition(r.contains(actual) && cropped == CGRect(x: 13,y: 31,width: 240,height: 99))
    precondition(LiveRectangle.crop(r.offsetBy(dx: -20,dy: 0),in: screen,scale: 2) == nil)
    precondition(LiveRectangle.crop(CGRect(x: -512,y: 83,width: 512,height: 15),in: screen,scale: 1) == nil)
    precondition(LiveRectangle.crop(screen,in: screen,scale: 3) == nil)
    precondition(state.take() == nil)
    state.begin()
    state.rect = cropped
    precondition(state.take() == cropped && state.waiting)
    state.rect = CGRect(x: 10,y: 10,width: 300,height: 120)
    state.rect = CGRect(x: 10,y: 10,width: 70,height: 50)
    precondition(state.take() == nil && !state.acknowledge(1,2))
    precondition(state.acknowledge(1,1) && state.take()?.width == 70)
    state.close()
    precondition(state.take() == nil && !state.acknowledge(1,2))
    state.begin()
    state.rect = cropped
    precondition(state.take() == cropped && !state.acknowledge(1,1) && state.acknowledge(2,1))
    let small = LiveRectangle.frame(CGSize(width: 50,height: 90),in: screen)
    let big = LiveRectangle.frame(CGSize(width: 1300,height: 900),in: screen)
    let limited = LiveRectangle.frame(CGSize(width: 3000,height: 2000),in: screen)
    precondition(small.maxY == big.maxY && small.minX == big.minX && small.width == 50 && big.width == 1300)
    precondition(screen.contains(limited) && limited.height <= screen.height)
    // Replay both A44CCC screens. Previously the host shrank a 646 pt
    // picture to 599 pt and both viewers could relocate to another corner.
    let host = CGRect(x: 3008,y: 254,width: 1800,height: 1125)
    let guest = CGRect(x: 0,y: 93,width: 2190,height: 1141)
    for display in [host,guest,screen] {
        let space = LiveRectangle.previewArea(display)
        for size in [CGSize(width: 646,height: 173),CGSize(width: 647,height: 607),
                     CGSize(width: 112,height: 74),CGSize(width: 2048,height: 2000)] {
            let position = LiveRectangle.Placement(size: size,area: space)
            let live = LiveRectangle.frame(size,in: space)
            for header in [CGFloat(80),40] {
                let panel = position.panel(header: header)
                let video = position.viewport(header: header)
                precondition(display.contains(panel) && panel.maxY <= display.maxY-66)
                precondition(panel.width >= 500 && panel.height >= 240)
                precondition(video.offsetBy(dx: panel.minX,dy: panel.minY) == position.image)
                precondition(position.image.minX == live.minX && position.image.minY == live.minY)
                precondition(position.image.width == live.width && position.image.height == live.height-LiveRectangle.bar)
            }
        }
    }
    print("PASS VM A44CCC both interactive images preserve preview placement and size with overlapping crops")
    print("PASS live rectangle inward rounding, offset scale, bounds, resizing, latest crop only, late and duplicate acknowledgements")

    let session = UUID()
    let stamp = VideoStamp(number: 1,received: 50,width: 768,height: 512,points: LiveRectangle.canvas,sps: Data([1]),pps: Data([2]))
    let body = Data([1,2,3])
    let message = PeerMessage.drawing(1,cropped.size,stamp)
    let wire = try Packet(session,message).encode(video: body)
    let result = try Packet.decode(wire.dropFirst(8),sizes: Packet.lengths(wire.prefix(8)),session: session)
    guard case .drawing(1,let size,let decoded) = result.0 else { preconditionFailure() }
    precondition(size == cropped.size && decoded == stamp && result.1 == body)
    precondition((try? Packet(session,message).encode()) == nil)
    precondition((try? Packet(session,.drawing(1,.zero,stamp)).encode(video: body)) == nil)
    precondition((try? Packet(session,.drawn(1,0)).encode()) == nil)
    var normal = VMExchange()
    precondition((try? normal.receive(message)) == nil && !normal.ready && !normal.viewing)
    precondition((try? normal.receive(.presented(1))) == nil)
    print("PASS live rectangle packet size and body checks, no committed video or input before grants")
}

private func vmPressChecks(_ p: ReachPoint, near: ReachPoint, far: ReachPoint) throws {
    final class Page: NSObject, WebInputDocument {
        var identity = 1, count = 0, menus = 0
        func showMenu(at point: ReachPoint, validate: () -> Bool) throws -> String {
            guard validate() else { throw TextFailure("denied menu") }
            menus += 1
            return "AXLink"
        }
        lazy var button = NSButton(title: "Press me",target: self,action: #selector(hit(_:)))
        @objc func hit(_ sender: Any) { count += 1 }
        func begin(at point: ReachPoint, validate: () -> Bool) throws -> WebPress? {
            WebPress(role: "AXButton") { [self,identity] _, validate in
                guard identity == self.identity, validate() else { throw TextFailure("button changed") }
                // This is an owned AppKit action, not an AX hit on Safari.
                // Check the target invocation independently of the return.
                DispatchQueue.main.sync { _ = self.button.accessibilityPerformPress() }
            }
        }
        func insertion(at p: ReachPoint, starting: Bool) -> (index: Int, count: Int) { preconditionFailure() }
        func selection() -> NSRange { preconditionFailure() }
        func select(_ range: NSRange, validate: () throws -> Void) throws { preconditionFailure() }
    }
    let page = Page()
    var allowed = true, receipts = 0, failures = 0
    let worker = TextInput(page,meter: Capture(),baseline: false,valid: { _ in allowed },feedback: { _,result in
        guard case .failure = result else { preconditionFailure() }
        failures += 1
    })
    worker.onPress = { event,role in
        precondition(event.type == .leftMouseUp && role == "AXButton")
        receipts += 1
    }
    func send(_ type: NSEvent.EventType, _ at: ReachPoint, age: Double = 0) {
        worker.submit(.init(type: type,point: at,received: CACurrentMediaTime()-age))
    }
    func drain() {
        let limit = CACurrentMediaTime()+2
        while worker.busy && CACurrentMediaTime() < limit {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
        }
        precondition(!worker.busy)
    }
    send(.leftMouseDown,p); drain()
    precondition(page.count == 0)
    send(.leftMouseUp,near); send(.leftMouseUp,near); drain()
    precondition(page.count == 1 && receipts == 1)
    send(.leftMouseDown,p); send(.leftMouseDragged,far); send(.leftMouseUp,p); drain()
    send(.leftMouseDown,p); drain(); page.identity += 1; send(.leftMouseUp,p); drain()
    send(.leftMouseDown,p); drain(); send(.leftMouseUp,p,age: 1); drain()
    allowed = false
    send(.leftMouseDown,p); send(.leftMouseUp,p); drain()
    allowed = true
    send(.leftMouseDown,p); drain(); worker.cancel(); send(.leftMouseUp,p); drain()
    precondition(page.count == 1 && receipts == 1 && failures == 4)
    print("PASS VM rotated Safari role fixtures, one offscreen NSButton action, coalesced drag, retarget, expiry and cancellation")

    precondition(VMSafariText.menuTarget(["AXStaticText","AXLink","AXWebArea"]) == 1)
    precondition(VMSafariText.menuTarget(["AXStaticText","AXWebArea"]) == 0)
    precondition(VMSafariText.menuTarget(["AXStaticText","AXSecureTextField","AXWebArea"]) == nil)
    precondition(VMSafariText.menuTarget(["AXToolbar"]) == nil)
    worker.onPress = { event,role in
        precondition(event.type == .rightMouseDown && role == "AXLink")
        receipts += 1
    }
    send(.rightMouseDown,p); drain()
    allowed = false
    send(.rightMouseDown,p); drain()
    allowed = true
    send(.rightMouseDown,p,age: 1); drain()
    precondition(page.count == 1 && page.menus == 1 && receipts == 2 && failures == 6)
    let request = RemotePointer(frame: 1,sequence: 1,phase: .context,uv: CGPoint(x: 0.5,y: 0.5),option: false,sent: 0)
    for grant in [VMGrant.pointer,.move,.text,.control] {
        var flow = VMExchange()
        _ = try flow.approve(grant)
        _ = try flow.receive(.grant(.control))
        let allowed = (try? flow.receive(.pointer(request))) != nil
        precondition(allowed == (grant == .control))
    }
    print("PASS scoped right click, editor toolbar exclusions, expiry and control grant")
    struct OldRelease: Codable {
        let frame,sequence: Int
        let phase: RemotePointer.Phase
        let uv: CGPoint
        let option: Bool
        let sent: Double
    }
    let prior = OldRelease(frame: 1,sequence: 2,phase: .up,uv: .zero,option: false,sent: 1)
    var release = try JSONDecoder().decode(RemotePointer.self,from: JSONEncoder().encode(prior))
    precondition(release.wantsPressReceipt == nil)
    release.wantsPressReceipt = true
    let oldReader = try JSONDecoder().decode(OldRelease.self,from: JSONEncoder().encode(release))
    precondition(oldReader.sequence == 2 && oldReader.phase == .up)
    let session = UUID()
    let payload = try Packet(session,.response(UUID(),release)).encode()
    let message = try Packet.decode(payload.dropFirst(8),sizes: Packet.lengths(payload.prefix(8)),session: session)
    guard case .response(_,let response) = message.0, response.wantsPressReceipt == true else { preconditionFailure() }
    let invalid = RemotePointer(frame: 1,sequence: 1,phase: .down,uv: .zero,option: false,sent: 1,wantsPressReceipt: true)
    precondition(!invalid.validPayload)
    var state = VMEditState()
    state.released(2)
    precondition(!state.receive(.pressSent,sequence: 1,now: 1))
    precondition(state.receive(.pressSent,sequence: 2,now: 1) && !state.enabled)
    precondition(!state.receive(.caret,sequence: 2,now: 1))
    print("PASS VM v3 release compatibility and opt-in press feedback never enables typing")
}

private func vmPickerChecks() {
    let picker = Selection(frame: CGRect(x: 0,y: 0,width: 1100,height: 720))
    picker.box = CGRect(x: 265,y: 275,width: 481,height: 341)
    var approvals = [VMGrant]()
    picker.finish = { if $0 == nil { approvals.append(.pointer) } }
    picker.approveControl = { approvals.append(.control) }
    func key(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
        picker.keyDown(with: NSEvent.keyEvent(with: .keyDown,location: .zero,modifierFlags: flags,timestamp: 1,
                                             windowNumber: 0,context: nil,characters: text,charactersIgnoringModifiers: text,
                                             isARepeat: false,keyCode: code)!)
    }
    picker.showChoices(scope: "TextEdit",windows: [picker.box])
    var toggles = 0
    picker.toggleLive = { toggles += 1 }
    key("l",37,.command)
    precondition(toggles == 0)
    key("l",37)
    precondition(toggles == 1 && approvals.isEmpty)
    key("\r",36)
    key("\r",76)
    key("c",8,.command)
    precondition(approvals.isEmpty)
    key("c",8)
    precondition(approvals == [.control])
    picker.clearChoices()
    key("c",8)
    key("p",35)
    precondition(approvals == [.control])
    picker.showChoices(scope: nil,windows: [])
    key("c",8)
    key("\r",36)
    key("p",35)
    precondition(approvals == [.control,.pointer])
    picker.clearChoices()
    picker.approveControl = nil
    key("\r",36)
    precondition(approvals == [.control,.pointer,.pointer])
    print("PASS VM AppKit picker requires explicit C or P, rejects Return and Cmd-C, one-way Return preserved")
}

private func vmEditChecks(_ p: ReachPoint) throws {
    let line = VMInsertion(anchor: 2,text: "hi👋")
    let input = RemotePointer(frame: 1,sequence: 3,phase: .insert,uv: .zero,option: false,sent: 51,insertion: line)
    for denied in [VMGrant.pointer,.move,.text] {
        var link = VMExchange()
        _ = try link.approve(denied)
        _ = try link.receive(.grant(.control))
        precondition((try? link.receive(.pointer(input))) == nil)
        precondition((try? link.receive(.editStatus(2,.caret))) == .viewer)
    }
    var session = VMExchange()
    _ = try session.approve(.control)
    _ = try session.receive(.grant(.pointer))
    precondition((try? session.receive(.editStatus(2,.caret))) == nil)
    precondition((try? session.receive(.pointer(input))) == .source)
    _ = try session.withdraw()
    precondition((try? session.receive(.pointer(input))) == .discard)
    for value in ["","a\nb","\t","\u{0}","\u{2028}",String(repeating: "🙂",count: 65)] {
        var invalid = input
        invalid.insertion = VMInsertion(anchor: 2,text: value)
        precondition((try? Packet(UUID(),.response(UUID(),invalid)).encode()) == nil)
    }
    let unexpected = RemotePointer(frame: 1,sequence: 3,phase: .hover,uv: .zero,option: false,sent: 51,insertion: line)
    precondition((try? Packet(UUID(),.pointer(unexpected)).encode()) == nil)
    var ui = VMEditState()
    ui.released(2)
    precondition(!ui.receive(.caret,sequence: 1,now: 50))
    precondition(ui.receive(.caret,sequence: 2,now: 50))
    precondition(!ui.receive(.caret,sequence: 2,now: 52))
    precondition(ui.prepare(line.text,sequence: 3,now: 80) == nil)
    ui.released(2)
    precondition(ui.receive(.caret,sequence: 2,now: 50))
    precondition(ui.prepare(line.text,sequence: 3,now: 51) == line)
    precondition(ui.prepare(line.text,sequence: 4,now: 52) == nil)
    precondition(!ui.receive(.inserted,sequence: 4,now: 52))
    precondition(ui.receive(.inserted,sequence: 3,now: 52))
    print("PASS VM edit payload bounds, per-direction authority, withdrawal, expired and duplicate viewer actions")

    let caret = NSRange(location: 1,length: 0)
    let change = TextDrag.Change(before: caret,after: caret,count: 2,writable: true)
    let verified = VMEditAnchor(sequence: 2,point: p,change: change,issued: 50)
    var anchor: VMEditAnchor? = verified
    precondition(VMEditAnchor.take(&anchor,for: input,now: 51) != nil)
    precondition(VMEditAnchor.take(&anchor,for: input,now: 51) == nil)
    anchor = verified
    precondition(VMEditAnchor.take(&anchor,for: input,now: 80) == nil && anchor == nil)
    anchor = VMEditAnchor(sequence: 1,point: p,change: change,issued: 50)
    precondition(VMEditAnchor.take(&anchor,for: input,now: 51) == nil && anchor == nil)
    final class Editor: TextDocument {
        var canInsert = true, ignore = false
        var range = NSRange(location: 1,length: 0)
        var count = 2, writes = 0, index = 1
        func insertion(at point: ReachPoint, starting: Bool) -> (index: Int, count: Int) { (index,count) }
        func selection() -> NSRange { range }
        func select(_ range: NSRange, validate: () throws -> Void) throws { try validate(); self.range = range }
        func characterCount() -> Int { count }
        func insert(_ text: String, validate: () throws -> Void) throws {
            try validate()
            writes += 1
            if !ignore { count += text.utf16.count; range.location += text.utf16.count }
        }
    }
    let editor = Editor()
    let edit = TextCommit(caret: caret,count: 2,text: line.text)
    func denied() -> Bool { (try? edit.apply(at: p,in: editor,validate: {})) == nil }
    editor.canInsert = false
    precondition(denied())
    editor.canInsert = true
    editor.range.length = 1
    precondition(denied())
    editor.range = caret
    editor.count = 3
    precondition(denied())
    editor.count = 2
    editor.index = 0
    precondition(denied() && editor.writes == 0)
    editor.index = 1
    editor.ignore = true
    precondition(denied() && editor.writes == 1)
    editor.ignore = false
    var allowed = false, completed = false
    let worker = TextInput(editor,meter: Capture(),baseline: false,valid: { _ in allowed },feedback: { _,_ in })
    func attempt(cancel: Bool = false, age: Double = 0) -> Bool {
        completed = false
        worker.commit(edit,at: p,received: CACurrentMediaTime()-age) { result in
            if case .success = result { completed = true }
        }
        if cancel { worker.cancel() }
        let deadline = CACurrentMediaTime()+2
        while worker.busy && CACurrentMediaTime() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
        }
        precondition(!worker.busy)
        return completed
    }
    precondition(!attempt())
    allowed = true
    precondition(!attempt(cancel: true) && !attempt(age: 1) && editor.writes == 1)
    precondition(attempt() && editor.writes == 2 && editor.count == 6 && editor.range.location == 5)
    print("PASS VM one-shot caret, changed and read-only editors, missing readback, worker cancellation and Unicode count")
}

// Exercise the real TLS configuration only on loopback. No capture, shared
// directory, VM listener or interaction with any other process.
func vmTLSCheck() throws {
    let vm = try VMInvite.fresh()
    let settings = vm.parameters(source: true,tcp: NWProtocolTCP.Options())
    settings.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),port: .any)
    let server = try NWListener(using: settings)
    var viewer: NWConnection?, incoming: NWConnection?
    server.newConnectionHandler = { candidate in
        incoming = candidate
        candidate.stateUpdateHandler = { state in
            if case .failed(let error) = state { print("VM TLS server",error); exit(1) }
            if case .ready = state {
                guard let m = incoming?.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                      sec_protocol_metadata_get_negotiated_tls_ciphersuite(m.securityProtocolMetadata) == VMInvite.cipher
                else { print("VM TLS wrong cipher"); exit(1) }
                incoming?.send(content: Data([42]),completion: .idempotent)
            }
        }
        candidate.start(queue: .main)
    }
    server.stateUpdateHandler = { state in
        switch state {
        case .ready:
            viewer = NWConnection(host: .ipv4(.loopback),port: server.port!,
                using: vm.parameters(source: false,tcp: NWProtocolTCP.Options()))
            viewer?.start(queue: .main)
            viewer?.receive(minimumIncompleteLength: 1,maximumLength: 1) { data,_,_,_ in
                guard data == Data([42]) else { print("VM TLS failed"); exit(1) }
                print("PASS VM TLS-PSK handshake and byte on localhost")
                exit(0)
            }
        case .waiting(let reason),.failed(let reason): print("VM TLS loopback unavailable",reason); exit(1)
        default: break
        }
    }
    server.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now()+8) { print("VM TLS timeout"); exit(1) }
    dispatchMain()
}
