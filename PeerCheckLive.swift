import Foundation
import CoreVideo
import QuartzCore
import Metal

// The only CPU access to pixels in this probe is in this synthetic check.
// The source image intentionally has an odd aspect ratio and a moving marker.
private let size = CGSize(width: 192,height: 112)
private func fixture(_ uv: CGPoint) throws -> CVPixelBuffer {
    var output: CVPixelBuffer?
    guard CVPixelBufferCreate(nil,192,112,kCVPixelFormatType_32BGRA,bgraAttributes() as CFDictionary,&output) == 0,
          let output, CVPixelBufferLockBaseAddress(output,[]) == 0 else { throw PeerError("fixture buffer") }
    defer { CVPixelBufferUnlockBaseAddress(output,[]) }
    let stride = CVPixelBufferGetBytesPerRow(output)
    for y in 0..<112 {
        let row = CVPixelBufferGetBaseAddress(output)!.advanced(by: y*stride).assumingMemoryBound(to: UInt32.self)
        for x in 0..<192 {
            let hit = abs(x-Int(uv.x*192)) < 12 && abs(y-Int(uv.y*112)) < 12
            row[x] = hit ? 0xffff2244 : 0xff102040
        }
    }
    return output
}

private func checkPixel(_ image: CVPixelBuffer, at uv: CGPoint) throws {
    guard CVPixelBufferLockBaseAddress(image,.readOnly) == 0 else { throw PeerError("fixture read") }
    defer { CVPixelBufferUnlockBaseAddress(image,.readOnly) }
    let offset = Int(uv.y*112)*CVPixelBufferGetBytesPerRow(image) + Int(uv.x*192)*4
    let pixel = CVPixelBufferGetBaseAddress(image)!.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
    guard pixel[2] > 170, pixel[1] < 110 else { throw PeerError("wrong return pixel") }
}

private let start = CGPoint(x: 0.25,y: 0.25), end = CGPoint(x: 0.75,y: 0.75)

private func testCrop() throws {
    guard let device = MTLCreateSystemDefaultDevice() else { throw PeerError("no Metal device") }
    let url = URL(fileURLWithPath: "build/PortalViewer.app/Contents/Resources/default.metallib")
    let crop = CGRect(x: 32,y: 16,width: 129,height: 81)
    let gpu = try MetalCrop(device,crop: crop,library: device.makeLibrary(URL: url))
    let source = try fixture(.init(x: 0.375,y: 0.375))
    guard CVPixelBufferLockBaseAddress(source,[]) == 0 else { throw PeerError("cannot fill fixture") }
    for y in 0..<112 {
        let row = CVPixelBufferGetBaseAddress(source)!.advanced(by: y*CVPixelBufferGetBytesPerRow(source))
            .assumingMemoryBound(to: UInt32.self)
        for x in 0..<192 where !crop.contains(CGPoint(x: x,y: y)) { row[x] = 0xff00ff00 }
    }
    CVPixelBufferUnlockBaseAddress(source,[])
    let frame = Frame(pixel: source,received: CACurrentMediaTime(),rect: CGRect(origin: .zero,size: size),
                      backing: 1,scale: 1)
    let (meta,bytes) = try gpu.encode(frame,crop: crop,number: 1,points: crop.size)
    guard meta.width == 128, meta.height == 80 else { throw PeerError("crop extended") }
    let returned = try PortalDecoder(meta).decode(meta,bytes)
    guard CVPixelBufferLockBaseAddress(returned,.readOnly) == 0 else { throw PeerError("cannot read fixture") }
    defer { CVPixelBufferUnlockBaseAddress(returned,.readOnly) }
    for y in 0..<80 {
        let row = CVPixelBufferGetBaseAddress(returned)!.advanced(by: y*CVPixelBufferGetBytesPerRow(returned))
            .assumingMemoryBound(to: UInt8.self)
        for x in 0..<128 {
            if row[x*4+1] > 140 { throw PeerError("green guard pixel leaked into crop") }
            if x == 40 && y == 26 && row[x*4+2] < 170 { throw PeerError("marker missing after crop") }
        }
    }
    print("PASS Metal 129x81 → 128x80 H.264, marker and four green guard edges")
}

private func checkedPacket(_ wire: Data, _ id: UUID) throws -> (PeerMessage,Data) {
    let sizes = try Packet.lengths(wire.prefix(8))
    return try Packet.decode(wire.dropFirst(8),sizes: sizes,session: id)
}

