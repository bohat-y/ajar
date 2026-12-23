import VideoToolbox
import Foundation

private func logCodec(_ session: VTSession, _ key: CFString, _ role: String) {
    var raw: UnsafeRawPointer?
    let status = VTSessionCopyProperty(session,key: key,allocator: nil,valueOut: &raw)
    let value = raw.map { Unmanaged<CFTypeRef>.fromOpaque($0).takeRetainedValue() }
    let accelerated = (value as? NSNumber).map { $0.boolValue ? "yes" : "no" } ?? "unknown"
    print("VM codec",role,"hardware=\(accelerated) status=\(status)")
}

private func checkVT(_ status: OSStatus, _ operation: String) throws {
    if status != noErr { throw PeerError("\(operation) error \(status)") }
}

private final class ResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<T,Error>?
    func put(_ sample: T?, status: OSStatus) {
        lock.withLock {
            if status == noErr, let sample { value = .success(sample) }
            else { value = .failure(PeerError("codec callback error \(status)")) }
        }
    }
    func get() throws -> T {
        try lock.withLock {
            guard let value else { throw PeerError("codec produced no output") }
            return try value.get()
        }
    }
}

func bgraAttributes() -> [CFString:Any] {
    [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
     kCVPixelBufferMetalCompatibilityKey: true,
     kCVPixelBufferIOSurfacePropertiesKey: [:] as [String:Any]]
}

// Both codecs run off the UI thread, one picture at a time. Only compressed
// bytes cross the process boundary. Never supply an uncropped SCK surface.
final class PortalEncoder {
    private let session: VTCompressionSession
    private let width, height: Int

    init(width: Int, height: Int) throws {
        guard VideoStamp.supports(width,height) else { throw PeerError("unsupported crop dimensions") }
        self.width = width
        self.height = height
        var output: VTCompressionSession?
        try checkVT(VTCompressionSessionCreate(allocator: nil,width: Int32(width),height: Int32(height),
            codecType: kCMVideoCodecType_H264,encoderSpecification: nil,
            imageBufferAttributes: bgraAttributes() as CFDictionary,compressedDataAllocator: nil,
            outputCallback: nil,refcon: nil,compressionSessionOut: &output), "create H.264 encoder")
        guard let output else { throw PeerError("missing encoder") }
        session = output
        try checkVT(VTSessionSetProperties(output,propertyDictionary: [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 60,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_Main_AutoLevel
        ] as CFDictionary),"set low latency mode")
    }

    deinit { VTCompressionSessionInvalidate(session) }

    // Optional allocation hint. A codec that declines can still encode
    // normally on the first frame.
    func prepare() -> OSStatus { VTCompressionSessionPrepareToEncodeFrames(session) }

    func encode(_ pixel: CVPixelBuffer, number: Int, received: Double, points: CGSize) throws -> (VideoStamp,Data) {
        guard CVPixelBufferGetWidth(pixel) == width, CVPixelBufferGetHeight(pixel) == height,
              CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_32BGRA else {
            throw PeerError("encoder input changed")
        }
        let box = ResultBox<CMSampleBuffer>()
        let pts = CMTime(seconds: received,preferredTimescale: 1_000_000)
        try checkVT(VTCompressionSessionEncodeFrame(session,imageBuffer: pixel,presentationTimeStamp: pts,
            duration: .invalid,frameProperties: nil,infoFlagsOut: nil) { status,_,sample in
                box.put(sample,status: status)
            },"encode")
        try checkVT(VTCompressionSessionCompleteFrames(session,untilPresentationTimeStamp: .invalid),"flush")
        let sample = try box.get()
        if number == 1 { logCodec(session,kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,"H264 encode") }
        guard sample.isValid, sample.numSamples == 1, let format = sample.formatDescription,
              format.nalUnitHeaderLength == 4, format.parameterSets.count == 2,
              let block = sample.dataBuffer, (1...Packet.maxVideo).contains(block.dataLength)
        else { throw PeerError("unexpected H.264 sample format") }
        let sets = Array(format.parameterSets)
        let stamp = VideoStamp(number: number,received: received,width: width,height: height,points: points,
                               sps: sets[0],pps: sets[1])
        var bytes = Data(count: block.dataLength)
        try bytes.withUnsafeMutableBytes { try block.copyDataBytes(to: $0) }
        return (stamp,bytes)
    }
}

// One validated AVCC format per stream. The provisional viewer can pass
// compressed samples straight to AVFoundation, while Metal needs BGRA.
final class PortalSamples {
    let format: CMVideoFormatDescription
    private let first: VideoStamp

    init(_ frame: VideoStamp) throws {
        guard frame.valid else { throw PeerError("invalid format") }
        first = frame
        format = try CMVideoFormatDescription(h264ParameterSets: [frame.sps,frame.pps])
        guard format.dimensions.width == frame.width, format.dimensions.height == frame.height else {
            throw PeerError("inconsistent H.264 dimensions")
        }
    }

    func sample(_ frame: VideoStamp, _ bytes: Data) throws -> CMSampleBuffer {
        guard frame.width == first.width, frame.height == first.height, frame.points == first.points,
              frame.sps == first.sps, frame.pps == first.pps,
              (1...Packet.maxVideo).contains(bytes.count) else { throw PeerError("video format changed") }
        let block = try CMBlockBuffer(length: bytes.count)
        try bytes.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(seconds: frame.received,preferredTimescale: 1_000_000),
            decodeTimeStamp: .invalid)
        return try CMSampleBuffer(dataBuffer: block,formatDescription: format,numSamples: 1,
                                        sampleTimings: [timing],sampleSizes: [bytes.count])
    }
}

final class PortalDecoder {
    private let session: VTDecompressionSession
    private let samples: PortalSamples
    init(_ frame: VideoStamp) throws {
        samples = try PortalSamples(frame)
        var output: VTDecompressionSession?
        try checkVT(VTDecompressionSessionCreate(allocator: nil,formatDescription: samples.format,
            decoderSpecification: nil,imageBufferAttributes: bgraAttributes() as CFDictionary,
            outputCallback: nil,decompressionSessionOut: &output), "create H.264 decoder")
        guard let output else { throw PeerError("missing decoder") }
        session = output
    }
    deinit { VTDecompressionSessionInvalidate(session) }

    func decode(_ frame: VideoStamp, _ bytes: Data) throws -> CVPixelBuffer {
        let sample = try samples.sample(frame,bytes)
        let box = ResultBox<CVPixelBuffer>()
        try checkVT(VTDecompressionSessionDecodeFrame(session,sampleBuffer: sample,flags: [],
            infoFlagsOut: nil) { status,_,image,_,_ in box.put(image,status: status) },"decode")
        let image = try box.get()
        if frame.number == 1 { logCodec(session,kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,"H264 decode") }
        guard CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(image) == frame.width, CVPixelBufferGetHeight(image) == frame.height
        else { throw PeerError("unexpected decoded surface") }
        return image
    }
}
