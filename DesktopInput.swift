import AppKit

// The display has a fixed origin even when the Receiver window moves.
// Invert the presented transform in points, then flip top-left to AppKit.
func desktopTip(_ point: CGPoint, fit: Fit, screen: CGRect) -> CGPoint? {
    guard fit.source == screen.size, let uv = fit.inverse(point) else { return nil }
    return CGPoint(x: screen.minX + uv.x*screen.width, y: screen.maxY - uv.y*screen.height)
}

// Only the spawned Receiver gets this pipe. No global or PID event posting.
struct DesktopInput: Codable {
    enum Phase: String, Codable { case down, drag, up }
    let number: Int
    let phase: Phase
    let window: Int
    let frame: CGRect
    let tip: CGPoint

    func local(window id: Int, frame current: CGRect) -> CGPoint? {
        guard id == window, frame == current, frame.contains(tip) else { return nil }
        return CGPoint(x: tip.x-frame.minX,y: tip.y-frame.minY)
    }

    var type: NSEvent.EventType {
        switch phase {
        case .down: return .leftMouseDown
        case .drag: return .leftMouseDragged
        case .up: return .leftMouseUp
        }
    }
}

struct DesktopGesture {
    private(set) var held: DesktopInput?
    private var number = 0

    // A changed hit or a moved window ends the gesture at the last accepted
    // point. A drag cannot start or resume on a different window.
    mutating func next(_ phase: DesktopInput.Phase, tip: CGPoint, window: Int,
                       frame: CGRect) -> DesktopInput? {
        guard frame.contains(tip) else { return release() }
        if phase == .down {
            guard held == nil else { return release() }
            number = number % 32767 + 1
        } else if held?.window != window || held?.frame != frame {
            return release()
        }
        let e = DesktopInput(number: number,phase: phase,window: window,frame: frame,tip: tip)
        held = phase == .up ? nil : e
        return e
    }

    mutating func release() -> DesktopInput? {
        guard let last = held else { return nil }
        held = nil
        return DesktopInput(number: last.number,phase: .up,window: last.window,frame: last.frame,tip: last.tip)
    }
}
