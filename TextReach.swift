import AppKit

// Keep the TextEdit experiment independent of Quartz event delivery.
// The probe never reads document strings or uses the system clipboard.
protocol TextDocument {
    var canInsert: Bool { get }
    func insert(_ text: String, validate: () throws -> Void) throws
    func characterCount() throws -> Int
    func insertion(at point: ReachPoint, starting: Bool) throws -> (index: Int, count: Int)
    func selection() throws -> NSRange
    func select(_ range: NSRange, validate: () throws -> Void) throws
}

extension TextDocument {
    var canInsert: Bool { false }
    func insert(_ text: String, validate: () throws -> Void) throws { throw TextFailure("no text writer") }
    func characterCount() throws -> Int { throw TextFailure("no character count") }
}

struct TextFailure: Error, CustomStringConvertible {
    let description: String
    let hint: String
    init(_ reason: String, hint: String = "Text failed • see log") {
        description = reason
        self.hint = hint
    }
}

struct TextGap: Error {
    let count: Int
    let range: CFRange
}

struct TextDrag {
    private var start: (window: AppWindow, anchor: Int, count: Int, confirmed: NSRange)?
    var held: Bool { start != nil }
    mutating func cancel() { start = nil }

    // AXRangeForPosition returns a composed character. Use its two boundaries
    // for the horizontal, left-to-right TextEdit test, never a partial glyph.
    static func boundary(_ range: CFRange, count: Int, x: CGFloat, bounds: CGRect?) throws -> Int {
        guard range.location >= 0, range.location <= count, range.length >= 0,
              range.length <= count-range.location else { throw TextFailure("invalid character range") }
        if let bounds, bounds.width > 0, x >= bounds.midX { return range.location + range.length }
        return range.location
    }

    struct Change {
        let before, after: NSRange
        let count: Int
        var writable = false
    }

    mutating func handle(_ type: NSEvent.EventType, at p: ReachPoint,
                         in document: TextDocument, skipRepeats: Bool = false,
                         validate: () throws -> Void = {}) throws -> Change? {
        let down = type == .leftMouseDown
        guard down || (held && (type == .leftMouseDragged || type == .leftMouseUp)) else { return nil }
        let previous = down ? nil : start
        // Any error or an up terminates this gesture. Never replay a stale
        // location into another window or fall through to synthetic clicks.
        cancel()
        if let previous, previous.window != p.window { throw TextFailure("window changed") }
        let hit: (index: Int, count: Int)
        do {
            hit = try document.insertion(at: p,starting: down)
        } catch let gap as TextGap {
            // Safari can return a non-character between valid drag samples.
            // Never fabricate a caret. Resume only on the same editor/length.
            if let previous, type == .leftMouseDragged, gap.count == previous.count {
                start = previous
                return nil
            }
            throw TextFailure("invalid character range \(gap.range.location),\(gap.range.length) count=\(gap.count)",
                              hint: "Click or release on a letter")
        }
        if let previous, previous.count != hit.count { throw TextFailure("document length changed") }
        guard hit.index >= 0, hit.index <= hit.count else { throw TextFailure("invalid insertion point") }
        let anchor = previous?.anchor ?? hit.index
        let wanted = NSRange(location: min(anchor,hit.index),length: abs(hit.index-anchor))
        // A drag can deliver many positions over the same half of a glyph.
        // Always check the release, even if it matches the last drag.
        if skipRepeats && type == .leftMouseDragged && previous?.confirmed == wanted {
            start = previous
            return nil
        }
        let before = try document.selection()
        if before != wanted { try document.select(wanted,validate: validate) }
        let actual = skipRepeats && before == wanted ? before : try document.selection()
        guard actual == wanted else {
            throw TextFailure("selection mismatch requested=\(wanted) read=\(actual)")
        }
        if type != .leftMouseUp { start = (p.window,anchor,hit.count,actual) }
        return Change(before: before,after: actual,count: hit.count)
    }
}

// One explicit insertion at a verified empty selection. An AX timeout may
// follow a successful write, so only poll metadata and never retry a write.
struct TextCommit {
    let caret: NSRange
    let count: Int
    let text: String

    func apply(at point: ReachPoint, in document: TextDocument, validate: () throws -> Void) throws {
        let hit = try document.insertion(at: point,starting: false)
        let length = text.utf16.count
        guard caret.length == 0, caret.location >= 0, caret.location <= count,
              length > 0, count <= Int.max-length,
              hit.index == caret.location, hit.count == count,
              document.canInsert, try document.selection() == caret else {
            throw TextFailure("editor or caret changed")
        }
        try document.insert(text,validate: validate)
        let expected = NSRange(location: caret.location+length,length: 0)
        for attempt in 0...2 {
            if try document.characterCount() == count+length, try document.selection() == expected { return }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.008) }
        }
        throw TextFailure("insertion readback mismatch")
    }
}

final class AXTextDocument: TextDocument {
    private let app: AXUIElement
    private let pid: pid_t
    private let automatic: AppAX?
    private let expected: AXUIElement?
    private var editor: AXUIElement?
    private var awaitingRange: NSRange?

