import Foundation
import CoreGraphics

struct PeerError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

// All timestamps are in the same Mac's CACurrentMediaTime domain.
// A new selection requires a new session. Revision 1 is immutable.
struct VideoStamp: Codable, Equatable {
    let number: Int
    let received: Double
    let width, height: Int
    let points: CGSize
    let sps, pps: Data

    var valid: Bool {
        number > 0 && received.isFinite && received > 0 &&
        Self.supports(width,height) && (1...8192).contains(points.width) &&
        (1...8192).contains(points.height) && (1...512).contains(sps.count) &&
        (1...512).contains(pps.count)
    }

    static func supports(_ w: Int, _ h: Int) -> Bool {
        (16...4096).contains(w) && (16...4096).contains(h) &&
        w.isMultiple(of: 2) && h.isMultiple(of: 2) && w*h <= 4096*2160
    }
}

// The preview codec keeps a constant raster. Physical point size travels
// with each picture, never the source display origin or the mouse position.
struct LiveRectangle {
    static let canvas = CGSize(width: 768,height: 512)
    static func valid(_ size: CGSize) -> Bool {
        (16...4096).contains(size.width) && (16...4096).contains(size.height) &&
            size.width.rounded() == size.width && size.height.rounded() == size.height &&
            size.width*size.height <= 4096*2160
    }

    static func crop(_ rect: CGRect, in screen: CGRect, scale: CGFloat) -> CGRect? {
        guard screen.contains(rect), scale >= 1, scale.isFinite else { return nil }
        let x = ceil(rect.minX-screen.minX), y = ceil(screen.maxY-rect.maxY)
        let size = CGSize(width: floor(rect.maxX-screen.minX)-x,height: floor(screen.maxY-rect.minY)-y)
        guard valid(size), valid(CGSize(width: scale*size.width,height: scale*size.height)) else { return nil }
        return CGRect(origin: CGPoint(x: x,y: y),size: size)
    }

    static func previewScale(_ size: CGSize, backing: CGFloat) -> CGFloat {
        size.width >= canvas.width*0.75 && size.height >= canvas.height*0.75 ? 1 : backing
    }

    static let bar: CGFloat = 32
    static func frame(_ size: CGSize, in space: CGRect) -> CGRect {
        let scale = min(1,space.width/size.width,(space.height-bar)/size.height)
        let w = floor(size.width*scale), h = floor(size.height*scale)+bar
        return CGRect(x: space.minX,y: space.maxY-h,width: w,height: h)
    }

    // Keep the image in exactly the same global points when the 32 pt
    // preview bar becomes an 80 pt control bar. Leave room for Stop sharing.
    static func previewArea(_ screen: CGRect) -> CGRect {
        let r = screen.insetBy(dx: 30,dy: 72)
        return CGRect(x: r.minX,y: r.minY,width: r.width,height: r.height-(80-bar))
    }

    struct Placement {
        let image: CGRect
        init(size: CGSize, area: CGRect) {
            let frame = LiveRectangle.frame(size,in: area)
            image = CGRect(x: frame.minX,y: frame.minY,width: frame.width,height: frame.height-LiveRectangle.bar)
        }

        func panel(header: CGFloat) -> CGRect {
            let height = max(240,image.height+header)
            return CGRect(x: image.minX,y: image.maxY+header-height,width: max(500,image.width),height: height)
        }

        func viewport(header: CGFloat) -> CGRect {
            let bounds = panel(header: header)
            return image.offsetBy(dx: -bounds.minX,dy: -bounds.minY)
        }
    }

    // Grow the click-through window in chunks, anchored at the same top
    // left. During a drag only the visible layers need to follow each point.
    static func backing(for frame: CGRect, in area: CGRect, previous: CGRect?) -> CGRect {
        func bucket(_ n: CGFloat) -> CGFloat { ceil(n/256)*256 }
        let w = min(area.width,max(previous?.width ?? 0,bucket(frame.width)))
        let h = min(area.height,max(previous?.height ?? 0,bucket(frame.height)))
        return CGRect(x: area.minX,y: area.maxY-h,width: w,height: h)
    }

    // Sizes and pictures are ordered on the same connection. A captured
    // picture can predate several resize events. It must never rewind a drag.
    struct Layout {
        private(set) var id = 0
        private(set) var size: CGSize?
        private(set) var number = 0
        mutating func update(_ drag: Int, _ next: CGSize) throws {
            guard valid(next), (drag > id && size == nil) || (drag == id && size != nil) else {
                throw PeerError("stale live geometry")
            }
            id = drag
            size = next
        }
        // A modern drag can have a size before its very first picture.
        // Old peers carry the only available size in the video header.
        mutating func picture(_ drag: Int, number next: Int, capturedSize: CGSize, interactive: Bool) throws -> CGSize {
            guard next == number+1 else { throw PeerError("out of order live picture") }
            if !interactive { try update(drag,capturedSize) }
            guard id == drag, let size else { throw PeerError("picture without preview size") }
            number = next
            return size
        }
        mutating func clear() { size = nil; number = 0 }
    }

