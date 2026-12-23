import AppKit

final class Selection: NSView {
    // Move only the outline while dragging. Redrawing the full translucent
    // display at Retina scale used to compete with capture on every event.
    private let outline = CALayer()
    var start: CGPoint?
    var box = CGRect.zero
    var windowOutline: CGRect?
    var caption = ""
    var finish: ((CGRect?) -> Void)?
    var approveMove: (() -> Void)?
    var approveText: (() -> Void)?
    var approveControl: (() -> Void)?
    private var choices: NSView?
    private var choiceHint: NSTextField?
    private var outlines = [CGRect]()
    func clearChoices() {
        choices?.removeFromSuperview()
        choices = nil
        choiceHint = nil
        outlines = []
    }

    // Keep permission choices beside the crop. Return alone must never
    // silently start a pointer-only session or grant editing rights.
    func showChoices(scope: String?, windows: [CGRect], webPress: Bool = false) {
        clearChoices()
        guard approveControl != nil, !box.isEmpty else { return }
        outlines = windows
        let width = min(bounds.width-24,510)
        let x = min(max(12,box.midX-width/2),bounds.maxX-width-12)
        let y = box.minY > 126 ? box.minY-116 : min(bounds.maxY-122,box.maxY+12)
        let card = NSView(frame: CGRect(x: x,y: y,width: width,height: 104))
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(white: 0.1,alpha: 0.98).cgColor
        func line(_ value: String, _ y: CGFloat, _ font: NSFont) -> NSTextField {
            let label = NSTextField(labelWithString: value)
            label.font = font
            label.frame = CGRect(x: 16,y: y,width: width-32,height: 20)
            label.textColor = .white
            card.addSubview(label)
            return label
        }
        _ = line(scope ?? "Pointer only • no eligible editor",72,.boldSystemFont(ofSize: 15))
        let hint = webPress ? "Safari allows editor focus, web clicks and context menus." :
            "Choose what the other Mac can do here."
        choiceHint = line(scope == nil ? "Redraw over TextEdit or Safari for control." : hint,49,.systemFont(ofSize: 13))
        let title = webPress ? "Allow click, move, select and type (C)" : "Allow move, select and type (C)"
        let allow = NSButton(title: title,target: self,action: #selector(control))
        allow.frame = CGRect(x: 10,y: 9,width: width-195,height: 36)
        allow.bezelStyle = .rounded
        allow.contentTintColor = .systemBlue
        allow.isEnabled = scope != nil
        let point = NSButton(title: "Pointer only (P)",target: self,action: #selector(pointerOnly))
        point.frame = CGRect(x: width-180,y: 9,width: 170,height: 36)
        point.bezelStyle = .rounded
        card.addSubview(allow)
        card.addSubview(point)
        addSubview(card)
        choices = card
    }
    @objc private func control() {
        if choices != nil && !outlines.isEmpty && start == nil { approveControl?() }
    }
    @objc private func pointerOnly() {
        if choices != nil && start == nil { finish?(nil) }
    }
    var started: (() -> Void)?
    var toggleLive: (() -> Void)?
    var changed: ((CGRect) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        started?()
        clearChoices()
        start = event.locationInWindow
        wantsLayer = true
        outline.borderColor = NSColor.cyan.cgColor
        outline.borderWidth = 1
        outline.frame = .zero
        layer?.addSublayer(outline)
        windowOutline = nil
        box = .zero
        needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        let p = event.locationInWindow
        box = CGRect(x: start.x,y: start.y,width: p.x-start.x,height: p.y-start.y).standardized
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.frame = box
        CATransaction.commit()
        if let window { changed?(window.convertToScreen(box)) }
    }
    override func mouseUp(with event: NSEvent) {
        mouseDragged(with: event)
        start = nil
        outline.removeFromSuperlayer()
        needsDisplay = true
        if let window { finish?(window.convertToScreen(box)) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { print("selection cancelled"); NSApp.terminate(nil) }
        if let toggleLive, event.charactersIgnoringModifiers?.lowercased() == "l", !event.isARepeat,
           event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
            toggleLive()
            return
        }
        if event.charactersIgnoringModifiers?.lowercased() == "m", start == nil, !event.isARepeat { approveMove?() }
        if event.charactersIgnoringModifiers?.lowercased() == "t", start == nil, !event.isARepeat { approveText?() }
        if approveControl != nil {
            guard start == nil, !event.isARepeat,
                  event.modifierFlags.intersection([.command,.control,.option]).isEmpty else { return }
            if event.keyCode == 36 || event.keyCode == 76 {
                choiceHint?.stringValue = outlines.isEmpty ? "P for pointer only, or redraw over TextEdit or Safari." :
                    "Choose C for control or P for pointer only. Return starts neither."
                choiceHint?.textColor = .systemYellow
                print("VM picker awaiting explicit choice • Return ignored")
            } else if event.charactersIgnoringModifiers?.lowercased() == "c" { control() }
            else if event.charactersIgnoringModifiers?.lowercased() == "p" { pointerOnly() }
            return
        }
        if event.keyCode == 36 && start == nil { finish?(nil) }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        NSColor.black.withAlphaComponent(0.20).setFill()
        bounds.fill()
        for windowOutline in outlines.isEmpty ? [windowOutline].compactMap({ $0 }) : outlines {
            NSColor.systemGreen.setStroke()
            let outline = NSBezierPath(rect: windowOutline.insetBy(dx: 1,dy: 1))
            outline.lineWidth = 2
            outline.stroke()
        }
        NSColor.cyan.setStroke()
        if start == nil { NSBezierPath(rect: box).stroke() }
        (caption as NSString).draw(at: CGPoint(x: 24,y: bounds.height-92), withAttributes: [
            .font: NSFont.systemFont(ofSize: 17,weight: .bold), .foregroundColor: NSColor.white,
            .backgroundColor: NSColor.black])
    }
}
