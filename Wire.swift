import CoreGraphics
import Foundation

struct Health: Codable {
    let id: UInt32
    let frame, content: CGRect
    let scale: CGFloat
    let mini, visible, active, onSpace: Bool
    let ticks, draws, applied, localEvents: Int
    let testMarker: CGPoint?
}

struct Input: Codable {
    enum Phase: String, Codable { case down, drag, up, cancel }
    let seq: Int
    let phase: Phase
    let crop: CGRect
    let uv: CGPoint
}

struct Pointer {
    private(set) var position: CGPoint?
    var marker = CGPoint(x: grid.midX, y: grid.midY)
    var held: Bool { position != nil }
    var seq = 0
    private(set) var localEvents = 0
    private var localHeld = false

    mutating func cancelRemote() { position = nil }

    // The marker is shared. Only portal events move the cyan peer pointer.
    mutating func applyLocal(_ phase: Input.Phase, at p: CGPoint, bounds: CGRect) {
        guard phase != .cancel, bounds.contains(p), localHeld || phase == .down else {
            localHeld = false
            return
        }
        localHeld = phase != .up
        marker = p
        localEvents += 1
    }

    mutating func apply(_ event: Input, bounds: CGRect) {
        guard event.seq > seq else { return }
        seq = event.seq
        guard event.phase != .cancel, bounds.contains(event.crop),
              let uv = unit(event.uv), held || event.phase == .down else {
            position = nil
            return
        }
        marker = point(uv, in: event.crop)
        position = event.phase == .up ? nil : marker
    }
}

func send<T: Encodable>(_ value: T, to file: FileHandle) {
    if var data = try? JSONEncoder().encode(value) {
        data.append(10)
        try? file.write(contentsOf: data)
    }
}

func receive<T: Decodable>(_ type: T.Type, from file: FileHandle, tracking: RunLoop.Mode? = nil,
                           handle: @escaping (T?) -> Void) {
    DispatchQueue.global().async {
        func deliver(_ value: T?) {
            if let tracking {
                // A control's native tracking loop can keep the outer dispatch
                // callback on the stack until the matching up arrives.
                let modes = [RunLoop.Mode.default.rawValue,tracking.rawValue] as NSArray
                CFRunLoopPerformBlock(CFRunLoopGetMain(),modes) { handle(value) }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            } else {
                DispatchQueue.main.async { handle(value) }
            }
        }
        var data = Data()
        while true {
            let bytes = file.availableData
            if bytes.isEmpty { break }
            data.append(bytes)
            while let end = data.firstIndex(of: 10) {
                guard let value = try? JSONDecoder().decode(T.self, from: data[..<end]) else { break }
                deliver(value)
                data.removeSubrange(...end)
            }
            if data.count > 4096 { break }
        }
        deliver(nil)
    }
}
