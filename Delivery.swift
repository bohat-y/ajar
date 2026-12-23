import AppKit

// Receiver can opt into moving its own title bar. The packet's frame stays
// fixed at press time. Only accept subsequent moves from that same gesture.
struct ReceiverTitleDrag {
    let press: DesktopInput
    let area: CGRect
    var expected: CGRect

    init?(_ input: DesktopInput, window: Int, frame: CGRect, contentTop: CGFloat,
          visible: CGRect, enabled: Bool) {
        guard enabled, input.phase == .down, visible.contains(frame),
              let local = input.local(window: window,frame: frame),
              local.x >= 90, local.y >= contentTop else { return nil }
        press = input
        area = visible
        expected = frame
    }

    func origin(_ input: DesktopInput, window: Int, frame: CGRect) -> CGPoint? {
        guard input.phase != .down, input.number == press.number, window == press.window,
              frame == expected, input.local(window: window,frame: press.frame) != nil else { return nil }
        let x = press.frame.minX + (input.tip.x-press.tip.x).rounded()
        let y = press.frame.minY + (input.tip.y-press.tip.y).rounded()
        return CGPoint(x: min(max(x,area.minX),area.maxX-frame.width),
                       y: min(max(y,area.minY),area.maxY-frame.height))
    }
}

// One verified mouse event for one control in our own window. A nested
// tracking loop can consume drag/up without calling NSWindow.sendEvent.
// Only forward an event if the window actually asks to dispatch that event.
struct ControlRoute {
    let target: Int
    let original: NSEvent
    let event: NSEvent

    func matches(_ incoming: NSEvent) -> Bool {
        if incoming === original || incoming === event { return true }
        return incoming.type == event.type && incoming.windowNumber == event.windowNumber &&
            incoming.eventNumber == event.eventNumber &&
            (incoming.timestamp == original.timestamp || incoming.timestamp == event.timestamp)
    }

    func deliver(to responder: NSResponder) {
        switch event.type {
        case .leftMouseDown: responder.mouseDown(with: event)
        case .leftMouseDragged: responder.mouseDragged(with: event)
        case .leftMouseUp: responder.mouseUp(with: event)
        default: break
        }
    }
}

// Only repair verified Portal gestures. Choose the control on down and
// keep the same target even if a drag crosses the other control.
struct ReceiverDrag {
    private var held: (number: Int, last: CGPoint, target: Int)?
    private(set) var current: ControlRoute?
    private var dispatched = false
    private(set) var repaired = 0, rejected = 0

    mutating func takeRoute(for incoming: NSEvent) -> ControlRoute? {
        guard !dispatched, let route = current, route.matches(incoming) else { return nil }
        dispatched = true
        return route
    }

    mutating func process(_ e: NSEvent, projected: CGPoint, window: Int,
                          content: CGRect, controls: [CGRect], active: Bool, fromPipe: Bool = false) -> NSEvent {
        current = nil
        dispatched = false
        guard e.windowNumber == window else { return e }
        let valid = active && projected.x.isFinite && projected.y.isFinite && content.contains(projected)
        let point: CGPoint
        let target: Int
        switch e.type {
        case .leftMouseDown:
            held = nil
            guard fromPipe || !content.contains(e.locationInWindow) else { return e }
            guard valid, let index = controls.firstIndex(where: { $0.contains(projected) }) else {
                rejected += 1
                return e
            }
            target = index
            point = projected
        case .leftMouseDragged, .leftMouseUp:
            guard let held, held.number == e.eventNumber else { return e }
            target = held.target
            // End tracking at the last accepted point if an up cannot be
            // mapped. Never let a bogus location make the slider jump.
            if !valid { rejected += 1 }
            point = valid ? projected : held.last
        default: return e
        }
        let up = e.type == .leftMouseUp
        if up { held = nil }
        guard let local = NSEvent.mouseEvent(with: e.type,location: point,modifierFlags: e.modifierFlags,
                    timestamp: e.timestamp,windowNumber: window,context: nil,eventNumber: e.eventNumber,
                    clickCount: 1,pressure: up ? 0 : 1) else {
            rejected += 1
            return e
        }
        if !up { held = (e.eventNumber,point,target) }
        current = ControlRoute(target: target,original: e,event: local)
        repaired += 1
        return local
    }
}

// Keep observations independent. An event reaching the queue proves neither
// delivery to the intended NSWindow nor any change to a standard control.
struct Delivery {
    private(set) var down = 0, drag = 0, up = 0, moves = 0
    private(set) var otherWindow = 0, dispatched = 0, windowDown = 0
    private(set) var cursorOutside = 0
    private(set) var sliderChanges = 0, textChanges = 0
    private(set) var slider: Int
    private(set) var selection: NSRange

    init(slider: Int, selection: NSRange) {
        self.slider = slider
        self.selection = selection
    }

    // Sample the first move per phase and first drag per gesture.
    mutating func dequeued(_ event: NSEvent, window: Int, inside: Bool) -> String? {
        switch event.type {
        case .mouseMoved:
            moves += 1
            return moves == 1 ? "move" : nil
        case .leftMouseDown:
            down += 1
            if event.windowNumber != window { otherWindow += 1 }
            if !inside { cursorOutside += 1 }
            firstDrag = true
            return "down"
        case .leftMouseDragged:
            drag += 1
            defer { firstDrag = false }
            return firstDrag ? "drag" : nil
        case .leftMouseUp:
            up += 1
            return "up"
        default: return nil
        }
    }
    private var firstDrag = true

    mutating func appDown() { dispatched += 1 }
    mutating func routedDown() { windowDown += 1 }
    mutating func sliderAction(_ value: Int) {
        if slider != value { sliderChanges += 1; slider = value }
    }
    mutating func selectionChanged(_ range: NSRange) {
        if selection != range { textChanges += 1; selection = range }
    }

    var summary: String {
        "queue down=\(down) drag=\(drag) up=\(up) moves=\(moves) otherWindow=\(otherWindow) " +
        "cursorOutsideOnDown=\(cursorOutside) appDown=\(dispatched) windowDown=\(windowDown) " +
        "sliderChanges=\(sliderChanges) value=\(slider) textChanges=\(textChanges) selection=\(selection)"
    }
}
