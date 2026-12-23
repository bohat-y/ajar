import ScreenCaptureKit
import QuartzCore

struct Frame {
    let pixel: CVPixelBuffer
    let received: Double
    let rect: CGRect
    let backing, scale: CGFloat
    var size: CGSize { CGSize(width: CVPixelBufferGetWidth(pixel), height: CVPixelBufferGetHeight(pixel)) }

    // SCScreenshotManager may omit the stream metadata. Require the exact
    // BGRA dimensions of the live crop and reject any explicit non-picture.
    static func refresh(_ sample: CMSampleBuffer, pixels: CGSize, points: CGSize,
                        backing: CGFloat, received: Double) -> Frame? {
        guard sample.isValid, CMSampleBufferDataIsReady(sample), let pixel = sample.imageBuffer,
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
              CGFloat(CVPixelBufferGetWidth(pixel)) == pixels.width,
              CGFloat(CVPixelBufferGetHeight(pixel)) == pixels.height,
              pixels == CGSize(width: points.width*backing,height: points.height*backing) else { return nil }
        if let info = (CMSampleBufferGetSampleAttachmentsArray(sample,createIfNecessary: false)
                        as? [[SCStreamFrameInfo:Any]])?.first, let status = info[.status] {
            guard status as? Int == SCFrameStatus.complete.rawValue else { return nil }
        }
        return Frame(pixel: pixel,received: received,rect: CGRect(origin: .zero,size: points),backing: backing,scale: 1)
    }
}

// One serial SCK queue, one waiting item. Report observed drops separately from
// non-updates. No fabricated capture-side loss from differences in timestamps.
final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let lock = NSLock()
    private var waiting: (SCFrameStatus, Frame?)?
    private var counts = [String:Int]()
    private var times = [Double]()
    private var dispatchTimes = [Double]()
    private var selectionTimes = [Double]()
    private var eventAges = [Double]()
    private var eventSelectionTimes = [Double]()
    var logTransitions = true
    private var lastStatus = -1
    private var lastSignal: Double = 0
    private var lastWasIdle = false
    var idleSignal: Double? {
        lock.withLock { lastWasIdle ? lastSignal : nil }
    }

    // A one-shot refresh counts only once the opposite viewer acknowledges
    // it. Never overwrite a newer callback, a suspension or a stop.
    @discardableResult
    func confirmIdle(_ expected: Double, requested: Double) -> Bool {
        lock.withLock {
            guard lastWasIdle, lastSignal == expected, requested > expected else { return false }
            lastSignal = requested
            return true
        }
    }
    // An idle sample is a heartbeat for a static document, not a new image.
    func signalAge(at now: Double) -> Double? {
        lock.withLock { lastSignal > 0 ? max(0,now-lastSignal) : nil }
    }

    func responsive(at now: Double) -> Bool {
        (signalAge(at: now) ?? .infinity) < 1
    }
    var consume: ((SCFrameStatus, Frame?) -> Void)?
    var failure: ((String) -> Void)?

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.failure?(error.localizedDescription) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        let start = CACurrentMediaTime()
        if type == .screen { accept(sample, at: start) }
    }

    func accept(_ sample: CMSampleBuffer, at start: Double) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false) as? [[SCStreamFrameInfo:Any]])?.first,
              let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { count("noStatus"); return }
        count("status\(raw)")
        lock.withLock {
            lastWasIdle = status == .idle
            lastSignal = lastWasIdle || status == .complete ? start : 0
        }
        if logTransitions && raw != lastStatus { print("status", raw, "host", start); lastStatus = raw }
        if status == .idle { return }
        var frame: Frame?
        if status == .complete, sample.isValid, let pixel = sample.imageBuffer,
           CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA,
           let dict = info[.contentRect] as? NSDictionary,
           let r = CGRect(dictionaryRepresentation: dict),
           let s = info[.scaleFactor] as? NSNumber, let k = info[.contentScale] as? NSNumber {
            frame = Frame(pixel: pixel, received: start, rect: r,
                          backing: CGFloat(s.doubleValue), scale: CGFloat(k.doubleValue))
        } else if status == .complete { count("malformed") }
        let schedule = lock.withLock {
            let empty = waiting == nil
            if waiting?.1 != nil { counts["replaced", default: 0] += 1 }
            waiting = (status,frame)
            return empty
        }
        if schedule {
            DispatchQueue.main.async { [self] in
                let item = lock.withLock { () -> (SCFrameStatus,Frame?)? in
                    defer { waiting = nil }
                    return waiting
                }
                if let item { consume?(item.0,item.1) }
            }
        }
    }

    func count(_ key: String) { lock.withLock { counts[key,default: 0] += 1 } }

    func presented(_ time: Double, since start: Double) {
        lock.withLock {
            guard time >= start else { counts["noTime",default: 0] += 1; return }
            counts["presented",default: 0] += 1
            if times.count < 36000 { times.append((time-start)*1000) }
        }
    }

    func receivedOnMain(at time: Double, since start: Double) {
        lock.withLock {
            if time >= start && dispatchTimes.count < 36000 { dispatchTimes.append((time-start)*1000) }
        }
    }

    func eventReceived(age: Double) {
        lock.withLock {
            if age >= 0 && eventAges.count < 36000 { eventAges.append(age*1000) }
        }
    }

    func selectionVerified(at time: Double, since start: Double, age: Double?) {
        lock.withLock {
            guard time >= start && selectionTimes.count < 36000 else { return }
            let duration = time-start
            selectionTimes.append(duration*1000)
            if let age, age >= 0 { eventSelectionTimes.append((age+duration)*1000) }
        }
    }

    private static func summary(_ t: [Double]) -> String {
        let a = t.sorted(), n = a.count
        return n == 0 ? "n/a" : String(format: "median=%.3f p95=%.3f ms n=%d",
            (a[(n-1)/2]+a[n/2])/2, a[Int(ceil(Double(n)*0.95))-1], n)
    }

    func latencyReport() -> String {
        let (ages,total,input,dispatch) = lock.withLock {
            (eventAges,eventSelectionTimes,selectionTimes,dispatchTimes)
        }
        return "latency eventToHandler [\(Self.summary(ages))] eventToChangedReadback [\(Self.summary(total))] " +
               "handlerToChangedReadback [\(Self.summary(input))] callbackToMain [\(Self.summary(dispatch))]"
    }

    func report(since start: Double) {
        let (c,t) = lock.withLock { (counts,times) }
        let elapsed = CACurrentMediaTime()-start
        let latency = Self.summary(t)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let ingress = c["decoded"] == nil ? "complete" : "decoded"
        print(String(format: "%.3fs \(ingress)=%.2f/s presented=%.2f/s peakRSS=%.1fMiB",
                     elapsed, Double(c["decoded"] ?? c["status0"] ?? 0)/elapsed,
                     Double(c["presented",default: 0])/elapsed, Double(usage.ru_maxrss)/1048576), latency, c)
    }
}

