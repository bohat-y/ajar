import AppKit
import QuartzCore

final class AutoSession {
    static let hint = "Click or select text  •  ⌥ drag to move window"
    let ax: AppAX
    var pending: (gesture: PortalGesture, element: AXUIElement)?
    var sequence = 0
    init(pid: pid_t, profile: AppProfile) { ax = AppAX(pid: pid,profile: profile) }
}

extension Probe {
    func configureAuto(_ w: NSPanel, bar: NSView, rotate: NSButton, stop: NSButton) {
        rotate.autoresizingMask = .minXMargin
        stop.autoresizingMask = .minXMargin
        bar.autoresizingMask = [.width,.minYMargin]
        label.frame.size.width = 330
        label.autoresizingMask = .width
        label.font = .systemFont(ofSize: 12,weight: .medium)
        renderer.view.autoresizingMask = [.width,.height]
        w.styleMask.insert(.resizable)
        w.contentMinSize = CGSize(width: 530,height: 250)
        w.setContentSize(CGSize(width: 680,height: 420))
        if let (_,patch) = candidate {
            let frame = screen.visibleFrame
            let x = patch.midX < frame.midX ? frame.maxX-w.frame.width-10 : frame.minX+10
            w.setFrameOrigin(CGPoint(x: x,y: frame.midY-w.frame.height/2))
        }
        NotificationCenter.default.addObserver(self,selector: #selector(resizeAuto),
                                               name: NSWindow.didResizeNotification,object: w)
    }

    @objc func resizeAuto() {
        guard !stopping else { return }
        endReach("portal resized")
        hoverPoint = nil
        cursor?.show(nil)
        presented = nil
        invalidThrough = CACurrentMediaTime()
        redrawApp()
    }

    // Pick a route exactly once on down. A drag leaving its target can
    // cancel, never reinterpret its release as another kind of action.
    func autoInput(_ event: TextInput.Event, session: AutoSession, option: Bool) {
        let type = event.type, p = event.point
        guard [.leftMouseDown,.leftMouseDragged,.leftMouseUp].contains(type) else { return }
        let degrees = angle * 180 / .pi
        func valid() -> Bool {
            validTextPoint(p) && CACurrentMediaTime()-event.received < 0.35
        }
        do {
            if type == .leftMouseDown {
                endReach("new gesture")
                session.sequence += 1
                guard valid() else { throw TextFailure("source unavailable",hint: "Refocus source") }
                let hit: (action: PortalAction,element: AXUIElement)
                if option { hit = (.move,try session.ax.focusedWindow(p)) }
                else { hit = try session.ax.resolve(p) }
                guard valid() else { throw TextFailure("stale press") }
                if hit.action == .text {
                    if try session.ax.focusForSelection(hit.element,validate: valid) { print("auto text focus requested") }
                    guard valid() else { throw TextFailure("source moved after focus") }
                    prepareText(pid: p.window.pid,editor: hit.element)
                }
                session.pending = (PortalGesture(start: p,action: hit.action),hit.element)
                print("auto down",session.sequence,hit.action.rawValue,"window",p.window.id,
                      "degrees",degrees,"option",option)
            }
            guard let (gesture,original) = session.pending else { return }
            if type == .leftMouseUp { session.pending = nil }
            switch gesture.action {
            case .text:
                textInput?.submit(event)
            case .press:
                guard gesture.isClick(p) else { throw TextFailure("press moved",hint: "Click cancelled") }
                textFeedback = "Release on the same control"
                guard type == .leftMouseUp else { return }
                try session.ax.press(p,original: original,validate: valid)
                textFeedback = "Press sent • check page"
                print("auto AXPress sent, check page","window",p.window.id,"degrees",degrees)
            case .move:
                guard let origin = gesture.destination(p,visible: screen.visibleFrame) else {
                    throw TextFailure("move outside desktop",hint: "Keep source inside the display")
                }
                let before = p.window.frame.origin
                textFeedback = "Move \(Int(origin.x-before.x)), \(Int(origin.y-before.y)) pt on release"
                guard type == .leftMouseUp else { return }
                guard hypot(origin.x-before.x,origin.y-before.y) >= 3 else {
                    textFeedback = AutoSession.hint
                    return
                }
                try session.ax.move(p,original: original,origin: origin,validate: valid)
                textFeedback = "Checking window…"
                let seq = session.sequence
                print("auto move requested",seq,p.window.id,"from",before,"to",origin,"degrees",degrees)
                DispatchQueue.main.asyncAfter(deadline: .now()+0.25) { [weak self] in
                    guard let self, !self.stopping else { return }
                    let stack = AppWindow.visible()
                    let actual = p.window.tracked(in: stack)?.frame.origin
                    let verified = PortalGesture.verifiedMove(from: p.window,to: origin,in: stack)
                    print("auto move readback",seq,p.window.id,"origin",String(describing: actual),
                          "verified",verified,"degrees",degrees)
                    if session.sequence == seq {
                        self.textFeedback = verified ? "Window moved" : "Check original window"
                    }
                }
            }
        } catch {
            session.pending = nil
            textFeedback = (error as? TextFailure)?.hint ?? "Action unavailable"
            print("auto blocked",session.sequence,error,"window",p.window.id,"degrees",degrees)
            NSSound.beep()
        }
    }
}
