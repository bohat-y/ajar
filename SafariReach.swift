import AppKit

enum AppProfile: String {
    case safari = "com.apple.Safari"
    case textEdit = "com.apple.TextEdit"
}

enum PortalAction: String {
    case text, press, move

    // Roles are ordered from the hit element up to the confirmed window.
    // A drag never changes actions after mouse-down. Unknown controls are inert.
    static func resolve(_ path: [String], in profile: AppProfile) -> (action: Self, index: Int?)? {
        guard !path.contains("AXSecureTextField"), !path.contains("AXTextField") else { return nil }
        if path.isEmpty { return (.move,nil) }  // hit the window itself
        let web = path.firstIndex(of: "AXWebArea")
        if web == nil && path.last == "AXToolbar" && path.dropLast().allSatisfy({ $0 == "AXGroup" }) {
            return (.move,nil)
        }
        guard (profile == .safari) == (web != nil) else { return nil }
        let content = path.prefix(web ?? path.count)
        for (i,role) in content.enumerated() {
            switch role {
            case "AXTextArea": return (.text,i)
            case "AXButton", "AXLink": return profile == .safari ? (.press,i) : nil
            case "AXGroup","AXStaticText","AXScrollArea","AXImage": continue
            default: return nil
            }
        }
        // Only empty page background can be used as an implicit handle.
        if web != nil && content.allSatisfy({ $0 == "AXGroup" }) { return (.move,nil) }
        return nil
    }
}

// One gesture in a window-attached crop. Use the already inverted points.
// Commit a move only on release so moving the source cannot shift the anchor.
struct PortalGesture {
    let start: ReachPoint
    let action: PortalAction

    func destination(_ end: ReachPoint, visible: CGRect) -> CGPoint? {
        let frame = start.window.frame
        guard action == .move, start.window == end.window, visible.contains(frame) else { return nil }
        let x = frame.minX + (end.tip.x-start.tip.x).rounded()
        let y = frame.minY + (end.tip.y-start.tip.y).rounded()
        return CGPoint(x: min(max(x,visible.minX),visible.maxX-frame.width),
                       y: min(max(y,visible.minY),visible.maxY-frame.height))
    }

    func isClick(_ end: ReachPoint) -> Bool {
        action == .press && start.window == end.window &&
            hypot(end.tip.x-start.tip.x,end.tip.y-start.tip.y) <= 6
    }

    static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX-b.minX) <= 1 && abs(a.minY-b.minY) <= 1 &&
            abs(a.width-b.width) <= 1 && abs(a.height-b.height) <= 1
    }

    static func unique(_ target: AppWindow, in stack: [AppWindow]) -> Bool {
        let matches = stack.filter { $0.pid == target.pid && $0.layer == 0 &&
            Self.matches($0.frame,target.frame) }
        return matches.count == 1 && matches.first == target
    }

    static func verifiedMove(from old: AppWindow, to origin: CGPoint, in stack: [AppWindow]) -> Bool {
        guard let current = old.tracked(in: stack), current.frame.origin != old.frame.origin else { return false }
        return hypot(current.frame.minX-origin.x,current.frame.minY-origin.y) <= 1
    }
}

// Deliberately narrow. Safari's web content can be represented by another
// process. Bind to the focused AXWindow and the appropriate ancestor instead
// of assuming every AX child belongs to the browser's main PID.
final class AppAX {
    let pid: pid_t
    let profile: AppProfile
    private let app: AXUIElement

