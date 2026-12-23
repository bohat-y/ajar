import AppKit
import QuartzCore

extension VMGrant {
    func permits(_ bundle: String?) -> Bool {
        !allowsText || bundle.flatMap(AppProfile.init(rawValue:)) != nil
    }

    func selects(option: Bool) -> Bool {
        self == .text || (self == .control && !option)
    }
}

// Only the source stores the original point and range. The viewer can refer
// to that release once, even if it has moved the pointer into the typing bar.
struct VMEditAnchor {
    let sequence: Int
    let point: ReachPoint
    let change: TextDrag.Change
    let issued: Double

    static func take(_ current: inout Self?, for input: RemotePointer, now: Double) -> Self? {
        defer { current = nil }
        guard let current, input.phase == .insert, input.validPayload,
              input.insertion?.anchor == current.sequence, current.change.writable,
              current.change.after.length == 0, (0..<VMInsertion.lifetime).contains(now-current.issued) else { return nil }
        return current
    }
}

// Only the local picker can grant a capability for this desktop patch.
final class VMRegion {
    typealias Mode = VMGrant
    let invite: VMInvite
    private var file: URL?
    private var patch: CGRect?
    private var candidate: AppWindow?
    private struct Target {
        let window: AppWindow
        let owner: NSRunningApplication
        var editor: TextInput?
    }
    private var offered = [Target]()
    private var targets = [Target]()
    private var active: Target?
    private var dragWindow: AppWindow?
    private var mode: Mode = .pointer
    private var textInput: TextInput? { active?.editor }
    private var anchor: VMEditAnchor?
    var editStatus: ((Int,VMEditStatus) -> Void)?
    var controlWindows: [AppWindow] { offered.map(\.window) }
    var offersWebPress: Bool { offered.contains { $0.owner.bundleIdentifier == AppProfile.safari.rawValue } }
    var controlScope: String? {
        guard !offered.isEmpty else { return nil }
        let names = Set(offered.compactMap { $0.owner.localizedName }).sorted().joined(separator: " + ")
        return "\(names) • \(offered.count) outlined window\(offered.count == 1 ? "" : "s")"
    }
    var viewerAt: ((CGPoint) -> Int?)?
    private var move: VMWindowDrag?
    var moveLive: () -> Bool = { false }
    var moving: Bool { move?.released == false }
    private(set) var bounds = CGRect.zero
    private(set) var label = "Pointer only"
    private(set) var lastPointer = 0.0
    private var firstMapped = false

    private let epoch = CACurrentMediaTime()
    private var lastTrace = 0.0
    init(invite: VMInvite) { self.invite = invite }

    func debug(_ line: @autoclosure () -> String) {
        guard invite.logging?.detailed == true else { return }
        print("VM \(Int((CACurrentMediaTime()-epoch)*1000))ms [debug]",line())
    }

    func warn(_ hint: String, _ detail: String) {
        label = hint
        print("VM \(Int((CACurrentMediaTime()-epoch)*1000))ms [warn]",hint,"•",detail)
    }

    private func failure(_ hint: String, _ detail: String) {
        label = hint
        print("VM \(Int((CACurrentMediaTime()-epoch)*1000))ms [error]",hint,"•",detail)
    }

    func publish(_ info: LocalTicket, in directory: URL) throws {
        file = try invite.publish(info,in: directory)
        print("VM waiting for Portal-\(invite.code).invite • expires in 180 seconds • log=\(invite.logging?.rawValue ?? "info")")
    }

    func retire() {
        if let file { unlink(file.path); self.file = nil }
    }

    deinit { retire() }