    // At most one outstanding preview. A late capture or ack cannot revive
    // a closed drag. While waiting, only the newest rectangle is retained.
    struct Sender {
        private(set) var id = 0
        private(set) var number = 0
        private(set) var active = false
        private(set) var waiting = false
        var rect: CGRect?
        mutating func begin() {
            id += 1
            number = 0
            rect = nil
            active = true
            waiting = false
        }
        mutating func take() -> CGRect? {
            guard active, !waiting, let rect else { return nil }
            number += 1
            waiting = true
            return rect
        }
        mutating func acknowledge(_ drag: Int, _ frame: Int) -> Bool {
            guard active, waiting, drag == id, frame == number else { return false }
            waiting = false
            return true
        }
        mutating func close() { active = false; waiting = false; rect = nil }
    }
}

// A single committed line, tied to a specific verified mouse-up. No key codes.
struct VMInsertion: Codable, Equatable {
    static let lifetime = 30.0
    let anchor: Int
    let text: String
    var valid: Bool {
        anchor > 0 && (1...256).contains(text.utf8.count) &&
        text.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }
}

enum VMEditStatus: String, Codable {
    case caret, selected, moved, readOnly, inserted, unverified, blocked, pressSent, menuSent
}

struct RemotePointer: Codable {
    // Focus is a separate toolbar action. It consumes a sequence number and
    // passes the same freshness checks, but never starts a pointer gesture.
    enum Phase: String, Codable { case hover, down, drag, up, cancel, focus, insert, context }
    let frame, sequence: Int
    let phase: Phase
    let uv: CGPoint
    let option: Bool
    var sent: Double
    var insertion: VMInsertion? = nil
    // Older v3 viewers don't know the pressSent enum case. This field
    // requests feedback only and never grants authority.
    var wantsPressReceipt: Bool? = nil

    var validPayload: Bool {
        if phase == .context && option { return false }
        guard wantsPressReceipt == nil || phase == .up else { return false }
        guard phase == .insert else { return insertion == nil }
        guard let insertion else { return false }
        return !option && insertion.valid && insertion.anchor < sequence
    }
}

enum PeerMessage: Codable {
    case hello, ready, ping, pong, stop
    case duplexHello, duplexReady, grant(VMGrant), withdraw
    // A provisional stream has no input path and never advances the
    // committed video's sequence. The drag id invalidates late work.
    case interactiveHello, drawingSize(Int,CGSize)
    // Only on mutually updated builds. A selection notice is never a grant.
    case continuousHello, selectionReady
    case drawHello, drawing(Int,CGSize,VideoStamp), drawn(Int,Int), clearDrawing(Int)
    case editStatus(Int,VMEditStatus)
    case challenge(UUID), response(UUID,RemotePointer)
    case active(Bool)
    case video(VideoStamp)
    case presented(Int)
    case pointer(RemotePointer)
}

// Each end grants one immutable crop with one local capability. The value
// received from the other end is a hint for the viewer, never local authority.
enum VMGrant: String, Codable {
    case pointer, move, text, control
    var allowsText: Bool { self == .text || self == .control }
    var allowsMove: Bool { self == .move || self == .control }
    var instruction: String {
        switch self {
        case .pointer: return "Pointer only"
        case .move: return "⌥ drag to move"
        case .text: return "Drag to select"
        case .control: return "Click / select • ⌥ move"
        }
    }
}

struct Packet: Codable {
    let version: Int
    let session: UUID
    let revision: Int
    let message: PeerMessage

    init(_ session: UUID, _ message: PeerMessage, version: Int = 1, revision: Int = 1) {
        self.version = version
        self.session = session
        self.revision = revision
        self.message = message
    }

    // Length-prefixed JSON control record followed by optional binary AVCC.
    // Validate both lengths before requesting either allocation from Network.
    static let maxHeader = 4096, maxVideo = 12 * 1024 * 1024

    static func lengths(_ prefix: Data) throws -> (Int, Int) {
        guard prefix.count == 8 else { throw PeerError("truncated packet prefix") }
        let sizes = prefix.withUnsafeBytes { p in
            (Int(p.loadUnaligned(as: UInt32.self).bigEndian),
             Int(p.loadUnaligned(fromByteOffset: 4,as: UInt32.self).bigEndian))
        }
        guard (1...maxHeader).contains(sizes.0), sizes.1 <= maxVideo else {
            throw PeerError("oversized or empty packet")
        }
        return sizes
    }

