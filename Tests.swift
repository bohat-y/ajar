import ScreenCaptureKit
import AppKit
import CoreGraphics
import Foundation
import Dispatch
import QuartzCore

func distance(_ p: CGPoint, _ q: CGPoint) -> CGFloat { hypot(p.x-q.x,p.y-q.y) }
let ten = CGFloat.pi/18

@main
struct Tests {
    static func main() throws {
        if CommandLine.arguments.last == "vm-tls" { try vmTLSCheck(); return }
        if CommandLine.arguments.contains("latency") {
            latency()
            return
        }
        if CommandLine.arguments.contains("desktop-peer") {
            desktopPeer()
            return
        }
        if CommandLine.arguments.contains("peer") {
            var pointer = Pointer()
            receive(Input.self, from: .standardInput) { event in
                guard let event else { exit(0) }
                pointer.apply(event,bounds: CGRect(x: 0,y: 0,width: 704,height: 464))
                send([pointer.marker.x,pointer.marker.y,pointer.held ? 1 : 0,
                      pointer.position == nil ? 0 : 1],to: .standardOutput)
            }
            dispatchMain()
        }

        try vmChecks()
        let left = CGRect(x: -1440,y: 250,width: 1440,height: 900)
        let selectedBox = CGRect(x: -1400,y: 580,width: 640,height: 400)
        let expected = CGRect(x: 40,y: 170,width: 640,height: 400)
        precondition(selected(selectedBox,in: left) == expected)
        precondition(selected(selectedBox.offsetBy(dx: 800,dy: 0),in: left) == nil)
        let frame = CGRect(x: 65,y: -100,width: 704,height: 492)
        let content = CGRect(x: 65,y: -100,width: 704,height: 464)
        precondition(local(content,in: frame).minY == 28)
        for backing in [CGFloat(1),2] {
            for k in [CGFloat(1),0.75] {
                let r = CGRect(x: 8,y: 10,width: 704*k,height: 492*k)
                let buffer = CGSize(width: 1500,height: 1200)
                for rect in [r, r.applying(CGAffineTransform(scaleX: backing,y: backing))] {
                    let actual = pixelCrop(grid, full: frame.size,rect: rect,backing: backing,
                                           contentScale: k,buffer: buffer)
                    precondition(actual == CGRect(x: (8+32*k)*backing,y: (10+32*k)*backing,
                                                  width: 640*k*backing,height: 400*k*backing))
                }
            }
        }
        precondition(pixelCrop(grid, full: frame.size,rect: frame,backing: 2,
                               contentScale: 1,buffer: CGSize(width: 9,height: 9)) == nil)
        print("PASS offset, cross-display rejection, title inset, 1x/2x, 0.75/1 scales, geometry mismatch")

        // Grid's 28 pt title inset moves the recorded selection from y=322 to 350.
        let resized = CGSize(width: 888, height: 1109)
        func recordedCrop(_ height: CGFloat, full: CGSize) -> CGRect? {
            pixelCrop(CGRect(x: 174, y: 350, width: 253, height: 114), full: full,
                      rect: CGRect(x: 0, y: 0, width: 394.75564312934875, height: height),
                      backing: 2, contentScale: 0.44454464316368103,
                      buffer: CGSize(width: 1408, height: 986))
        }
        let recordedHeight: CGFloat = 493.00000926852226
        precondition(recordedCrop(recordedHeight, full: resized) == CGRect(x: 155, y: 312, width: 224, height: 100))
        precondition(recordedCrop(493.25, full: resized) == nil)
        precondition(recordedCrop(recordedHeight, full: CGSize(width: 704, height: 493)) == nil)
        print("PASS recorded resize, reject real overflow and stale dimensions")

        let corners = [CGPoint.zero,CGPoint(x:1,y:0),CGPoint(x:1,y:1),CGPoint(x:0,y:1)]
        var worst: CGFloat = 0, cancellation: CGFloat = 0, quantized: CGFloat = 0, count = 0, rejected = 0
        for angle in [CGFloat(0),ten,-ten,CGFloat.pi/2,1.017] {
            let fit = Fit(view: CGSize(width: 520,height: 360),source: grid.size,angle: angle)
            precondition(fit.inverse(.zero) == nil)
            for i in 0...40 {
                for j in 0...40 {
                    let uv = CGPoint(x: Double(i)/40,y: Double(j)/40)
                    let q = fit.project(uv)
                    let recovered = fit.inverse(q)!
                    worst = max(worst,2*distance(point(uv,in: grid),point(recovered,in: grid)))
                    // Idealized nearest point on a half-point input lattice at 2x.
                    let snapped = CGPoint(x: (q.x*2).rounded()/2, y: (q.y*2).rounded()/2)
                    if let p = fit.inverse(snapped) {
                        quantized = max(quantized,2*distance(point(uv,in: grid),point(p,in: grid)))
                    } else { rejected += 1 }
                    let delta = CGPoint(x: q.x-260,y: q.y-180)
                    cancellation = max(cancellation,distance(rotate(rotate(delta,ten),-ten),delta))
                    count += 1
                }
            }
            for uv in [CGPoint(x:-0.001,y:0.5),CGPoint(x:1.001,y:0.5),
                       CGPoint(x:0.5,y:-0.001),CGPoint(x:0.5,y:1.001)] {
                precondition(fit.inverse(fit.project(uv)) == nil)
            }
        }
        precondition(worst < 1e-8 && cancellation < 1e-8)
        print("PASS",count,"samples max source px @2x",worst,"+10/-10 residual pt",cancellation)
        print("2x rounded portal input max accepted source px",quantized,"outside",rejected)
        let v = zip([CGPoint(x:10,y:15),CGPoint(x:90,y:6),CGPoint(x:100,y:120),CGPoint(x:0,y:95)],
                    corners).map { Vertex(p:$0,uv:$1) }
        let m = [(v[0],v[0],v[1]),(v[0],v[1],v[2]),(v[0],v[2],v[3])]
        for a in v { precondition(distance(unwarp(a.p,mesh:m)!,a.uv) < 1e-12) }
        precondition(unwarp(CGPoint(x:55,y:67.5),mesh:m) == CGPoint(x:0.5,y:0.5))
        precondition(unwarp(.zero,mesh:m) == nil)
        precondition(distance(unwarp(CGPoint(x:27.5,y:81.25),mesh:m)!,CGPoint(x:0.25,y:0.75)) < 1e-12)
        for n in [1,2,640,1280] {
            for p in [0.0,0.01,0.5,0.99,1.0] {
                let t = min(max(p*Double(n),0.5),Double(n)-0.5)-0.5
                precondition(floor(t) >= 0 && ceil(t) < Double(n))
            }
        }
        print("PASS deformed triangles, seam, margins, degenerate triangle and texel-center math")
        sharedMarker()
        appWindow()
        reachThrough()
        receiverCoordinates()
        try desktopInput()
        desktopReport()
        try textReach()
        safariReach()
        checkDragFixtures()
        try ipc()
        samples()
    }

