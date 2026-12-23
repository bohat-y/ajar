import AppKit
import SwiftUI
import Metal

private struct Welcome: View {
    let host: () -> Void
    let join: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 92, height: 92)
            Text("Ajar").font(.largeTitle.bold())
            Text("Open a live window between this Mac and a macOS VM. Each side chooses what to share.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Host on this Mac", action: host).buttonStyle(.borderedProminent)
                Button("Join from VM", action: join)
            }.controlSize(.large)
            Divider()
            Text("Draw privately, then approve. Press L before drawing only if you want to share the drag live.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(28).frame(width: 426)
    }
}

@main
final class AjarApp: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var session: ShareProbe?

    static func main() {
        signal(SIGPIPE, SIG_IGN)
        setlinebuf(stdout)
        let app = NSApplication.shared
        let owner = AjarApp()
        app.setActivationPolicy(.regular)
        app.delegate = owner
        withExtendedLifetime(owner) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bar = NSMenu()
        let appMenu = NSMenu()
        let item = NSMenuItem()
        item.submenu = appMenu
        bar.addItem(item)
        appMenu.addItem(withTitle: "About Ajar", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Ajar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = bar

        let welcome = Welcome(host: { [weak self] in self?.host() },
                              join: { [weak self] in self?.begin(in: nil) })
        let panel = NSWindow(contentViewController: NSHostingController(rootView: welcome))
        panel.styleMask = [.titled, .closable, .miniaturizable]
        panel.title = "Ajar"
        panel.isReleasedWhenClosed = false
        panel.center()
        window = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        session == nil
    }

    private func host() {
        let folder = NSOpenPanel()
        folder.message = "Choose the dedicated VMShare folder shared with your trusted UTM guest. Anyone who can read the invitation can join."
        folder.canChooseDirectories = true
        folder.canChooseFiles = false
        folder.prompt = "Create Invitation"
        guard folder.runModal() == .OK, let url = folder.url else { return }
        do {
            guard try VMGuest.requestAccess() else { return }
            begin(in: url)
        } catch {
            VMGuest.showError(String(describing: error))
        }
    }

    private func begin(in directory: URL?) {
        guard session == nil else { return }
        guard MTLCreateSystemDefaultDevice() != nil, !NSScreen.screens.isEmpty else {
            VMGuest.showError("Ajar requires a display and Metal on both Macs.")
            return
        }
        let role = directory == nil ? "vm-join" : "vm-duplex"
        let peer = ShareProbe(arguments: ["Ajar", role, "auto"])
        peer.invitationDirectory = directory
        session = peer
        window?.orderOut(nil)
        peer.startSession()
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.applicationWillTerminate(notification)
    }
}
