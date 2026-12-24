import CoreGraphics
import Metal
import simd

/// A grip next to the selection that a finger can drag.
enum Handle: Equatable {
    case move(axis: Int)
    case rotate(axis: Int)
    /// Corner 0...3, counter-clockwise from the front left; scales evenly.
    case resize(corner: Int)
    case stretch(axis: Int)
}

/// Builds, places and hit-tests the handles of the current tool. Sizes are
/// constant on screen so they stay touchable at any zoom.
struct HandleSet {
    static let touchRadius: CGFloat = 26

    var handles: [Handle]
    var bounds: Bounds
    let projection: Projection

    static let axes: [SIMD3<Double>] = [SIMD3(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
    static let colors: [SIMD4<Float>] = [SIMD4(1.0, 0.27, 0.23, 1), SIMD4(0.20, 0.78, 0.35, 1), SIMD4(0.04, 0.52, 1.0, 1)]
    private static let knob = SIMD4<Float>(1, 1, 1, 1)

    init(tool: EditTool, bounds: Bounds, stretchable: Bool, projection: Projection) {
        self.bounds = bounds
        self.projection = projection
        switch tool {
        case .move: handles = (0..<3).map { .move(axis: $0) }
        case .rotate: handles = (0..<3).map { .rotate(axis: $0) }
        case .scale: handles = (0..<4).map { .resize(corner: $0) } + (stretchable ? (0..<3).map { .stretch(axis: $0) } : [])
        case .layFlat, .paint: handles = []
        }
    }

    /// Millimetres of one point near the selection.
    private var unit: Double { projection.millimetresPerPoint(at: bounds.center) }

    var ringRadius: Double { max(simd_length(bounds.size) / 2 + 10 * unit, 62 * unit) }

    /// Where a handle sits; for rings, their centre.
    func anchor(_ handle: Handle) -> SIMD3<Double> {
        switch handle {
        case .move(let axis), .stretch(let axis):
            var p = bounds.center
            p[axis] = bounds.max[axis] + 16 * unit
            // Next to the side handles of a small object there must be room for a finger.
            if case .stretch = handle { p[axis] = max(p[axis], bounds.center[axis] + (axis == 2 ? 44 : 62) * unit) }
            if axis != 2 { p.z = bounds.min.z }
            return p
        case .rotate: return bounds.center
        case .resize(let corner):
            let half = simd_max(bounds.size / 2 + 8 * unit, SIMD3(repeating: 30 * unit))
            return SIMD3(bounds.center.x + (corner == 1 || corner == 2 ? half.x : -half.x), bounds.center.y + (corner >= 2 ? half.y : -half.y), bounds.min.z)
        }
    }

    /// Corner of the object itself, which stays in place while the opposite one is dragged.
    func corner(_ index: Int) -> SIMD3<Double> {
        SIMD3(index == 1 || index == 2 ? bounds.max.x : bounds.min.x, index >= 2 ? bounds.max.y : bounds.min.y, bounds.min.z)
    }

    // MARK: Picking

    func hit(_ point: CGPoint) -> Handle? {
        var best: (handle: Handle, distance: CGFloat)?
        for handle in handles {
            guard let distance = distance(from: point, to: handle), distance < Self.touchRadius else { continue }
            if best == nil || distance < best!.distance { best = (handle, distance) }
        }
        return best?.handle
    }

    private func distance(from point: CGPoint, to handle: Handle) -> CGFloat? {
        switch handle {
        case .move(let axis):
            let start = anchor(handle)
            guard let a = projection.point(start), let b = projection.point(start + Self.axes[axis] * 52 * unit) else { return nil }
            return Self.distance(point, a, b)
        case .rotate(let axis):
            var nearest: CGFloat?
            for step in 0..<72 {
                guard let p = projection.point(ringPoint(axis, Double(step) / 72 * 2 * .pi)) else { continue }
                let d = hypot(p.x - point.x, p.y - point.y)
                if nearest == nil || d < nearest! { nearest = d }
            }
            return nearest
        case .resize, .stretch:
            guard let p = projection.point(anchor(handle)) else { return nil }
            return hypot(p.x - point.x, p.y - point.y)
        }
    }

    private static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let t = min(1, max(0, ((p.x - a.x) * dx + (p.y - a.y) * dy) / max(0.01, dx * dx + dy * dy)))
        return hypot(p.x - a.x - dx * t, p.y - a.y - dy * t)
    }

    func ringPoint(_ axis: Int, _ angle: Double) -> SIMD3<Double> {
        let u = Self.axes[(axis + 1) % 3], v = Self.axes[(axis + 2) % 3]
        return bounds.center + (u * cos(angle) + v * sin(angle)) * ringRadius
    }

    // MARK: Drawing

    func items(active: Handle?, builder: HandleMeshes) -> [SceneItem] {
        handles.flatMap { handle -> [SceneItem] in
            // While one handle is dragged the others step back.
            if let active, active != handle { return [] }
            switch handle {
            case .move(let axis):
                let place = simd_double4x4.translation(anchor(handle)) * Self.pointing(axis) * .scale(SIMD3(repeating: 52 * unit))
                return [SceneItem(mesh: builder.arrow, model: simd_float4x4(place), color: Self.colors[axis], flat: true)]
            case .rotate(let axis):
                guard let ring = builder.ring(radius: ringRadius, thickness: (active == handle ? 2.6 : 1.7) * unit) else { return [] }
                let place = simd_double4x4.translation(bounds.center) * Self.pointing(axis)
                return [SceneItem(mesh: ring, model: simd_float4x4(place), color: Self.colors[axis], flat: true)]
            case .resize:
                return knob(at: anchor(handle), color: SIMD4(0.04, 0.52, 1.0, 1), mesh: builder.ball, radius: 8.5)
            case .stretch(let axis):
                return knob(at: anchor(handle), color: Self.colors[axis], mesh: builder.cube, radius: 7)
            }
        }
    }

    /// A white-rimmed grip that reads on light and dark models.
    private func knob(at point: SIMD3<Double>, color: SIMD4<Float>, mesh: MTLMesh, radius: Double) -> [SceneItem] {
        func item(_ r: Double, _ c: SIMD4<Float>) -> SceneItem {
            SceneItem(mesh: mesh, model: simd_float4x4(.translation(point) * .scale(SIMD3(repeating: r * unit))), color: c, flat: true)
        }
        return [item(radius + 2.2, Self.knob), item(radius, color)]
    }

    /// Turns +Z onto an axis.
    private static func pointing(_ axis: Int) -> simd_double4x4 {
        switch axis {
        case 0: .rotation(.pi / 2, axis: SIMD3(0, 1, 0))
        case 1: .rotation(-.pi / 2, axis: SIMD3(1, 0, 0))
        default: matrix_identity_double4x4
        }
    }
}

/// Unit meshes for the handles.
final class HandleMeshes {
    let arrow, ball, cube: MTLMesh
    private let make: ([SIMD3<Float>], [UInt32]) -> MTLMesh?
    private var ringCache: (Double, Double, MTLMesh)?

