import AppKit
import MetalKit
import ScreenCaptureKit
import AVFoundation

// One encoder per provisional gesture, independent of the final SCStream.
// SCK receives the exact current crop, never the surrounding display.
private final class DrawingEncoder {
    let queue = DispatchQueue(label: "portal.liveRectangle.encode",qos: .userInteractive)
    private var cropper: MetalCrop?

    private func resources() throws -> MetalCrop {
        if let cropper { return cropper }
        guard let device = MTLCreateSystemDefaultDevice() else { throw PeerError("no GPU") }
        let result = try MetalCrop(device,crop: CGRect(origin: .zero,size: LiveRectangle.canvas))
        cropper = result
        return result
    }

    func prepare() {
        queue.async { [weak self] in
            guard let self else { return }
            let start = CACurrentMediaTime()
            do {
                let status = try self.resources().prepareDrawing()
                print("VM drawing prepare encoderMs=\(Int((CACurrentMediaTime()-start)*1000)) status=\(status)")
            } catch {
                // Retry from the normal encode path only for an actual crop.
                print("VM drawing [warn] encoder preparation failed • \(error)")
            }
        }
    }

    func encode(_ frame: Frame, number: Int) throws -> (VideoStamp,Data) {
        try resources().encodeDrawing(frame,number: number)
    }
}

final class LiveDrawing {
    private let link: LocalLink
    private let excludeUTM: Bool
    private var filter: SCContentFilter?
    private var screen: NSScreen?
    private var original = CGRect.zero
    private var encoder: DrawingEncoder?
    private var preparedEncoder: DrawingEncoder?
    private var guestFilter: (screen: NSScreen, task: Task<SCContentFilter?,Never>)?
    private var timer: Timer?
    private var submitted = 0.0
    private var state = LiveRectangle.Sender()
    private var epoch = 0
    private var sent = 0
    private var announced: CGSize?
    private var lastAnnouncement = -Double.infinity
    private var updates = 0
    private var stage = "idle"
    private var slowStart = false
    private var began = 0.0
    private var captured = 0.0, encoded = 0.0
    private var samples = [(capture: Double, encode: Double, ack: Double)]()
    var onFailure: ((String) -> Void)?
    var live: Bool { timer != nil }

    // The local picker is removed on approval. The existing timer can
    // continue only the exact crop the user just confirmed.
    func canContinue(_ crop: CGRect) -> Bool {
        live && state.active && state.rect == crop && announced != nil && link.continuousPreview
    }

    init(_ link: LocalLink, excludeUTM: Bool) {
        self.link = link
        self.excludeUTM = excludeUTM
    }