    // Work front to back. Subtract every ordinary window, even an unsupported
    // one, before deciding whether a window behind it is exposed in the crop.
    static func exposed(_ patch: CGRect, stack: [AppWindow]) -> [AppWindow] {
        var free = [patch], windows = [AppWindow]()
        for w in stack where w.layer == 0 && w.frame.intersects(patch) {
            var seen = false
            var remaining = [CGRect]()
            for r in free {
                let hit = r.intersection(w.frame)
                guard !hit.isEmpty else { remaining.append(r); continue }
                if min(hit.width,hit.height) >= 8 { seen = true }
                let strips = [
                    CGRect(x: r.minX,y: r.minY,width: r.width,height: hit.minY-r.minY),
                    CGRect(x: r.minX,y: hit.maxY,width: r.width,height: r.maxY-hit.maxY),
                    CGRect(x: r.minX,y: hit.minY,width: hit.minX-r.minX,height: hit.height),
                    CGRect(x: hit.maxX,y: hit.minY,width: r.maxX-hit.maxX,height: hit.height)
                ]
                remaining.append(contentsOf: strips.filter { !$0.isEmpty })
            }
            if seen { windows.append(w) }
            free = remaining
            if free.isEmpty { break }
        }
        return windows
    }

    private func controllable(_ rect: CGRect, stack: [AppWindow]) -> [Target] {
        guard invite.duplex else { return [] }
        return Self.exposed(rect,stack: stack).compactMap { window in
            guard let app = NSRunningApplication(processIdentifier: window.pid), app.activationPolicy == .regular,
                  app.localizedName != nil, Mode.control.permits(app.bundleIdentifier),
                  PortalGesture.unique(window,in: stack) else { return nil }
            return Target(window: window,owner: app)
        }
    }

    func pick(_ rect: CGRect, screen: NSScreen) -> (String,CGRect?) {
        patch = nil
        candidate = nil
        offered = []
        guard let crop = selected(rect,in: screen.frame),
              min(crop.width,crop.height)*screen.backingScaleFactor >= 16 else {
            return ("Draw a larger patch on one display",nil)
        }
        patch = rect
        let stack = AppWindow.visible()
        offered = controllable(rect,stack: stack)
        let picked = AppWindow.pick(rect,from: stack)
        if case .failure(let reason) = picked {
            if controlScope != nil {
                debug("screen region • eligible windows=\(offered.count) selection=\(rect)")
                return ("Fixed screen area • Control applies only to the outlined windows • Other apps can appear",nil)
            }
            debug("pointer only • \(reason.rawValue) • selection=\(rect)")
            if invite.duplex { return ("Include visible TextEdit or Safari content for control • Other apps can appear",nil) }
            return ("\(reason.rawValue) for control • Redraw or Return for pointer only • Esc cancels",nil)
        }
        guard case .success(let window) = picked,
              let app = NSRunningApplication(processIdentifier: window.pid), app.activationPolicy == .regular,
              app.bundleIdentifier != "com.utmapp.UTM", let name = app.localizedName else {
            return (invite.duplex ? "Fixed area including other apps • Pointer only" :
                        "Return shares this fixed area including other apps • pointer only • Esc cancels",nil)
        }
        candidate = window
        debug("candidate " + window.diagnostic(name: name,bundle: app.bundleIdentifier))
        let text: String
        switch app.bundleIdentifier.flatMap(AppProfile.init(rawValue:)) {
        case .safari: text = " • T select page or editor text"
        case .textEdit: text = " • T select editable text"
        case nil: text = ""
        }
        let pointer = invite.duplex ? " • Esc cancels" : " • Return pointer only • Esc cancels"
        return ("\(name) • Fixed area includes other apps • M move\(text)\(pointer)",
                window.frame)
    }