    static func desktopReport() {
        let session = """
        receiver ready pid 301 window 80 mode desktop
        desktop input down 1 window 80 degrees 10.0
        receiver queue down 1 window 80 region slider cursorInside false
        receiver handler slider 1
        receiver queue drag 1 window 80 cursorInside false
        desktop input up 1 window 80 degrees 10.0
        receiver queue up 1 window 80 cursorInside false
        receiver tracking session 1 cursorInside false drag 108 up 1 sliderChanges 46 textChanges 0
        """
        let report = DesktopCheck(session)
        precondition(report.rotated && report.drags.count == 1 && report.drags[0].changes == 46)
        func edit(_ old: String, _ new: String) -> DesktopCheck {
            DesktopCheck(session.replacingOccurrences(of: old,with: new))
        }
        let flat = edit("degrees 10.0","degrees 0.0")
        precondition(!flat.rotated && flat.drags.count == 1)
        precondition(!edit("degrees 10.0","degrees 360.0").rotated)
        precondition(!edit("cursorInside false","cursorInside true").rotated)
        precondition(!edit("queue down 1 window 80","queue down 1 window 81").rotated)
        precondition(!edit("desktop input down","direct down").rotated)
        precondition(!edit("input up 1","input up 2").rotated)
        precondition(!edit("queue up 1","queue up 2").rotated)
        precondition(!edit("handler slider","handler text").rotated)
        precondition(!edit("drag 108","drag 0").rotated)
        precondition(!edit("sliderChanges 46","sliderChanges 0").rotated)
        let inactive = DesktopCheck(String(repeating: "desktop view only at press\n",count: 6))
        precondition(inactive.viewOnly == 6 && inactive.sent == 0 && !inactive.rotated)
        print("PASS desktop report, rotated control drag, flat, direct, wrong window, missing release, view-only")
    }

    static func desktopInput() throws {
        let screen = CGRect(x: -1440,y: 250,width: 1440,height: 900)
        let fit = Fit(view: CGSize(width: 780,height: 520),source: screen.size,angle: ten)
        let flat = Fit(view: fit.view,source: screen.size,angle: 0)
        let references: [(CGPoint,CGPoint)] = [
            (CGPoint(x: 101.29529991572565,y: 0),CGPoint(x: -1440,y: 1150)),
            (CGPoint(x: 750.2189135200753,y: 114.42274149728152),CGPoint(x: 0,y: 1150)),
            (CGPoint(x: 678.7047000842744,y: 520),CGPoint(x: 0,y: 250)),
            (CGPoint(x: 29.78108647992474,y: 405.57725850271845),CGPoint(x: -1440,y: 250)),
            (CGPoint(x: 390,y: 260),CGPoint(x: -720,y: 700)),
            (CGPoint(x: 150.89885863604258,y: 245.71916058171846),CGPoint(x: -1240,y: 640))
        ]
        let worst = references.map { 2*distance(desktopTip($0.0,fit: fit,screen: screen)!,$0.1) }.max()!
        precondition(worst < 1e-8)
        precondition(desktopTip(.zero,fit: fit,screen: screen) == nil)
        precondition(desktopTip(.zero,fit: flat,screen: screen) == nil)
        precondition(desktopTip(CGPoint(x: 390,y: 260),fit: flat,screen: screen) == CGPoint(x: -720,y: 700))
        precondition(desktopTip(.zero,fit: fit,screen: screen.insetBy(dx: 1,dy: 0)) == nil)

        var gesture = DesktopGesture()
        let frame = CGRect(x: -1400,y: 490,width: 530,height: 343)
        let start = CGPoint(x: -1240,y: 640), end = CGPoint(x: -1180,y: 640)
        precondition(gesture.next(.drag,tip: start,window: 80,frame: frame) == nil)
        let down = gesture.next(.down,tip: start,window: 80,frame: frame)!
        let move = gesture.next(.drag,tip: end,window: 80,frame: frame)!
        let up = gesture.next(.drag,tip: end,window: 81,frame: frame)!
        precondition(up.phase == .up && up.tip == end && up.window == 80 && gesture.release() == nil)
        precondition(down.local(window: 80,frame: frame) == CGPoint(x: 160,y: 150))
        precondition(down.local(window: 81,frame: frame) == nil)
        precondition(down.local(window: 80,frame: frame.offsetBy(dx: 1,dy: 0)) == nil)
        _ = gesture.next(.down,tip: start,window: 80,frame: frame)
        precondition(gesture.next(.drag,tip: .zero,window: 80,frame: frame)?.tip == start)
        precondition(gesture.held == nil)

        let process = Process(), events = Pipe(), reply = Pipe()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["desktop-peer"]
        process.standardInput = events
        process.standardOutput = reply
        try process.run()
        for event in [down,move,up] { send(event,to: events.fileHandleForWriting) }
        try events.fileHandleForWriting.close()
        let data = reply.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let points = try data.split(separator: 10).map { try JSONDecoder().decode(CGPoint.self,from: $0) }
        precondition(process.terminationStatus == 0 && points == [
            CGPoint(x: 160,y: 150),CGPoint(x: 220,y: 150),CGPoint(x: 220,y: 150)])
        print("PASS whole display 0°/+10°, offset, margins, two-process tracking pipe, release, max error @2x px",worst)

        // Replay press 5 from the live full-display run. The previously
        // rejected gesture should move only the consenting window.
        let area = CGRect(x: 0,y: 40,width: 1800,height: 1080)
        let source = CGRect(x: 28,y: 405,width: 530,height: 343)
        func packet(_ phase: DesktopInput.Phase,_ x: CGFloat,_ y: CGFloat) -> DesktopInput {
            DesktopInput(number: 5,phase: phase,window: 113060,frame: source,tip: CGPoint(x: x,y: y))
        }
        func title(_ input: DesktopInput, enabled: Bool = true) -> ReceiverTitleDrag? {
            ReceiverTitleDrag(input,window: 113060,frame: source,contentTop: 314,visible: area,enabled: enabled)
        }
        let press = packet(.down,372.8645,731.5832)
        precondition(title(press,enabled: false) == nil)
        precondition(title(packet(.down,45,731)) == nil && title(packet(.down,290,467)) == nil)
        var titleMove = title(press)!
        let midpoint = packet(.drag,400,733)
        let finish = packet(.up,508.1574,736.4341)
        precondition(titleMove.origin(midpoint,window: 113060,frame: source) == CGPoint(x: 55,y: 406))
        titleMove.expected = source.offsetBy(dx: 27,dy: 1)
        precondition(titleMove.origin(finish,window: 113060,frame: source) == nil)
        precondition(titleMove.origin(finish,window: 99,frame: titleMove.expected) == nil)
        precondition(titleMove.origin(finish,window: 113060,frame: titleMove.expected) == CGPoint(x: 163,y: 410))
        precondition(titleMove.origin(packet(.drag,30,720),window: 113060,frame: titleMove.expected)?.x == 0)
        print("PASS 04:26 title-bar replay, opt-in, control exclusion, frame validation and display bounds")
    }

    static func desktopPeer() {
        let frame = CGRect(x: -1400,y: 490,width: 530,height: 343)
        var result = [NSEvent.EventType](), eof = false
        var route = ReceiverDrag()
        receive(DesktopInput.self,from: .standardInput,tracking: .eventTracking) { item in
            guard let item else { eof = true; return }
            let p = item.local(window: 80,frame: frame)!
            let e = NSEvent.mouseEvent(with: item.type,location: p,modifierFlags: [],timestamp: 1,
                      windowNumber: 80,context: nil,eventNumber: item.number,clickCount: 1,pressure: 0)!
            let delivered = route.process(e,projected: p,window: 80,
                content: CGRect(x: 0,y: 0,width: 530,height: 314),
                controls: [CGRect(x: 39,y: 139,width: 452,height: 28)],active: true,fromPipe: true)
            precondition(route.takeRoute(for: delivered)?.target == 0)
            result.append(delivered.type)
            send(delivered.locationInWindow,to: .standardOutput)
        }
        let deadline = Date().addingTimeInterval(3)
        while !eof && Date() < deadline {
            _ = RunLoop.main.run(mode: .eventTracking,before: Date().addingTimeInterval(0.01))
        }
        precondition(eof && result == [.leftMouseDown,.leftMouseDragged,.leftMouseUp])
    }