    // Prepare resources only. No screenshot request or transmission can
    // happen until an explicit L drag produces an eligible rectangle.
    func prepare(on display: NSScreen) {
        if preparedEncoder == nil {
            preparedEncoder = DrawingEncoder()
            preparedEncoder?.prepare()
        }
        // Only the guest can reuse its filter across drags. It excludes
        // this process alone and a display change ends the session. Refresh
        // the host's UTM exclusions on every drag as before.
        guard !excludeUTM, guestFilter?.screen != display else { return }
        guestFilter?.task.cancel()
        let task = Task<SCContentFilter?,Never> { @MainActor in
            let start = CACurrentMediaTime()
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly: true)
                guard !Task.isCancelled else { return nil }
                let filter = try Probe.displayFilter(content,screen: display,excludeUTM: false)
                print("VM drawing prepare filterMs=\(Int((CACurrentMediaTime()-start)*1000))")
                return filter
            } catch {
                print("VM drawing [warn] prepare filter unavailable • refresh at drag")
                return nil
            }
        }
        guestFilter = (display,task)
    }

    func releasePreparation() {
        guestFilter?.task.cancel()
        guestFilter = nil
        preparedEncoder = nil
    }

    func begin(on display: NSScreen) {
        stop()
        screen = display
        original = display.frame
        let token = epoch
        let prepared = guestFilter?.screen == display ? guestFilter?.task : nil
        let timer = Timer(timeInterval: 1.0/60,repeats: true) { [weak self] _ in self?.tick() }
        self.timer = timer
        RunLoop.main.add(timer,forMode: .common)
        print("VM drawing started • explicit L • view only")
        Task { @MainActor [weak self] in
            do {
                let cached = await prepared?.value
                guard self?.epoch == token else { return }
                if let cached {
                    self?.filter = cached
                } else {
                    let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly: false)
                    guard let self, self.epoch == token else { return }
                    self.filter = try Probe.displayFilter(content,screen: display,excludeUTM: self.excludeUTM)
                }
                self?.tick()
            } catch {
                if let self, self.epoch == token { self.fail("Display filter unavailable • \(error)") }
            }
        }
    }

    func update(_ box: CGRect) {
        guard live, let screen else { return }
        guard let crop = LiveRectangle.crop(box,in: original,scale: screen.backingScaleFactor) else {
            clear()
            return
        }
        if !state.active {
            state.begin()
            began = CACurrentMediaTime()
            stage = "filter"
            slowStart = false
            samples.removeAll(keepingCapacity: true)
            updates = 0
            encoder = preparedEncoder ?? DrawingEncoder()
            preparedEncoder = nil
        }
        state.rect = crop
        // Submit the first crop on this mouse event if the filter is ready.
        if state.number == 0 { tick() }
        else { announce() }
    }

    private func announce(final: Bool = false) {
        let now = CACurrentMediaTime()
        guard link.joined, link.interactivePreview, let size = state.rect?.size, announced != size,
              final || (link.canSendResize && (announced == nil || now-lastAnnouncement >= 1.0/60)) else { return }
        link.send(.drawingSize(state.id,size))
        announced = size
        lastAnnouncement = now
        updates += 1
    }

    private func tick() {
        guard live, link.joined, let screen else { return }
        announce()
        if state.active && sent == 0 && !slowStart && CACurrentMediaTime()-began > 1 {
            slowStart = true
            let waiting = state.number == 0 && filter != nil ? "size" : stage
            print("VM drawing [warn] waiting for first picture id=\(state.id) stage=\(waiting)")
        }
        guard let filter, !link.interactivePreview || announced != nil else { return }
        let backing = CGFloat(filter.pointPixelScale)
        guard screen.frame == original, screen.backingScaleFactor == backing,
              NSScreen.screens.contains(screen) else { fail("Display changed"); return }
        if state.waiting && CACurrentMediaTime()-submitted > 3 { fail("Preview timed out during \(stage) frame=\(state.number)"); return }
        // Keep geometry responsive while using fewer picture updates at rest.
        let now = CACurrentMediaTime()
        let hz = now-lastAnnouncement < 0.2 || !link.interactivePreview ? 30.0 : 15.0
        guard sent == 0 || now-submitted >= 1/hz else { return }
        guard let encoder, let rect = state.take() else { return }
        let id = state.id, number = state.number
        submitted = CACurrentMediaTime()
        stage = "capture"
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        // At large sizes Retina input only increases downsampling work
        // for the fixed 768 x 512 preview. The final stream stays native.
        let scale = LiveRectangle.previewScale(rect.size,backing: backing)
        config.scalesToFit = true
        config.width = Int(rect.width*scale)
        config.height = Int(rect.height*scale)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        config.capturesAudio = false
        let size = CGSize(width: config.width,height: config.height)
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter,configuration: config) { [weak self] sample,error in
            let image = sample.flatMap { Frame.refresh($0,pixels: size,points: rect.size,
                                                        backing: scale,received: CACurrentMediaTime()) }
            DispatchQueue.main.async {
                guard let self, self.state.active, self.state.id == id else { return }
                guard let image, error == nil else {
                    self.fail("Capture failed • \(error?.localizedDescription ?? "unexpected crop dimensions")")
                    return
                }
                self.captured = CACurrentMediaTime()
                self.stage = "encode"
                encoder.queue.async { [weak self] in
                    let result = Result { try encoder.encode(image,number: number) }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.link.joined, self.state.active, self.state.id == id else { return }
                        do {
                            let (stamp,data) = try result.get()
                            self.encoded = CACurrentMediaTime()
                            self.stage = "ack"
                            self.link.send(.drawing(id,rect.size,stamp),video: data)
                            self.sent = number
                            if number == 1 {
                                let wait = Int(1000*(self.submitted-self.began))
                                let capture = Int(1000*(self.captured-self.submitted))
                                let encode = Int(1000*(self.encoded-self.captured))
                                print("VM drawing first id=\(id) waitMs=\(wait) captureMs=\(capture) encodeMs=\(encode) dragToSendMs=\(Int(1000*(self.encoded-self.began)))")
                            }
                            if number == 1 || number.isMultiple(of: 30) {
                                print("VM drawing sent id=\(id) frame=\(number) points=\(rect.size)")
                            }
                        } catch { self.fail("Encoding failed • \(error)") }
                    }
                }
            }
        }
    }

    func acknowledge(_ id: Int, _ number: Int) throws {
        if id < state.id || (!state.active && id == state.id) { return }
        guard sent == number, state.acknowledge(id,number) else { throw PeerError("wrong live acknowledgement") }
        if samples.count == 256 { samples.removeFirst() }
        samples.append(((captured-submitted)*1000,(encoded-captured)*1000,(CACurrentMediaTime()-encoded)*1000))
        stage = "idle"
        // A slow frame should not need a further timer interval.
        tick()
    }

    private func clear(confirmed: Bool = false) {
        // An ordered grant ends a confirmed preview. Explicit cancellation
        // discards the geometry as well as the displayed pixels.
        if state.active {
            // A rapid C may race the last rate-limited mouse-up geometry.
            if confirmed { announce(final: true) }
            func stats(_ values: [Double]) -> String {
                guard !values.isEmpty else { return "n/a" }
                let s = values.sorted()
                return String(format: "%.1f/%.1f",s[(s.count-1)/2],s[Int(ceil(0.95*Double(s.count)))-1])
            }
            let total = stats(samples.map { $0.capture+$0.encode+$0.ack })
            print("VM drawing summary id=\(state.id) durationMs=\(Int((CACurrentMediaTime()-began)*1000)) sizes=\(updates) frames=\(sent) median/p95Ms capture=\(stats(samples.map(\.capture))) encode=\(stats(samples.map(\.encode))) sendToAck=\(stats(samples.map(\.ack))) total=\(total) n=\(samples.count)")
        }
        if state.active && (sent > 0 || announced != nil) && !confirmed {
            link.send(.clearDrawing(state.id))
            print("VM drawing cleared id=\(state.id) frames=\(sent)")
        }
        state.close()
        announced = nil
        encoder = nil
        sent = 0
    }

    func stop(confirmed: Bool = false) {
        epoch += 1
        timer?.invalidate()
        timer = nil
        filter = nil
        screen = nil
        clear(confirmed: confirmed)
    }

    private func fail(_ reason: String) {
        print("VM [error] drawing stopped • \(reason)")
        stop()
        onFailure?(reason)
    }
}

