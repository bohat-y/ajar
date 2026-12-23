import AppKit

// Check event posting separately from AX trust. Once the source is known,
// the TextEdit selection path also requires AX trust.
struct ReachAccess {
    let post, capture, trusted: Bool
    enum Missing: String {
        case post = "Accessibility"
        case capture = "Screen & System Audio Recording"
    }
    var missing: Missing? {
        if !post { return .post }
        if !capture { return .capture }
        return nil
    }

    static func check(_ stage: String) -> ReachAccess {
        let state = ReachAccess(post: CGPreflightPostEventAccess(),
                                capture: CGPreflightScreenCaptureAccess(),
                                trusted: AXIsProcessTrusted())
        print("reach access",stage,"post=\(state.post) capture=\(state.capture) axTrusted=\(state.trusted)")
        return state
    }
}

// Only the "reach" probe posts events. Each position is checked against the
// confirmed window, the actual frontmost hit and the last presented transform.
struct ReachPoint: Equatable {
    let window: AppWindow
    let tip: CGPoint                   // AppKit global, y up
    let primaryTop: CGFloat
    var local: CGPoint {
        CGPoint(x: tip.x-window.frame.minX, y: tip.y-window.frame.minY)
    }
    var quartz: CGPoint { CGPoint(x: tip.x,y: primaryTop-tip.y) }

    // The guest may be in front of the host app. This path is used only
    // for AX text selection, never to construct or post a mouse event.
    init?(vmTip tip: CGPoint, window: AppWindow, approved: AppWindow, bounds: CGRect, primaryTop: CGFloat) {
        guard window.pid == approved.pid, window.id == approved.id, window.layer == 0,
              approved.layer == 0, bounds.contains(tip), window.frame.contains(tip) else { return nil }
        self.window = window
        self.tip = tip
        self.primaryTop = primaryTop
    }

    init?(_ tip: CGPoint, window: AppWindow, crop: CGRect, primaryTop: CGFloat,
          activePID: pid_t?, hit: Int) {
        let offset = CGPoint(x: tip.x-window.frame.minX,y: window.frame.maxY-tip.y)
        guard window.pid == activePID, hit == Int(window.id), window.frame.contains(tip),
              crop.contains(offset) else { return nil }
        self.window = window
        self.tip = tip
        self.primaryTop = primaryTop
    }
}

struct ReachEvent {
    let type: NSEvent.EventType
    let position: ReachPoint
    let number: Int

    // Keep the AppKit window number on the event as well as the public
    // Quartz target fields. Posting to a process alone doesn't select a view.
    func makeEvent() -> CGEvent? {
        let window = position.window
        let pressed = type == .leftMouseDown || type == .leftMouseDragged
        guard let event = NSEvent.mouseEvent(with: type, location: position.local,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: Int(window.id), context: nil, eventNumber: number,
                    clickCount: type == .mouseMoved ? 0 : 1, pressure: pressed ? 1 : 0)?.cgEvent
        else { return nil }
        event.location = position.quartz
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.id))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                   value: Int64(window.id))
        return event
    }
}

// The sender is injected so tests exercise the production drag lifecycle
// without posting anything. A post is an attempt, never an acknowledgement.
struct Reach {
    private(set) var held: ReachPoint?
    private var number = 0

    mutating func handle(_ type: NSEvent.EventType, at p: ReachPoint?,
                         send: (ReachEvent) -> Bool) {
        guard let p, held == nil || held?.window == p.window else {
            release(send: send)
            return
        }
        switch type {
        case .mouseMoved:
            if held == nil { _ = send(ReachEvent(type: type,position: p,number: 0)) }
        case .leftMouseDown:
            guard held == nil else { release(send: send); return }
            number = number % 32767 + 1
            if send(ReachEvent(type: type,position: p,number: number)) { held = p }
        case .leftMouseDragged:
            guard held != nil else { return }
            if send(ReachEvent(type: type,position: p,number: number)) { held = p }
            else { release(send: send) }
        case .leftMouseUp:
            guard held != nil else { return }
            if send(ReachEvent(type: type,position: p,number: number)) { held = nil }
            else { release(send: send) }
        default:
            release(send: send)
        }
    }

    // Leaving the approved patch ends the drag at its last accepted point.
    // A native mouse-up may commit a drag. There is no general undo event.
    mutating func release(send: (ReachEvent) -> Bool) {
        guard let last = held else { return }
        held = nil
        _ = send(ReachEvent(type: .leftMouseUp,position: last,number: number))
    }
}
