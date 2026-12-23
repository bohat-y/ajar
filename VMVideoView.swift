import AppKit
import AVFoundation

// The VM may decode successfully without delivering a usable Metal drawable
// timestamp. Give AVFoundation the same BGRA buffer, without reading it back.
// The sibling MTKView continues to receive all mouse and rotation events.
final class VMVideoView: NSView {
    private let video = AVSampleBufferDisplayLayer()
    private var enqueued = 0
    private var generation = 0
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var isFlipped: Bool { false }

    init(over surface: NSView) {
        super.init(frame: surface.frame)
        autoresizingMask = [.width,.height]
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.masksToBounds = true
        video.videoGravity = .resize
        layer?.addSublayer(video)
        surface.superview?.addSubview(self,positioned: .above,relativeTo: surface)
    }

    required init?(coder: NSCoder) { nil }

    var statusSummary: String {
        let output = video.sampleBufferRenderer
        let ready: String
        if #available(macOS 14.4, *) { ready = String(video.isReadyForDisplay) } else { ready = "unknown" }
        return "video enqueued=\(enqueued) status=\(output.status.rawValue) ready=\(ready) acceptsData=\(output.isReadyForMoreMediaData) size=\(bounds.size)"
    }

    func show(_ image: Frame, number: Int, fit: Fit, ready: @escaping () -> Void,
              failed: @escaping (String) -> Void) {
        generation += 1
        let token = generation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.bounds = CGRect(x: 0,y: 0,width: fit.source.width*fit.scale,height: fit.source.height*fit.scale)
        video.position = CGPoint(x: bounds.midX,y: bounds.midY)
        // Fit is top-left, y down. This view has a bottom-left origin.
        video.setAffineTransform(CGAffineTransform(rotationAngle: -fit.angle))
        CATransaction.commit()
        let output = video.sampleBufferRenderer
        if output.status == .failed { failed("video layer error \((output.error as NSError?)?.code ?? 0)"); return }
        if number != enqueued {
            guard output.isReadyForMoreMediaData else { return }
            do {
                let format = try CMVideoFormatDescription(imageBuffer: image.pixel)
                let timing = CMSampleTimingInfo(duration: .invalid,
                    presentationTimeStamp: CMTime(seconds: image.received,preferredTimescale: 1_000_000),
                    decodeTimeStamp: .invalid)
                let sample = try CMSampleBuffer(imageBuffer: image.pixel,formatDescription: format,
                    sampleTiming: timing)
                sample.sampleAttachments[0][.displayImmediately] = true
                output.enqueue(sample)
                enqueued = number
            } catch { failed("video sample error \((error as NSError).code)"); return }
        }
        // Flow control only. A ready layer is not a measured presentation.
        // Rechecking on a later run loop also lets the geometry take effect.
        DispatchQueue.main.asyncAfter(deadline: .now()+(number == 1 ? 0.02 : 0.008)) { [weak self] in
            guard let self, self.generation == token, self.enqueued == number,
                  self.window?.isOnActiveSpace == true, self.window?.occlusionState.contains(.visible) == true,
                  self.bounds.size == fit.view, output.status == .rendering else { return }
            if #available(macOS 14.4, *), !self.video.isReadyForDisplay { return }
            ready()
        }
    }
}