// Each end has an independent incoming panel, decoder and acknowledgement
// sequence. Neither preview can take focus or forward input.
final class DrawingViewer {
    private let link: LocalLink
    private let peer: String
    private let queue = DispatchQueue(label: "portal.liveRectangle.decode",qos: .userInteractive)
    private var samples: PortalSamples? // queue only
    private var panel: DrawingPanel?
    weak var picker: NSWindow?
    private var picture = AVSampleBufferDisplayLayer()
    private let glow = ResizeGlow()
    private var began = 0.0
    private var backing: CGRect?
    private var resizes = 0, layouts = 0
    private var id: Int { layout.id }
    private var number: Int { layout.number }
    var hasPreview: Bool { layout.size != nil }
    var placement: LiveRectangle.Placement? {
        guard let shown, !failed else { return nil }
        return LiveRectangle.Placement(size: shown,area: area)
    }

    // The click-through preview can overlap the local selection or its
    // controls. Keep the picker readable until its grant is committed.
    func picking(_ selection: CGRect) {
        guard picker != nil, let panel, let image = placement?.image else { return }
        let alpha: CGFloat = image.intersects(selection) ? 0.35 : 1
        if panel.alphaValue != alpha { panel.alphaValue = alpha }
    }
    private var pending = false
    private var failed = false
    private var area = CGRect.zero
    private var layout = LiveRectangle.Layout()
    private var shown: CGSize?

    init(_ link: LocalLink, peer: String) {
        self.link = link
        self.peer = peer
    }

    func resize(_ drag: Int, _ size: CGSize, on screen: NSScreen) throws {
        if layout.size == nil {
            guard drag > id, number == 0 else { throw PeerError("invalid preview start") }
            area = LiveRectangle.previewArea(screen.visibleFrame)
        }
        try layout.update(drag,size)
        if !failed { try place(size) }
    }

    func receive(_ drag: Int, _ size: CGSize, _ stamp: VideoStamp, _ data: Data, on screen: NSScreen) throws {
        guard !pending else { throw PeerError("overlapping live pictures") }
        if layout.size == nil { area = LiveRectangle.previewArea(screen.visibleFrame) }
        _ = try layout.picture(drag,number: stamp.number,capturedSize: size,interactive: link.interactivePreview)
        pending = true
        // Decode timestamp uses the receiving machine's clock.
        let local = VideoStamp(number: stamp.number,received: CACurrentMediaTime(),width: stamp.width,
                               height: stamp.height,points: stamp.points,sps: stamp.sps,pps: stamp.pps)
        if stamp.number == 1, shown != nil {
            print("VM drawing first packet id=\(drag) sizeToPacketMs=\(Int(1000*(local.received-began)))")
        }
        queue.async { [weak self] in
            guard let self else { return }
            let result = Result { () throws -> CMSampleBuffer in
                if local.number == 1 { self.samples = try PortalSamples(local) }
                guard let samples = self.samples else { throw PeerError("missing preview format") }
                return try samples.sample(local,data)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.link.joined, drag == self.id, self.number == local.number else { return }
                do {
                    try self.show(result.get(),size: size,attempt: 0)
                } catch { self.displayFailure(error) }
            }
        }
    }

