import AppKit

// A mouse-down binds exactly one route. Selection-only grants never
// activate a control, including when a drag crosses a link.
final class VMSafariText: WebInputDocument {
    enum Target: Equatable {
        case editor(Int), page(Int), press(Int)

        static func resolve(_ roles: [String], allowPress: Bool = false) -> Self? {
            guard let web = roles.firstIndex(of: "AXWebArea"),
                  !roles.contains(where: { ["AXSecureTextField","AXTextField","AXComboBox",
                                            "AXMenuItem","AXToolbar"].contains($0) }) else { return nil }
            if allowPress, let hit = PortalAction.resolve(roles,in: .safari),
               hit.action == .press, let i = hit.index { return .press(i) }
            guard !roles.contains("AXButton") else { return nil }
            if let editor = roles[..<web].firstIndex(of: "AXTextArea") { return .editor(editor) }
            // Some pages expose only a group or the web area at a text hit.
            // Require a marker and check the range's actual screen bounds.
            let allowed = ["AXWebArea","AXGroup","AXStaticText","AXLink","AXHeading","AXParagraph",
                           "AXList","AXListItem","AXScrollArea","AXRow","AXCell","AXTable"]
            return roles[..<web].allSatisfy(allowed.contains) ? .page(web) : nil
        }
    }

    private let app: AppAX
    private let bounds: CGRect
    private let detailed: Bool
    private let control: Bool
    private var active: AXTextDocument?
    private(set) var page: WebPageDrag?
    var canInsert: Bool { active?.canInsert == true }
    func insert(_ text: String, validate: () throws -> Void) throws {
        guard let editor = active else { throw TextFailure("no Safari editor") }
        try editor.insert(text,validate: validate)
    }
    func characterCount() throws -> Int {
        guard let editor = active else { throw TextFailure("no Safari editor") }
        return try editor.characterCount()
    }

    init(pid: pid_t, bounds: CGRect, detailed: Bool, control: Bool) {
        app = AppAX(pid: pid,profile: .safari)
        self.bounds = bounds
        self.detailed = detailed
        self.control = control
    }

    static func menuTarget(_ path: [String]) -> Int? {
        guard let route = Target.resolve(path,allowPress: true) else { return nil }
        switch route {
        case .editor(let i),.press(let i): return i
        case .page(let web): return path[..<web].firstIndex(of: "AXStaticText")
        }
    }

    func showMenu(at point: ReachPoint, validate: () -> Bool) throws -> String {
        active = nil
        page = nil
        guard control, bounds.contains(point.tip) else { throw TextFailure("no menu approval") }
        let hit = try app.hitPath(point)
        guard let i = Self.menuTarget(hit.roles) else { throw TextFailure("unsupported menu target \(hit.roles)") }
        let element = hit.nodes[i]
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element,&actions) == .success,
              (actions as? [String])?.contains(kAXShowMenuAction) == true else {
            throw TextFailure("AXShowMenu missing on \(hit.roles[i])",hint: "No menu for this element")
        }
        let current = try app.hitPath(point)
        guard let j = Self.menuTarget(current.roles), CFEqual(current.nodes[j],element), validate() else {
            throw TextFailure("context menu target changed")
        }
        let result = AXUIElementPerformAction(element,kAXShowMenuAction as CFString)
        guard result == .success else { throw TextFailure("AXShowMenu AX=\(result.rawValue)") }
        return hit.roles[i]
    }

    func begin(at point: ReachPoint, validate: () -> Bool) throws -> WebPress? {
        active = nil
        page = nil
        let hit = try app.hitPath(point)
        let target = Target.resolve(hit.roles,allowPress: control)
        if detailed {
            let route = target.map { String(describing: $0) } ?? "unsupported"
            print("VM [debug] Safari route=\(route) roles=\(hit.roles)")
        }
        switch target {
        case .press(let i):
            let original = hit.nodes[i]
            return WebPress(role: hit.roles[i]) { [app] release, validate in
                try app.press(release,original: original,validate: validate)
            }
        case .editor(let i):
            let editor = hit.nodes[i]
            // Only a down in the approved multiline editor can request
            // focus. Recheck the hit, focus and identity after the request
            // in AXTextDocument.insertion before allowing any range write.
            if control, try app.focusForSelection(editor,validate: validate) {
                if detailed { print("VM [debug] Safari editor focus requested window=\(point.window.id)") }
                guard validate() else { throw TextFailure("source changed after editor focus") }
            }
            active = AXTextDocument(pid: app.pid,profile: .safari,expected: editor)
        case .page(let i):
            page = try SafariPageText(app: app,web: hit.nodes[i],bounds: bounds)
        case nil:
            throw TextFailure("Safari unsupported roles=\(hit.roles)",hint: "Use page content")
        }
        return nil
    }

    func insertion(at point: ReachPoint, starting: Bool) throws -> (index: Int, count: Int) {
        guard let active else { throw TextFailure("no bound Safari text target") }
        let value = try active.insertion(at: point,starting: starting)
        if detailed, starting {
            print("VM [debug] Safari editor focus verified window=\(point.window.id)")
        }
        return value
    }

    func selection() throws -> NSRange {
        guard let active else { throw TextFailure("no bound Safari selection") }
        return try active.selection()
    }

    func select(_ range: NSRange, validate: () throws -> Void) throws {
        guard let active else { throw TextFailure("no bound Safari selection") }
        try active.select(range,validate: validate)
    }
}

