import Foundation
import Network
import QuartzCore

// Single-user rendezvous. No Bonjour, host option or externally reachable
// listener. The random session ID is a local capability, never printed.
struct LocalTicket: Codable {
    let port: UInt16
    let session: UUID
}

final class Rendezvous {
    private let file: FileHandle
    private let path: String
    private var published = false

    init(publish ticket: LocalTicket, at path: String) throws {
        self.path = path
        let fd = open(path, O_CREAT | O_NOFOLLOW | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PeerError("cannot create private rendezvous") }
        file = FileHandle(fileDescriptor: fd,closeOnDealloc: true)
        var s = stat()
        guard fstat(fd,&s) == 0, s.st_uid == getuid(), s.st_mode & 0o077 == 0,
              s.st_nlink == 1, s.st_mode & S_IFMT == S_IFREG,
              flock(fd,LOCK_EX | LOCK_NB) == 0 else { throw PeerError("unsafe rendezvous or source already active") }
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: JSONEncoder().encode(ticket))
        published = true
    }

    static func read(_ path: String) throws -> LocalTicket {
        let fd = open(path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PeerError("Start make source first") }
        defer { close(fd) }
        var s = stat()
        guard fstat(fd,&s) == 0, s.st_uid == getuid(), s.st_mode & 0o077 == 0,
              s.st_mode & S_IFMT == S_IFREG, s.st_size > 0, s.st_size < 512,
              flock(fd,LOCK_SH | LOCK_NB) == -1, errno == EWOULDBLOCK else {
            throw PeerError("No active source with a private rendezvous")
        }
        let data = try FileHandle(fileDescriptor: fd,closeOnDealloc: false).readToEnd() ?? Data()
        let ticket = try JSONDecoder().decode(LocalTicket.self,from: data)
        guard ticket.port > 0 else { throw PeerError("invalid listener port") }
        return ticket
    }

    deinit { if published { unlink(path) } }
}

// All protocol state and callbacks are serialized on main. Video work uses
// dedicated queues. There is only one candidate connection per launch.
final class LocalLink {
    private let source: Bool
    private let vm: VMInvite?
    private var challenges = VMChallenges()
    private var duplex: Bool { vm?.duplex == true }
    private var pulse: Timer?
    let session: UUID
    private var listener: NWListener?
    private var connection: NWConnection?
    private var heartbeat: Timer?
    private var lastPacket = CACurrentMediaTime()
    private var writes = 0
    private(set) var joined = false
    private(set) var liveDrawing = false
    private(set) var interactivePreview = false
    private(set) var continuousPreview = false
    private var activity: NSObjectProtocol?
    var canSendResize: Bool { joined && interactivePreview && writes < 4 }
    private(set) var closed = false
    var onJoin: (() -> Void)?
    var onMessage: ((PeerMessage,Data) throws -> Void)?
    var onEnd: ((String) -> Void)?

    init(source: Bool, session: UUID = UUID(), vm: VMInvite? = nil) {
        self.source = source
        self.vm = vm
        self.session = vm?.ticket.session ?? session
    }

