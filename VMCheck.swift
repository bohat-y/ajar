import AppKit
import Metal
import QuartzCore

// Only generated pixels. Test the viewer even if the VM lacks an encoder.
// One 64 × 64 red H.264 Main keyframe generated with ffmpeg's color source
// and libx264. The three NAL units are SPS, PPS and IDR respectively.
private func decodeRed() throws -> CVPixelBuffer {
    let stamp = VideoStamp(number: 1,received: CACurrentMediaTime(),width: 64,height: 64,
        points: CGSize(width: 64,height: 64),
        sps: Data(base64Encoded: "Z01ACuyiE2AiAAADAAIAAAMAZB4kSyw=")!,
        pps: Data(base64Encoded: "aOvjyyA=")!)
    let idr = Data(base64Encoded: "ZYiEACv//tjn8yyTl3q36DTaRLapcOrL2vgZCbdHQlguA1g9ow==")!
    let sample = withUnsafeBytes(of: UInt32(idr.count).bigEndian) { Data($0) } + idr
    let pixel = try PortalDecoder(stamp).decode(stamp,sample)
    try verifyRed(pixel)
    return pixel
}

private func verifyRed(_ pixel: CVPixelBuffer) throws {
    guard CVPixelBufferLockBaseAddress(pixel,.readOnly) == kCVReturnSuccess else { throw PeerError("pixel lock") }
    defer { CVPixelBufferUnlockBaseAddress(pixel,.readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pixel) else { throw PeerError("missing pixel") }
    let p = base.advanced(by: CVPixelBufferGetBytesPerRow(pixel)*16+16*4).assumingMemoryBound(to: UInt8.self)
    guard p[2] > 170, p[1] < 90, p[0] < 90 else { throw PeerError("unexpected decoded color") }
}

private func redSurface() throws -> CVPixelBuffer {
    var output: CVPixelBuffer?
    guard CVPixelBufferCreate(nil,192,112,kCVPixelFormatType_32BGRA,bgraAttributes() as CFDictionary,&output) == 0,
          let output, CVPixelBufferLockBaseAddress(output,[]) == kCVReturnSuccess
    else { throw PeerError("create test surface") }
    defer { CVPixelBufferUnlockBaseAddress(output,[]) }
    guard let base = CVPixelBufferGetBaseAddress(output) else { throw PeerError("missing test surface") }
    for y in 0..<112 {
        let row = base.advanced(by: y*CVPixelBufferGetBytesPerRow(output)).assumingMemoryBound(to: UInt32.self)
        for x in 0..<192 { row[x] = 0xffff0000 }
    }
    return output
}

private final class Report {
    private var file: FileHandle?
    private(set) var saved = false
    let start = CACurrentMediaTime()
    var lines = [String]()
    var failures = 0

    init(_ folder: URL) {
        let url = folder.appendingPathComponent("portal-check-\(UUID().uuidString).log")
        let fd = open(url.path,O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,0o600)
        if fd >= 0 { file = FileHandle(fileDescriptor: fd,closeOnDealloc: true) }
    }

    func emit(_ line: String) {
        let timestamp = Int((CACurrentMediaTime()-start)*1000)
        lines.append(line)
        do { try file?.write(contentsOf: Data("\(timestamp)ms \(line)\n".utf8)) }
        catch { file = nil } // Continue on screen even if the share disappears.
    }

    func check(_ name: String,_ body: () throws -> Void) {
        emit("START \(name)")
        do { try body() }
        catch {
            failures += 1
            // Never relay arbitrary framework messages, paths or stack traces.
            let reason = (error as? PeerError)?.description ?? "framework error \((error as NSError).code)"
            emit("FAIL \(name) • \(reason)")
            return
        }
        emit("PASS \(name)")
    }

    func run() {
        emit("BEGIN PortalCheck 1 • arm64 • \(ProcessInfo.processInfo.operatingSystemVersionString)")
        if CGMainDisplayID() == 0 { emit("DISPLAY unavailable") }
        else {
            for (i,s) in NSScreen.screens.enumerated() {
                emit("DISPLAY \(i) points \(s.frame) scale \(s.backingScaleFactor)")
            }
        }
        let device = MTLCreateSystemDefaultDevice()
        check("Metal and portal shaders") {
            guard let device, let library = device.makeDefaultLibrary(),
                  library.makeFunction(name: "portalVertex") != nil, library.makeFunction(name: "patch") != nil
            else { throw PeerError("no Metal device or shader library") }
        }
        check("H.264 viewer decode") { _ = try decodeRed() }
        check("H.264 source encode") {
            let encoder = try PortalEncoder(width: 192,height: 112)
            let (stamp,bytes) = try encoder.encode(redSurface(),number: 1,received: CACurrentMediaTime(),
                                                  points: CGSize(width: 192,height: 112))
            guard stamp.valid && !bytes.isEmpty else { throw PeerError("no video output") }
        }
        check("Metal crop and H.264 round trip") {
            guard let device else { throw PeerError("no Metal device") }
            let rect = CGRect(x: 32,y: 16,width: 128,height: 80)
            let pipeline = try MetalCrop(device,crop: rect)
            let frame = Frame(pixel: try redSurface(),received: CACurrentMediaTime(),
                              rect: CGRect(x: 0,y: 0,width: 192,height: 112),backing: 1,scale: 1)
            let (stamp,data) = try pipeline.encode(frame,crop: rect,number: 1,points: rect.size)
            try verifyRed(PortalDecoder(stamp).decode(stamp,data))
        }
        emit("END failures \(failures)")
        if let file {
            do { try file.close(); saved = true }
            catch { saved = false }
        }
    }
}

@main
struct VMCheck {
    static func main() {
        let args = CommandLine.arguments
        if args.count == 3 && args[1] == "--check" {
            let report = Report(URL(fileURLWithPath: args[2],isDirectory: true))
            report.run()
            print(report.lines.joined(separator: "\n"))
            guard report.saved else { print("Report could not be saved"); exit(2) }
            exit(report.failures == 0 ? 0 : 1)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate()
        let picker = NSOpenPanel()
        picker.title = "Portal • VM graphics check"
        picker.message = "Choose the VMShare folder to send this run’s macOS build, display geometry and graphics test results to the host. Uses generated pixels only. No desktop capture or remote control."
        picker.prompt = "Run and save report"
        picker.directoryURL = Bundle.main.bundleURL.deletingLastPathComponent()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        let alert = NSAlert()
        let report = Report(folder)
        report.run()
        alert.messageText = report.failures == 0 ? "Graphics checks passed" : "Some graphics checks failed"
        let status = report.saved ? "Report saved in " + folder.lastPathComponent :
            "Couldn’t save the full report. You can copy these results or choose a local folder next time."
        alert.informativeText = report.lines.filter { !$0.hasPrefix("START") }.joined(separator: "\n") +
            "\n\n" + status
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Copy results")
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report.lines.joined(separator: "\n"),forType: .string)
        }
    }
}
