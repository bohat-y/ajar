import MetalKit

final class Surface: MTKView {
    var pointer: ((Input.Phase, CGPoint) -> Void)?
    var turn: ((CGFloat) -> Void)?
    var appPointer: ((NSEvent, CGPoint?) -> Void)?
    private var area: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect,.activeAlways,
            .mouseEnteredAndExited,.mouseMoved,.enabledDuringMouseDrag], owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func location(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: isFlipped ? p.y : bounds.height-p.y)
    }
    private func emit(_ phase: Input.Phase, _ event: NSEvent) {
        let p = location(event)
        pointer?(phase, p)
        appPointer?(event,p)
    }
    override func mouseMoved(with event: NSEvent) { appPointer?(event,location(event)) }
    override func mouseEntered(with event: NSEvent) { appPointer?(event,location(event)) }
    override func mouseExited(with event: NSEvent) { appPointer?(event,nil) }
    override func mouseDown(with event: NSEvent) { emit(.down,event) }
    override func mouseDragged(with event: NSEvent) { emit(.drag,event) }
    override func rightMouseDown(with event: NSEvent) { appPointer?(event,location(event)) }
    override func mouseUp(with event: NSEvent) { emit(.up,event) }
    override func rotate(with event: NSEvent) { turn?(-CGFloat(event.rotation) * .pi / 180) }
}

final class Renderer: NSObject, MTKViewDelegate {
    let view: Surface
    let meter: Capture
    private let cache: CVMetalTextureCache
    private let pipeline: MTLRenderPipelineState
    private let commands: MTLCommandQueue
    private let slots = DispatchSemaphore(value: 2)
    private var next: (Frame,CGRect,Fit,Bool)?
    private var measurement: MTLComputePipelineState?
    var testPoint: CGPoint?
    var onPresent: ((Double, Fit, DragCheck.Observation?) -> Void)?
    // Captured per submission. Does not change the presentation callback or
    // treat command completion as evidence that the image was on screen.
    var diagnostic: ((String) -> Void)?

