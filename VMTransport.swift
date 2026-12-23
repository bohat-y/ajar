import Foundation
import Network
import Security

enum VMLogLevel: String, Codable {
    case info, debug, trace
    var detailed: Bool { self != .info }
}

// Keep the input deadline independent of the session teardown deadline.
// Only a previously live stream can wait. Explicit stops and invalid samples
// still follow the capture delegate's immediate failure path.
enum VMStreamHealth: Equatable {
    case live, waiting, stalled
    // Keep an established two-way link alive across short guest stalls.
    // These are teardown deadlines only. Input deadlines never change.
    static let recoveryLimit = 15.0
    static func check(age: Double?, recovering: Bool = false) -> Self {
        guard let age, age < (recovering ? recoveryLimit : 6) else { return .stalled }
        return age < 1 ? .live : .waiting
    }
}

// A quiet display may stop sending idle callbacks. At most one extra
// frame can be requested or awaiting acknowledgement at either endpoint.
struct VMIdleRefresh {
    struct Request: Equatable {
        let signal, started: Double
        let frame: Int
    }
    private(set) var inFlight: Request?
    private(set) var submitted: Request?
    private var retryAfter = 0.0

    mutating func begin(now: Double, idle: Double?, gate: InputGate) -> Request? {
        guard let idle, (0.5..<VMStreamHealth.recoveryLimit).contains(now-idle), now >= retryAfter,
              inFlight == nil, submitted == nil, gate.displayed > 0, gate.pending == nil else { return nil }
        let request = Request(signal: idle,started: now,frame: gate.displayed+1)
        inFlight = request
        retryAfter = now+0.5
        return request
    }

    mutating func complete(_ request: Request, now: Double, idle: Double?, gate: InputGate,
                           valid: Bool) -> Bool {
        guard inFlight == request else { return false }
        inFlight = nil
        guard valid, idle == request.signal, (0..<0.8).contains(now-request.started),
              gate.pending == nil, gate.displayed+1 == request.frame else { return false }
        submitted = request
        return true
    }

    mutating func acknowledge(_ number: Int, now: Double) -> Request? {
        guard let sent = submitted, sent.frame == number else { return nil }
        submitted = nil
        return (0..<1).contains(now-sent.started) ? sent : nil
    }
}

// Track the age of the same unacknowledged picture across Metal retries.
// Never switch on a timer alone when the panel isn't visible.
struct VMDisplayWatch {
    private var pending: Double?
    mutating func submitted(now: Double) { if pending == nil { pending = now } }
    mutating func accepted() { pending = nil }
    func needsFallback(now: Double, visible: Bool) -> Bool {
        visible && pending.map { now - $0 >= 0.45 } == true
    }
}

// UTM's private bridge on the test Mac. No discovery, routable host option
// or fallback to the unencrypted localhost transport.
struct VMInvite: Codable {
    static let address = IPv4Address("192.168.64.1")!
    static let cipher = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!
    let version: Int
    let ticket: LocalTicket
    let key: Data
    var logging: VMLogLevel?
    var offersDrawing: Bool? = nil
    // Older v3 hosts can send a preview but cannot receive one.
    var acceptsGuestDrawing: Bool? = nil
    var offersInteractivePreview: Bool? = nil
    var continuousPreview: Bool? = nil
    var code: String { String(ticket.session.uuidString.prefix(6)) }

    // Both endpoints must understand editor grants and insertion receipts.
    static let duplexVersion = 3
    var duplex: Bool { version == Self.duplexVersion }

    func drawingRoles(guest: Bool, negotiated: Bool) -> (send: Bool,receive: Bool) {
        guard duplex, negotiated, offersDrawing == true else { return (false,false) }
        return guest ? (acceptsGuestDrawing == true,true) : (true,acceptsGuestDrawing == true)
    }

    static func fresh(logging: VMLogLevel = .info, duplex: Bool = false) throws -> VMInvite {
        var bytes = [UInt8](repeating: 0,count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault,bytes.count,&bytes) == errSecSuccess else {
            throw PeerError("no session key")
        }
        return VMInvite(version: duplex ? duplexVersion : 1,ticket: LocalTicket(port: 0,session: UUID()),key: Data(bytes),logging: logging,
                        offersDrawing: duplex ? true : nil,acceptsGuestDrawing: duplex ? true : nil,
                        offersInteractivePreview: duplex ? true : nil,continuousPreview: duplex ? true : nil)
    }

