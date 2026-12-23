import AppKit
import QuartzCore

// Resolve an ambiguous web hit once, on the same worker as selection.
// The bound action is consumed only by the matching release.
struct WebPress {
    let role: String
    let perform: (ReachPoint, () -> Bool) throws -> Void
}

protocol WebPageDrag: AnyObject {
    func handle(_ type: NSEvent.EventType, at point: ReachPoint, validate: () throws -> Void) throws -> TextDrag.Change?
}

protocol WebInputDocument: TextDocument {
    var page: WebPageDrag? { get }
    func showMenu(at point: ReachPoint, validate: () -> Bool) throws -> String
    func begin(at point: ReachPoint, validate: () -> Bool) throws -> WebPress?
}

extension WebInputDocument {
    var page: WebPageDrag? { nil }
    func showMenu(at point: ReachPoint, validate: () -> Bool) throws -> String {
        throw TextFailure("no context menu")
    }
}

// The main queue owns the gesture and pending events. The serial worker
// gets a snapshot for one AX operation. The main thread never waits for AX.
final class TextInput {
    struct Event {
        let type: NSEvent.EventType
        let point: ReachPoint
        let received: Double
        var age: Double? = nil  // Event timestamp to handler, in seconds.
        var sequence = 0
        var checkWritable = false
        var wantsPressReceipt = false
        var withinClick = false
    }

    typealias Outcome = Result<TextDrag.Change?,Error>
    private let worker = DispatchQueue(label: "portal.text",qos: .userInteractive)
    private let document: TextDocument
    private let meter: Capture
    private let valid: (ReachPoint) -> Bool
    private let feedback: (Event,Outcome) -> Void
    private var drag = TextDrag()
    private var click: PortalGesture?
    private var press: WebPress?
    var onPress: ((Event,String) -> Void)?
    private var pending = [Event]()
    private var generation = 0
    private var inFlight: Int?
    private(set) var held = false
    var busy: Bool { inFlight != nil }
    let baseline: Bool

    init(_ document: TextDocument, meter: Capture, baseline: Bool,
         valid: @escaping (ReachPoint) -> Bool, feedback: @escaping (Event,Outcome) -> Void) {
        self.document = document
        self.meter = meter
        self.baseline = baseline
        self.valid = valid
        self.feedback = feedback
    }

    @discardableResult
    func cancel() -> Bool {
        guard held || drag.held || press != nil || !pending.isEmpty || inFlight == generation else { return false }
        generation += 1
        held = false
        click = nil
        press = nil
        pending.removeAll()
        drag.cancel()
        return true
    }

    func submit(_ event: Event) {
        var event = event
        switch event.type {
        case .rightMouseDown: guard !held && !baseline else { return }
        case .leftMouseDown: held = true
        case .leftMouseDragged: guard held else { return }
        case .leftMouseUp:
            guard held else { return }
            held = false
        default: return
        }
        // Check every sample before coalescing. A drag away and back to the
        // same button must never become a click on release.
        if event.type == .leftMouseDown {
            click = PortalGesture(start: event.point,action: .press)
        } else if click?.isClick(event.point) != true { click = nil }
        event.withinClick = click != nil
        if event.type == .leftMouseUp { click = nil }
        meter.count("text.input")
        if let age = event.age { meter.eventReceived(age: age) }
        if baseline {
            let result = Outcome { try drag.handle(event.type,at: event.point,in: document) }
            finish(event,result,at: CACurrentMediaTime())
            return
        }
        // A release carries its own final position. Never merge across a
        // press or release, even if the user clicks twice in rapid succession.
        if event.type != .leftMouseDown && pending.last?.type == .leftMouseDragged {
            pending.removeLast()
            meter.count("text.coalesced")
        }
        guard pending.count < 8 else {
            cancel()
            feedback(event,.failure(TextFailure("text input backlog",hint: "Try again")))
            return
        }
        pending.append(event)
        launch()
    }

