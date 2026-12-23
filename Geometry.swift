import CoreGraphics
import Foundation

let grid = CGRect(x: 32, y: 32, width: 640, height: 400)

// Input is global AppKit. Both local spaces below are top-left, in points.
func local(_ r: CGRect, in frame: CGRect) -> CGRect {
    CGRect(x: r.minX-frame.minX, y: frame.maxY-r.maxY, width: r.width, height: r.height)
}

func selected(_ r: CGRect, in frame: CGRect) -> CGRect? {
    guard frame.contains(r), r.width >= 8, r.height >= 8 else { return nil }
    let a = local(r, in: frame)
    return CGRect(x: ceil(a.minX), y: ceil(a.minY),
                  width: floor(a.maxX)-ceil(a.minX), height: floor(a.maxY)-ceil(a.minY))
}

func point(_ uv: CGPoint, in r: CGRect) -> CGPoint {
    CGPoint(x: r.minX + uv.x*r.width, y: r.minY + uv.y*r.height)
}

func unit(_ p: CGPoint) -> CGPoint? {
    let eps = 1e-12
    guard p.x >= -eps, p.x <= 1+eps, p.y >= -eps, p.y <= 1+eps else { return nil }
    return CGPoint(x: min(1,max(0,p.x)), y: min(1,max(0,p.y)))
}

func rotate(_ p: CGPoint, _ a: CGFloat) -> CGPoint {
    CGPoint(x: p.x*cos(a)-p.y*sin(a), y: p.x*sin(a)+p.y*cos(a))
}

struct Fit {
    let view, source: CGSize
    let angle: CGFloat
    var scale: CGFloat {
        let c = abs(cos(angle)), s = abs(sin(angle))
        return min(view.width / (source.width*c + source.height*s),
                   view.height / (source.width*s + source.height*c))
    }

    func project(_ uv: CGPoint) -> CGPoint {
        let p = rotate(CGPoint(x: (uv.x-0.5)*source.width, y: (uv.y-0.5)*source.height), angle)
        return CGPoint(x: view.width/2 + p.x*scale, y: view.height/2 + p.y*scale)
    }

    func inverse(_ q: CGPoint) -> CGPoint? {
        let p = rotate(CGPoint(x: q.x-view.width/2, y: q.y-view.height/2), -angle)
        return unit(CGPoint(x: 0.5 + p.x/(scale*source.width), y: 0.5 + p.y/(scale*source.height)))
    }
}

struct Vertex {
    let p, uv: CGPoint
}

func unwarp(_ q: CGPoint, mesh: [(Vertex, Vertex, Vertex)]) -> CGPoint? {
    for (a,b,c) in mesh {
        func area(_ p: CGPoint, _ r: CGPoint) -> CGFloat {
            (p.x-a.p.x)*(r.y-a.p.y) - (p.y-a.p.y)*(r.x-a.p.x)
        }
        let d = area(b.p,c.p)
        guard abs(d) > 1e-10 else { continue }
        let v = area(q,c.p)/d, w = area(b.p,q)/d, u = 1-v-w
        guard min(u,v,w) >= -1e-12 else { continue }
        return unit(CGPoint(x: u*a.uv.x + v*b.uv.x + w*c.uv.x,
                            y: u*a.uv.y + v*b.uv.y + w*c.uv.y))
    }
    return nil
}

// Validate scaled content against independent geometry from the cooperating process.
// Accept either surface points or already-converted pixels, only when unambiguous.
func pixelCrop(_ crop: CGRect, full: CGSize, rect: CGRect, backing: CGFloat,
               contentScale: CGFloat, buffer: CGSize) -> CGRect? {
    guard backing >= 1, contentScale > 0, full.width > 0, full.height > 0,
          CGRect(origin: .zero, size: full).contains(crop) else { return nil }
    let k = backing * contentScale
    let surface = CGRect(origin: .zero, size: buffer)
    // Float scale metadata can put an edge a few millionths of a pixel
    // outside the actual buffer. Only tolerate rounding, then clip to it.
    let tolerance: CGFloat = 0.001
    var candidates = [CGRect]()
    for s in Set<CGFloat>([backing, 1]) {
        let area = CGRect(x: rect.minX*s, y: rect.minY*s, width: rect.width*s, height: rect.height*s)
        if abs(area.width - full.width*k) <= 1.01 && abs(area.height - full.height*k) <= 1.01 &&
            surface.insetBy(dx: -tolerance, dy: -tolerance).contains(area) {
            candidates.append(surface.intersection(area))
        }
    }
    guard candidates.count == 1, let r = candidates.first else { return nil }
    let x = r.width/full.width, y = r.height/full.height
    let x0 = ceil(r.minX + crop.minX*x), y0 = ceil(r.minY + crop.minY*y)
    let w = floor(r.minX + crop.maxX*x)-x0, h = floor(r.minY + crop.maxY*y)-y0
    guard min(w,h) >= 1 else { return nil }
    return CGRect(x: x0, y: y0, width: w, height: h)
}
