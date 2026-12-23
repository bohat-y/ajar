import CoreGraphics
import Foundation

// Fixed references for the 520 x 360 pt view and the full 640 x 400 pt grid.
// Do not generate the test input with the transform under test.
struct DragCheck {
    struct Step {
        let phase: Input.Phase
        let view, source: CGPoint

        init(_ phase: Input.Phase, _ x: CGFloat, _ y: CGFloat, _ sx: CGFloat, _ sy: CGFloat) {
            self.phase = phase
            view = CGPoint(x: x, y: y)
            source = CGPoint(x: sx, y: sy)
        }
    }

    static let angle = CGFloat.pi / 18
    static let countdown = 2.0
    static let hold = 1.2
    static let labels = ["Tile 2", "Tile 7", "Center", "Tile 34", "Tile 39", "Release"]
    static let steps = [
        Step(.down, 139.411808, 42.931378, 152, 72),
        Step(.drag, 420.196064, 92.441218, 552, 72),
        Step(.drag, 260, 180, 352, 232),
        Step(.drag, 99.803936, 267.558782, 152, 392),
        Step(.drag, 380.588192, 317.068622, 552, 392),
        Step(.up, 380.588192, 317.068622, 552, 392)
    ]

    // Only four aggregate values come back from Metal. No image leaves the GPU.
    struct Observation {
        let sums: SIMD4<Float> // pink x sum, y sum, count, cyan count
        let pixelsPerPoint: CGFloat
    }

    static func returnedError(step: Step, backing: CGFloat, observation: Observation,
                              fit: Fit, expectedAngle: CGFloat) -> CGFloat? {
        let v = observation.sums, d = observation.pixelsPerPoint
        guard d > 0, backing > 0, fit.angle == expectedAngle, fit.view == CGSize(width: 520, height: 360),
              fit.source == grid.size, CGFloat(v.z) / (d*d) >= 50 else { return nil }
        let cyanArea = CGFloat(v.w) / (d*d)
        guard step.phase == .up ? cyanArea < 2 : cyanArea >= 40 else { return nil }
        let x = CGFloat(v.x/v.z)/d, y = CGFloat(v.y/v.z)/d
        return hypot(x-step.view.x, y-step.view.y)*backing/fit.scale
    }

    static func errors(step: Step, marker: CGPoint, backing: CGFloat,
                       observation: Observation, fit: Fit) -> (source: CGFloat, returned: CGFloat)? {
        guard let returned = returnedError(step: step,backing: backing,observation: observation,
                                           fit: fit,expectedAngle: angle) else { return nil }
        return (hypot(marker.x-step.source.x,marker.y-step.source.y)*backing,returned)
    }
}
