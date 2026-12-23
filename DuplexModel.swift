import Foundation
import CoreGraphics

extension Seat {
    static let view = CGSize(width: 520,height: 360)

    // The negative-angle references are the horizontal reflection of the
    // fixed positive-angle landmarks. Never generate the aim point with Fit.
    var route: [DragCheck.Step] {
        if self == .a { return DragCheck.steps }
        return DragCheck.steps.map {
            DragCheck.Step($0.phase,Self.view.width-$0.view.x,$0.view.y,
                           2*grid.midX-$0.source.x,$0.source.y)
        }
    }

    func aim(_ index: Int, through fit: Fit) throws -> (RemotePointer.Phase,CGPoint) {
        guard route.indices.contains(index), fit.angle == angle, fit.view == Self.view,
              fit.source == grid.size, let uv = fit.inverse(route[index].view),
              let phase = RemotePointer.Phase(rawValue: route[index].phase.rawValue)
        else { throw PeerError("wrong portal transform") }
        return (phase,uv)
    }

    // The source checks its own independently received coordinates.
    func markerError(_ pointer: Pointer, phase: RemotePointer.Phase, index: Int) throws -> CGFloat {
        guard route.indices.contains(index), phase.rawValue == route[index].phase.rawValue,
              pointer.held == (phase != .up) else { throw PeerError("incorrect drag phase") }
        let wanted = route[index].source
        let error = hypot(wanted.x-pointer.marker.x,wanted.y-pointer.marker.y)
        guard error < 0.01 else { throw PeerError("source marker off by \(error) px") }
        return error
    }
}

// One instance per outgoing board. Stopping a board revokes only its own
// remote gesture. The other direction uses a different link, gate and ID.
struct BoardShare {
    private(set) var live = true
    private(set) var hover: CGPoint?
    private(set) var gate = InputGate()
    private(set) var rejected = 0

    mutating func beginFrame(now: Double) -> Int? {
        guard live, gate.pending == nil else { return nil }
        gate.submitted(now: now)
        return gate.displayed + 1
    }

    mutating func acknowledge(_ frame: Int) -> Bool { live && gate.acknowledge(frame) }

    mutating func interrupt(_ pointer: inout Pointer) {
        gate.cancel()
        hover = nil
        pointer.cancelRemote()
    }

    mutating func stop(_ pointer: inout Pointer) {
        live = false
        interrupt(&pointer)
    }

    mutating func handle(_ input: RemotePointer, at now: Double, localHeld: Bool,
                         pointer: inout Pointer) -> Bool {
        guard gate.accept(input,now: now,live: live && !localHeld) else {
            rejected += 1
            interrupt(&pointer)
            return false
        }
        hover = nil
        switch input.phase {
        case .focus,.insert,.context: rejected += 1; interrupt(&pointer); return false
        case .hover: hover = point(input.uv,in: grid)
        case .cancel: interrupt(&pointer)
        case .down,.drag,.up:
            guard let phase = Input.Phase(rawValue: input.phase.rawValue) else { return false }
            pointer.apply(Input(seq: input.sequence,phase: phase,crop: grid,uv: input.uv),bounds: grid)
        }
        return true
    }
}