private func testLivePair() throws {
    let run = UUID(), a = UUID(), b = UUID()
    func args(_ name: String, _ id: String) -> [String] {
        ["PortalSource","duplex-live","0",name,id,"single"]
    }
    guard var left = LivePair(args("A",run.uuidString)), var right = LivePair(args("B",run.uuidString))
    else { throw PeerError("live seat arguments") }
    precondition(LivePair(args("C",run.uuidString)) == nil && LivePair(args("A","../ticket")) == nil)
    precondition(left.ticket(.a) == right.ticket(right.seat.other) && left.ticket(.b) != right.ticket(.a))
    precondition(left.ticket(.a) != LivePair(args("A",UUID().uuidString))!.ticket(.a))
    precondition(!left.beginPicker(connected: false,firstImage: false))
    precondition(!right.beginPicker(connected: true,firstImage: false))
    precondition(left.beginPicker(connected: true,firstImage: false))
    precondition(right.beginPicker(connected: true,firstImage: true))
    precondition(!left.beginPicker(connected: true,firstImage: true))
    precondition(!right.beginPicker(connected: true,firstImage: true))
    let area = CGRect(x: -1800,y: 82,width: 1800,height: 1060)
    let l = left.viewerFrame(in: area), r = right.viewerFrame(in: area)
    precondition(area.contains(l) && area.contains(r) && !l.intersects(r))
    precondition(!left.barFrame(in: area).intersects(right.barFrame(in: area)))
    precondition(left.seat.angle + right.seat.angle == 0)
    let status = try Packet(a,.active(false)).encode()
    guard case .active(false) = try checkedPacket(status,a).0 else { throw PeerError("lost preview state") }
    precondition((try? checkedPacket(status,b)) == nil)
    var gate = InputGate()
    func input(_ n: Int, _ phase: RemotePointer.Phase) -> RemotePointer {
        .init(frame: 1,sequence: n,phase: phase,uv: start,option: false,sent: 5)
    }
    let focus = try Packet(a,.pointer(input(1,.focus))).encode()
    guard case .pointer(let request) = try checkedPacket(focus,a).0, request.phase == .focus
    else { throw PeerError("focus framing") }
    precondition(!gate.accept(request,now: 5,live: true) && gate.rejection == .frame)
    gate.submitted(now: 5)
    precondition(gate.acknowledge(1))
    precondition(!gate.accept(input(2,.focus),now: 5.3,live: true) && gate.rejection == .expired)
    precondition(gate.accept(input(3,.down),now: 5,live: true))
    precondition(!gate.accept(input(4,.focus),now: 5,live: true) && gate.rejection == .phase && !gate.held)
    precondition(!gate.accept(input(5,.up),now: 5,live: true))
    precondition(gate.accept(input(6,.focus),now: 5,live: true) && !gate.held)
    precondition(!gate.accept(input(6,.focus),now: 5,live: true) && gate.rejection == .sequence)
    left.revoke()
    right.peerRevoked()
    precondition(!gate.accept(input(7,.focus),now: 5,live: left.sharing))
    precondition(left.viewing && right.sharing && !right.viewing && !left.finished && !right.finished)
    right.revoke()
    left.peerRevoked()
    precondition(left.finished && right.finished)
    print("PASS live roles, private ticket names, picker order, offset layout, status isolation, focus guard, separate revocation")
}

private func testProtocol() throws {
    try testLivePair()
    let dims = try MetalCrop.dimensions(.init(x: 32,y: 16,width: 129,height: 81))
    precondition(dims == (128,80))
    precondition((try? MetalCrop.dimensions(.init(x: -1,y: 0,width: 64,height: 64))) == nil)
    precondition((try? MetalCrop.dimensions(.init(x: 0,y: 0,width: 64,height: 15))) == nil)
    let id = UUID()
    let hello = try Packet(id,.hello).encode()
    guard case .hello = try checkedPacket(hello,id).0 else { fatalError("handshake") }
    precondition((try? checkedPacket(hello,UUID())) == nil)
    precondition((try? checkedPacket(hello.dropLast(),id)) == nil)
    precondition((try? Packet.lengths(Data(repeating: 255,count: 8))) == nil)
    precondition((try? Packet(id,.ready,revision: 2).encode()) == nil)
    precondition((try? Packet(id,.hello,version: 2).encode()) == nil)
    precondition((try? Packet(id,.ping).encode(video: Data([1]))) == nil)
    var gate = InputGate()
    func down(_ sequence: Int, _ frame: Int, _ uv: CGPoint = start) -> RemotePointer {
        .init(frame: frame,sequence: sequence,phase: .down,uv: uv,option: false,sent: 5)
    }
    precondition(!gate.accept(down(1,0),now: 5,live: true))
    gate.submitted(now: 1)
    precondition(!gate.acknowledge(2) && gate.acknowledge(1))
    precondition(!gate.accept(down(2,1),now: 5.3,live: true))
    precondition(!gate.accept(down(3,0),now: 5,live: true))
    precondition(!gate.accept(down(4,1,CGPoint(x: 1.1,y: 0)),now: 5,live: true))
    precondition(!gate.accept(down(5,1),now: 5,live: false))
    precondition(gate.accept(down(6,1),now: 5,live: true))
    precondition(!gate.accept(down(6,1),now: 5,live: true) && !gate.held)
    gate.submitted(now: 4)
    precondition(!gate.accept(down(7,1),now: 5,live: true))
    print("PASS peer framing, session, version, revision, replay, stale input, bounds, visibility, stalled ack")
}