// Per-process CPU time on the local endpoint. The guest cannot infer host
// scheduling limits. A late timer is an event-loop symptom, not a diagnosis.
final class VMPerformance {
    private var timer: Timer?
    private var observer: NSObjectProtocol?
    private var previous = CACurrentMediaTime()
    private var began = CACurrentMediaTime()
    private var baseline = cpuSeconds()
    private var late = 0.0

    init() {
        observer = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,queue: .main) { [weak self] _ in self?.report() }
        let timer = Timer(timeInterval: 0.25,repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            self.late = max(self.late,now-self.previous-0.25)
            self.previous = now
            if now-self.began >= 5 { self.report() }
        }
        self.timer = timer
        RunLoop.main.add(timer,forMode: .common)
    }

    private static func cpuSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF,&usage) == 0 else { return nil }
        return Double(usage.ru_utime.tv_sec+usage.ru_stime.tv_sec) +
            Double(usage.ru_utime.tv_usec+usage.ru_stime.tv_usec)*1e-6
    }

    private func report() {
        let now = CACurrentMediaTime()
        let current = Self.cpuSeconds()
        let info = ProcessInfo.processInfo
        let thermal: String
        switch info.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        var cpu = "n/a"
        if let current, let baseline, now-began > 0.1 {
            cpu = String(format: "%.1f%%",100*(current-baseline)/(now-began))
        }
        print("VM performance durationMs=\(Int((now-began)*1000)) portalCPU=\(cpu) logicalCPUs=\(info.activeProcessorCount) thermal=\(thermal) lowPower=\(info.isLowPowerModeEnabled) maxTimerLateMs=\(Int(late*1000))")
        began = now
        baseline = current
        late = 0
    }

    deinit {
        timer?.invalidate()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if CACurrentMediaTime()-began > 0.5 { report() }
    }
}