    func publish(_ info: LocalTicket, in directory: URL) throws -> URL {
        guard info.session == ticket.session, info.port > 0 else { throw PeerError("invite mismatch") }
        let url = directory.appendingPathComponent("Portal-\(code).invite")
        let data = try JSONEncoder().encode(VMInvite(version: version,ticket: info,key: key,logging: logging,
                                                    offersDrawing: offersDrawing,acceptsGuestDrawing: acceptsGuestDrawing,
                                                    offersInteractivePreview: offersInteractivePreview,continuousPreview: continuousPreview))
        let fd = open(url.path,O_CREAT | O_EXCL | O_CLOEXEC | O_WRONLY | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw PeerError("cannot create VMShare invite") }
        let file = FileHandle(fileDescriptor: fd,closeOnDealloc: true)
        do {
            try file.write(contentsOf: data)
            try file.close()
        } catch { unlink(url.path); throw PeerError("cannot write VMShare invite") }
        return url
    }

    static func read(_ url: URL, duplex: Bool = false) throws -> Self {
        let fd = open(url.path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw PeerError("cannot open invite") }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd,&s) == 0, s.st_mode & S_IFMT == S_IFREG, (1...1024).contains(s.st_size),
              let data = try FileHandle(fileDescriptor: fd,closeOnDealloc: false).read(upToCount: 1025),
              data.count == s.st_size, let invite = try? JSONDecoder().decode(Self.self,from: data),
              invite.key.count == 32, invite.ticket.port != 0
        else { throw PeerError("invalid invite") }
        guard invite.version == (duplex ? duplexVersion : 1) else {
            throw PeerError("Incompatible invite. Use the same app version on both sides for two-way sharing.")
        }
        return invite
    }

    static func accepts(_ ip: IPv4Address) -> Bool {
        ip.rawValue.prefix(3) == address.rawValue.prefix(3) && (2...254).contains(ip.rawValue.last!)
    }

    func parameters(source: Bool, tcp: NWProtocolTCP.Options) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let opts = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(opts,.TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(opts,.TLSv12)
        sec_protocol_options_append_tls_ciphersuite(opts,Self.cipher)
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let name = Data("portal-utm-\(version)".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(opts,secret as __DispatchData,name as __DispatchData)
        let config = NWParameters(tls: tls,tcp: tcp)
        if source { config.requiredLocalEndpoint = .hostPort(host: .ipv4(Self.address),port: .any) }
        return config
    }
}

// Viewer UI state. A late reply cannot arm an old click, and a commit can
// only be sent once. The owner independently enforces the same constraints.
struct VMEditState {
    private(set) var release: Int?
    private(set) var pending: Int?
    private(set) var expires: Double?
    var enabled: Bool { expires != nil }

    mutating func reset() { self = Self() }
    mutating func released(_ sequence: Int) { reset(); release = sequence }

    mutating func receive(_ status: VMEditStatus, sequence: Int, now: Double) -> Bool {
        switch status {
        case .caret:
            guard release == sequence, !enabled else { return false }
            expires = now+VMInsertion.lifetime
        case .selected,.moved,.readOnly,.pressSent,.menuSent:
            guard release == sequence else { return false }
            reset()
        case .blocked:
            guard release == sequence || pending == sequence else { return false }
            reset()
        case .inserted,.unverified:
            guard pending == sequence else { return false }
            reset()
        }
        return true
    }

    mutating func prepare(_ text: String, sequence: Int, now: Double) -> VMInsertion? {
        guard let release, let expires, now < expires, sequence > release else { return nil }
        let insertion = VMInsertion(anchor: release,text: text)
        guard insertion.valid else { return nil }
        reset()
        pending = sequence
        return insertion
    }
}

// Two immutable directions on one ordered, authenticated connection. The
// sender of a video owns its crop. Acks and input always go back to that
// sender. Local revocation is immediate, even with packets still in flight.
struct VMExchange {
    enum Route: Equatable { case consent, viewer, source, blankViewer, discard }
    private(set) var local: VMGrant?
    private(set) var remote: VMGrant?
    private(set) var localStopped = false
    private(set) var remoteStopped = false
    var ready: Bool { local != nil && remote != nil }
    var sharing: Bool { ready && !localStopped }
    var viewing: Bool { ready && !remoteStopped }
    var finished: Bool { localStopped && remoteStopped }

    // A live selection keeps sending its existing view-only preview until
    // the peer has chosen too. Either peer can choose first, or both can
    // signal readiness concurrently. Only grant messages unlock input.
    private(set) var waiting: VMGrant?
    private(set) var peerSelected = false

    mutating func choose(_ mode: VMGrant, continuing: Bool) throws -> PeerMessage {
        guard local == nil, waiting == nil else { throw PeerError("duplicate choice") }
        if continuing && remote == nil && !peerSelected {
            waiting = mode
            return .selectionReady
        }
        return try approve(mode)
    }

