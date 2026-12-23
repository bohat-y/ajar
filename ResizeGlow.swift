import AppKit
import QuartzCore

// Render in the receiving window's layer tree. No child windows, bitmap
// redraws, per-particle Swift loops or display timers are needed.
final class ResizeGlow {
    private let light = CALayer()
    private let right = CAEmitterLayer()
    private let bottom = CAEmitterLayer()
    private let edges = (0..<4).map { _ in CAGradientLayer() }
    private(set) var last = CGRect.zero
    private static let cyan = CGColor(srgbRed: 0.02,green: 0.88,blue: 1,alpha: 1)
    private static let violet = CGColor(srgbRed: 0.65,green: 0.32,blue: 1,alpha: 1)
    static let fade = 0.48

    init() {
        light.zPosition = 100
        light.opacity = 0
        light.masksToBounds = true
        for (i,edge) in edges.enumerated() {
            let color = i < 2 ? Self.cyan : Self.violet
            edge.colors = [CGColor(gray: 1,alpha: 0.96),color.copy(alpha: 0.8)!,
                           color.copy(alpha: 0.22)!,color.copy(alpha: 0)!]
            edge.locations = [0,0.10,0.38,1]
            edge.startPoint = i.isMultiple(of: 2) ? CGPoint(x: 0.5,y: i == 0 ? 1 : 0) :
                                                   CGPoint(x: i == 1 ? 1 : 0,y: 0.5)
            edge.endPoint = CGPoint(x: 1-edge.startPoint.x,y: 1-edge.startPoint.y)
            light.addSublayer(edge)
        }
        let sprite = Self.spark()
        for emitter in [right,bottom] {
            emitter.emitterShape = .line
            emitter.renderMode = .additive
            emitter.birthRate = 0
            emitter.emitterCells = [Self.cyan,Self.violet].map { color in
                let cell = CAEmitterCell()
                cell.contents = sprite
                cell.color = color
                cell.birthRate = 80
                cell.lifetime = 0.30
                cell.lifetimeRange = 0.09
                cell.alphaSpeed = -2.6
                cell.velocity = 112
                cell.velocityRange = 65
                cell.emissionLongitude = .pi/2
                cell.emissionRange = 1.15
                cell.scale = 0.46
                cell.scaleRange = 0.19
                cell.scaleSpeed = -0.5
                return cell
            }
            light.addSublayer(emitter)
        }
    }

    private static func spark() -> CGImage? {
        guard let ctx = CGContext(data: nil,width: 20,height: 20,bitsPerComponent: 8,bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        for (r,alpha) in [(10.0,0.09),(6.0,0.35),(3.0,1.0)] {
            ctx.setFillColor(red: 1,green: 1,blue: 1,alpha: alpha)
            ctx.fillEllipse(in: CGRect(x: 10-r,y: 10-r,width: 2*r,height: 2*r))
        }
        return ctx.makeImage()
    }

    private func pulse(_ layer: CALayer, _ key: String, _ duration: Double) {
        let decay = CABasicAnimation(keyPath: key)
        decay.fromValue = 1
        decay.toValue = 0
        decay.duration = duration
        decay.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(decay,forKey: key)
    }

    func track(_ video: CGRect, in parent: NSPanel) {
        guard parent.isVisible, !video.isEmpty, video != last, let content = parent.contentView else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { stop(); return }
        if !content.wantsLayer { content.wantsLayer = true }
        guard let root = content.layer else { return }
        place(video,in: root)
    }

    func place(_ video: CGRect, in root: CALayer) {
        guard video != last, !video.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if light.superlayer !== root { root.addSublayer(light) }
        light.frame = video
        let w = video.width, h = video.height
        let t = min(15,w/3,h/3)
        edges[0].frame = CGRect(x: 0,y: h-t,width: w,height: t)
        edges[1].frame = CGRect(x: w-t,y: 0,width: t,height: h)
        edges[2].frame = CGRect(x: 0,y: 0,width: w,height: t)
        edges[3].frame = CGRect(x: 0,y: 0,width: t,height: h)
        // The line emitter runs along its local x axis. Turn it for the
        // right edge and send both particle trails into the picture.
        right.bounds = CGRect(x: 0,y: 0,width: h,height: 1)
        right.position = CGPoint(x: w-1,y: h/2)
        right.setAffineTransform(CGAffineTransform(rotationAngle: .pi/2))
        right.emitterPosition = CGPoint(x: h/2,y: 0)
        right.emitterSize = CGSize(width: h,height: 0)
        bottom.frame = CGRect(x: 0,y: 0,width: w,height: 1)
        bottom.emitterPosition = CGPoint(x: w/2,y: 1)
        bottom.emitterSize = CGSize(width: w,height: 0)
        if w != last.width { pulse(right,"birthRate",0.10) }
        if h != last.height { pulse(bottom,"birthRate",0.10) }
        pulse(light,"opacity",Self.fade)
        last = video
    }

    func stop() {
        light.removeAllAnimations()
        right.removeAllAnimations()
        bottom.removeAllAnimations()
        light.removeFromSuperlayer()
        last = .zero
    }
}
