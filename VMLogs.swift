import Foundation

// Host-side only. Follow regular log files, never an invitation or a symlink
// in the guest-writable directory. Only print complete, terminal-safe lines.
final class SessionLog {
    let url: URL
    private let file: FileHandle
    private var partial = Data()
    private var clipping = false

    init?(_ url: URL) {
        let fd = open(url.path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        var s = stat()
        guard fstat(fd,&s) == 0, s.st_mode & S_IFMT == S_IFREG else { close(fd); return nil }
        self.url = url
        file = FileHandle(fileDescriptor: fd,closeOnDealloc: true)
    }

    func joins(_ code: String) -> Bool {
        guard let data = try? file.read(upToCount: 512),
              let end = data.firstIndex(of: 10) else { return false }
        let first = String(decoding: data[..<end],as: UTF8.self)
        let words = first.split(separator: " ")
        guard let i = words.firstIndex(of: "joining"), let id = words.dropFirst(i+1).first, id == code else { return false }
        do { try file.seek(toOffset: 0); return true } catch { return false }
    }

    func drain(_ emit: (String) -> Void) {
        guard var remaining = (try? file.seekToEnd()) else { return }
        // Restore the last read offset. A snapshot stops at this poll's EOF.
        if remaining < offset { offset = 0; partial.removeAll(); clipping = false }
        do { try file.seek(toOffset: offset) } catch { return }
        remaining -= offset
        while remaining > 0, let chunk = try? file.read(upToCount: Int(min(65536,remaining))), !chunk.isEmpty {
            offset += UInt64(chunk.count)
            remaining -= UInt64(chunk.count)
            for byte in chunk {
                if byte == 10 {
                    let line = String(decoding: partial,as: UTF8.self)
                    let safe = line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
                    emit(String(safe) + (clipping ? "…" : ""))
                    partial.removeAll(keepingCapacity: true)
                    clipping = false
                } else if partial.count < 2048 { partial.append(byte) }
                else { clipping = true }
            }
        }
    }
    private var offset: UInt64 = 0
}

func files(_ path: String, prefix: String) -> [URL] {
    let dir = URL(fileURLWithPath: path)
    let entries = (try? FileManager.default.contentsOfDirectory(at: dir,includingPropertiesForKeys: nil)) ?? []
    return entries.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "log" }
        .sorted { $0.lastPathComponent > $1.lastPathComponent }
}

setbuf(stdout,nil)
let args = CommandLine.arguments
guard args.count == 4 else { exit(2) }

// Read the host's own grant records in the launch terminal. This also works
// with already installed version 3 apps, including a guest we can't update.
struct ControlSummary {
    private var host: String?
    private var guest: String?
    mutating func observe(_ line: String) {
        let fields = line.split(separator: " ")
        guard fields.count == 5, fields[0] == "VM", fields[1] == "duplex", fields[3] == "approved",
              ["pointer","control","move","text"].contains(fields[4]) else { return }
        let mode = String(fields[4])
        let side: String
        switch fields[2] {
        case "local": host = mode; side = "Host"
        case "remote": guest = mode; side = "VM"
        default: return
        }
        let description: String
        switch mode {
        case "control": description = "CONTROL • Option-drag to move, drag to select, click for typing"
        case "move": description = "MOVE ONLY • Option-drag"
        case "text": description = "SELECTION ONLY • drag over text"
        default: description = "POINTER ONLY • moving windows, selecting and typing are disabled"
        }
        print("\(side) allows \(description)")
        guard let host, let guest else { return }
        if host == "control" && guest == "control" {
            print("Both sides approved control. Look for an insertion field in each viewer.")
        } else {
            let missing = host == "control" ? "VM" : guest == "control" ? "host" : "host and VM"
            print("For two-way editing, restart and press C on the \(missing).")
        }
    }
}

if args[3] == "vm-grants" || args[3] == "vm-grants-watch" {
    guard let log = SessionLog(URL(fileURLWithPath: args[1])) else { exit(1) }
    let parent = getppid()
    var status = ControlSummary()
    repeat {
        log.drain { status.observe($0) }
        if args[3] == "vm-grants" || getppid() != parent || parent == 1 { break }
        Thread.sleep(forTimeInterval: 0.2)
    } while true
    exit(0)
}

