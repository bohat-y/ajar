import MetalKit

// Confine the cache, output pool and VT session to the encoder queue. Only
// this type sees a full capture surface. The encoder receives a new BGRA
// image filled edge-to-edge by the same clamped shader used by the viewer.
final class MetalCrop {
    private let cache: CVMetalTextureCache
    private let pipeline: MTLRenderPipelineState
    private let queue: MTLCommandQueue
    private let pool: CVPixelBufferPool
    private let encoder: PortalEncoder
    private let bounds: CGRect
    private let width, height: Int

    static func dimensions(_ r: CGRect) throws -> (Int, Int) {
        guard r == r.integral, r.minX >= 0, r.minY >= 0, r.width >= 16, r.height >= 16,
              r.width <= 4096, r.height <= 4096 else { throw PeerError("choose a 16–4096 px region") }
        // Even H.264 dimensions, never extend the source rectangle.
        let w = Int(r.width) & ~1, h = Int(r.height) & ~1
        guard VideoStamp.supports(w,h) else { throw PeerError("choose a smaller crop") }
        return (w,h)
    }

    init(_ device: MTLDevice, crop: CGRect, library: MTLLibrary? = nil) throws {
        (width,height) = try Self.dimensions(crop)
        bounds = crop
        var cache: CVMetalTextureCache?
        var pool: CVPixelBufferPool?
        var attributes = bgraAttributes()
        attributes[kCVPixelBufferWidthKey] = width
        attributes[kCVPixelBufferHeightKey] = height
        guard CVMetalTextureCacheCreate(nil,nil,device,nil,&cache) == 0, let cache,
              CVPixelBufferPoolCreate(nil,nil,attributes as CFDictionary,&pool) == 0, let pool,
              let queue = device.makeCommandQueue(), let lib = library ?? device.makeDefaultLibrary()
        else { throw PeerError("cannot create crop resources") }
        self.cache = cache
        self.pool = pool
        self.queue = queue
        let config = MTLRenderPipelineDescriptor()
        config.vertexFunction = lib.makeFunction(name: "portalVertex")
        config.fragmentFunction = lib.makeFunction(name: "patch")
        config.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: config)
        encoder = try PortalEncoder(width: width,height: height)
        print("peer Metal crop",crop,"H.264",width,height)
    }

    private func mapped(_ pixel: CVPixelBuffer, usage: MTLTextureUsage) throws -> (CVMetalTexture,MTLTexture) {
        var wrapper: CVMetalTexture?
        let attrs = [kCVMetalTextureUsage: usage.rawValue] as CFDictionary
        guard CVMetalTextureCacheCreateTextureFromImage(nil,cache,pixel,attrs,.bgra8Unorm,
                  CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel),0,&wrapper) == 0,
              let wrapper, let texture = CVMetalTextureGetTexture(wrapper)
        else { throw PeerError("cannot map BGRA crop texture") }
        return (wrapper,texture)
    }

    func encode(_ frame: Frame, crop: CGRect, number: Int, points: CGSize) throws -> (VideoStamp,Data) {
        guard bounds == crop, CGRect(origin: .zero,size: frame.size).contains(crop) else {
            throw PeerError("crop geometry changed")
        }
        return try render(frame,crop: crop,number: number,points: points)
    }

    func prepareDrawing() -> OSStatus { encoder.prepare() }

    // Only the provisional path accepts a changing size. SCK has already
    // isolated the requested rectangle. Stretch it into a fixed codec raster.
    func encodeDrawing(_ frame: Frame, number: Int) throws -> (VideoStamp,Data) {
        guard bounds == CGRect(origin: .zero,size: LiveRectangle.canvas),
              LiveRectangle.valid(frame.size), frame.rect.origin == .zero,
              frame.rect.width*frame.backing == frame.size.width,
              frame.rect.height*frame.backing == frame.size.height else { throw PeerError("bad live rectangle") }
        return try render(frame,crop: CGRect(origin: .zero,size: frame.size),number: number,points: LiveRectangle.canvas)
    }

    private func render(_ frame: Frame, crop: CGRect, number: Int, points: CGSize) throws -> (VideoStamp,Data) {
        var pixel: CVPixelBuffer?
        let limit = [kCVPixelBufferPoolAllocationThresholdKey: 4] as CFDictionary
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil,pool,limit,&pixel) == 0, let pixel
        else { throw PeerError("crop buffer pool full") }
        let src = try mapped(frame.pixel,usage: .shaderRead)
        let dst = try mapped(pixel,usage: .renderTarget)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst.1
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let command = queue.makeCommandBuffer(), let render = command.makeRenderCommandEncoder(descriptor: pass)
        else { throw PeerError("crop command allocation failed") }
        let vertices: [SIMD4<Float>] = [SIMD4(-1,1,0,0), SIMD4(1,1,1,0), SIMD4(-1,-1,0,1), SIMD4(1,-1,1,1)]
        var edges = SIMD4<Float>(Float(crop.minX),Float(crop.minY),Float(crop.maxX),Float(crop.maxY))
        render.setRenderPipelineState(pipeline)
        vertices.withUnsafeBytes { render.setVertexBytes($0.baseAddress!,length: $0.count,index: 0) }
        render.setFragmentBytes(&edges,length: 16,index: 0)
        render.setFragmentTexture(src.1,index: 0)
        render.drawPrimitives(type: .triangleStrip,vertexStart: 0,vertexCount: 4)
        render.endEncoding()
        command.commit()
        withExtendedLifetime((frame.pixel,src.0,dst.0)) { command.waitUntilCompleted() }
        guard command.status == .completed else { throw PeerError("GPU crop failed") }
        return try encoder.encode(pixel,number: number,received: frame.received,points: points)
    }
}