    func approve(_ requested: Mode, screen: NSScreen) -> CGRect? {
        guard let patch, let crop = selected(patch,in: screen.frame) else {
            warn("Draw a patch on one display","missing or invalid selection")
            return nil
        }
        if requested == .control {
            let current = controllable(patch,stack: AppWindow.visible())
            guard !offered.isEmpty, current.map(\.window) == controlWindows,
                  offered.allSatisfy({ !$0.owner.isTerminated }) else {
                warn("Redraw around TextEdit or Safari","eligible window list changed or missing")
                return nil
            }
            targets = offered
        } else if requested != .pointer {
            guard let candidate, case .success(let current) = AppWindow.pick(patch,from: AppWindow.visible()),
                  current == candidate, let app = NSRunningApplication(processIdentifier: current.pid) else {
                warn("Select inside one visible app","missing or changed candidate")
                return nil
            }
            guard requested.permits(app.bundleIdentifier) else {
                warn("Use TextEdit or Safari","unsupported app or mode")
                return nil
            }
            targets = [Target(window: current,owner: app)]
        } else { targets.removeAll() }
        guard targets.isEmpty || AXIsProcessTrusted() else {
            targets.removeAll()
            failure("Local Accessibility unavailable","approval denied")
            return nil
        }
        for target in targets {
            let current = target.window, app = target.owner
            label = requested == .move ? "⌥ drag " + (app.localizedName ?? "window") : requested.instruction
            print("VM \(requested.rawValue) approved",current.diagnostic(name: app.localizedName,bundle: app.bundleIdentifier))
            if requested.allowsMove && targets.count == 1 {
                let area = screen.visibleFrame
                let room = CGSize(width: area.width-current.frame.width,height: area.height-current.frame.height)
                if !area.contains(current.frame) || max(room.width,room.height) < 30 {
                    warn("Shrink window, then ⌥ drag","available motion in points \(room)")
                }
            }
        }
        mode = requested
        bounds = Self.hostBounds(crop,display: screen.frame)
        print("VM fixed region",bounds,"mode",mode.rawValue)
        if invite.duplex {
            print("VM web press",mode == .control && offersWebPress ? "enabled for approved Safari windows" : "off")
        }
        debug("display-local top-left crop=\(crop) requested pixels=\(crop.width*screen.backingScaleFactor)x\(crop.height*screen.backingScaleFactor)")
        return crop
    }

    func cancel() { dragWindow = nil; anchor = nil; move?.cancel(); move = nil; textInput?.cancel(); lastPointer = 0 }

    func pointerLeft() {
        if move?.released == true || (mode == .control && move == nil && textInput?.held == false) {
            lastPointer = 0  // A completed release may still be awaiting AX readback.
        } else { cancel() }
    }

    func prepareText(meter: Capture, cursor: CursorOverlay, panel: NSPanel, live: @escaping () -> Bool) {
        guard mode.allowsText else { return }
        for index in targets.indices {
            let target = targets[index]
            guard let bundle = target.owner.bundleIdentifier, let profile = AppProfile(rawValue: bundle) else { continue }
            let editor = makeEditor(target.window,profile: profile,meter: meter,cursor: cursor,panel: panel,live: live)
            targets[index].editor = editor
        }
    }

    private func makeEditor(_ approved: AppWindow, profile: AppProfile, meter: Capture, cursor: CursorOverlay,
                            panel: NSPanel, live: @escaping () -> Bool) -> TextInput {
        // Only a local C grant on Safari can activate web controls.
        let document: TextDocument
        if profile == .safari {
            document = VMSafariText(pid: approved.pid,bounds: bounds,detailed: invite.logging?.detailed == true,
                                    control: mode == .control && invite.duplex)
        } else {
            document = AXTextDocument(pid: approved.pid,profile: profile)
        }
        let input = TextInput(document,meter: meter,baseline: false,valid: { [weak self,weak cursor,weak panel] p in
            guard let self, let cursor, let panel, live(), AXIsProcessTrusted(),
                  self.allowed(p.tip,panel: panel) else { return false }
            return self.visible(at: p.tip,cursor: cursor) == p.window
        },feedback: { [weak self] event,result in
            guard let self else { return }
            switch result {
            case .success(let change?):
                if event.type == .leftMouseUp {
                    self.label = change.after.length > 0 ? "Selection verified" : "Caret verified"
                    print("VM text readback window=\(event.point.window.id) length=\(change.after.length) verified true")
                    if self.mode == .control {
                        if change.writable && change.after.length == 0 {
                            self.anchor = VMEditAnchor(sequence: event.sequence,point: event.point,
                                                       change: change,issued: CACurrentMediaTime())
                            self.editStatus?(event.sequence,.caret)
                        } else if change.after.length > 0 {
                            self.editStatus?(event.sequence,.selected)
                        } else {
                            self.warn("Selection only","AXSelectedText unavailable for this element")
                            self.editStatus?(event.sequence,.readOnly)
                        }
                    }
                }
            case .success(nil): break
            case .failure(let error):
                let hint = (error as? TextFailure)?.hint ?? "Check original text area"
                self.failure("Input • " + hint,"window=\(event.point.window.id) seq=\(event.sequence) \(error)")
                self.editStatus?(event.sequence,.blocked)
            }
        })
        input.onPress = { [weak self] event,role in
            guard let self else { return }
            if event.type == .rightMouseDown {
                self.label = "Menu requested"
                print("VM menu sent window=\(event.point.window.id) seq=\(event.sequence) role=\(role) AXShowMenu • visibility unverified")
                self.editStatus?(event.sequence,.menuSent)
                return
            }
            self.label = "Press sent • check page"
            print("VM press sent window=\(event.point.window.id) seq=\(event.sequence) role=\(role) AXPress • page result unverified")
            if event.wantsPressReceipt { self.editStatus?(event.sequence,.pressSent) }
        }
        return input
    }