// The marker CF types are in AXUIElement.h. WebKit's attribute names are
// implementation-specific. Fail on unsupported calls and never fall back to
// a global mouse event, DOM scripting or reading a page's string contents.
final class SafariPageText: WebPageDrag {
    private let checkPage: (ReachPoint) throws -> Void
    private let lookup: (String,CFTypeRef?) throws -> CFTypeRef
    private let write: (AXTextMarkerRange) -> AXError
    private let bounds: CGRect
    private let selected = "AXSelectedTextMarkerRange"
    private var anchor: (mark: AXTextMarker, point: ReachPoint)?
    private var confirmed: AXTextMarkerRange?
    private var confirmedLength = 0

    init(bounds: CGRect, checkPage: @escaping (ReachPoint) throws -> Void,
         lookup: @escaping (String,CFTypeRef?) throws -> CFTypeRef,
         write: @escaping (AXTextMarkerRange) -> AXError) {
        self.bounds = bounds
        self.checkPage = checkPage
        self.lookup = lookup
        self.write = write
    }

    convenience init(app: AppAX, web: AXUIElement, bounds: CGRect) throws {
        let selection = "AXSelectedTextMarkerRange" as CFString
        var writable = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(web,selection,&writable)
        guard result == .success, writable.boolValue else {
            throw TextFailure("page selection writable=\(writable.boolValue) AX=\(result.rawValue)",
                              hint: "Page selection unavailable")
        }
        self.init(bounds: bounds,checkPage: { point in
            let hit = try app.hitPath(point)
            guard case .page(let i) = VMSafariText.Target.resolve(hit.roles), CFEqual(web,hit.nodes[i])
            else { throw TextFailure("Safari page or role changed \(hit.roles)",hint: "Stay on the same page") }
        },lookup: { name,argument in
            var value: CFTypeRef?
            var status: AXError
            if let argument {
                status = AXUIElementCopyParameterizedAttributeValue(web,name as CFString,argument,&value)
                if name == "AXTextMarkerRangeForUnorderedTextMarkers",
                   status == .parameterizedAttributeUnsupported || status == .attributeUnsupported {
                    status = AXUIElementCopyParameterizedAttributeValue(web,"AXTextMarkerRangeForTextMarkers" as CFString,argument,&value)
                }
            } else {
                status = AXUIElementCopyAttributeValue(web,name as CFString,&value)
            }
            guard status == .success, let value else {
                throw TextFailure("\(name) AX=\(status.rawValue)",hint: "Page marker unavailable")
            }
            return value
        },write: { AXUIElementSetAttributeValue(web,selection,$0) })
    }

    private func marker(_ value: CFTypeRef) throws -> AXTextMarker {
        guard CFGetTypeID(value) == AXTextMarkerGetTypeID() else { throw TextFailure("invalid Safari marker") }
        return value as! AXTextMarker
    }

    private func mark(_ point: ReachPoint) throws -> AXTextMarker {
        var p = point.quartz
        guard bounds.contains(point.tip), let position = AXValueCreate(.cgPoint,&p) else {
            throw TextFailure("page point outside crop")
        }
        return try marker(lookup("AXTextMarkerForPosition",position))
    }