    init(pid: pid_t, profile: AppProfile? = nil, expected: AXUIElement? = nil) {
        self.pid = pid
        self.automatic = profile.map { AppAX(pid: pid,profile: $0) }
        self.expected = expected
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app,0.12)
    }

    private func check(_ error: AXError, _ operation: String) throws {
        guard error != .success else { return }
        let detail = "\(operation) error=\(error.rawValue)"
        if operation == kAXRangeForPositionParameterizedAttribute && error == .noValue {
            throw TextFailure(detail,hint: "Click on a letter")
        }
        throw TextFailure(detail)
    }

    private func attribute(_ element: AXUIElement, _ name: String, _ parameter: AXValue? = nil) throws -> CFTypeRef {
        var result: CFTypeRef?
        if let parameter {
            try check(AXUIElementCopyParameterizedAttributeValue(element,name as CFString,parameter,&result),name)
        } else {
            try check(AXUIElementCopyAttributeValue(element,name as CFString,&result),name)
        }
        guard let result else { throw TextFailure("missing \(name)") }
        return result
    }

    static func decodeRange(_ value: CFTypeRef) throws -> CFRange {
        var result = CFRange()
        guard CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue,.cfRange,&result) else { throw TextFailure("invalid AX range") }
        return result
    }

    func insertion(at point: ReachPoint, starting: Bool) throws -> (index: Int, count: Int) {
        guard pid == point.window.pid else { throw TextFailure("wrong process") }
        var location = point.quartz
        let hit = try automatic?.textArea(point,starting: starting) ?? focusedTextArea(at: location)
        if let expected, !CFEqual(expected,hit) { throw TextFailure("original text area changed") }
        if starting {
            var writable = DarwinBoolean(false)
            try check(AXUIElementIsAttributeSettable(hit,kAXSelectedTextRangeAttribute as CFString,&writable),
                      "selection writable")
            guard writable.boolValue else { throw TextFailure("read-only selection") }
            editor = hit
        } else {
            guard let editor, CFEqual(hit,editor) else { throw TextFailure("text area changed") }
        }
        guard let count = try attribute(hit,kAXNumberOfCharactersAttribute) as? Int, count >= 0,
              let position = AXValueCreate(.cgPoint,&location) else { throw TextFailure("invalid position or count") }
        if count == 0 { return (0,0) }
        let value = try attribute(hit,kAXRangeForPositionParameterizedAttribute,position)
        let character = try Self.decodeRange(value)
        guard character.location >= 0, character.location <= count, character.length >= 0,
              character.length <= count-character.location else {
            throw TextGap(count: count,range: character)
        }
        var rect = CGRect.zero
        if character.length > 0,
           let box = try? attribute(hit,kAXBoundsForRangeParameterizedAttribute,(value as! AXValue)),
           CFGetTypeID(box) == AXValueGetTypeID() {
            AXValueGetValue(box as! AXValue,.cgRect,&rect)
        }
        let index = try TextDrag.boundary(character,count: count,x: location.x,bounds: rect)
        return (index,count)
    }

    private func focusedTextArea(at p: CGPoint) throws -> AXUIElement {
        var element: AXUIElement?
        try check(AXUIElementCopyElementAtPosition(app,Float(p.x),Float(p.y),&element),"hit test")
        guard var hit = element else { throw TextFailure("no text hit") }
        let focus = try attribute(app,kAXFocusedUIElementAttribute)
        // A hit on a child (for example a link) can be inside the text
        // area. Only accept that area's own focused, same-process ancestor.
        for _ in 0..<4 {
            AXUIElementSetMessagingTimeout(hit,0.12)
            var owner: pid_t = 0
            try check(AXUIElementGetPid(hit,&owner),"text owner")
            guard owner == pid else { throw TextFailure("wrong text owner") }
            let role = try attribute(hit,kAXRoleAttribute) as? String
            if role == kAXTextAreaRole {
                guard CFEqual(hit,focus) else {
                    throw TextFailure("text area lacks focus",hint: "Focus original text")
                }
                return hit
            }
            guard role != kAXWindowRole, let parent = try? attribute(hit,kAXParentAttribute),
                  CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            hit = parent as! AXUIElement
        }
        throw TextFailure("point outside focused text area",hint: "Click on a letter")
    }

    func selection() throws -> NSRange {
        guard let editor else { throw TextFailure("no editor") }
        // A web process may publish its new selection after the setter
        // returns. Poll only on the automatic input worker and never repeat a write.
        let wanted = awaitingRange
        awaitingRange = nil
        for attempt in 0...2 {
            let r = try Self.decodeRange(attribute(editor,kAXSelectedTextRangeAttribute))
            let value = NSRange(location: r.location,length: r.length)
            if wanted == nil || value == wanted || attempt == 2 { return value }
            Thread.sleep(forTimeInterval: 0.008)
        }
        throw TextFailure("no selection readback")
    }

    var canInsert: Bool {
        guard automatic != nil, let editor else { return false }
        var writable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(editor,kAXSelectedTextAttribute as CFString,&writable) == .success
            && writable.boolValue
    }

    func characterCount() throws -> Int {
        guard let editor, let count = try attribute(editor,kAXNumberOfCharactersAttribute) as? Int
        else { throw TextFailure("missing editor length") }
        return count
    }

    func insert(_ text: String, validate: () throws -> Void) throws {
        guard let editor, let automatic, try automatic.focused(editor) else { throw TextFailure("lost editor") }
        try validate()
        try check(AXUIElementSetAttributeValue(editor,kAXSelectedTextAttribute as CFString,text as CFString),
                  "insert text")
    }

    func select(_ range: NSRange, validate: () throws -> Void) throws {
        var r = CFRange(location: range.location,length: range.length)
        guard let editor, let value = AXValueCreate(.cfRange,&r) else { throw TextFailure("no editor") }
        let focused = try automatic?.focused(editor) ?? CFEqual(editor,attribute(app,kAXFocusedUIElementAttribute))
        guard focused else {
            throw TextFailure("lost text focus")
        }
        try validate()
        try check(AXUIElementSetAttributeValue(editor,kAXSelectedTextRangeAttribute as CFString,value),
                  "set selection")
        if automatic != nil { awaitingRange = range }
    }
}