    static func appWindow() {
        let frame = AppWindow.flip(CGRect(x: -980,y: -100,width: 800,height: 600), top: 1000)
        precondition(frame == CGRect(x: -980,y: 500,width: 800,height: 600))
        let target = AppWindow(id: 5, pid: 80, layer: 0, frame: frame)
        let patch = CGRect(x: -900,y: 600,width: 640,height: 400)
        let crop = selected(patch,in: frame)!
        precondition(crop == CGRect(x: 80,y: 100,width: 640,height: 400))
        let covering = AppWindow(id: 7,pid: 90,layer: 0,
                                 frame: CGRect(x: -600,y: 740,width: 80,height: 100))
        precondition(AppWindow.pick(patch,from: [target,covering]) == .success(target))
        precondition(AppWindow.pick(patch,from: [covering,target]) == .failure(.overlap))
        precondition(AppWindow.pick(patch.offsetBy(dx: 160,dy: 0),from: [target]) == .failure(.overlap))
        precondition(AppWindow.pick(.zero,from: [target]) == .failure(.small))
        let fit = Fit(view: CGSize(width: 520,height: 360),source: crop.size,angle: ten)
        let center = CGPoint(x: 260,y: 180)
        func tip(_ p: CGPoint, _ windows: [AppWindow]) -> CGPoint? {
            target.destination(p,fit: fit,crop: crop,stack: windows)
        }
        precondition(tip(center,[target]) == CGPoint(x: -580,y: 800))
        precondition(tip(center,[covering,target]) == nil)
        precondition(tip(.zero,[target]) == nil)
        precondition(tip(center,[]) == nil)
        let moved = AppWindow(id: 5,pid: 80,layer: 0,frame: frame.offsetBy(dx: 450,dy: -130))
        precondition(tip(center,[moved]) == CGPoint(x: -130,y: 670))
        precondition(tip(center,[AppWindow(id: 5,pid: 81,layer: 0,frame: frame)]) == nil)
        precondition(tip(center,[AppWindow(id: 5,pid: 80,layer: 0,frame: frame.insetBy(dx: 1,dy: 1))]) == nil)
        // Independent +10° view fixtures for the four off-center targets.
        let first = tip(CGPoint(x: 139.411808,y: 42.931378),[covering,target])!
        let last = tip(CGPoint(x: 380.588192,y: 317.068622),[target])!
        precondition(distance(first,CGPoint(x: -780,y: 960)) < 0.00001)
        precondition(distance(last,CGPoint(x: -380,y: 640)) < 0.00001)
        print("PASS app selection, rotated hover at offset origin, movement, occlusion, margins, removal and resize")

        // Replay the 21:51 TextEdit selection from the lower right, including
        // fractional edges and the observed [24, 0, 0] window levels.
        let desktop = CGRect(x: 0,y: 0,width: 1800,height: 1169)
        let editor = AppWindow(id: 21,pid: 55,layer: 0,
                               frame: AppWindow.flip(CGRect(x: 195,y: 99,width: 586,height: 476),top: desktop.maxY))
        let reverse = CGRect(x: 620.8671875,y: 743.0703125,width: -405.90625,height: 306.875).standardized
        let overlay = AppWindow(id: 22,pid: 56,layer: 24,frame: desktop)
        let behind = AppWindow(id: 24,pid: 58,layer: 0,frame: desktop)
        let popup = AppWindow(id: 23,pid: 57,layer: 3,frame: reverse.insetBy(dx: 40,dy: 40))
        precondition(AppWindow.pick(reverse,from: [overlay]) == .failure(.missing))
        precondition(AppWindow.pick(reverse,from: [overlay,editor,behind]) == .success(editor))
        let local = selected(reverse,in: editor.frame)!
        precondition(local == CGRect(x: 20,y: 21,width: 405,height: 305))
        precondition(pixelCrop(local,full: editor.frame.size,rect: CGRect(origin: .zero,size: editor.frame.size),
                               backing: 2,contentScale: 1,buffer: CGSize(width: 1172,height: 952))
                     == CGRect(x: 40,y: 42,width: 810,height: 610))
        // Synthetic portal positions for one off-center landmark 101 pt
        // from the crop's left and 60 pt from its top. No live mouse data.
        let landmarks = [CGPoint(x: 140.196721,y: 70.819672), CGPoint(x: 178.524710,y: 74.416377),
                         CGPoint(x: 206.022630,y: 76.996786), CGPoint(x: 227.866791,y: 79.046646)]
        for (i,p) in landmarks.enumerated() {
            let rotated = Fit(view: fit.view,source: local.size,angle: CGFloat(i)*ten)
            func hover(_ q: CGPoint, _ stack: [AppWindow]) -> CGPoint? {
                editor.destination(q,fit: rotated,crop: local,
                                   stack: AppWindow.cursorStack(stack, desktops: [desktop]))
            }
            precondition(distance(hover(p,[overlay,editor,behind])!,CGPoint(x: 316,y: 989)) < 0.00001)
            precondition(hover(center,[overlay,editor]) == CGPoint(x: 417.5,y: 896.5))
            precondition(hover(.zero,[overlay,editor]) == nil)
            precondition(hover(center,[overlay,popup,editor]) == nil)
            precondition(hover(center,[behind,editor]) == nil)
        }
        print("PASS TextEdit reverse drag, layer 24 overlay, 2x crop, simulated 0/10/20/30° hover and occlusion")
    }

