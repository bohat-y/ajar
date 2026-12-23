import AppKit
import QuartzCore
import CoreVideo

// Headless exercise of two independent portal directions on the same pair
// of processes. This fixture substitutes actual raw BGRA boards for H.264. It
// never connects to a socket, captures the desktop or calls Accessibility.
struct PeerPipeCheck {
    let sourceID, viewerID: UUID
    let read, write: FileHandle

    private func send(_ id: UUID, _ message: PeerMessage, _ data: Data = Data()) throws {
        let wire = try Packet(id,message).encode(video: data)
        try write.write(contentsOf: wire)
    }

    private func receive(_ id: UUID) throws -> (PeerMessage,Data) {
        func exact(_ length: Int) throws -> Data {
            var bytes = Data()
            while bytes.count < length {
                guard let part = try read.read(upToCount: length-bytes.count), !part.isEmpty else {
                    throw PeerError("pipe closed")
                }
                bytes.append(part)
            }
            return bytes
        }
        let sizes = try Packet.lengths(exact(8))
        let wire = try exact(sizes.0+sizes.1)
        let other = id == sourceID ? viewerID : sourceID
        precondition((try? Packet.decode(wire,sizes: sizes,session: other)) == nil)
        return try Packet.decode(wire,sizes: sizes,session: id)
    }