    init(pid: pid_t, profile: AppProfile) {
        self.pid = pid
        self.profile = profile
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.10)
    }

    private func check(_ error: AXError, _ operation: String) throws {
        if error != .success {
            throw TextFailure("\(profile.rawValue) \(operation) AX error \(error.rawValue)",hint: "\(operation) unavailable")
        }
    }

    private func read(_ ref: AXUIElement, _ name: String) throws -> CFTypeRef {
        var result: CFTypeRef?
        try check(AXUIElementCopyAttributeValue(ref,name as CFString,&result),name)
        guard let result else { throw TextFailure("missing \(name)") }
        return result
    }

    private func element(_ ref: AXUIElement, _ name: String) throws -> AXUIElement {
        let value = try read(ref,name)
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw TextFailure("bad \(name)") }
        let child = value as! AXUIElement
        AXUIElementSetMessagingTimeout(child,0.10)
        return child
    }

    private func frame(_ window: AXUIElement) throws -> CGRect {
        let pos = try read(window,kAXPositionAttribute)
        let size = try read(window,kAXSizeAttribute)
        var p = CGPoint.zero, s = CGSize.zero
        guard CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue,.cgPoint,&p), AXValueGetValue(size as! AXValue,.cgSize,&s)
        else { throw TextFailure("invalid window geometry") }
        return CGRect(origin: p,size: s)
    }

    func focusedWindow(_ p: ReachPoint) throws -> AXUIElement {
        let w = try element(app,kAXFocusedWindowAttribute)
        var owner: pid_t = 0
        try check(AXUIElementGetPid(w,&owner),"window owner")
        let requested = AppWindow.flip(p.window.frame,top: p.primaryTop)
        guard owner == pid, p.window.pid == pid, try read(w,kAXRoleAttribute) as? String == kAXWindowRole,
              PortalGesture.matches(try frame(w),requested)
        else { throw TextFailure("window mismatch",hint: "Focus selected window") }
        return w
    }

    // Keep the original hit and its ancestors so text-only VM requests can
    // distinguish web content from a link press, toolbar or window move.
    func hitPath(_ p: ReachPoint) throws -> (window: AXUIElement, nodes: [AXUIElement], roles: [String]) {
        let w = try focusedWindow(p)
        var result: AXUIElement?
        try check(AXUIElementCopyElementAtPosition(app,Float(p.quartz.x),Float(p.quartz.y),&result),"hit test")
        guard var node = result else { throw TextFailure("missing AX hit") }
        var bound = false
        var nodes = [AXUIElement](), path = [String]()
        for _ in 0..<24 {
            if CFEqual(node,w) { bound = true; break }
            AXUIElementSetMessagingTimeout(node,0.10)
            guard let role = try read(node,kAXRoleAttribute) as? String else { break }
            if role == kAXWindowRole || role == kAXApplicationRole { break }
            nodes.append(node)
            path.append(role)
            if role == "AXWebArea", let owner = try? element(node,kAXWindowAttribute), CFEqual(owner,w) {
                bound = true
                break
            }
            guard let parent = try? element(node,kAXParentAttribute), !CFEqual(parent,node) else { break }
            node = parent
        }
        guard bound else { throw TextFailure("unbound hit roles=\(path)",hint: "Check original window") }
        return (w,nodes,path)
    }

    func resolve(_ p: ReachPoint) throws -> (action: PortalAction, element: AXUIElement) {
        let (w,nodes,path) = try hitPath(p)
        guard let choice = PortalAction.resolve(path,in: profile) else {
            throw TextFailure("unsupported hit roles=\(path)",hint: "Unsupported area • ⌥ drag to move")
        }
        return (choice.action,choice.index.map { nodes[$0] } ?? w)
    }

    // Only an explicit press on a verified editable area can request focus.
    @discardableResult
    func focusForSelection(_ editor: AXUIElement, validate: () -> Bool) throws -> Bool {
        if try focused(editor) { return false }
        for name in [kAXSelectedTextRangeAttribute,kAXFocusedAttribute] {
            var writable = DarwinBoolean(false)
            try check(AXUIElementIsAttributeSettable(editor,name as CFString,&writable),name)
            guard writable.boolValue else {
                throw TextFailure("read-only \(name)",hint: "Focus original text area first")
            }
        }
        guard validate() else { throw TextFailure("stale focus request") }
        try check(AXUIElementSetAttributeValue(editor,kAXFocusedAttribute as CFString,kCFBooleanTrue),"focus")
        return true
    }

    // Called on the text worker. WebKit may update focus after the setter
    // returns. Read again briefly on down without issuing a second write.
    func textArea(_ p: ReachPoint, starting: Bool) throws -> AXUIElement {
        let hit = try resolve(p)
        guard hit.action == .text else {
            throw TextFailure("expected editor, resolved \(hit.action.rawValue)",hint: "Use editable text")
        }
        if try focused(hit.element) { return hit.element }
        if starting {
            for _ in 0..<5 {
                Thread.sleep(forTimeInterval: 0.008)
                if try focused(hit.element) { return hit.element }
            }
        }
        throw TextFailure("text area lacks focus",hint: "Focus original text area first")
    }

    func focused(_ editor: AXUIElement) throws -> Bool {
        if let focus = try? element(app,kAXFocusedUIElementAttribute), CFEqual(focus,editor) { return true }
        return try read(editor,kAXFocusedAttribute) as? Bool == true
    }

    func press(_ p: ReachPoint, original: AXUIElement, validate: () -> Bool) throws {
        let current = try resolve(p)
        guard current.action == .press else { throw TextFailure("button or link changed") }
        let hit = current.element
        var actions: CFArray?
        try check(AXUIElementCopyActionNames(hit,&actions),"actions")
        guard CFEqual(hit,original), (actions as? [String])?.contains(kAXPressAction) == true, validate()
        else { throw TextFailure("control changed or AXPress missing",hint: "Press cancelled") }
        // Never retry on timeout. A completed press can also time out.
        try check(AXUIElementPerformAction(hit,kAXPressAction as CFString),"AXPress")
    }

    func move(_ p: ReachPoint, original: AXUIElement, origin: CGPoint, validate: () -> Bool) throws {
        let w = try focusedWindow(p)
        var writable = DarwinBoolean(false)
        try check(AXUIElementIsAttributeSettable(w,kAXPositionAttribute as CFString,&writable),"movable")
        var topLeft = CGPoint(x: origin.x,y: p.primaryTop-origin.y-p.window.frame.height)
        guard writable.boolValue, CFEqual(w,original), let value = AXValueCreate(.cgPoint,&topLeft), validate()
        else { throw TextFailure("window changed or position read-only",hint: "Move cancelled") }
        try check(AXUIElementSetAttributeValue(w,kAXPositionAttribute as CFString,value),"AXPosition")
    }
}
