import AppKit
import QuartzCore

// Own the layer tree from the first geometry message. The receiver can
// still be picking a region, or can approve while this preview is running.
final class DrawingPanel: NSPanel {
    let root = CALayer()
    private let video: CALayer
    private let outline = CALayer()
    private let peer: String
    private let bar = CALayer()
    private let caption = CATextLayer()

    init(frame: CGRect, video: CALayer, peer: String) {
        self.video = video
        self.peer = peer
        super.init(contentRect: frame,styleMask: [.borderless,.nonactivatingPanel],backing: .buffered,defer: false)
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue+1)
        collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        let host = NSView(frame: CGRect(origin: .zero,size: frame.size))
        root.frame = host.bounds
        host.layer = root
        host.wantsLayer = true
        contentView = host
        // The size can arrive seconds before any pixels. Keep the centre
        // transparent while AVFoundation prepares its first frame.
        outline.borderColor = NSColor.systemCyan.cgColor
        outline.borderWidth = 1
        root.addSublayer(outline)
        video.isOpaque = false
        video.backgroundColor = nil
        video.bounds = CGRect(origin: .zero,size: LiveRectangle.canvas)
        video.anchorPoint = CGPoint(x: 0,y: 1)
        root.addSublayer(video)
        bar.backgroundColor = NSColor(white: 0.26,alpha: 1).cgColor
        bar.masksToBounds = true
        root.addSublayer(bar)
        caption.foregroundColor = NSColor.white.cgColor
        caption.fontSize = 13
        caption.truncationMode = .end
        caption.string = "\(peer) • Waiting for video…"
        bar.addSublayer(caption)
    }

    func place(_ image: CGRect, backing: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if frame != backing { setFrame(backing,display: false,animate: false) }
        root.frame = CGRect(origin: .zero,size: backing.size)
        outline.frame = image
        video.position = CGPoint(x: 0,y: image.maxY)
        video.setAffineTransform(CGAffineTransform(scaleX: image.width/LiveRectangle.canvas.width,
                                                  y: image.height/LiveRectangle.canvas.height))
        bar.frame = CGRect(x: 0,y: image.maxY,width: image.width,height: LiveRectangle.bar)
        caption.contentsScale = backingScaleFactor
        caption.frame = CGRect(x: 10,y: 6,width: max(0,image.width-20),height: 19)
    }

    func videoReady() {
        guard video.superlayer === root, outline.superlayer === root else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outline.removeFromSuperlayer()
        caption.string = "\(peer) • Live preview"
        CATransaction.commit()
    }

    func front(above picker: NSWindow?) {
        if parent !== picker {
            detach()
            picker?.addChildWindow(self,ordered: .above)
        }
        orderFrontRegardless()
    }

    func detach() { parent?.removeChildWindow(self) }
}