    // Withhold the ack on failure. The sender's preview timeout clears this
    // generation and leaves the ordinary picker usable on both machines.
    private func displayFailure(_ error: Error) {
        failed = true
        glow.stop()
        panel?.detach()
        panel?.orderOut(nil)
        print("VM [error] live rectangle display failure • \(error)")
    }

    private func place(_ size: CGSize) throws {
        guard shown != size else { return }
        let frame = LiveRectangle.frame(size,in: area)
        let next = LiveRectangle.backing(for: frame,in: area,previous: backing)
        if panel == nil {
            picture.videoGravity = .resize
            panel = DrawingPanel(frame: next,video: picture,peer: peer)
        }
        guard let panel else { throw PeerError("no live preview panel") }
        if backing != next { backing = next; resizes += 1 }
        layouts += 1
        let image = CGRect(x: 0,y: next.height-frame.height,width: frame.width,height: frame.height-LiveRectangle.bar)
        panel.place(image,backing: next)
        if shown == nil {
            began = CACurrentMediaTime()
            panel.front(above: picker)
            print("VM drawing opened id=\(id) picker=\(picker != nil) frame=\(panel.frame)")
            // The picker can itself be ordered front during the same event.
            DispatchQueue.main.async { [weak self,id] in
                guard let self, self.id == id, self.hasPreview, !self.failed else { return }
                self.panel?.front(above: self.picker)
            }
        }
        glow.track(image,in: panel)
        shown = size
    }

    // Removing a parent window also orders out its children. The peer may
    // still be resizing when this receiver approves its own outgoing crop.
    func releasePicker() {
        picker = nil
        guard let panel else { return }
        panel.alphaValue = 1
        if hasPreview && !failed { panel.front(above: nil) }
        else { panel.detach(); panel.orderOut(nil); self.panel = nil }
    }

    // Enqueue is flow control. Check actual AVFoundation readiness separately
    // so animation and the next picture don't wait for an occlusion update.
    private func checkDisplay(_ drag: Int, attempt: Int = 0) {
        guard id == drag, shown != nil, !failed, let panel else { return }
        let ready: Bool
        if #available(macOS 14.4, *) { ready = picture.isReadyForDisplay }
        else { ready = picture.sampleBufferRenderer.status == .rendering }
        let visible = panel.isVisible && panel.isOnActiveSpace && panel.occlusionState.contains(.visible)
        let elapsed = Int(1000*(CACurrentMediaTime()-began))
        if ready { panel.videoReady() }
        let readyToReport = ready && (visible || attempt >= 10)
        if readyToReport || attempt == 10 {
            let tag = ready && visible ? "" : "[warn] "
            print("VM drawing \(tag)display check id=\(drag) ready=\(ready) visible=\(visible) onSpace=\(panel.isOnActiveSpace) elapsedMs=\(elapsed) frame=\(panel.frame)")
            if readyToReport { return }
        }
        if !visible && attempt < 10 { panel.front(above: picker) }
        let delay = attempt < 6 ? 1.0/60 : 0.1
        DispatchQueue.main.asyncAfter(deadline: .now()+delay) { [weak self] in
            self?.checkDisplay(drag,attempt: attempt+1)
        }
    }

    private func show(_ sample: CMSampleBuffer, size: CGSize, attempt: Int) throws {
        try place(layout.size ?? size)
        let output = picture.sampleBufferRenderer
        guard output.status != .failed else { throw PeerError("live video layer failed") }
        guard output.isReadyForMoreMediaData else {
            guard attempt < 25 else { throw PeerError("live video layer never became ready") }
            DispatchQueue.main.asyncAfter(deadline: .now()+0.02) { [weak self,id,number] in
                guard let self, self.link.joined, self.id == id, self.number == number, self.pending else { return }
                do { try self.show(sample,size: size,attempt: attempt+1) }
                catch { self.displayFailure(error) }
            }
            return
        }
        sample.sampleAttachments[0][.displayImmediately] = true
        output.enqueue(sample)
        if number == 1 { checkDisplay(id) }
        pending = false
        link.send(.drawn(id,number))
        if number == 1 || number.isMultiple(of: 30) { print("VM drawing enqueued id=\(id) frame=\(number) points=\(size)") }
    }

    func clear(_ drag: Int) throws {
        guard drag == id, layout.size != nil else { throw PeerError("wrong live stop") }
        clear()
    }

    func clear() {
        glow.stop()
        panel?.detach()
        panel?.orderOut(nil)
        panel = nil
        picture.sampleBufferRenderer.flush(removingDisplayedImage: true)
        if hasPreview { picture = AVSampleBufferDisplayLayer() }
        layout.clear()
        failed = false
        shown = nil
        pending = false
        if layouts > 0 { print("VM drawing display sizes=\(layouts) backingChanges=\(resizes) video=AVCC") }
        resizes = 0
        layouts = 0
        backing = nil
        queue.async { [weak self] in self?.samples = nil }
    }
}
