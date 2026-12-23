import Foundation
import CoreGraphics

enum Seat: String {
    case a = "A", b = "B"
    var other: Seat { self == .a ? .b : .a }
    var angle: CGFloat { self == .a ? DragCheck.angle : -DragCheck.angle }
    var app: String { self == .a ? "Safari" : "TextEdit" }
}

// Each instance owns one outgoing share and one incoming viewer. The run
// identifier names two rendezvous files. Each link has its own secret UUID.
struct LivePair {
    let seat: Seat
    let run: UUID
    let split: Bool
    private(set) var pickerStarted = false
    private(set) var sharing = true
    private(set) var viewing = true
    var finished: Bool { !sharing && !viewing }

    init?(_ args: [String]) {
        guard args.count == 6, args[1] == "duplex-live", let seat = Seat(rawValue: args[3]),
              let run = UUID(uuidString: args[4]), ["single","split"].contains(args[5]) else { return nil }
        self.seat = seat
        self.run = run
        split = args[5] == "split"
    }

    func ticket(_ source: Seat) -> String { "live-\(run.uuidString)-\(source.rawValue).ticket" }

    // Both apps have full-screen pickers. Serialize them even on two screens
    // so the Return confirming A cannot also approve B.
    mutating func beginPicker(connected: Bool, firstImage: Bool) -> Bool {
        guard sharing, viewing, !pickerStarted, connected, seat == .a || firstImage else { return false }
        pickerStarted = true
        return true
    }

    mutating func revoke() { sharing = false }
    mutating func peerRevoked() { viewing = false }

    func viewerFrame(in area: CGRect) -> CGRect {
        let width = min(680,max(440,(split ? area.width : area.width/2)-24))
        let x = split ? area.midX-width/2 : seat == .a ? area.minX+12 : area.maxX-width-12
        return CGRect(x: x,y: area.minY+12,width: width,height: min(420,max(240,area.height*0.42)))
    }

    func barFrame(in area: CGRect) -> CGRect {
        let x = split || seat == .a ? area.minX+12 : area.maxX-437
        return CGRect(x: x,y: area.maxY-56,width: 425,height: 44)
    }
}