    private func range(_ value: CFTypeRef) throws -> AXTextMarkerRange {
        guard CFGetTypeID(value) == AXTextMarkerRangeGetTypeID() else { throw TextFailure("bad Safari marker range") }
        return value as! AXTextMarkerRange
    }

    private func length(_ markers: AXTextMarkerRange) throws -> Int {
        guard let n = try lookup("AXLengthForTextMarkerRange",markers) as? NSNumber,
              (0..<Int(Int32.max)).contains(n.intValue) else { throw TextFailure("invalid Safari range length") }
        return n.intValue
    }

    private func box(_ markers: AXTextMarkerRange, top: CGFloat) throws -> CGRect {
        let rect = try lookup("AXBoundsForTextMarkerRange",markers)
        var value = CGRect.zero
        guard CFGetTypeID(rect) == AXValueGetTypeID(), AXValueGetValue(rect as! AXValue,.cgRect,&value)
        else { throw TextFailure("invalid Safari page range bounds") }
        return AppWindow.flip(value,top: top)
    }

    private func same(_ a: AXTextMarkerRange, _ b: AXTextMarkerRange) -> Bool {
        CFEqual(AXTextMarkerRangeCopyStartMarker(a),AXTextMarkerRangeCopyStartMarker(b)) &&
        CFEqual(AXTextMarkerRangeCopyEndMarker(a),AXTextMarkerRangeCopyEndMarker(b))
    }

    static func rangeMiss(_ box: CGRect, in crop: CGRect, from a: CGPoint, to b: CGPoint) -> TextFailure? {
        guard !box.isEmpty else { return TextFailure("empty page range bounds",hint: "Drag over letters") }
        guard crop.contains(box) else {
            return TextFailure("page range outside crop • range=\(box.size) crop=\(crop.size)",hint: "Include the whole line")
        }
        // A position in whitespace may resolve to unrelated nearby text.
        let near = box.insetBy(dx: -12,dy: -8)
        guard near.contains(a), near.contains(b) else {
            return TextFailure("page range away from pointer",hint: "Start and end on letters")
        }
        return nil
    }

    // WebKit can return NSNotFound for a document-wide index even when
    // both endpoints are usable. Keep the actual markers through readback.
    func handle(_ type: NSEvent.EventType, at p: ReachPoint, validate: () throws -> Void) throws -> TextDrag.Change? {
        if type == .leftMouseDown {
            confirmed = nil
            confirmedLength = 0
            anchor = (try mark(p),p)
            return nil
        }
        guard let anchor, anchor.point.window == p.window else { throw TextFailure("missing Safari anchor") }
        try checkPage(p)
        let end = try mark(p)
        guard !CFEqual(anchor.mark,end) else { return nil }
        let pair = [anchor.mark,end] as CFArray
        let wanted = try range(lookup("AXTextMarkerRangeForUnorderedTextMarkers",pair))
        if type == .leftMouseDragged, let confirmed, same(confirmed,wanted) { return nil }
        let count = try length(wanted)
        if count == 0 {
            if type == .leftMouseDragged { return nil }
            throw TextFailure("Safari page markers span zero characters",hint: "Drag over page letters")
        }
        let requested = try box(wanted,top: p.primaryTop)
        if let failure = Self.rangeMiss(requested,in: bounds,from: anchor.point.tip,to: p.tip) {
            if type == .leftMouseDragged { return nil }
            throw failure
        }
        try checkPage(anchor.point)
        guard CFEqual(try mark(anchor.point),anchor.mark) else { throw TextFailure("page anchor changed") }
        try validate()
        let status = write(wanted)
        guard status == .success else { throw TextFailure("\(selected) write AX=\(status.rawValue)") }
        for attempt in 0...3 {
            if attempt > 0 { Thread.sleep(forTimeInterval: 0.008) }
            guard let actual = try? range(lookup(selected,nil)), try length(actual) == count else { continue }
            let actualBox = try box(actual,top: p.primaryTop)
            guard Self.rangeMiss(actualBox,in: bounds,from: anchor.point.tip,to: p.tip) == nil,
                  same(actual,wanted) || actualBox == requested else { continue }
            defer { confirmed = actual; confirmedLength = count }
            // Only the length is known. Page selections cannot arm text insertion.
            return .init(before: NSRange(location: NSNotFound,length: confirmedLength),
                         after: NSRange(location: NSNotFound,length: count),count: count)
        }
        throw TextFailure("page selection readback mismatch",hint: "Check page selection")
    }
}