    private func allowed(_ point: CGPoint, panel: NSPanel) -> Bool {
        panel.isOnActiveSpace && panel.occlusionState.contains(.visible) &&
            !panel.frame.contains(point) && bounds.contains(point)
    }

    private func handleContent(_ input: RemotePointer, at tip: CGPoint, cursor: CursorOverlay,
                               edgeTarget: AppWindow?) {
        guard let textInput else {
            if input.phase == .up { editStatus?(input.sequence,.blocked) }
            return
        }
        let type: NSEvent.EventType
        switch input.phase {
        case .context:
            guard mode == .control && invite.duplex else { return }
            type = .rightMouseDown
        case .down:
            guard !input.option else { warn("Drag without ⌥","T grants text selection only"); return }
            type = .leftMouseDown
        case .drag: guard textInput.held else { return }; type = .leftMouseDragged
        case .up:
            guard textInput.held else { editStatus?(input.sequence,.blocked); return }
            type = .leftMouseUp
        default: return
        }
        // Avoid enumerating the entire desktop for every intermediate
        // sample. Validate the full window again before any AX write and
        // at release. Never switch to a different target mid-drag.
        let target: AppWindow?
        if type == .leftMouseDragged {
            target = dragWindow.flatMap { cursor.hitWindow(at: tip,excluding: viewerAt?(tip)) == Int($0.id) ? $0 : nil }
        } else {
            target = edgeTarget
        }
        guard let approved = active?.window, let top = NSScreen.screens.first?.frame.maxY,
              let window = target,
              let point = ReachPoint(vmTip: tip,window: window,approved: approved,bounds: bounds,primaryTop: top) else {
            textInput.cancel()
            editStatus?(input.sequence,.blocked)
            warn("Input target changed","missing, ambiguous or covered window")
            return
        }
        if type == .leftMouseDown { dragWindow = window }
        if type == .leftMouseUp { dragWindow = nil }
        textInput.submit(.init(type: type,point: point,received: input.sent,sequence: input.sequence,
                               checkWritable: mode == .control && type == .leftMouseUp,
                               wantsPressReceipt: input.wantsPressReceipt == true))
    }

