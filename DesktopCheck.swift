import Foundation

// Read one local run. A direct click can change the very same slider, so
// require both sides of the gesture, the native handler and a control change.
struct DesktopCheck {
    private struct Press {
        let angle: Double
        var target: Substring?
        var handler = false, dragged = false, released = false, ended = false
    }

    private(set) var sent = 0, viewOnly = 0, rejected = 0
    private(set) var drags = [(control: String, degrees: Double, changes: Int)]()

    init(_ log: String) {
        var window: Substring?
        var pending = [Int: Press]()
        for line in log.split(separator: "\n") {
            if line == "desktop view only at press" { viewOnly += 1; continue }
            if line.hasPrefix("receiver desktop rejected down ") { rejected += 1; continue }
            guard line.hasPrefix("desktop input ") || line.hasPrefix("receiver ") else { continue }
            let words = line.split(separator: " ")
            func value(_ key: Substring) -> Substring? {
                guard let i = words.firstIndex(of: key), i+1 < words.count else { return nil }
                return words[i+1]
            }
            if line.hasPrefix("receiver ready ") {
                window = value("mode") == "desktop" ? value("window") : nil
                pending.removeAll()
                continue
            }
            guard let window, words.count >= 4, let id = Int(words[3]), id > 0 else { continue }
            if line.hasPrefix("desktop input ") {
                guard value("window") == window, let degrees = value("degrees").flatMap(Double.init),
                      degrees.isFinite else { continue }
                if words[2] == "down" {
                    sent += 1
                    pending[id] = Press(angle: degrees)
                } else if words[2] == "up", pending[id]?.angle == degrees {
                    pending[id]?.released = true
                }
                continue
            }
            guard var press = pending[id] else { continue }
            if words[1] == "queue", value("window") == window, value("cursorInside") == "false" {
                switch words[2] {
                case "down": press.target = value("region")
                case "drag": press.dragged = press.handler
                case "up": press.ended = press.released
                default: break
                }
            } else if words[1] == "handler", words[2] == press.target {
                press.handler = true
            } else if line.hasPrefix("receiver tracking session ") {
                pending[id] = nil
                guard press.dragged, press.ended, let control = press.target,
                      control == "slider" || control == "text", value("cursorInside") == "false",
                      let count = Int(value("drag") ?? ""), count > 0, value("up") == "1",
                      let changes = Int(value(control == "slider" ? "sliderChanges" : "textChanges") ?? ""),
                      changes > 0 else { continue }
                drags.append((String(control),press.angle,changes))
                continue
            }
            pending[id] = press
        }
    }

    var rotated: Bool { drags.contains { abs($0.degrees.remainder(dividingBy: 360)) >= 0.5 } }

    func report() {
        print("Desktop presses • \(sent) sent, \(rejected) rejected by Receiver, \(viewOnly) view-only")
        for drag in drags {
            print(String(format: "Tracked %@ drag at %.1f° • %d changes",drag.control,drag.degrees,drag.changes))
        }
        if rotated {
            print("Rotated control drag confirmed in Receiver.")
        } else if sent == 0 && viewOnly > 0 {
            print("No press reached Receiver. Click the original Receiver, then drag its slider inside the portal.")
        } else {
            print("Rotated control drag pending. Try +10° and drag the slider inside the portal.")
        }
    }
}

#if DESKTOP_CHECK
@main
struct DesktopReport {
    static func main() throws {
        let log = try String(contentsOfFile: CommandLine.arguments[1],encoding: .utf8)
        DesktopCheck(log).report()
    }
}
#endif
