import AppKit
import MetalKit

// Generate a frame from the owned Grid scene. AppKit drawing stays on main.
// The encoders never see another window, a display, or a peer's viewer.
final class DuplexVideo {
    // The main thread finishes drawing and unlocks before transfer. The
    // encoder has exclusive read access until the pool recycles the image.
    private struct DrawnBoard: @unchecked Sendable { let pixel: CVPixelBuffer }
    private let encodeQueue = DispatchQueue(label: "duplex.encode",qos: .userInteractive)
    private let decodeQueue = DispatchQueue(label: "duplex.decode",qos: .userInteractive)
    private var encoder: PortalEncoder?
    private var decoder: PortalDecoder?
    private let pool: CVPixelBufferPool

    init(offscreenCheck: Bool = false) throws {
        var attrs: [CFString:Any] = offscreenCheck
            ? [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] : bgraAttributes()
        attrs[kCVPixelBufferWidthKey] = Int(grid.width)
        attrs[kCVPixelBufferHeightKey] = Int(grid.height)
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil,nil,attrs as CFDictionary,&pool) == kCVReturnSuccess, let pool
        else { throw PeerError("cannot create board buffers") }
        self.pool = pool
    }

    func render(_ board: Board) throws -> CVPixelBuffer {
        let limits = [kCVPixelBufferPoolAllocationThresholdKey: 5] as CFDictionary
        var image: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,limits,&image) == kCVReturnSuccess,
              let image, CVPixelBufferLockBaseAddress(image,[]) == kCVReturnSuccess
        else { throw PeerError("board buffer unavailable") }
        defer { CVPixelBufferUnlockBaseAddress(image,[]) }
        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let address = CVPixelBufferGetBaseAddress(image), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: address,width: Int(grid.width),height: Int(grid.height),
                  bitsPerComponent: 8,bytesPerRow: CVPixelBufferGetBytesPerRow(image),space: space,bitmapInfo: format)
        else { throw PeerError("board graphics context unavailable") }
        canvas.translateBy(x: -grid.minX,y: grid.maxY)
        canvas.scaleBy(x: 1,y: -1)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: canvas,flipped: true)
        board.paint()
        canvas.flush()
        return image
    }

    func encode(_ board: Board, number: Int, now: Double,
                done: @escaping (Result<(VideoStamp,Data),Error>) -> Void) throws {
        let image = DrawnBoard(pixel: try render(board))
        encodeQueue.async { [self] in
            let result = Result { () throws -> (VideoStamp,Data) in
                if encoder == nil { encoder = try PortalEncoder(width: Int(grid.width),height: Int(grid.height)) }
                return try encoder!.encode(image.pixel,number: number,received: now,points: grid.size)
            }
            DispatchQueue.main.async { done(result) }
        }
    }

    func decode(_ stamp: VideoStamp, _ bytes: Data, done: @escaping (Result<Frame,Error>) -> Void) {
        decodeQueue.async { [self] in
            let result = Result { () throws -> Frame in
                if decoder == nil { decoder = try PortalDecoder(stamp) }
                let pixel = try decoder!.decode(stamp,bytes)
                return Frame(pixel: pixel,received: stamp.received,rect: CGRect(origin: .zero,size: grid.size),
                             backing: 1,scale: 1)
            }
            DispatchQueue.main.async { done(result) }
        }
    }
}
