import AppKit
import QuartzCore

// Main owns one original grab, one outstanding AX call and one newest point.
// The worker binds the AX window once and never looks up a replacement.
final class VMWindowDrag {
    typealias Writer = (CGPoint) -> AXError
    struct Sample {
        let tip: CGPoint
        let sent: Double
        var release: Int?
    }
    private static let worker = DispatchQueue(label: "portal.vm.window",qos: .userInteractive)
    private let target: AppWindow
    private let start: CGPoint
    private let area: CGRect
    private let bind: () -> Writer?
    private let visible: (CGPoint) -> AppWindow?
    private let finish: (Int?,String?) -> Void
    private var writer: Writer?
    private var expected: CGPoint
    private var previous: CGPoint?
    private var pending: Sample?
    private var busy = false, scheduled = false, stopped = false
    private var lastWrite = -Double.infinity
    private var verifyingTimeout = false
    private var recovered = 0
    private var release: Int?
    private var writes = 0, coalesced = 0, verifiedDuringDrag = 0
    var released: Bool { release != nil }

    init(_ window: AppWindow, at start: CGPoint, in area: CGRect,
         bind: @escaping () -> Writer?, visible: @escaping (CGPoint) -> AppWindow?,
         finish: @escaping (Int?,String?) -> Void) {
        target = window
        expected = window.frame.origin
        self.start = start
        self.area = area
        self.bind = bind
        self.visible = visible
        self.finish = finish
    }

    static func origin(_ frame: CGRect, from start: CGPoint, to tip: CGPoint,
                       in area: CGRect, moving: Bool) -> CGPoint? {
        guard area.contains(frame), frame.contains(start), area.contains(tip) else { return nil }
        let x = min(max(area.minX,frame.minX+(tip.x-start.x).rounded()),area.maxX-frame.width)
        let y = min(max(area.minY,frame.minY+(tip.y-start.y).rounded()),area.maxY-frame.height)
        guard moving || hypot(x-frame.minX,y-frame.minY) >= 3 else { return nil }
        return CGPoint(x: x,y: y)
    }

    // Overlap AX window enumeration with the user's initial movement.
    // Preparing the binding is read-only. Revalidate before every write.
    func prepare() {
        guard !busy, !stopped, writer == nil else { return }
        busy = true
        Self.worker.async { [weak self,bind] in
            let result = bind()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.busy = false
                guard let result else { self.end("AX window lookup failed"); return }
                self.writer = result
                self.pump()
            }
        }
    }

    func submit(_ sample: Sample) {
        guard !stopped, !released else { return }
        if pending != nil { coalesced += 1 }
        pending = sample
        release = sample.release
        pump()
    }

    func cancel() {
        stopped = true
        pending = nil
    }

    private func end(_ error: String? = nil) {
        cancel()
        print("VM move readback",target.id,"verified",error == nil,"writes",writes,
              "verifiedBeforeUp",verifiedDuringDrag,"coalesced",coalesced,"timeoutVerified",recovered)
        finish(release,error)
    }

    private func retry(_ delay: Double) {
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now()+delay) { [weak self] in
            self?.scheduled = false
            self?.pump()
        }
    }

    private func pump() {
        guard !stopped, !busy, !scheduled, let sample = pending else { return }
        let now = CACurrentMediaTime()
        // A readback may finish after the input deadline. Only a new
        // position write needs fresh input. Verification cannot move a window.
        let fresh = (0...0.25).contains(now-sample.sent)
        if !fresh && previous == nil { end("stale move"); return }
        let wait = 1.0/60 - (now-lastWrite)
        if wait > 0 && !released { retry(wait); return }
        guard let origin = Self.origin(target.frame,from: start,to: sample.tip,in: area,moving: writes > 0) else {
            if released { end("too little movement or no room") }
            else { pending = nil }
            return
        }
        guard let writer else { prepare(); return }
        guard let window = visible(sample.tip), window.id == target.id, window.pid == target.pid,
              window.layer == target.layer, window.frame.size == target.frame.size,
              window.frame.contains(sample.tip) else { end("covered, changed or missing window"); return }
        func near(_ point: CGPoint) -> Bool {
            hypot(point.x-window.frame.minX,point.y-window.frame.minY) <= 1
        }
        // WindowServer can briefly report the last confirmed origin. Poll
        // only that position. A third origin means somebody else moved it.
        guard near(expected) else {
            if let previous, near(previous), now-lastWrite < 0.18 { retry(0.008); return }
            end(verifyingTimeout ? "AX timeout, position unverified" : "unexpected window position")
            return
        }
        if verifyingTimeout {
            // At a one-point boundary an unchanged origin is not proof.
            if let previous, window.frame.origin == previous {
                if now-lastWrite < 0.18 { retry(0.008); return }
                end("AX timeout, unchanged window")
                return
            }
            recovered += 1
            verifyingTimeout = false
        }
        if previous != nil && !released { verifiedDuringDrag += 1 }
        previous = nil
        if origin == expected {
            pending = nil
            if released { end() }
            return
        }
        guard fresh else { end("stale move"); return }
        pending = nil
        busy = true
        lastWrite = now
        Self.worker.async { [weak self] in
            // No new AX write after a local stop or an expired request.
            let valid = DispatchQueue.main.sync { self?.stopped == false }
            let status: AXError? = valid && CACurrentMediaTime()-sample.sent <= 0.25 ? writer(origin) : nil
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { return }
                self.busy = false
                guard let status else { self.end("stale queued move"); return }
                // AX cannotComplete may arrive after Safari moved. Inspect
                // the bound window first and never retry that write.
                guard status == .success || status == .cannotComplete else {
                    self.end("AXPosition failed \(status.rawValue)"); return
                }
                self.verifyingTimeout = status == .cannotComplete
                self.previous = self.expected
                self.expected = origin
                self.writes += 1
                // Verify even when the last sample was a release or the user
                // stopped moving. Never replay that sample as a new write.
                if self.pending == nil { self.pending = sample }
                self.pump()
            }
        }
    }
}