    static func reachThrough() {
        let w = AppWindow(id: 12345,pid: 55,layer: 0,frame: CGRect(x: 195,y: 594,width: 586,height: 476))
        let line = w.diagnostic(name: "TextEdit\nTest",bundle: "com.apple.TextEdit")
        precondition(line.contains("TextEdit") && line.contains("com.apple.TextEdit"))
        precondition(line.contains("pid=55 window=12345") && !line.contains("\n"))
        for trust in [false,true] {
            precondition(ReachAccess(post: false,capture: true,trusted: trust).missing == .post)
            precondition(ReachAccess(post: false,capture: false,trusted: trust).missing == .post)
            precondition(ReachAccess(post: true,capture: false,trusted: trust).missing == .capture)
            precondition(ReachAccess(post: true,capture: true,trusted: trust).missing == nil)
        }
        print("PASS selected app identity and independent capture and event permission checks")
        let crop = CGRect(x: 20,y: 21,width: 405,height: 305)
        let fit = Fit(view: CGSize(width: 520,height: 360),source: crop.size,angle: ten)
        func mapped(_ p: CGPoint, pid: pid_t? = 55, hit: Int = 12345) -> ReachPoint? {
            guard let tip = w.destination(p,fit: fit,crop: crop,stack: [w]) else { return nil }
            return ReachPoint(tip,window: w,crop: crop,primaryTop: 1169,activePID: pid,hit: hit)
        }
        let first = CGPoint(x: 178.524710,y: 74.416377)
        let a = mapped(first)!, b = mapped(CGPoint(x: 389.013335,y: 290.021330))!
        precondition(distance(a.local,CGPoint(x: 121,y: 395)) < 0.00001)
        precondition(distance(a.quartz,CGPoint(x: 316,y: 180)) < 0.00001)
        precondition(distance(b.quartz,CGPoint(x: 568,y: 361)) < 0.00001)
        precondition(mapped(.zero) == nil && mapped(first,pid: nil) == nil)
        precondition(mapped(first,pid: 56) == nil && mapped(first,hit: 12346) == nil)
        precondition(ReachPoint(CGPoint(x: 620,y: 900),window: w,crop: crop,primaryTop: 1169,
                                activePID: w.pid,hit: Int(w.id)) == nil)
        var relay = Reach(), events = [ReachEvent]()
        func record(_ event: ReachEvent) -> Bool { events.append(event); return true }
        relay.handle(.leftMouseDragged,at: a,send: record)
        relay.handle(.leftMouseUp,at: a,send: record)
        relay.handle(.leftMouseDown,at: nil,send: record)
        relay.handle(.leftMouseDown,at: a,send: { _ in false })
        precondition(events.isEmpty && relay.held == nil)
        relay.handle(.mouseMoved,at: a,send: record)
        relay.handle(.leftMouseDown,at: a,send: record)
        relay.handle(.leftMouseDragged,at: b,send: record)
        relay.handle(.leftMouseUp,at: b,send: record)
        precondition(events.map(\.type) == [.mouseMoved,.leftMouseDown,.leftMouseDragged,.leftMouseUp])
        precondition(relay.held == nil && events[1].number == events[3].number)
        // Inspect only. No permissions, activation, real windows or posting.
        for item in events {
            let event = item.makeEvent()!
            precondition(event.type.rawValue == item.type.rawValue)
            precondition(distance(event.location,item.position.quartz) < 0.001)
            precondition(event.getIntegerValueField(.eventTargetUnixProcessID) == w.pid)
            precondition(event.getIntegerValueField(.mouseEventWindowUnderMousePointer) == w.id)
            precondition(event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) == w.id)
            precondition(NSEvent(cgEvent: event)?.windowNumber == Int(w.id))
            if item.type != .mouseMoved {
                precondition(event.getIntegerValueField(.mouseEventNumber) == item.number)
                precondition(event.getIntegerValueField(.mouseEventClickState) == 1)
            }
        }
        // Feed the receiver's accounting from the actual +10° sender
        // construction. This does not exercise WindowServer or AppKit routing.
        var stats = Delivery(slider: 25,selection: NSRange(location: 0,length: 0))
        let phases = events.map {
            stats.dequeued(NSEvent(cgEvent: $0.makeEvent()!)!,window: Int(w.id),inside: false)
        }
        precondition(phases == ["move","down","drag","up"])
        precondition(stats.moves == 1 && stats.down == 1 && stats.drag == 1 && stats.up == 1)
        precondition(stats.cursorOutside == 1 && stats.otherWindow == 0)
        precondition(stats.dispatched == 0 && stats.windowDown == 0)
        stats.appDown()
        stats.routedDown()
        stats.sliderAction(25)
        stats.selectionChanged(NSRange(location: 0,length: 0))
        precondition(stats.sliderChanges == 0 && stats.textChanges == 0)
        stats.sliderAction(73)
        stats.selectionChanged(NSRange(location: 6,length: 4))
        precondition(stats.sliderChanges == 1 && stats.textChanges == 1)
        _ = stats.dequeued(NSEvent(cgEvent: events[1].makeEvent()!)!,window: 42,inside: true)
        precondition(stats.otherWindow == 1 && stats.cursorOutside == 1 && stats.down == 2)
        precondition(stats.dispatched == 1 && stats.windowDown == 1)
        print("PASS +10° receiver counters distinguish queue, dispatch, wrong window, cursor position and control changes")
        events.removeAll()
        relay.handle(.leftMouseDown,at: a,send: record)
        relay.handle(.leftMouseDragged,at: b,send: record)
        relay.handle(.leftMouseDragged,at: nil,send: record)
        relay.handle(.leftMouseDragged,at: a,send: record)
        relay.handle(.leftMouseUp,at: a,send: record)
        relay.release(send: record)
        precondition(events.map(\.type) == [.leftMouseDown,.leftMouseDragged,.leftMouseUp])
        precondition(events.last?.position == b && relay.held == nil)
        print("PASS +10° native move/down/drag/up construction, PID, window, focus, bounds, release. No posting.")
    }

    static func receiverCoordinates() {
        // Paired 03:56 logs. The sender recorded the endpoints and Receiver
        // recorded the invalid local point. Quartz transport here is simulated.
        let w = AppWindow(id: 112656,pid: 35881,layer: 0,
                          frame: CGRect(x: 28,y: 405,width: 530,height: 343))
        let crop = CGRect(x: 96,y: 64,width: 366,height: 274)
        let content = CGRect(x: 0,y: 0,width: 530,height: 314)
        let slider = CGRect(x: 39,y: 139,width: 452,height: 28)
        let text = CGRect(x: 39,y: 38,width: 452,height: 45)
        let broken = CGPoint(x: -1,y: 344)
        let start = CGPoint(x: 163.9384331597222,y: 149.8727430555556)
        let end = CGPoint(x: 312.38483072916665,y: 149.40894097222224)
        var drag = ReceiverDrag()
        func payload(_ type: NSEvent.EventType, _ p: CGPoint, number: Int = 1) -> NSEvent {
            NSEvent.mouseEvent(with: type,location: p,modifierFlags: [],timestamp: 42,
                               windowNumber: Int(w.id),context: nil,eventNumber: number,
                               clickCount: 1,pressure: type == .leftMouseUp ? 0 : 1)!
        }
        func apply(_ event: NSEvent, _ projected: CGPoint,
                   active: Bool = true, window: Int = 112656) -> NSEvent {
            drag.process(event,projected: projected,window: window,content: content,
                         controls: [slider,text],active: active)
        }
        let phases: [(NSEvent.EventType,CGPoint)] = [
            (.leftMouseDown,start),(.leftMouseDragged,CGPoint(x: 211,y: 151)),(.leftMouseUp,end)
        ]
        var maxError: CGFloat = 0
        for (type,local) in phases {
            let tip = CGPoint(x: w.frame.minX+local.x,y: w.frame.minY+local.y)
            let target = ReachPoint(tip,window: w,crop: crop,primaryTop: 1169,activePID: w.pid,hit: Int(w.id))!
            let posted = ReachEvent(type: type,position: target,number: 1).makeEvent()!
            let q = CGEvent(withDataAllocator: nil,data: posted.data!)!.location
            let projected = CGPoint(x: q.x-w.frame.minX,y: 1169-q.y-w.frame.minY)
            let original = payload(type,broken)
            let result = apply(original,projected)
            precondition(result !== original && result.type == type && result.timestamp == original.timestamp)
            precondition(result.eventNumber == 1 && result.windowNumber == Int(w.id))
            maxError = max(maxError,2*distance(result.locationInWindow,local))
        }
        precondition(maxError < 0.001 && drag.repaired == 3)
        let down = payload(.leftMouseDown,broken)
        let direct = payload(.leftMouseDown,start)
        let orphan = payload(.leftMouseDragged,broken)
        precondition(apply(orphan,start) === orphan && apply(direct,end) === direct)
        precondition(apply(down,start,window: 42) === down && apply(down,start,active: false) === down)
        precondition(apply(down,CGPoint(x: 440,y: 268)) === down)
        precondition(apply(down,CGPoint(x: CGFloat.nan,y: 10)) === down)
        let letter = CGPoint(x: 125,y: 56)
        precondition(apply(down,letter).locationInWindow == letter)
        let unrelated = payload(.leftMouseDragged,broken,number: 2)
        precondition(apply(unrelated,start) === unrelated)
        precondition(apply(payload(.leftMouseUp,broken),broken).locationInWindow == letter)
        precondition(apply(orphan,start) === orphan)
        print("PASS 03:56 Receiver event replay, simulated Quartz transport, max error @2x px",maxError)

        // 04:02 Receiver log. Exercise responder dispatch without a display.
        // Real NSSlider and NSTextView tracking still requires AppKit's GUI.
        final class Recorder: NSResponder {
            var events = [NSEvent]()
            override func mouseDown(with event: NSEvent) { events.append(event) }
            override func mouseDragged(with event: NSEvent) { events.append(event) }
            override func mouseUp(with event: NSEvent) { events.append(event) }
        }
        let controls = [Recorder(),Recorder()]
        let sliderDown = CGPoint(x: 161.24232482910156,y: 157.177978515625)
        let textDown = CGPoint(x: 51.411354064941406,y: 68.2711181640625)
        let textEnd = CGPoint(x: 153.1568145751953,y: 54.60406494140625)
        for (number,index,points) in [(1,0,[sliderDown,CGPoint(x: 161.46348571777344,y: 157.177978515625),
                                              CGPoint(x: 201.59115600585938,y: 157.560302734375)]),
                                      (5,1,[textDown,sliderDown,textEnd])] {
            for (type,point) in zip([NSEvent.EventType.leftMouseDown,.leftMouseDragged,.leftMouseUp],points) {
                let raw = payload(type,broken,number: number)
                let mapped = apply(raw,point)
                precondition(drag.takeRoute(for: payload(type,broken,number: 99)) == nil)
                let route = drag.takeRoute(for: raw)!
                precondition(route.target == index && route.event === mapped)
                route.deliver(to: controls[route.target])
                precondition(drag.takeRoute(for: mapped) == nil)
            }
            precondition(controls[index].events.map(\.type) == [.leftMouseDown,.leftMouseDragged,.leftMouseUp])
            precondition(controls[index].events.map(\.locationInWindow) == points)
        }
        let background = CGPoint(x: 120.03509521484375,y: 93.43853759765625)
        precondition(apply(down,background) === down && drag.takeRoute(for: down) == nil)
        precondition(apply(direct,start) === direct && drag.takeRoute(for: direct) == nil)
        print("PASS 04:02 two NSResponder targets, down/drag/up, capture across controls, single delivery and background rejection")
    }

    static func textReach() throws {
        // The 22:23 TextEdit geometry with a simulated row of 12 pt cells.
        // Positions are fixed references, independent of Fit.project.
        final class Editor: TextDocument {
            var current = NSRange(location: 0,length: 0)
            var count = 40, writes = 0, hits = 0, reads = 0
            var gap = false
            var expectMain = true
            var accept = true
            func insertion(at point: ReachPoint, starting: Bool) throws -> (index: Int, count: Int) {
                precondition(Thread.isMainThread == expectMain)
                hits += 1
                if gap { throw TextGap(count: count,range: CFRange(location: -1,length: 0)) }
                let p = point.quartz
                precondition(abs(p.y-379) < 0.00001)
                return (Int(((p.x-284)/12).rounded()),count)
            }
            func selection() -> NSRange {
                reads += 1
                return current
            }
            func select(_ range: NSRange, validate: () throws -> Void) throws {
                try validate()
                writes += 1
                if accept { current = range }
            }
        }
        let w = AppWindow(id: 111207,pid: 55,layer: 0,frame: CGRect(x: 262,y: 501,width: 586,height: 416))
        let crop = CGRect(x: 22,y: 32,width: 402,height: 280)
        let fixtures: [(CGFloat,CGPoint,CGPoint)] = [
            (0,CGPoint(x: 94.142857,y: 122.142857),CGPoint(x: 155.857143,y: 122.142857)),
            (ten,CGPoint(x: 135.789230,y: 110.493658),CGPoint(x: 185.036353,y: 119.177254))
        ]
        for (angle,a,b) in fixtures {
            let fit = Fit(view: CGSize(width: 520,height: 360),source: crop.size,angle: angle)
            func mapped(_ p: CGPoint) -> ReachPoint {
                let tip = w.destination(p,fit: fit,crop: crop,stack: [w])!
                return ReachPoint(tip,window: w,crop: crop,primaryTop: 1169,activePID: w.pid,hit: Int(w.id))!
            }
            var drag = TextDrag()
            let editor = Editor()
            func send(_ type: NSEvent.EventType, _ p: CGPoint) throws {
                _ = try drag.handle(type,at: mapped(p),in: editor)
            }
            try send(.mouseMoved,a)
            try send(.leftMouseDragged,a)
            precondition(editor.writes == 0)
            try send(.leftMouseDown,a)
            try send(.leftMouseUp,a)
            precondition(editor.current == NSRange(location: 6,length: 0) && !drag.held)
            try send(.leftMouseDown,a)
            try send(.leftMouseDragged,b)
            try send(.leftMouseUp,b)
            precondition(editor.current == NSRange(location: 6,length: 4) && editor.writes == 2)
            try send(.leftMouseDown,a)
            editor.gap = true
            let writes = editor.writes
            try send(.leftMouseDragged,b)
            precondition(drag.held && editor.writes == writes)
            editor.gap = false
            try send(.leftMouseUp,b)
            precondition(editor.current == NSRange(location: 6,length: 4) && !drag.held)
            try send(.leftMouseDown,b)
            editor.gap = true
            do { try send(.leftMouseUp,a); preconditionFailure("accepted invalid release") }
            catch is TextFailure { precondition(!drag.held) }
            editor.gap = false
            try send(.leftMouseDown,b)
            try send(.leftMouseDragged,a)
            try send(.leftMouseUp,a)
            precondition(editor.current == NSRange(location: 6,length: 4))
            try send(.leftMouseDown,b)
            drag.cancel()
            try send(.leftMouseUp,a)
            precondition(editor.current == NSRange(location: 10,length: 0))
            try send(.leftMouseDown,b)
            editor.count += 1
            do { try send(.leftMouseDragged,a); preconditionFailure("accepted changed document") }
            catch is TextFailure { precondition(!drag.held) }
            editor.accept = false
            do { try send(.leftMouseDown,a); preconditionFailure("accepted ignored write") }
            catch is TextFailure { precondition(!drag.held) }

            let first = mapped(a), last = mapped(b)
            for baseline in [false,true] {
                let doc = Editor()
                doc.expectMain = baseline
                let meter = Capture()
                var accepted = [NSEvent.EventType](), errors = 0, valid = true
                let input = TextInput(doc,meter: meter,baseline: baseline,valid: { _ in
                    precondition(Thread.isMainThread)
                    return valid
                },feedback: { event,result in
                    precondition(Thread.isMainThread)
                    switch result {
                    case .success: accepted.append(event.type)
                    case .failure: errors += 1
                    }
                })
                func post(_ type: NSEvent.EventType, _ point: ReachPoint) {
                    input.submit(.init(type: type,point: point,received: CACurrentMediaTime()))
                }
                func drain() {
                    let deadline = CACurrentMediaTime()+2
                    while input.busy && CACurrentMediaTime() < deadline {
                        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
                    }
                    precondition(!input.busy)
                }
                // Submit a whole burst before allowing a main-queue completion.
                post(.leftMouseDown,first)
                for i in 0..<200 { post(.leftMouseDragged,i.isMultiple(of: 2) ? last : first) }
                post(.leftMouseUp,last)
                drain()
                precondition(errors == 0 && !input.held && doc.hits == (baseline ? 202 : 2))
                precondition(doc.current == NSRange(location: 6,length: 4))
                if baseline { continue }
                precondition(accepted == [.leftMouseDown,.leftMouseUp])
                precondition(meter.latencyReport().contains("ms n=2]"))
                post(.leftMouseDown,last)
                post(.leftMouseDragged,first)
                drain()
                precondition(input.held && doc.current == NSRange(location: 6,length: 4))
                let reads = doc.reads
                post(.leftMouseDragged,first)
                drain()
                precondition(doc.reads == reads)
                // An intervening external selection change must be noticed on up.
                doc.current = NSRange(location: 0,length: 0)
                post(.leftMouseUp,first)
                drain()
                precondition(doc.current == NSRange(location: 6,length: 4) && !input.held)
                let writes = doc.writes
                post(.leftMouseDown,first)
                post(.leftMouseDragged,last)
                input.cancel()
                post(.leftMouseUp,last)
                drain()
                precondition(doc.writes == writes && errors == 0)
                post(.leftMouseDown,first)
                valid = false
                drain()
                precondition(errors == 1 && doc.writes == writes && !input.held)
                valid = true
                input.submit(.init(type: .leftMouseDown,point: first,received: CACurrentMediaTime()-1))
                drain()
                precondition(errors == 2 && doc.writes == writes && !input.held)
                post(.leftMouseDown,first)
                post(.leftMouseUp,first)
                post(.leftMouseDown,last)
                post(.leftMouseUp,last)
                drain()
                precondition(accepted.suffix(4) == [.leftMouseDown,.leftMouseUp,.leftMouseDown,.leftMouseUp])
                precondition(doc.current == NSRange(location: 10,length: 0) && errors == 2)
            }
        }
        let box = CGRect(x: 50,y: 2,width: 20,height: 16)
        let cluster = CFRange(location: 3,length: 2)
        let left = try TextDrag.boundary(cluster,count: 5,x: 59,bounds: box)
        let right = try TextDrag.boundary(cluster,count: 5,x: 61,bounds: box)
        precondition(left == 3 && right == 5)
        let invalid = try? TextDrag.boundary(cluster,count: 4,x: 61,bounds: box)
        precondition(invalid == nil)
        var raw = cluster
        let native = AXValueCreate(.cfRange,&raw)!
        let decoded = try AXTextDocument.decodeRange(native)
        precondition(decoded.location == 3 && decoded.length == 2)
        let wrongType = try? AXTextDocument.decodeRange(NSNumber(value: 4))
        precondition(wrongType == nil)
        print("PASS simulated TextEdit 0°/+10° caret, forward/reverse selection, composed boundaries, cancellation and refused writes")
        print("PASS 0°/+10° mock burst 202 hits baseline / 2 async, reverse, release, repeat, cancellation, focus, expiry and rapid clicks")
    }

    static func safariReach() {
        let visible = CGRect(x: -1440,y: 120,width: 1440,height: 870)
        let frame = CGRect(x: -1350,y: 220,width: 860,height: 650)
        let crop = CGRect(x: 32,y: 80,width: 600,height: 400)
        let win = AppWindow(id: 70,pid: 401,layer: 0,frame: frame)
        let clone = AppWindow(id: 71,pid: 401,layer: 0,frame: frame)
        let expected = frame.offsetBy(dx: 120,dy: -40)
        let moved = AppWindow(id: 70,pid: 401,layer: 0,frame: expected)
        precondition(PortalGesture.unique(win,in: [win]))
        precondition(!PortalGesture.unique(win,in: [win,clone]))
        precondition(!PortalGesture.unique(win,in: [clone]))
        precondition(PortalGesture.verifiedMove(from: win,to: expected.origin,in: [moved]))
        precondition(!PortalGesture.verifiedMove(from: win,to: expected.origin,in: [clone]))
        precondition(!PortalGesture.verifiedMove(from: win,to: frame.origin,in: [win]))
        precondition(!PortalGesture.verifiedMove(from: win,to: frame.origin,in: [moved]))
        precondition(AppWindow.flip(expected,top: 1169).origin == CGPoint(x: -1230,y: 339))
        func route(_ roles: [String], _ app: AppProfile = .safari) -> PortalAction? {
            PortalAction.resolve(roles,in: app)?.action
        }
        precondition(route(["AXStaticText","AXGroup","AXTextArea","AXGroup","AXWebArea"]) == .text)
        precondition(route(["AXGroup","AXTextArea","AXGroup","AXWebArea"]) == .text)
        precondition(route(["AXButton","AXGroup","AXWebArea"]) == .press)
        precondition(route(["AXStaticText","AXLink","AXWebArea"]) == .press)
        precondition(route(["AXGroup","AXWebArea"]) == .move)
        precondition(route(["AXGroup","AXToolbar"]) == .move)
        precondition(route(["AXTextArea","AXScrollArea"],.textEdit) == .text)
        precondition(route(["AXTextArea","AXScrollArea"]) == nil)
        precondition(route(["AXButton","AXToolbar"]) == nil)
        precondition(route(["AXButton"],.textEdit) == nil)
        precondition(route(["AXStaticText","AXWebArea"]) == nil)
        precondition(route(["AXButton","AXTextField","AXWebArea"]) == nil)
        precondition(route(["AXSecureTextField","AXWebArea"]) == nil)
        precondition(route(["AXCheckBox","AXGroup","AXWebArea"]) == nil)
        precondition(AppProfile(rawValue: "example.other") == nil)
        print("PASS automatic Safari and TextEdit hit routing, toolbar, blank background and unsupported roles")
        for size in [CGSize(width: 680,height: 380),CGSize(width: 825,height: 700)] {
            for angle in [CGFloat.zero,ten,-ten] {
                let fit = Fit(view: size,source: crop.size,angle: angle)
                func sample(_ x: CGFloat,_ y: CGFloat,_ window: AppWindow) -> ReachPoint {
                    let q = fit.project(CGPoint(x: x/crop.width,y: y/crop.height))
                    let p = window.destination(q,fit: fit,crop: crop,stack: [window])!
                    return ReachPoint(p,window: window,crop: crop,primaryTop: 1169,
                                      activePID: window.pid,hit: Int(window.id))!
                }
                let start = sample(100,100,win), end = sample(220,140,win)
                let move = PortalGesture(start: start,action: .move)
                precondition(move.destination(end,visible: visible) == expected.origin)
                precondition(move.destination(sample(220,140,moved),visible: visible) == nil)
                precondition(move.destination(sample(220,140,clone),visible: visible) == nil)
                precondition(move.destination(sample(100,320,win),visible: visible)?.y == visible.minY)
                let press = PortalGesture(start: start,action: .press)
                precondition(press.isClick(sample(102,103,win)) && !press.isClick(end))
                precondition(!press.isClick(sample(100,100,clone)) && !move.isClick(start))
                precondition(press.destination(end,visible: visible) == nil)
            }
        }
        print("PASS Safari 0°/±10° at two portal sizes, move readback, duplicate frames, stale targets and press limits")
    }

    static func checkDragFixtures() {
        let fit = Fit(view: CGSize(width: 520, height: 360), source: grid.size, angle: DragCheck.angle)
        var pointer = Pointer()
        for (i,step) in DragCheck.steps.enumerated() {
            let uv = fit.inverse(step.view)!
            pointer.apply(Input(seq: i+1, phase: step.phase, crop: grid, uv: uv),
                          bounds: CGRect(x: 0, y: 0, width: 704, height: 465))
            for d in [CGFloat(1),2] {
                // Simulate the shader's aggregate statistics at each backing scale.
                // Use the fixture coordinates independently of the inverse under test.
                let pink = Float(100*d*d), cyan = Float(150*d*d)
                func sample(_ ring: Bool, shift: CGFloat = 0) -> DragCheck.Observation {
                    let x = Float(((step.view.x+shift)*d).rounded())
                    let y = Float((step.view.y*d).rounded())
                    return .init(sums: SIMD4(x*pink,y*pink,pink,ring ? cyan : 0), pixelsPerPoint: d)
                }
                for backing in [CGFloat(1),2] {
                    func errors(_ o: DragCheck.Observation) -> (source: CGFloat, returned: CGFloat)? {
                        DragCheck.errors(step: step, marker: pointer.marker, backing: backing, observation: o, fit: fit)
                    }
                    let observed = errors(sample(pointer.held))!
                    precondition(observed.source <= 0.01 && observed.returned <= 2)
                    precondition(errors(sample(!pointer.held)) == nil)
                    precondition(errors(.init(sums: .zero, pixelsPerPoint: d)) == nil)
                    precondition(errors(sample(pointer.held, shift: 3))!.returned > 2)
                }
            }
        }
        print("PASS +10° reference points, simulated 1x/2x returns, missing dot, wrong ring and offset")
    }

    static func sharedMarker() {
        var pointer = Pointer()
        let board = CGRect(x: 0, y: 0, width: 704, height: 465)
        let a = CGPoint(x: 72, y: 72), b = CGPoint(x: 632, y: 392)
        pointer.applyLocal(.down, at: a, bounds: board)
        precondition(pointer.marker == a && pointer.position == nil)
        pointer.applyLocal(.drag, at: b, bounds: board)
        pointer.applyLocal(.up, at: b, bounds: board)
        precondition(pointer.marker == b && pointer.seq == 0 && pointer.localEvents == 3)

        let center = CGPoint(x: 0.5, y: 0.5)
        pointer.apply(Input(seq: 1, phase: .down, crop: grid, uv: center), bounds: board)
        precondition(pointer.marker == point(center, in: grid) && pointer.held)
        pointer.applyLocal(.down, at: a, bounds: board)
        pointer.applyLocal(.drag, at: CGPoint(x: -1, y: 72), bounds: board)
        pointer.applyLocal(.up, at: b, bounds: board)
        precondition(pointer.marker == a && pointer.position == point(center, in: grid))
        precondition(pointer.held && pointer.seq == 1 && pointer.localEvents == 4)
        pointer.apply(Input(seq: 2, phase: .up, crop: grid, uv: center), bounds: board)
        precondition(pointer.marker == point(center, in: grid) && pointer.position == nil && !pointer.held)
        pointer.applyLocal(.down, at: b, bounds: board)
        pointer.applyLocal(.up, at: a, bounds: board)
        precondition(pointer.marker == a && pointer.position == nil && pointer.seq == 2)
        print("PASS portal release clears the ring and local dragging keeps it hidden")
    }

    static func syntheticFrame() -> (CMSampleBuffer,NSMutableDictionary) {
        var image: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil,64,48,kCVPixelFormatType_32BGRA,nil,&image) == 0)
        var desc: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil,imageBuffer: image!,
                                                                  formatDescriptionOut: &desc) == 0)
        var timing = CMSampleTimingInfo(duration: .invalid,presentationTimeStamp: .zero,decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator: nil,imageBuffer: image!,
            formatDescription: desc!,sampleTiming: &timing,sampleBufferOut: &sample) == 0)
        let a = CMSampleBufferGetSampleAttachmentsArray(sample!,createIfNecessary: true)!
        let info = unsafeBitCast(CFArrayGetValueAtIndex(a,0),to: CFMutableDictionary.self) as NSMutableDictionary
        let r = CGRect(x: 0,y: 0,width: 32,height: 24)
        info[SCStreamFrameInfo.contentRect] = r.dictionaryRepresentation
        info[SCStreamFrameInfo.contentScale] = 1
        info[SCStreamFrameInfo.scaleFactor] = 2
        return (sample!,info)
    }

    // Controlled overload. A separate producer keeps sending 60 Hz samples
    // while a mock document takes longer than one refresh to answer a hit.
    static func latency() {
        final class SlowEditor: TextDocument {
            var current = NSRange(location: 0,length: 0)
            var hits = 0
            func insertion(at point: ReachPoint, starting: Bool) -> (index: Int, count: Int) {
                hits += 1
                Thread.sleep(forTimeInterval: 0.020)
                return (Int(point.local.x),64)
            }
            func selection() -> NSRange { current }
            func select(_ range: NSRange, validate: () throws -> Void) throws {
                try validate()
                current = range
            }
        }
        print("Synthetic 60 Hz x 1 s, 64x48 BGRA, 20 ms mock hit, no AX, capture device or GPU")
        for baseline in [true,false] {
            let meter = Capture(), doc = SlowEditor()
            let (sample,info) = syntheticFrame()
            info[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
            let w = AppWindow(id: 1,pid: 55,layer: 0,frame: CGRect(x: 0,y: 0,width: 64,height: 48))
            var frames = 0, released = false
            meter.consume = { _,frame in
                frames += 1
                meter.receivedOnMain(at: CACurrentMediaTime(),since: frame!.received)
            }
            let input = TextInput(doc,meter: meter,baseline: baseline,valid: { _ in true },
                                  feedback: { event,result in
                if case .failure(let error) = result { preconditionFailure("mock failed \(error)") }
                if event.type == .leftMouseUp { released = true }
            })
            let deliver: (Int,Double) -> Void = { i,sent in
                let now = CACurrentMediaTime()
                let tip = CGPoint(x: i+1,y: 12)
                let p = ReachPoint(tip,window: w,crop: w.frame,primaryTop: 48,activePID: w.pid,hit: 1)!
                let type: NSEvent.EventType = i == 0 ? .leftMouseDown : i == 59 ? .leftMouseUp : .leftMouseDragged
                input.submit(.init(type: type,point: p,received: now,age: now-sent))
            }
            let produce = {
                let first = CACurrentMediaTime()
                for i in 0..<60 {
                    let delay = first + Double(i)/60 - CACurrentMediaTime()
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let sent = CACurrentMediaTime()
                    meter.accept(sample,at: sent)
                    DispatchQueue.main.async { deliver(i,sent) }
                }
            }
            let start = CACurrentMediaTime()
            DispatchQueue(label: "probe.synthetic").async { produce() }
            while !released && CACurrentMediaTime()-start < 5 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.002))
            }
            precondition(released && !input.busy)
            precondition(doc.current == NSRange(location: 1,length: 59))
            print(baseline ? "baseline" : "async","delivered",frames,"replaced",60-frames,
                  "hits",doc.hits,"final",doc.current)
            print(meter.latencyReport())
        }
    }

    static func samples() {
        let (sample,info) = syntheticFrame()
        let r = CGRect(x: 0,y: 0,width: 32,height: 24)
        let sink = Capture()
        sink.receivedOnMain(at: 1.002,since: 1)
        sink.eventReceived(age: 0.003)
        sink.selectionVerified(at: 1.005,since: 1,age: 0.003)
        sink.selectionVerified(at: 1.001,since: 1,age: nil)
        precondition(sink.latencyReport() ==
            "latency eventToHandler [median=3.000 p95=3.000 ms n=1] eventToChangedReadback [median=8.000 p95=8.000 ms n=1] " +
            "handlerToChangedReadback [median=3.000 p95=5.000 ms n=2] callbackToMain [median=2.000 p95=2.000 ms n=1]")
        var delivered = 0
        sink.consume = { status, frame in
            delivered += 1
            if delivered == 1 {
                precondition(status == .complete && frame?.received == 2 && frame?.rect == r &&
                             frame?.size == CGSize(width:64,height:48) && frame?.backing == 2 && frame?.scale == 1)
            } else { precondition(status == .suspended && frame == nil) }
        }
        func push(_ status: SCFrameStatus, _ t: Double) {
            info[SCStreamFrameInfo.status] = status.rawValue
            sink.accept(sample,at:t)
        }
        push(.complete,1)
        push(.complete,2)
        push(.idle,3)
        precondition(sink.responsive(at: 3.9) && !sink.responsive(at: 4.1))
        precondition(VMStreamHealth.check(age: sink.signalAge(at: 3.9)) == .live)
        precondition(VMStreamHealth.check(age: sink.signalAge(at: 4)) == .waiting)
        precondition(VMStreamHealth.check(age: sink.signalAge(at: 9)) == .stalled)
        push(.idle,9.1)
        precondition(VMStreamHealth.check(age: sink.signalAge(at: 9.2)) == .live)
        RunLoop.main.run(until: Date(timeIntervalSinceNow:0.05))
        precondition(delivered == 1)
        push(.suspended,10)
        precondition(!sink.responsive(at: 10.1))
        precondition(VMStreamHealth.check(age: sink.signalAge(at: 10.1)) == .stalled)
        print("PASS VM heartbeat gap pauses input, idle restores it, six-second gap or suspension stops")
        RunLoop.main.run(until: Date(timeIntervalSinceNow:0.05))
        precondition(delivered == 2)
        print("PASS synthetic 64x48 BGRA sample, metadata, newest complete, idle, suspended")
        idleReplay()
    }

    // Session 268302: one complete picture, 300 idle ticks, then silence.
    // Simulate fresh one-shot samples and remote acknowledgements separately.
    static func idleReplay() {
        let (sample,info) = syntheticFrame()
        let capture = Capture()
        let size = CGSize(width: 64,height: 48)
        func push(_ status: SCFrameStatus, at time: Double) {
            info[SCStreamFrameInfo.status] = status.rawValue
            capture.accept(sample,at: time)
        }
        func picture(_ pixels: CGSize) -> Frame? {
            Frame.refresh(sample,pixels: pixels,points: CGSize(width: 32,height: 24),backing: 2,received: 6.6)
        }
        var refresh = VMIdleRefresh(), gate = InputGate()
        push(.complete,at: 1)
        gate.submitted(now: 1)
        precondition(gate.acknowledge(1))
        precondition(refresh.begin(now: 1.6,idle: capture.idleSignal,gate: gate) == nil)
        for i in 1...300 { push(.idle,at: 1+Double(i)/60) }
        precondition(capture.idleSignal == 6 && picture(size) == nil)
        info[SCStreamFrameInfo.status] = SCFrameStatus.complete.rawValue
        precondition(picture(size)?.size == size && picture(CGSize(width: 66,height: 48)) == nil)
        precondition(refresh.begin(now: 6.4,idle: capture.idleSignal,gate: gate) == nil)
        for i in 1...60 {
            let now = 6+0.6*Double(i)
            let request = refresh.begin(now: now,idle: capture.idleSignal,gate: gate)!
            precondition(refresh.begin(now: now+0.5,idle: capture.idleSignal,gate: gate) == nil)
            precondition(refresh.complete(request,now: now+0.03,idle: capture.idleSignal,gate: gate,valid: true))
            gate.submitted(now: now+0.03)
            precondition(capture.idleSignal == request.signal)
            precondition(refresh.acknowledge(request.frame+1,now: now+0.04) == nil)
            precondition(gate.acknowledge(request.frame))
            let confirmed = refresh.acknowledge(request.frame,now: now+0.09)!
            precondition(capture.confirmIdle(confirmed.signal,requested: confirmed.started))
            precondition(VMStreamHealth.check(age: capture.signalAge(at: now+0.55)) == .live)
        }
        precondition(gate.displayed == 61)
        let old = refresh.begin(now: 42.6,idle: capture.idleSignal,gate: gate)!
        push(.complete,at: 42.61)
        precondition(!refresh.complete(old,now: 42.62,idle: capture.idleSignal,gate: gate,valid: true))
        push(.idle,at: 43)
        let invalid = refresh.begin(now: 43.6,idle: capture.idleSignal,gate: gate)!
        precondition(!refresh.complete(invalid,now: 43.7,idle: capture.idleSignal,gate: gate,valid: false))
        precondition(!capture.responsive(at: 44.1))
        let expired = refresh.begin(now: 44.2,idle: capture.idleSignal,gate: gate)!
        precondition(!refresh.complete(expired,now: 45.1,idle: capture.idleSignal,gate: gate,valid: true))
        let late = refresh.begin(now: 45.2,idle: capture.idleSignal,gate: gate)!
        precondition(refresh.complete(late,now: 45.3,idle: capture.idleSignal,gate: gate,valid: true))
        precondition(refresh.acknowledge(late.frame,now: 46.3) == nil)
        precondition(VMStreamHealth.check(age: capture.signalAge(at: 49)) == .stalled)
        push(.suspended,at: 50)
        precondition(!capture.confirmIdle(43,requested: 50.1) && capture.idleSignal == nil)
        print("PASS VM 268302 replay, 300 idle callbacks and 36 simulated seconds of acked refreshes, late and invalid frames rejected")
    }

    static func ipc() throws {
        let process = Process(), events = Pipe(), reply = Pipe()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["peer"]
        process.standardInput = events
        process.standardOutput = reply
        try process.run()
        let fit = Fit(view: CGSize(width:520,height:360),source:grid.size,angle:ten)
        let points = [CGPoint(x:0.25,y:0.25),CGPoint(x:0.75,y:0.75),CGPoint(x:0.5,y:0.5)]
        let phases: [Input.Phase] = [.down,.drag,.up,.down,.cancel,.drag,.down]
        for (i,phase) in phases.enumerated() {
            let uv = fit.inverse(fit.project(points[i%3]))!
            send(Input(seq:i == 6 ? 1 : i+1,phase:phase,crop:grid,uv:uv),to:events.fileHandleForWriting)
        }
        try events.fileHandleForWriting.close()
        let data = reply.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let rows = try data.split(separator:10).map { try JSONDecoder().decode([CGFloat].self,from:$0) }
        precondition(process.terminationStatus == 0 && rows.count == 7)
        let expected: [[CGFloat]] = [[192,132,1,1],[512,332,1,1],[352,232,0,0],[192,132,1,1],
                                     [192,132,0,0],[192,132,0,0],[192,132,0,0]]
        for (r,e) in zip(rows,expected) {
            precondition(r.count == e.count && zip(r,e).allSatisfy { abs($0-$1) < 1e-8 })
        }
        print("PASS two processes, +10 degree drag, release, cancel, orphan drag, replay, EOF", rows)
    }
}