    init?(_ renderer: SceneRenderer) {
        make = { points, indices in
            var packed: [Float] = []
            packed.reserveCapacity(points.count * 3)
            for p in points { packed += [p.x, p.y, p.z] }
            return packed.withUnsafeBytes { v in indices.withUnsafeBytes { i in renderer.makeMesh(vertices: v, indices: i) } }
        }
        guard let arrow = Self.lathe([(0.030, 0), (0.030, 0.66), (0.115, 0.66), (0, 1)], make),
              let ball = Self.lathe((0...10).map { let a = Float($0) / 10 * .pi; return (sin(a), -cos(a)) }, make),
              let cube = make([SIMD3(-1, -1, -1), SIMD3(1, -1, -1), SIMD3(1, 1, -1), SIMD3(-1, 1, -1), SIMD3(-1, -1, 1), SIMD3(1, -1, 1), SIMD3(1, 1, 1), SIMD3(-1, 1, 1)],
                              [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7, 0, 1, 5, 0, 5, 4, 1, 2, 6, 1, 6, 5, 2, 3, 7, 2, 7, 6, 3, 0, 4, 3, 4, 7]) else { return nil }
        self.arrow = arrow
        self.ball = ball
        self.cube = cube
    }

    /// Surface of revolution around Z from (radius, height) pairs.
    private static func lathe(_ profile: [(Float, Float)], _ make: ([SIMD3<Float>], [UInt32]) -> MTLMesh?) -> MTLMesh? {
        let sides = 20
        var points: [SIMD3<Float>] = [], indices: [UInt32] = []
        for (radius, height) in profile {
            for side in 0..<sides {
                let a = Float(side) / Float(sides) * 2 * .pi
                points.append(SIMD3(cos(a) * radius, sin(a) * radius, height))
            }
        }
        for row in 0..<(profile.count - 1) {
            for side in 0..<sides {
                let a = UInt32(row * sides + side), b = UInt32(row * sides + (side + 1) % sides)
                indices += [a, b, b + UInt32(sides), a, b + UInt32(sides), a + UInt32(sides)]
            }
        }
        return make(points, indices)
    }

    func ring(radius: Double, thickness: Double) -> MTLMesh? {
        if let cached = ringCache, abs(cached.0 - radius) < 1e-6, abs(cached.1 - thickness) < 1e-6 { return cached.2 }
        let around = 96, sides = 8
        var points: [SIMD3<Float>] = [], indices: [UInt32] = []
        for i in 0..<around {
            let a = Double(i) / Double(around) * 2 * .pi
            for j in 0..<sides {
                let b = Double(j) / Double(sides) * 2 * .pi
                let r = radius + cos(b) * thickness
                points.append(SIMD3(Float(cos(a) * r), Float(sin(a) * r), Float(sin(b) * thickness)))
                let n = (i + 1) % around, k = (j + 1) % sides
                let p = UInt32(i * sides + j), q = UInt32(n * sides + j), s = UInt32(n * sides + k), t = UInt32(i * sides + k)
                indices += [p, q, s, p, s, t]
            }
        }
        guard let mesh = make(points, indices) else { return nil }
        ringCache = (radius, thickness, mesh)
        return mesh
    }
}
