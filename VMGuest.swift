import AppKit

// Writing synchronously to a VMShare mount on every print can block the
// AppKit and networking queues together. Bound buffering to one local pipe.
// If the share stalls, diagnostics may drop, but pointer events cannot pile
// up behind a filesystem write. Only stdout goes through this relay.
final class GuestLogRelay {
    private let done = DispatchSemaphore(value: 0)
    private let target: Int32
    private var original: Int32

    init(to destination: FileHandle, replacing target: Int32 = STDOUT_FILENO) throws {
        self.target = target
        original = dup(target)
        guard original >= 0 else { throw PeerError("Cannot preserve diagnostics stream") }
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let writer = pipe.fileHandleForWriting
        guard fcntl(writer.fileDescriptor,F_SETFL,O_NONBLOCK) == 0,
              dup2(writer.fileDescriptor,target) >= 0 else {
            close(original)
            throw PeerError("Cannot start guest logging")
        }
        try? writer.close()
        DispatchQueue(label: "portal.vm.log",qos: .utility).async { [done] in
            defer { try? reader.close(); try? destination.close(); done.signal() }
            var buffer = [UInt8](repeating: 0,count: 16384)
            var writable = true
            while true {
                let n = buffer.withUnsafeMutableBytes { read(reader.fileDescriptor,$0.baseAddress,$0.count) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return }
                if writable {
                    do { try destination.write(contentsOf: Data(buffer.prefix(n))) }
                    catch { writable = false } // Drain until EOF, even on a lost share.
                }
            }
        }
    }

    func finish() {
        guard original >= 0 else { return }
        if target == STDOUT_FILENO { fflush(stdout) }
        _ = dup2(original,target)
        close(original)
        original = -1
        _ = done.wait(timeout: .now()+0.25)
    }

    deinit { finish() }
}

// Guest setup runs before connecting. No host instruction requests OS
// permissions on this Mac. AX is optional for the pointer-only test.
enum VMGuest {
    static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "PortalSource"
    private static var diagnostics: GuestLogRelay?
    static func finishLog() {
        diagnostics?.finish()
        diagnostics = nil
    }
    static func requestAccess() throws -> Bool {
        if !CGPreflightScreenCaptureAccess() {
            let access = NSAlert()
            access.messageText = "Share a screen region"
            access.informativeText = "\(appName) needs Screen Recording on this Mac. Enable this copy in Privacy & Security. You will draw and approve the region after pairing. If macOS asks you to quit, reopen this same copy."
            access.addButton(withTitle: "Request Screen Access")
            access.addButton(withTitle: "Cancel")
            guard access.runModal() == .alertFirstButtonReturn else { return false }
            guard CGRequestScreenCaptureAccess() || CGPreflightScreenCaptureAccess() else {
                throw PeerError("Enable Screen Recording for \(appName), then reopen this copy.")
            }
        }
        if !AXIsProcessTrusted() {
            let ax = NSAlert()
            ax.messageText = "Control is optional"
            ax.informativeText = "Pointer only works now. To allow window moves, text editing or Safari web clicks on this Mac, enable Accessibility for \(appName). Each share still requires your approval."
            ax.addButton(withTitle: "Continue with Pointer")
            ax.addButton(withTitle: "Request Accessibility")
            ax.addButton(withTitle: "Cancel")
            switch ax.runModal() {
            case .alertFirstButtonReturn: break
            case .alertSecondButtonReturn:
                let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
                guard AXIsProcessTrustedWithOptions([key:true] as CFDictionary) else {
                    throw PeerError("After enabling Accessibility, reopen this copy.")
                }
            default: return false
            }
        }
        return true
    }

    static func join() throws -> VMInvite? {
        NSApp.activate()
        guard try requestAccess() else { return nil }
        let picker = NSOpenPanel()
        picker.title = "Two-way portal • Join host"
        picker.message = "Choose the matching invitation. Each side picks its own region. L shares the next drag live when supported. VMShare logs can include app names, window geometry and sampled coordinates in trace mode."
        picker.directoryURL = URL(fileURLWithPath: "/Volumes/My Shared Files/VMShare")
        picker.prompt = "Join"
        guard picker.runModal() == .OK, let url = picker.url else { return nil }
        let invite = try VMInvite.read(url,duplex: true)
        let path = url.deletingLastPathComponent().appendingPathComponent("portal-viewer-\(UUID().uuidString).log")
        // Only the probe's stdout goes to VMShare. Do not copy stderr, the
        // grant file or its contents into the diagnostics.
        let fd = open(path.path,O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW,0o600)
        guard fd >= 0 else { throw PeerError("Cannot create the guest diagnostic log in VMShare.") }
        diagnostics = try GuestLogRelay(to: FileHandle(fileDescriptor: fd,closeOnDealloc: true))
        print("joining \(invite.code) viewer=3 duplex guest log=\(invite.logging?.rawValue ?? "info")")
        return invite
    }

    static func showError(_ reason: String) {
        let alert = NSAlert()
        alert.messageText = "Two-way portal could not start"
        alert.informativeText = reason
        alert.runModal()
    }
}