@main
struct PeerCheckLive {
    static func main() {
        setbuf(stdout,nil)
        let args = CommandLine.arguments
        do {
            if args.dropFirst().first == "pipes" { try PeerPipeCheck.test(args); return }
            if args.last == "metal" { try testCrop(); return }
            if args.last == "protocol" { try testProtocol(); return }
            if args.last == "codec" {
                let t = CACurrentMediaTime()
                let encoder = try PortalEncoder(width: 192,height: 112)
                let id = UUID()
                var decoder: PortalDecoder?
                for i in 1...12 {
                    let uv = i.isMultiple(of: 2) ? start : end
                    let (stamp,bytes) = try encoder.encode(fixture(uv),number: i,received: CACurrentMediaTime(),points: size)
                    let wire = try Packet(id,.video(stamp)).encode(video: bytes)
                    let (message,body) = try checkedPacket(wire,id)
                    guard case .video(let frame) = message, stamp == frame else { throw PeerError("video header") }
                    if decoder == nil { decoder = try PortalDecoder(frame) }
                    try checkPixel(decoder!.decode(frame,body),at: uv)
                }
                print("PASS 12 synthetic 192x112 H.264 frames encoded, framed and decoded in",CACurrentMediaTime()-t,"s")
                return
            }
            let child = args.count == 3 && args[1] == "viewer"
            let ticket = child ? try Rendezvous.read(args[2]) : nil
            let link = LocalLink(source: !child,session: ticket?.session ?? UUID())
            let path = URL(fileURLWithPath: "build/check-\(getpid()).ticket").path
            var file: Rendezvous?
            var encoder: PortalEncoder?, decoder: PortalDecoder?
            var gate = InputGate(), complete = false
            let worker = Process()
            func transmit(_ uv: CGPoint) throws {
                if encoder == nil { encoder = try PortalEncoder(width: 192,height: 112) }
                let (frame,video) = try encoder!.encode(fixture(uv),number: gate.displayed+1,
                                                       received: CACurrentMediaTime(),points: size)
                gate.submitted(now: CACurrentMediaTime())
                link.send(.video(frame),video: video)
            }
            link.onJoin = {
                if !child {
                    do { try transmit(start) } catch { link.finish("\(error)") }
                }
            }
            link.onEnd = { why in
                file = nil
                if !complete { print("FAIL",why); exit(1) }
                exit(0)
            }
            link.onMessage = { message,body in
                switch message {
                case .video(let frame):
                    if decoder == nil { decoder = try PortalDecoder(frame) }
                    try checkPixel(decoder!.decode(frame,body),at: frame.number == 1 ? start : end)
                    link.send(.presented(frame.number))
                    if frame.number == 2 { complete = true; return }
                    let fit = Fit(view: CGSize(width: 600,height: 400),source: size,angle: .pi/18)
                    precondition(fit.inverse(.zero) == nil)
                    for (i,phase) in [RemotePointer.Phase.down,.drag,.up].enumerated() {
                        let uv = fit.inverse(fit.project(i == 0 ? start : end))!
                        link.send(.pointer(.init(frame: 1,sequence: i+1,phase: phase,uv: uv,
                                                  option: false,sent: CACurrentMediaTime())))
                    }
                case .presented(let n):
                    guard gate.acknowledge(n) else { throw PeerError("unexpected ack") }
                    if n == 2 {
                        complete = true
                        print("PASS two processes, localhost H.264, +10° normalized drag and returned marker")
                        link.finish("done")
                    }
                case .pointer(let p):
                    guard gate.accept(p,now: CACurrentMediaTime(),live: true) else { throw PeerError("bad input") }
                    if p.phase == .up { try transmit(p.uv) }
                default: throw PeerError("unexpected message")
                }
            }
            if let ticket { link.connect(port: ticket.port) }
            else {
                try link.listen { ticket in
                    file = try Rendezvous(publish: ticket,at: path)
                    _ = file
                    worker.executableURL = URL(fileURLWithPath: args[0])
                    worker.arguments = ["viewer",path]
                    try worker.run()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now()+12) { link.finish("timeout") }
            dispatchMain()
        } catch { print("FAIL",error); exit(1) }
    }
}