    private func insert(_ input: RemotePointer) {
        guard mode == .control, invite.duplex, let textInput, let insertion = input.insertion,
              let target = VMEditAnchor.take(&anchor,for: input,now: CACurrentMediaTime()) else {
            warn("Click in the editor again","missing or expired insertion target")
            editStatus?(input.sequence,.blocked)
            return
        }
        let seq = input.sequence
        let edit = TextCommit(caret: target.change.after,count: target.change.count,text: insertion.text)
        textInput.commit(edit,at: target.point,received: input.sent) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success:
                self.label = "Insertion verified"
                print("VM insert readback window=\(target.point.window.id) seq=\(seq) caret and count verified")
                self.editStatus?(seq,.inserted)
            case .failure(let error):
                self.failure("Check original editor","insertion unverified seq=\(seq) \(error)")
                self.editStatus?(seq,.unverified)
            }
        }
    }

    static func hostBounds(_ crop: CGRect, display: CGRect) -> CGRect {
        CGRect(x: display.minX+crop.minX,y: display.maxY-crop.maxY,width: crop.width,height: crop.height)
    }

    static func hostPoint(_ uv: CGPoint, in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX+uv.x*bounds.width,y: bounds.maxY-uv.y*bounds.height)
    }

    func handle(_ input: RemotePointer, screen: NSScreen, cursor: CursorOverlay, panel: NSPanel) {
        if input.phase == .insert { insert(input); return }
        let starts = input.phase == .down || input.phase == .context
        if starts { dragWindow = nil; anchor = nil; textInput?.cancel(); move?.cancel(); move = nil }
        lastPointer = CACurrentMediaTime()
        let tip = Self.hostPoint(input.uv,in: bounds)
        let edge = starts || input.phase == .up
        if invite.logging == .trace && (edge || lastPointer-lastTrace >= 0.1) {
            lastTrace = lastPointer
            print("VM \(Int((lastPointer-epoch)*1000))ms [trace] cursor \(input.phase.rawValue) seq=\(input.sequence) frame=\(input.frame) uv=\(input.uv) local=\(tip)")
        }
        guard allowed(tip,panel: panel) else {
            if edge { warn("Pointer blocked","hidden sharing bar, bar overlap or outside crop") }
            if edge { editStatus?(input.sequence,.blocked) }
            cancel(); cursor.show(nil); return
        }
        // Use the same point hit and desktop snapshot for routing and
        // diagnostics. Revalidate independently before every AX write.
        var edgeTarget: AppWindow?
        if edge && (mode != .pointer || invite.logging?.detailed == true) {
            let overlay = viewerAt?(tip)
            let hit = cursor.hitWindow(at: tip,excluding: overlay)
            if starts {
                active = targets.first { Int($0.window.id) == hit && !$0.owner.isTerminated }
            }
            let needsTarget = starts || (mode.allowsText && move == nil)
            let stack = needsTarget && active != nil ? AppWindow.visible() : []
            if let active, !active.owner.isTerminated, active.owner.processIdentifier == active.window.pid {
                edgeTarget = Self.resolve(active.window,at: tip,hit: hit,in: stack)
            }
            if invite.logging?.detailed == true {
                let context: String
                if let target = targets.first(where: { Int($0.window.id) == hit }) {
                    context = (edgeTarget ?? target.window).diagnostic(name: target.owner.localizedName,
                                                                   bundle: target.owner.bundleIdentifier)
                } else { context = "unapproved window=\(hit)" }
                let cost = Int(1000*(CACurrentMediaTime()-lastPointer))
                debug("hit \(input.phase.rawValue) seq=\(input.sequence) option=\(input.option) underPortal=\(overlay != nil) lookupMs=\(cost) \(context)")
            }
            if starts && mode != .pointer && active == nil {
                warn("Outside approved window","press hit unapproved window=\(hit)")
                return
            }
        }
        cursor.show(tip)
        if invite.duplex && !firstMapped {
            firstMapped = true
            print("VM duplex first pointer mapped • frame",input.frame,"seq",input.sequence)
        }
        // The down event decides the whole gesture, even if Option changes.
        if starts ? mode.selects(option: input.option) : (mode.allowsText && move == nil) {
            if input.phase != .hover { handleContent(input,at: tip,cursor: cursor,edgeTarget: edgeTarget) }
            return
        }
        switch input.phase {
        case .down:
            guard mode.allowsMove else { warn("Pointer only","choose C on this Mac to allow control"); return }
            guard input.option else { warn("Hold ⌥ to move","M allows Option-drag only"); return }
            let area = screen.visibleFrame
            guard let target = edgeTarget, area.contains(target.frame),
                  let top = NSScreen.screens.first?.frame.maxY else {
                warn("Move blocked","approved window missing, covered or larger than the usable display"); return
            }
            move = VMWindowDrag(target,at: tip,in: area,bind: {
                guard let ax = Self.window(target,top: top) else { return nil }
                return { origin in
                    var position = CGPoint(x: origin.x,y: top-origin.y-target.frame.height)
                    guard let value = AXValueCreate(.cgPoint,&position) else { return .illegalArgument }
                    return AXUIElementSetAttributeValue(ax,kAXPositionAttribute as CFString,value)
                }
            },visible: { [weak self,weak panel,weak cursor] point in
                guard let self, let panel, let cursor, self.moveLive(), AXIsProcessTrusted(),
                      screen.visibleFrame == area, NSScreen.screens.first?.frame.maxY == top,
                      self.allowed(point,panel: panel) else { return nil }
                return self.visible(at: point,cursor: cursor)
            },finish: { [weak self] sequence,error in
                guard let self else { return }
                self.move = nil
                if let error { self.warn("Move stopped",error) }
                else { self.label = "Window position verified" }
                if let sequence { self.editStatus?(sequence,error == nil ? .moved : .blocked) }
            })
            move?.prepare()
            label = "Moving window • release to finish"
            print("VM move began",target.id,"frame",input.frame,"live")
        case .drag,.up:
            guard let move else {
                if input.phase == .up { editStatus?(input.sequence,.blocked) }
                return
            }
            move.submit(.init(tip: tip,sent: input.sent,release: input.phase == .up ? input.sequence : nil))
        case .hover: break
        case .cancel,.focus,.insert,.context: cancel(); cursor.show(nil)
        }
    }

    static func destination(_ frame: CGRect, from start: CGPoint, to end: CGPoint, in area: CGRect) -> CGPoint? {
        guard frame.contains(end) else { return nil }
        return VMWindowDrag.origin(frame,from: start,to: end,in: area,moving: false)
    }

    // The approved desktop patch stays fixed. Each grab binds the visible
    // window identity and size, then tracks only our own changes of origin.
    static func resolve(_ approved: AppWindow, at tip: CGPoint, hit: Int, in stack: [AppWindow]) -> AppWindow? {
        guard hit == Int(approved.id), approved.layer == 0,
              let target = stack.first(where: { $0.id == approved.id && $0.pid == approved.pid && $0.layer == 0 }),
              target.frame.contains(tip),
              PortalGesture.unique(target,in: stack) else { return nil }
        return target
    }

    private func visible(at tip: CGPoint,cursor: CursorOverlay) -> AppWindow? {
        guard let active, !active.owner.isTerminated, active.owner.processIdentifier == active.window.pid else { return nil }
        return Self.resolve(active.window,at: tip,hit: cursor.hitWindow(at: tip,excluding: viewerAt?(tip)),in: AppWindow.visible())
    }

    // Match the exact AX window by pid and unique geometry even while UTM
    // is foreground. Do not activate, raise, issue clicks or move the mouse.
    private static func window(_ target: AppWindow, top: CGFloat) -> AXUIElement? {
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app,0.06)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app,kAXWindowsAttribute as CFString,&value) == .success,
              let windows = value as? [AXUIElement], windows.count <= 32 else { return nil }
        let expected = AppWindow.flip(target.frame,top: top)
        var match: AXUIElement?
        for w in windows {
            var pid: pid_t = 0, pos: CFTypeRef?, size: CFTypeRef?
            var p = CGPoint.zero, s = CGSize.zero
            AXUIElementSetMessagingTimeout(w,0.08)
            guard AXUIElementGetPid(w,&pid) == .success, pid == target.pid,
                  AXUIElementCopyAttributeValue(w,kAXPositionAttribute as CFString,&pos) == .success,
                  AXUIElementCopyAttributeValue(w,kAXSizeAttribute as CFString,&size) == .success,
                  let pos, let size, CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
                  AXValueGetValue(pos as! AXValue,.cgPoint,&p), AXValueGetValue(size as! AXValue,.cgSize,&s)
            else { return nil }
            if PortalGesture.matches(CGRect(origin: p,size: s),expected) {
                guard match == nil else { return nil }
                match = w
            }
        }
        return match
    }
}