    // Called on the serial AX worker immediately before each write.
    private func validate(_ point: ReachPoint, token: Int, deadline: Double) throws {
        let allowed = DispatchQueue.main.sync {
            guard token == generation, valid(point) else { return false }
            return token == generation
        }
        guard allowed && CACurrentMediaTime() < deadline else {
            throw TextFailure("stale text input",hint: "Check source")
        }
    }

    func commit(_ edit: TextCommit, at point: ReachPoint, received: Double,
                done: @escaping (Result<Void,Error>) -> Void) {
        guard !baseline, !busy, !held, pending.isEmpty else {
            done(.failure(TextFailure("editor busy")))
            return
        }
        let token = generation
        inFlight = token
        worker.async { [self] in
            let result = Result {
                try edit.apply(at: point,in: document) {
                    try validate(point,token: token,deadline: received+0.250)
                }
            }
            DispatchQueue.main.async { [self] in
                inFlight = nil
                if token == generation { done(result) }
                launch()
            }
        }
    }

    private func launch() {
        guard !busy, !pending.isEmpty else { return }
        let event = pending.removeFirst()
        let token = generation
        inFlight = token
        worker.async { [self, drag, press] in
            var next = drag
            var bound = press
            var sent: String?
            let outcome = Outcome {
                let deadline = event.received + 0.250
                guard CACurrentMediaTime() < deadline else { throw TextFailure("expired text input") }
                if event.type == .rightMouseDown {
                    guard let web = document as? WebInputDocument else {
                        throw TextFailure("context menu unavailable",hint: "Use Safari web content")
                    }
                    next.cancel()
                    bound = nil
                    sent = try web.showMenu(at: event.point) {
                        (try? self.validate(event.point,token: token,deadline: deadline)) != nil
                    }
                    return nil
                }
                if event.type == .leftMouseDown, let web = document as? WebInputDocument {
                    next.cancel()
                    bound = try web.begin(at: event.point) {
                        (try? self.validate(event.point,token: token,deadline: deadline)) != nil
                    }
                }
                if let action = bound {
                    guard event.withinClick else { throw TextFailure("drag left click radius",hint: "Press cancelled") }
                    guard event.type == .leftMouseUp else { return nil }
                    bound = nil
                    try action.perform(event.point) {
                        (try? self.validate(event.point,token: token,deadline: deadline)) != nil
                    }
                    sent = action.role
                    return nil
                }
                if let page = (document as? WebInputDocument)?.page {
                    return try page.handle(event.type,at: event.point) {
                        try validate(event.point,token: token,deadline: deadline)
                    }
                }
                var change = try next.handle(event.type,at: event.point,in: document,skipRepeats: true) {
                    try validate(event.point,token: token,deadline: deadline)
                }
                if event.checkWritable, change?.after.length == 0 {
                    change?.writable = document.canInsert
                }
                return change
            }
            let completed = CACurrentMediaTime()
            DispatchQueue.main.async { [self, next, bound, sent] in
                inFlight = nil
                if token == generation {
                    self.drag = next
                    self.press = bound
                    if let sent {
                        meter.count("web.pressSent")
                        onPress?(event,sent)
                    } else if case .success(nil) = outcome, bound != nil {
                        meter.count("web.tracking")
                    } else {
                        finish(event,outcome,at: completed)
                    }
                } else {
                    meter.count("text.cancelled")
                }
                launch()
            }
        }
    }

    private func finish(_ event: Event, _ outcome: Outcome, at time: Double) {
        switch outcome {
        case .failure:
            cancel()
        case .success(nil):
            meter.count("text.repeat")
            return
        case .success(let change?):
            meter.count("text.readback")
            if change.before != change.after {
                meter.count("text.changed")
                meter.selectionVerified(at: time,since: event.received,age: event.age)
            }
        }
        feedback(event,outcome)
    }
}