    mutating func noteSelection() throws {
        guard !peerSelected, remote == nil else { throw PeerError("unexpected selection notice") }
        peerSelected = true
    }

    mutating func finishWaiting() throws -> PeerMessage? {
        guard let waiting, peerSelected || remote != nil else { return nil }
        self.waiting = nil
        return try approve(waiting)
    }

    static func viewerFrame(in area: CGRect, avoiding patch: CGRect) -> CGRect {
        var w = min(680,area.width-24), h = min(420,area.height-132)
        // A wide crop may leave enough room for a narrower portal. Preserve
        // a gap even for an offset display and reserve the stop bar edges.
        let side = max(patch.minX-area.minX,area.maxX-patch.maxX)-20
        let vertical = max(patch.minY-area.minY,area.maxY-patch.maxY)-74
        if side < w && vertical < h {
            if side >= 500 { w = side }
            else if vertical >= 240 { h = vertical }
        }
        // Reserve both horizontal edges for the local Stop sharing bar.
        let choices = [area.maxX-w-12,area.minX+12].flatMap { x in
            [area.minY+66,area.maxY-h-66].map { y in CGRect(x: x,y: y,width: w,height: h) }
        }
        func overlap(_ r: CGRect) -> CGFloat {
            let box = r.intersection(patch)
            return box.isNull ? 0 : box.width*box.height
        }
        return choices.min { overlap($0) < overlap($1) }!
    }

    static func testPoint(elapsed: Double, fit: Fit) -> CGPoint? {
        guard (0..<15).contains(elapsed) else { return nil }
        let phase = elapsed * .pi / 2
        let p = CGPoint(x: 0.5+0.32*cos(phase),y: 0.5+0.32*sin(phase))
        return fit.inverse(fit.project(p))
    }

    mutating func approve(_ mode: VMGrant) throws -> PeerMessage {
        guard local == nil, waiting == nil else { throw PeerError("duplicate local approval") }
        local = mode
        return .grant(mode)
    }

    mutating func withdraw() throws -> PeerMessage {
        guard sharing else { throw PeerError("no local share to stop") }
        localStopped = true
        return .withdraw
    }

    mutating func receive(_ message: PeerMessage) throws -> Route {
        switch message {
        case .grant(let mode) where remote == nil:
            remote = mode
            return .consent
        case .withdraw where viewing:
            remoteStopped = true
            return .blankViewer
        case .video where viewing: return .viewer
        case .editStatus where ready && remote == .control:
            return viewing ? .viewer : .discard
        case .presented, .pointer:
            guard ready else { throw PeerError("input before both approvals") }
            if case .pointer(let p) = message, p.phase == .focus { throw PeerError("no VM activation") }
            if case .pointer(let p) = message, (p.phase == .insert || p.phase == .context) && local != .control {
                throw PeerError("no local editing grant")
            }
            return sharing ? .source : .discard
        default: throw PeerError("unexpected two-way message")
        }
    }
}

// An input echoes a recent random challenge. The source bounds its age
// using only its own clock, including the viewer's local event queue delay.
struct VMFreshness {
    private var recent = [(UUID,Double)]()
    mutating func challenge(now: Double) -> UUID {
        let id = UUID()
        // Keep one extra expiry interval to distinguish delayed motion
        // from an unknown challenge. InputGate still expires at 250 ms.
        recent.removeAll { now-$0.1 > 0.5 }
        recent.append((id,now))
        return id
    }
    func received(_ id: UUID, _ event: RemotePointer, now: Double) -> RemotePointer {
        let stamp = recent.first { $0.0 == id }?.1
        let valid = stamp != nil && (0...0.25).contains(event.sent)
        var local = event
        local.sent = valid ? stamp!-event.sent : now-1
        return local
    }
}

// Each end both issues (for its local crop) and echoes (for its viewer)
// challenges. Receiving a challenge never changes the issued set.
struct VMChallenges {
    private var issued = VMFreshness()
    private var remote: UUID?
    mutating func issue(now: Double) -> PeerMessage { .challenge(issued.challenge(now: now)) }
    mutating func remember(_ id: UUID) { remote = id }
    func wrap(_ p: RemotePointer, now: Double) throws -> PeerMessage {
        guard let remote else { throw PeerError("missing VM challenge") }
        var timed = p
        timed.sent = max(0,now-p.sent)
        return .response(remote,timed)
    }

    func unwrap(_ message: PeerMessage, now: Double) throws -> PeerMessage {
        guard case .response(let id,let event) = message else { throw PeerError("VM input missing challenge") }
        return .pointer(issued.received(id,event,now: now))
    }
}