    private func check(_ expected: UUID, _ bytes: Int) throws {
        guard version == 1, revision == 1, session == expected else {
            throw PeerError("wrong session, version or crop")
        }
        switch message {
        case .video(let frame):
            guard frame.valid, (1...Self.maxVideo).contains(bytes) else { throw PeerError("invalid video") }
        case .drawing(let id,let size,let frame):
            guard id > 0, LiveRectangle.valid(size), frame.valid, frame.points == LiveRectangle.canvas,
                  frame.width == Int(frame.points.width), frame.height == Int(frame.points.height),
                  (1...Self.maxVideo).contains(bytes) else { throw PeerError("invalid live rectangle") }
        default: guard bytes == 0 else { throw PeerError("unexpected body") }
        }
        switch message {
        case .drawn(let id,let n) where id <= 0 || n <= 0: throw PeerError("invalid live acknowledgement")
        case .drawingSize(let id,let size) where id <= 0 || !LiveRectangle.valid(size): throw PeerError("invalid preview dimensions")
        case .clearDrawing(let id) where id <= 0: throw PeerError("invalid live stop")
        case .pointer(let p), .response(_,let p):
            guard p.validPayload else { throw PeerError("invalid input payload") }
        case .editStatus(let n,_) where n <= 0: throw PeerError("invalid edit sequence")
        default: break
        }
    }

    func encode(video: Data = Data()) throws -> Data {
        try check(session,video.count)
        let header = try JSONEncoder().encode(self)
        guard header.count <= Self.maxHeader else { throw PeerError("header too large") }
        var packet = [UInt32(header.count).bigEndian, UInt32(video.count).bigEndian].withUnsafeBytes { Data($0) }
        packet.append(header)
        packet.append(video)
        return packet
    }

    static func decode(_ body: Data, sizes: (Int, Int), session: UUID) throws -> (PeerMessage,Data) {
        guard body.count == sizes.0 + sizes.1 else { throw PeerError("truncated packet") }
        let packet = try JSONDecoder().decode(Self.self, from: body.prefix(sizes.0))
        try packet.check(session,sizes.1)
        return (packet.message,Data(body.suffix(sizes.1)))
    }
}

// One outstanding picture. An idle SCK heartbeat can keep the last static
// picture usable. No input against unseen frames or a stalled replacement.
struct InputGate {
    enum Rejection: String { case sequence, unavailable, frame, expired, pending, bounds, phase }
    private(set) var rejection: Rejection?
    private(set) var displayed = 0
    private(set) var sequence = 0
    private(set) var held = false
    private var lastAccepted = -Double.infinity
    private(set) var pending: Double?

    mutating func submitted(now: Double) { pending = now }
    mutating func acknowledge(_ frame: Int) -> Bool {
        guard pending != nil, frame == displayed + 1 else { return false }
        displayed = frame
        pending = nil
        return true
    }
    mutating func cancel() { held = false }

    private mutating func reject(_ reason: Rejection) -> Bool {
        held = false
        rejection = reason
        return false
    }

    // Only while the source owns a verified Option-drag. Discard a delayed
    // intermediate packet like a coalesced mouse event. It can never update
    // the cursor, write a position, renew freshness or consume a release.
    mutating func discardLateMotion(_ p: RemotePointer, now: Double, live: Bool) -> Bool {
        guard held, live, p.phase == .drag, p.sequence == sequence+1,
              p.frame == displayed, p.validPayload, (0...1).contains(p.uv.x), (0...1).contains(p.uv.y),
              (0..<0.25).contains(now-lastAccepted), now-p.sent > 0.25, now-p.sent <= 0.5,
              pending.map({ now-$0 < 0.5 }) ?? true else { return false }
        sequence = p.sequence
        return true
    }

    mutating func accept(_ p: RemotePointer, now: Double, live: Bool) -> Bool {
        rejection = nil
        guard p.sequence == sequence+1 else { return reject(.sequence) }
        sequence = p.sequence
        guard live else { return reject(.unavailable) }
        guard displayed > 0, p.frame == displayed else { return reject(.frame) }
        guard (0...0.25).contains(now-p.sent) else { return reject(.expired) }
        if let pending, now-pending >= 0.5 { return reject(.pending) }
        guard (0...1).contains(p.uv.x), (0...1).contains(p.uv.y) else { return reject(.bounds) }
        guard p.validPayload else { return reject(.phase) }
        switch (held,p.phase) {
        case (_, .cancel), (true,.up): held = false
        case (false,.down): held = true
        case (true,.drag), (false,.hover), (false,.focus), (false,.context), (false,.insert): break
        default: return reject(.phase)
        }
        lastAccepted = now
        return true
    }
}