    private func run(_ seat: Seat, twoWay: Bool) throws {
        let session = seat == .a ? sourceID : viewerID
        let clock = seat == .a ? 200.0 : 81000.0
        var directions = VMExchange()
        var challenges = VMChallenges()
        if twoWay {
            try self.send(session,directions.approve(seat == .a ? .move : .pointer))
            guard try directions.receive(self.receive(session).0) == .consent, directions.ready,
                  directions.remote != directions.local else { throw PeerError("crossed grants") }
        }
        // Run the same rendered-board exercise through the VM session's
        // single wire, bidirectional challenges and independent revocation.
        func send(_ id: UUID, _ message: PeerMessage, _ data: Data = Data()) throws {
            guard twoWay else { try self.send(id,message,data); return }
            switch message {
            case .video:
                guard directions.sharing else { throw PeerError("revoked video") }
                try self.send(session,challenges.issue(now: clock))
            case .pointer(let event):
                guard directions.viewing else { throw PeerError("revoked gesture") }
                try self.send(session,challenges.wrap(event,now: clock+0.01))
                return
            case .stop where id == sourceID:
                try self.send(session,directions.withdraw())
                return
            default: break
            }
            try self.send(session,message,data)
        }
        func receive(_ id: UUID) throws -> (PeerMessage,Data) {
            guard twoWay else { return try self.receive(id) }
            var (message,body) = try self.receive(session)
            if case .challenge(let challenge) = message {
                challenges.remember(challenge)
                (message,body) = try self.receive(session)
            }
            if case .stop = message { return (message,body) }
            if case .response = message { message = try challenges.unwrap(message,now: clock+0.04) }
            switch try directions.receive(message) {
            case .viewer where id == viewerID, .source where id == sourceID: return (message,body)
            case .blankViewer where id == viewerID: return (.stop,body)
            default: throw PeerError("wrong VM direction")
            }
        }

        var share = BoardShare(), pointer = Pointer()
        let fit = Fit(view: Seat.view,source: grid.size,angle: seat.angle)
        precondition(fit.inverse(.zero) == nil)
        let board = Board(frame: grid)
        board.bounds = grid
        board.peerName = seat.rawValue
        let painter = try DuplexVideo(offscreenCheck: true)
        let width = Int(grid.width), height = Int(grid.height)
        func transmit() throws {
            guard let n = share.beginFrame(now: CACurrentMediaTime()) else { throw PeerError("source stopped") }
            let video = VideoStamp(number: n,received: CACurrentMediaTime(),width: width,height: height,
                                   points: grid.size,sps: Data([1]),pps: Data([2]))
            board.pointer = pointer
            board.ticks = n
            let image = try painter.render(board)
            guard CVPixelBufferLockBaseAddress(image,.readOnly) == kCVReturnSuccess else { throw PeerError("read board") }
            defer { CVPixelBufferUnlockBaseAddress(image,.readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(image) else { throw PeerError("empty board") }
            var raw = Data(capacity: width*height*4)
            for y in 0..<height {
                let row = base.advanced(by: CVPixelBufferGetBytesPerRow(image)*y)
                raw.append(row.assumingMemoryBound(to: UInt8.self),count: width*4)
            }
            try send(sourceID,.video(video),raw)
        }
        func checkImage(_ number: Int, _ there: CGPoint, held: Bool) throws {
            let (message,body) = try receive(viewerID)
            guard case .video(let frame) = message, frame.number == number,
                  frame.width == width, frame.height == height, body.count == width*height*4
            else { throw PeerError("wrong frame returned") }
            let x = Int(there.x-grid.minX), y = Int(there.y-grid.minY)
            let dot = (y*width+x+5)*4, ring = (y*width+x+14)*4
            let cyan = body[ring] > 170 && body[ring+1] > 170 && body[ring+2] < 100
            guard body[dot+2] > 200, body[dot+1] < 125, body[dot] < 180, cyan == held
            else { throw PeerError("wrong returned marker or ring at frame \(number)") }
            try send(viewerID,.presented(number))
        }
        func checkAck() throws {
            guard case .presented(let n) = try receive(sourceID).0, share.acknowledge(n)
            else { throw PeerError("missing acknowledgement") }
        }
        func command(_ phase: RemotePointer.Phase, _ uv: CGPoint, _ n: Int) -> RemotePointer {
            .init(frame: n,sequence: n,phase: phase,uv: uv,option: false,sent: twoWay ? clock : CACurrentMediaTime())
        }
        func apply() throws -> RemotePointer {
            guard case .pointer(let event) = try receive(sourceID).0,
                  share.handle(event,at: twoWay ? clock+0.04 : CACurrentMediaTime(),localHeld: false,pointer: &pointer)
            else { throw PeerError("rejected input") }
            return event
        }
        // A whole board exceeds the pipe buffer. Alternate the writers so
        // neither waits for the other to drain a full pipe.
        func exchange(_ n: Int, _ target: CGPoint, held: Bool) throws {
            if seat == .a { try transmit(); try checkAck() }
            try checkImage(n,target,held: held)
            if seat == .b { try transmit(); try checkAck() }
        }
        var expected = pointer.marker
        for index in seat.route.indices {
            try exchange(index+1,expected,held: index > 0)
            let (phase,uv) = try seat.aim(index,through: fit)
            try send(viewerID,.pointer(command(phase,uv,index+1)))
            let event = try apply()
            _ = try seat.other.markerError(pointer,phase: event.phase,index: index)
            expected = seat.route[index].source
        }
        let n = seat.route.count+1
        try exchange(n,expected,held: false)

        // Stop A during a second drag. B must still accept a new gesture,
        // render its result, then yield to a local press and ignore late ups.
        let middle = CGPoint(x: 0.5,y: 0.5)
        if seat == .a {
            _ = try apply()
            precondition(pointer.held)
            share.stop(&pointer)
            precondition(!pointer.held && share.beginFrame(now: 1) == nil)
            precondition(!share.handle(command(.up,.zero,n+1),at: CACurrentMediaTime(),localHeld: false,pointer: &pointer))
            try send(sourceID,.stop)
            try send(viewerID,.pointer(command(.down,middle,n)))
            try checkImage(n+1,CGPoint(x: grid.midX,y: grid.midY),held: true)
            try send(viewerID,.stop)
        } else {
            try send(viewerID,.pointer(command(.down,middle,n)))
            guard case .stop = try receive(viewerID).0 else { throw PeerError("missing stop A") }
            _ = try apply()
            precondition(share.live && pointer.held)
            try transmit()
            try checkAck()
            share.interrupt(&pointer)
            pointer.applyLocal(.down,at: grid.origin,bounds: grid)
            precondition(!share.handle(command(.up,middle,n+1),at: CACurrentMediaTime(),localHeld: true,pointer: &pointer))
            precondition(!pointer.held && pointer.marker == grid.origin)
            guard case .stop = try receive(sourceID).0 else { throw PeerError("missing stop B") }
            share.stop(&pointer)
        }
    }

    private func run(_ seat: Seat) throws {
        try run(seat,twoWay: false)
        try exchangeDrawing(seat,senderSeat: .a)
        try exchangeDrawing(seat,senderSeat: .b)
        try run(seat,twoWay: true)
        try exchangeText(seat)
    }

    // Same provisional wire and acks, substituting a small raw BGRA crop
    // for the compressed body. The last two sizes match while pixels change.
    private func exchangeDrawing(_ seat: Seat, senderSeat: Seat) throws {
        let session = seat == .a ? sourceID : viewerID
        let boxes = [(40,30),(300,230),(60,48),(60,48)]
        let area = CGRect(x: 0,y: 0,width: 700,height: 540)
        if seat != senderSeat {
            var layout = LiveRectangle.Layout()
            var last = Data()
            for (i,dims) in boxes.enumerated() {
                guard case .drawingSize(1,let latest) = try receive(session).0 else { throw PeerError("no provisional geometry") }
                try layout.update(1,latest)
                let (message,data) = try receive(session)
                guard case .drawing(1,let size,let stamp) = message,
                      stamp.number == i+1, size == CGSize(width: dims.0,height: dims.1),
                      data.count == dims.0*dims.1*4 else { throw PeerError("wrong live crop") }
                if i == 0 {
                    guard case .drawingSize(1,let next) = try receive(session).0 else { throw PeerError("resize blocked by video ack") }
                    try layout.update(1,next)
                    guard layout.size?.width == 300 && size.width == 40 else { throw PeerError("stale geometry") }
                }
                let latestSize = try layout.picture(1,number: stamp.number,capturedSize: size,interactive: true)
                precondition(latestSize == layout.size)
                let frame = LiveRectangle.frame(size,in: area)
                guard frame.maxY == area.maxY, frame.width == size.width, frame.height == size.height+LiveRectangle.bar,
                      data[0] == UInt8(i+1), data[3] == 255, data != last else { throw PeerError("stale live crop") }
                last = data
                try send(session,.drawn(1,stamp.number))
            }
            guard case .clearDrawing(1) = try receive(session).0 else { throw PeerError("live panel not closed") }
            return
        }
        var sender = LiveRectangle.Sender()
        sender.begin()
        for dims in boxes {
            sender.rect = CGRect(x: 10,y: 20,width: dims.0,height: dims.1)
            let crop = sender.take()!
            let n = sender.number
            let stamp = VideoStamp(number: n,received: CACurrentMediaTime(),width: 768,height: 512,
                                   points: LiveRectangle.canvas,sps: Data([1]),pps: Data([2]))
            var pixels = Data(count: dims.0*dims.1*4)
            for offset in stride(from: 0,to: pixels.count,by: 4) {
                pixels[offset] = UInt8(n)
                pixels[offset+3] = 255
            }
            try send(session,.drawingSize(sender.id,crop.size))
            try send(session,.drawing(sender.id,crop.size,stamp),pixels)
            if n == 1 { try send(session,.drawingSize(sender.id,CGSize(width: 300,height: 230))) }
            guard case .drawn(let id,let frame) = try receive(session).0, sender.acknowledge(id,frame)
            else { throw PeerError("wrong live crop acknowledgement") }
        }
        sender.close()
        try send(session,.clearDrawing(sender.id))
    }

    // Two real offscreen AppKit editors, using their in-process Accessibility
    // methods. The click maps to a known caret in this fixture. Only the live
    // VM test exercises cross-process AX hit testing and window permission.
    private func exchangeText(_ seat: Seat) throws {
        let session = seat == .a ? sourceID : viewerID
        let now = seat == .a ? 200.0 : 81000.0
        var directions = VMExchange(), challenges = VMChallenges(), gate = InputGate()
        var viewer = VMEditState()
        let editor = NSTextView(frame: CGRect(x: 0,y: 0,width: 240,height: 100))
        editor.string = "ax"
        try send(session,directions.approve(.control))
        guard try directions.receive(receive(session).0) == .consent, directions.remote == .control
        else { throw PeerError("edit grant") }
        try send(session,challenges.issue(now: now))
        guard case .challenge(let challenge) = try receive(session).0 else { throw PeerError("edit challenge") }
        challenges.remember(challenge)
        gate.submitted(now: now)
        precondition(gate.acknowledge(1))
        func exchange(_ sequence: Int, _ phase: RemotePointer.Phase, _ line: VMInsertion? = nil) throws -> RemotePointer {
            let p = RemotePointer(frame: 1,sequence: sequence,phase: phase,uv: CGPoint(x: 0.5,y: 0.5),
                                  option: false,sent: now,insertion: line)
            try send(session,challenges.wrap(p,now: now+0.01))
            let input = try challenges.unwrap(receive(session).0,now: now+0.04)
            guard try directions.receive(input) == .source, case .pointer(let other) = input,
                  gate.accept(other,now: now+0.04,live: true), other.phase == phase
            else { throw PeerError("edit input routing") }
            return other
        }
        func receipt(_ sequence: Int, _ status: VMEditStatus) throws {
            try send(session,.editStatus(sequence,status))
            let message = try receive(session).0
            guard try directions.receive(message) == .viewer, case .editStatus(let seq,let result) = message,
                  status == result, viewer.receive(result,sequence: seq,now: now)
            else { throw PeerError("edit receipt routing") }
        }
        _ = try exchange(1,.down)
        let up = try exchange(2,.up)
        let caret = NSRange(location: 1,length: 0)
        editor.setAccessibilitySelectedTextRange(caret)
        guard editor.accessibilitySelectedTextRange() == caret,
              editor.isAccessibilitySelectorAllowed(#selector(NSAccessibilityProtocol.setAccessibilitySelectedText(_:)))
        else { throw PeerError("fixture editor read only") }
        viewer.released(2)
        try receipt(up.sequence,.caret)
        let line = viewer.prepare(seat == .a ? "🟠" : "你好",sequence: 3,now: now+0.05)
        guard let incoming = try exchange(3,.insert,line).insertion, incoming.anchor == up.sequence
        else { throw PeerError("missing insertion") }
        editor.setAccessibilitySelectedText(incoming.text)
        guard editor.string == (seat == .a ? "a你好x" : "a🟠x"), editor.accessibilityNumberOfCharacters() == 4,
              editor.accessibilitySelectedTextRange() == NSRange(location: 3,length: 0)
        else { throw PeerError("wrong in-process editor result") }
        try receipt(3,.inserted)
        precondition(!viewer.enabled && viewer.pending == nil)
    }

    static func test(_ args: [String]) throws {
        if args.count == 4 {
            let source = try Rendezvous.read(args[2])
            try Self(sourceID: UUID(uuidString: args[3])!,viewerID: source.session,
                     read: .standardInput,write: .standardOutput).run(.b)
            return
        }
        let a = UUID(), b = UUID()
        let worker = Process(), input = Pipe(), output = Pipe()
        let path = URL(fileURLWithPath: "build/test-\(getpid()).ticket").path
        let ticket = try Rendezvous(publish: .init(port: 1,session: a),at: path)
        defer { withExtendedLifetime(ticket) {} }
        precondition((try? Rendezvous(publish: .init(port: 2,session: b),at: path)) == nil)
        worker.executableURL = URL(fileURLWithPath: args[0])
        worker.arguments = ["pipes",path,b.uuidString]
        worker.standardInput = input
        worker.standardOutput = output
        try worker.run()
        try Self(sourceID: a,viewerID: b,read: output.fileHandleForReading,
                 write: input.fileHandleForWriting).run(.a)
        worker.waitUntilExit()
        guard worker.terminationStatus == 0 else { throw PeerError("pipe peer failed") }
        print("PASS two processes, 12 rotated waypoints, 15 BGRA boards, marker and ring, session isolation, mid-drag Stop, reverse still live, local takeover")
        print("PASS VM two processes on one session, unrelated clocks, 12 rotated waypoints, 15 BGRA boards, stop one share mid-drag and continue the other")
        print("PASS VM two processes exchanged Unicode insertions and receipts between offscreen NSTextViews")
        print("PASS VM two processes in both directions, live rectangle grows, shrinks, updates while held, clears before grants")
    }
}