// A later expired invitation must not hide the last run with both peers.
if args[3] == "vm-performance" {
    let topics = ["VM performance ", "VM codec ", "VM drawing summary ", "VM drawing display ", "VM drawing first ", "VM drawing prepare ", "VM drawing [warn] ",
                  "VM move readback ", "VM fixed region ", "peer final encoded "]
    func wanted(_ line: String) -> Bool {
        topics.contains(where: line.hasPrefix) || line.contains(" decoded=") || line.contains("Preview timed out")
    }
    for path in files(args[1],prefix: "vm-source-") {
        guard let log = SessionLog(path) else { continue }
        var code: String?, connected = false, lines = [String]()
        log.drain { line in
            let prefix = "VM waiting for Portal-"
            if line.hasPrefix(prefix) {
                let id = line.dropFirst(prefix.count).prefix(6)
                if id.count == 6 && id.allSatisfy(\.isHexDigit) { code = String(id) }
            }
            if line.hasPrefix("VM drawing capabilities ") { connected = true }
            if wanted(line) { lines.append(line) }
        }
        guard connected, let code else { continue }
        print("Latest connected duplex session \(code)")
        for line in lines { print("[host]",line) }
        for guestPath in files(args[2],prefix: "portal-viewer-") {
            guard let guest = SessionLog(guestPath), guest.joins(code) else { continue }
            guest.drain { if wanted($0) { print("[guest]",$0) } }
            exit(0)
        }
        print("No matching guest log for \(code)")
        exit(0)
    }
    print("No connected duplex session yet")
    exit(0)
}

let watch = args[3].hasSuffix("-watch")
let errors = args[3].hasPrefix("vm-errors")
// Include old builds' untagged diagnostics. A normal GPU completion logs
// "error=0", so searching for the word "error" would falsely flag success.
var counts = [String:Int]()
var approvals = ControlSummary()
func show(_ line: String, from side: String) {
    let prefix = "[\(side)] "
    guard errors else { print(prefix + line); return }
    let lower = line.lowercased()
    let status = ["vm waiting for portal-", "vm fixed region ", "vm move approved ", "vm text approved ",
                  "vm performance ", "vm codec ", "vm control approved ", "vm insert readback ", "vm move requested ", "vm move readback ",
                  "vm text readback ", "vm move began ", "vm web press ", "vm press sent ", "vm menu sent ", "vm drawing ", "peer final encoded ",
                  "vm duplex ", "peer disconnected", "peer stopped", "user stop", "selection cancelled"].contains(where: lower.hasPrefix)
    if status || lower.contains("ended reason=") || lower.contains("viewer quit ") || lower.contains("hover test ") ||
        lower.contains("video layer ready frame=1 ") || lower.contains("metal presented frame=1 ") {
        print(prefix + line)
        return
    }
    let flags = ["[warn]", "[error]", "safari text route=", "safari route=", "safari editor focus", "remainingms=", "underportal=", "anchored preview", "queuedms=", "failed", "failure", "stalled", "expired", "rejected ",
                 "interrupted", "invalid ", "unavailable", "lost", "cancelled", "blocked", "timed out",
                 "timeout", "switching to video", "layout changed", "pointer only", "skipped draw", "gpu busy"]
    guard flags.contains(where: lower.contains) || lower.range(of: #"error=-?[1-9]"#,options: .regularExpression) != nil
        else { return }
    if watch { print(prefix + line); return }
    // Compact repeated reasons for a snapshot. Retain the full timestamps
    // and sequence numbers in vm-live-logs.
    let message = line.replacingOccurrences(of: #"^(?:VM )?\d+ms (?:\[debug\] )?"#,
                                            with: "",options: .regularExpression)
    let key = message.contains("invalid presentedTime=") ? "Metal returned an invalid presentation time" : message
    counts[prefix + key,default: 0] += 1
}
var host: SessionLog?, guest: SessionLog?, code: String?
if watch { print("Following the latest VM session • Ctrl-C stops this reader only") }
repeat {
    if let latest = files(args[1],prefix: "vm-source-").first, latest != host?.url {
        approvals = ControlSummary()
        host = SessionLog(latest)
        code = nil
        guest = nil
        print("[host] \(latest.lastPathComponent)")
    }
    host?.drain { line in
        if errors { approvals.observe(line) }
        let prefix = "VM waiting for Portal-"
        if line.hasPrefix(prefix) {
            let id = line.dropFirst(prefix.count).prefix(6)
            if id.count == 6 && id.allSatisfy(\.isHexDigit) { code = String(id) }
        }
        if !["Executable=","designated =>","# designated","Run vm-source"].contains(where: line.hasPrefix) {
            show(line,from: "host")
        }
    }
    if let code, guest == nil {
        for path in files(args[2],prefix: "portal-viewer-") {
            if let candidate = SessionLog(path), candidate.joins(code) {
                guest = candidate
                break
            }
        }
    }
    guest?.drain { show($0,from: "guest") }
    if watch { Thread.sleep(forTimeInterval: 0.3) }
    else if host == nil { print("No VM source log yet") }
    else if let code, guest == nil { print("No matching viewer log for \(code) yet") }
} while watch
for key in counts.keys.sorted() { print("\(counts[key]!)× \(key)") }
