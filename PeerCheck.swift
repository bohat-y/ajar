import Foundation
import CoreGraphics

// Headless compatibility fixture. No sockets, real windows, screen capture
// or event posting. The viewer sees only this synthetic crop. Window IDs,
// global coordinates, AX objects and display scale stay at the source.
private struct Picture: Codable {
    let version: Int
    let session: String
    let revision, frame, width, height: Int
    let format: String
    let pixels: Data

    var supported: Bool {
        version == 1 && format == "BGRA8" && width == 8 && height == 4 && pixels.count == 128
    }
}

private struct PointerPacket: Codable {
    let version: Int
    let session: String
    let revision, frame, sequence: Int
    let phase: String
    let u, v: Double
}

private struct Source {
    let session = UUID().uuidString
    let crop = CGRect(x: 48,y: 72,width: 4,height: 2)   // 2× at the source
    var revision = 7, frame = 11, sequence = 0
    var enabled = true, held = false

    func picture(at pixel: Int) -> Picture {
        var pixels = Data(repeating: 0,count: 128)
        for i in 0..<32 { pixels[i*4+3] = 255 }
        pixels[pixel*4+2] = 255
        return Picture(version: 1,session: session,revision: revision,frame: frame,
                       width: 8,height: 4,format: "BGRA8",pixels: pixels)
    }

    mutating func receive(_ event: PointerPacket) -> CGPoint? {
        guard enabled, event.version == 1, event.session == session, event.revision == revision,
              event.frame == frame, event.sequence == sequence+1,
              (0...1).contains(event.u), (0...1).contains(event.v) else { return nil }
        switch (held,event.phase) {
        case (false,"down"): held = true
        case (true,"drag"): break
        case (true,"up"): held = false
        default: return nil
        }
        sequence = event.sequence
        return point(CGPoint(x: event.u,y: event.v),in: crop)
    }
}

@main
struct PeerCheck {
    private static func encode<T: Encodable>(_ value: T, to handle: FileHandle) throws {
        var data = try JSONEncoder().encode(value)
        data.append(10)
        try handle.write(contentsOf: data)
    }

    private static func viewer() throws {
        // A 1× viewer, +10° and a different aspect ratio. Only normalized
        // positions go back. The viewer has no copy of the source app.
        guard let line = readLine() else { fatalError("missing first frame") }
        let first = try JSONDecoder().decode(Picture.self,from: Data(line.utf8))
        precondition(first.supported && first.pixels[10*4+2] == 255)
        let fit = Fit(view: CGSize(width: 710,height: 430),
                      source: CGSize(width: first.width,height: first.height),angle: .pi/18)
        precondition(fit.inverse(.zero) == nil)
        for (i,phase) in ["down","drag","up"].enumerated() {
            let ref = i == 0 ? CGPoint(x: 2.5/8,y: 1.5/4) : CGPoint(x: 6.5/8,y: 2.5/4)
            let uv = fit.inverse(fit.project(ref))!
            let packet = PointerPacket(version: first.version,session: first.session,revision: first.revision,
                                       frame: first.frame,sequence: i+1,phase: phase,u: uv.x,v: uv.y)
            try encode(packet,to: .standardOutput)
        }
        guard let reply = readLine() else { fatalError("no return frame") }
        let last = try JSONDecoder().decode(Picture.self,from: Data(reply.utf8))
        precondition(last.supported && last.frame == first.frame+1 && last.session == first.session &&
                     last.revision == first.revision && last.pixels[10*4+2] == 0 && last.pixels[22*4+2] == 255)
    }

    static func main() throws {
        if CommandLine.arguments.last == "viewer" { try viewer(); return }
        guard CommandLine.arguments.count == 2 else { fatalError("expected peer executable") }
        var source = Source()
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        child.arguments = ["viewer"]
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        try encode(source.picture(at: 10),to: input.fileHandleForWriting)
        var data = Data(), positions = [CGPoint]()
        while positions.count < 3 {
            let bytes = output.fileHandleForReading.availableData
            precondition(!bytes.isEmpty,"missing pointer packet")
            data.append(bytes)
            while let end = data.firstIndex(of: 10) {
                let packet = try JSONDecoder().decode(PointerPacket.self,from: data[..<end])
                guard let p = source.receive(packet) else { fatalError("rejected valid packet") }
                positions.append(p)
                precondition(source.receive(packet) == nil) // replay
                data.removeSubrange(...end)
            }
        }
        let expected = [CGPoint(x: 49.25,y: 72.75),CGPoint(x: 51.25,y: 73.25),CGPoint(x: 51.25,y: 73.25)]
        precondition(!source.held && positions.count == expected.count)
        for (p,q) in zip(positions,expected) { precondition(hypot(p.x-q.x,p.y-q.y) < 1e-8) }
        let last = positions.last!
        let pixel = Int((last.y-source.crop.minY)*2)*8 + Int((last.x-source.crop.minX)*2)
        source.frame += 1
        try encode(source.picture(at: pixel),to: input.fileHandleForWriting)
        try input.fileHandleForWriting.close()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0)

        func probe(version: Int = 1, revision: Int = 7, frame: Int = 12,
                   phase: String = "down", u: Double = 0.5) -> PointerPacket {
            PointerPacket(version: version,session: source.session,revision: revision,frame: frame,
                          sequence: 4,phase: phase,u: u,v: 0.5)
        }
        for packet in [probe(version: 2),probe(revision: 6),probe(frame: 11),
                       probe(phase: "drag"),probe(u: 1.1)] {
            precondition(source.receive(packet) == nil)
        }
        let valid = probe()
        source.enabled = false
        precondition(source.receive(valid) == nil)
        print("PASS 8×4 BGRA return, 2× → 1×, +10° down/drag/up, version, revision, stale frame, replay, bounds, stop")
    }
}