    init?(_ device: MTLDevice, meter: Capture, verify: Bool) {
        var c: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&c) == kCVReturnSuccess, let c,
              let commands = device.makeCommandQueue(), let lib = device.makeDefaultLibrary()
        else { return nil }
        self.meter = meter
        self.commands = commands
        cache = c
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = lib.makeFunction(name: "portalVertex")
        d.fragmentFunction = lib.makeFunction(name: "patch")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: d) else { return nil }
        self.pipeline = pipeline
        view = Surface(frame: CGRect(x: 0, y: 0, width: 520, height: 360), device: device)
        super.init()
        view.colorPixelFormat = .bgra8Unorm
        if verify {
            guard let function = lib.makeFunction(name: "measureMarker"),
                  let state = try? device.makeComputePipelineState(function: function) else { return nil }
            measurement = state
            view.framebufferOnly = false
        }
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.clearColor = MTLClearColorMake(0.018,0.018,0.018,1)
        view.delegate = self
    }

    func show(_ frame: Frame, _ crop: CGRect, _ fit: Fit, redraw: Bool = false) {
        next = (frame,crop,fit,redraw)
        view.draw()
        if next != nil { meter.count("noDraw"); next = nil; diagnostic?("MTKView skipped draw") }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { print("drawable pixels", size) }

    func draw(in view: MTKView) {
        guard let (frame, crop, fit, redraw) = next else { return }
        next = nil
        guard slots.wait(timeout: .now()) == .success else { meter.count("busy"); diagnostic?("GPU busy"); return }
        func failed(_ stage: String) {
            slots.signal()
            meter.count("renderFailure")
            diagnostic?("render failed at " + stage)
        }
        var result: CVMetalTexture?
        let code = CVMetalTextureCacheCreateTextureFromImage(nil,cache,frame.pixel,nil,.bgra8Unorm,
                       Int(frame.size.width),Int(frame.size.height),0,&result)
        guard code == kCVReturnSuccess, let wrapper = result, let texture = CVMetalTextureGetTexture(wrapper)
        else { failed("texture mapping CV=\(code)"); return }
        guard let cmd = commands.makeCommandBuffer() else { failed("command buffer"); return }
        guard let pass = view.currentRenderPassDescriptor else { failed("render pass"); return }
        guard let drawable = view.currentDrawable else { failed("drawable"); return }
        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { failed("encoder"); return }
        let corners = [CGPoint.zero,CGPoint(x:1,y:0),CGPoint(x:0,y:1),CGPoint(x:1,y:1)]
        let vertices = corners.map { uv -> SIMD4<Float> in
            let p = fit.project(uv)
            return SIMD4(Float(2*p.x/fit.view.width-1), Float(1-2*p.y/fit.view.height),
                         Float(uv.x), Float(uv.y))
        }
        var edges = SIMD4<Float>(Float(crop.minX),Float(crop.minY),Float(crop.maxX),Float(crop.maxY))
        encoder.setRenderPipelineState(pipeline)
        vertices.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!,length: $0.count,index: 0) }
        encoder.setFragmentBytes(&edges,length: MemoryLayout.size(ofValue: edges),index: 0)
        encoder.setFragmentTexture(texture,index: 0)
        encoder.drawPrimitives(type: .triangleStrip,vertexStart: 0,vertexCount: 4)
        encoder.endEncoding()
        // Verify the same drawable that will be presented. Normal runs skip
        // the compute pass, shared buffer and synchronization entirely.
        let sample: (MTLBuffer, CGFloat, DispatchGroup)?
        if let location = testPoint, let measurement,
           let sums = texture.device.makeBuffer(length: 16, options: .storageModeShared),
           let compute = cmd.makeComputeCommandEncoder() {
            let d = CGFloat(drawable.texture.width) / fit.view.width
            var target = SIMD4<Float>(Float(location.x*d), Float(location.y*d), Float(d), 0)
            compute.setComputePipelineState(measurement)
            compute.setTexture(drawable.texture, index: 0)
            compute.setBytes(&target, length: 16, index: 0)
            compute.setBuffer(sums, offset: 0, index: 1)
            let one = MTLSize(width: 1, height: 1, depth: 1)
            compute.dispatchThreadgroups(one, threadsPerThreadgroup: one)
            compute.endEncoding()
            let ready = DispatchGroup()
            ready.enter()
            cmd.addCompletedHandler { buffer in
                if buffer.status != .completed { memset(sums.contents(), 0, 16) }
                ready.leave()
            }
            sample = (sums, d, ready)
        } else { sample = nil }
        cmd.addCompletedHandler { [slots,meter,wrapper, pixel = frame.pixel,diagnostic] buffer in
            withExtendedLifetime((wrapper,pixel)) {}
            if buffer.status == .error { meter.count("gpuError") }
            slots.signal()
            if let diagnostic {
                let summary = "GPU status=\(buffer.status.rawValue) error=\((buffer.error as NSError?)?.code ?? 0)"
                DispatchQueue.main.async { diagnostic(summary) }
            }
        }
        let stamp = redraw ? CACurrentMediaTime() : frame.received
        drawable.addPresentedHandler { [meter,start = stamp,onPresent,diagnostic] d in
            let time = d.presentedTime
            if !redraw { meter.presented(time,since: start) }
            guard time.isFinite, time >= start else {
                if let diagnostic { DispatchQueue.main.async { diagnostic("invalid presentedTime=\(time) start=\(start)") } }
                return
            }
            if let (buffer, density, ready) = sample {
                ready.notify(queue: .main) {
                    let sums = buffer.contents().load(as: SIMD4<Float>.self)
                    onPresent?(start, fit, .init(sums: sums, pixelsPerPoint: density))
                }
            } else {
                DispatchQueue.main.async { onPresent?(start,fit,nil) }
            }
        }
        diagnostic?("submitted drawable=\(drawable.texture.width)x\(drawable.texture.height) redraw=\(redraw)")
        cmd.present(drawable)
        cmd.commit()
        meter.count(redraw ? "redraw" : "submitted")
    }
}