    private func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        if let vm { return vm.parameters(source: source,tcp: tcp) }
        let p = NWParameters(tls: nil,tcp: tcp)
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),port: .any)
        return p
    }

    func listen(_ ready: @escaping (LocalTicket) throws -> Void) throws {
        let server = try NWListener(using: parameters())
        listener = server
        server.stateUpdateHandler = { [weak self,weak server] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                guard let port = server?.port else { self.finish("missing port"); return }
                do { try ready(.init(port: port.rawValue,session: self.session)) }
                catch { self.finish("rendezvous failed \(error)") }
            case .failed(let reason), .waiting(let reason): self.finish("listener unavailable \(reason)")
            default: break
            }
        }
        server.newConnectionHandler = { [weak self] candidate in
            guard let self, !self.closed, self.connection == nil,
                  case .hostPort(.ipv4(let ip),_) = candidate.endpoint,
                  (self.vm == nil ? ip.rawValue == IPv4Address.loopback.rawValue : VMInvite.accepts(ip))
            else { candidate.cancel(); return }
            self.attach(candidate)
        }
        server.start(queue: .main)
    }

    func connect(port: UInt16) {
        guard port != 0, let port = NWEndpoint.Port(rawValue: port) else { finish("bad port"); return }
        attach(NWConnection(host: .ipv4(vm == nil ? .loopback : VMInvite.address),port: port,using: parameters()))
    }

    private func attach(_ c: NWConnection) {
        connection = c
        lastPacket = CACurrentMediaTime()
        c.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                if self.vm != nil {
                    guard let tls = self.connection?.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
                          sec_protocol_metadata_get_negotiated_tls_ciphersuite(tls.securityProtocolMetadata) == VMInvite.cipher
                    else { self.finish("missing VM TLS authentication"); return }
                    print("VM TLS ready")
                }
                if !self.source {
                    self.liveDrawing = self.duplex && self.vm?.offersDrawing == true
                    self.interactivePreview = self.liveDrawing && self.vm?.offersInteractivePreview == true
                    self.continuousPreview = self.interactivePreview && self.vm?.continuousPreview == true
                    if self.continuousPreview { self.send(.continuousHello) }
                    else { self.send(self.interactivePreview ? .interactiveHello : self.liveDrawing ? .drawHello : self.duplex ? .duplexHello : .hello) }
                }
                self.readPrefix()
            case .waiting(let reason), .failed(let reason): self.finish("connection unavailable \(reason)")
            case .cancelled: self.finish("disconnected")
            default: break
            }
        }
        let timer = Timer(timeInterval: 1,repeats: true) { [weak self] _ in
            guard let self, !self.closed else { return }
            let timeout = self.duplex && self.joined ? VMStreamHealth.recoveryLimit : 6
            if CACurrentMediaTime() - self.lastPacket > timeout { self.finish("peer timeout") }
            else if self.joined && !self.source { self.send(.ping) }
        }
        heartbeat = timer
        RunLoop.main.add(timer,forMode: .common)
        c.start(queue: .main)
    }

    func send(_ message: PeerMessage, video: Data = Data()) {
        guard !closed, let connection else { return }
        guard writes < 64 else { finish("send backlog"); return }
        do {
            var wire = message
            if vm != nil, case .pointer(let p) = message {
                wire = try challenges.wrap(p,now: CACurrentMediaTime())
            }
            let bytes = try Packet(session,wire).encode(video: video)
            writes += 1
            connection.send(content: bytes,completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                self.writes -= 1
                if let error { self.finish("send failed \(error)") }
            })
        } catch { finish("invalid outbound packet") }
    }

    private func read(_ length: Int, then: @escaping (Data) throws -> Void) {
        connection?.receive(minimumIncompleteLength: length,maximumLength: length) {
            [weak self] data,_,_,error in
            guard let self, !self.closed else { return }
            guard error == nil, let data, data.count == length else { self.finish("peer disconnected"); return }
            do { try then(data) } catch { self.finish("protocol error \(error)") }
        }
    }

    private func readPrefix() {
        read(8) { [weak self] prefix in
            let sizes = try Packet.lengths(prefix)
            self?.read(sizes.0+sizes.1) { [weak self] bytes in
                guard let self else { return }
                let (message,video) = try Packet.decode(bytes,sizes: sizes,session: self.session)
                self.lastPacket = CACurrentMediaTime()
                if !self.joined {
                    switch (self.source,self.duplex,message) {
                    case (true,false,.hello): self.listener?.cancel(); self.send(.ready)
                    case (true,true,.continuousHello) where self.vm?.continuousPreview == true && self.vm?.offersInteractivePreview == true && self.vm?.offersDrawing == true:
                        self.continuousPreview = true
                        self.interactivePreview = true
                        self.liveDrawing = true
                        self.listener?.cancel()
                        self.send(.duplexReady)
                    case (true,true,.interactiveHello) where self.vm?.offersInteractivePreview == true && self.vm?.offersDrawing == true:
                        self.interactivePreview = true
                        self.liveDrawing = true
                        self.listener?.cancel()
                        self.send(.duplexReady)
                    case (true,true,.drawHello) where self.vm?.offersDrawing == true:
                        self.liveDrawing = true
                        self.listener?.cancel()
                        self.send(.duplexReady)
                    case (true,true,.duplexHello): self.listener?.cancel(); self.send(.duplexReady)
                    case (false,false,.ready), (false,true,.duplexReady): break
                    default: throw PeerError("expected handshake")
                    }
                    self.joined = true
                    if self.vm != nil && (self.source || self.duplex) {
                        self.activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep,.latencyCritical],
                            reason: "Interactive portal sharing")
                        let timer = Timer(timeInterval: 0.04,repeats: true) { [weak self] _ in
                            guard let self, self.joined else { return }
                            self.send(self.challenges.issue(now: CACurrentMediaTime()))
                        }
                        self.pulse = timer
                        RunLoop.main.add(timer,forMode: .common)
                        timer.fire()
                    }
                    self.onJoin?()
                } else {
                    switch (self.source,message) {
                    case (_, .stop): self.finish("peer stopped")
                    case (true,.ping): self.send(.pong)
                    case (false,.pong): break
                    case (_,.challenge(let id)) where self.vm != nil && (!self.source || self.duplex):
                        self.challenges.remember(id)
                    case (_,.response) where self.vm != nil && (self.source || self.duplex):
                        try self.onMessage?(self.challenges.unwrap(message,now: CACurrentMediaTime()),video)
                    case (_,.pointer) where self.vm != nil: throw PeerError("VM input missing challenge")
                    case _ where self.duplex:
                        // The two-way state machine enforces direction and consent.
                        try self.onMessage?(message,video)
                    case (true,.pointer), (true,.presented), (false,.video), (false,.active):
                        try self.onMessage?(message,video)
                    default: throw PeerError("unexpected message")
                    }
                }
                if !self.closed { self.readPrefix() }
            }
        }
    }

    func finish(_ reason: String) {
        guard !closed else { return }
        closed = true
        joined = false
        heartbeat?.invalidate()
        pulse?.invalidate()
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
        listener?.cancel()
        connection?.cancel()
        onEnd?(reason)
    }
}
