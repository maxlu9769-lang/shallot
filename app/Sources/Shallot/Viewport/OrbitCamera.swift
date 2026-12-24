import CoreGraphics
import simd

/// Turntable camera. World is Z-up millimetres with the plate corner at the
/// origin; azimuth 0 looks from the front of the printer towards the back.
struct OrbitCamera: Equatable {
    var target = SIMD3<Double>(128, 128, 0)
    var azimuth = -0.55
    var elevation = 0.62
    var distance = 620.0

    static let fieldOfView = 30.0 * .pi / 180

    /// Unit vector from the target to the eye.
    var toEye: SIMD3<Double> {
        SIMD3(sin(azimuth) * cos(elevation), -cos(azimuth) * cos(elevation), sin(elevation))
    }
    var eye: SIMD3<Double> { target + toEye * distance }
    var right: SIMD3<Double> { SIMD3(cos(azimuth), sin(azimuth), 0) }
    var up: SIMD3<Double> { simd_cross(toEye, right) }

    var view: simd_double4x4 {
        let z = toEye, x = right, y = up, e = eye
        return simd_double4x4(columns: (SIMD4(x.x, y.x, z.x, 0), SIMD4(x.y, y.y, z.y, 0), SIMD4(x.z, y.z, z.z, 0),
                                        SIMD4(-simd_dot(x, e), -simd_dot(y, e), -simd_dot(z, e), 1)))
    }

    /// Millimetres covered by one point at the target's distance.
    func millimetresPerPoint(height: Double) -> Double { 2 * distance * tan(Self.fieldOfView / 2) / max(1, height) }

    // MARK: Navigation; every gesture keeps the scene under the finger

    mutating func orbit(by delta: CGSize) {
        azimuth -= Double(delta.width) * 0.0065
        elevation = min(1.5533, max(-1.2, elevation + Double(delta.height) * 0.0065))
    }

    mutating func pan(by delta: CGSize, height: Double) {
        let scale = millimetresPerPoint(height: height)
        target -= right * Double(delta.width) * scale
        target += up * Double(delta.height) * scale
        target = simd_clamp(target, SIMD3(repeating: -600), SIMD3(repeating: 900))
    }

    /// Zooms towards the world point `anchor`, which stays where it is on screen.
    mutating func zoom(by factor: Double, towards anchor: SIMD3<Double>?) {
        let next = min(3000, max(15, distance / factor))
        if let anchor { target = anchor + (target - anchor) * (next / distance) }
        distance = next
    }

    enum Direction: CaseIterable { case perspective, top, front, left, right, back }

    /// Fits `bounds` into the free part of the view.
    static func framing(_ bounds: Bounds, direction: Direction, in projection: Projection) -> OrbitCamera {
        var camera = OrbitCamera()
        switch direction {
        case .perspective: break
        case .top: camera.azimuth = 0; camera.elevation = 1.5533
        case .front: camera.azimuth = 0; camera.elevation = 0
        case .back: camera.azimuth = .pi; camera.elevation = 0
        case .left: camera.azimuth = -.pi / 2; camera.elevation = 0
        case .right: camera.azimuth = .pi / 2; camera.elevation = 0
        }
        camera.target = bounds.center
        camera.fit(bounds, in: projection)
        return camera
    }

    mutating func fit(_ bounds: Bounds, in projection: Projection) {
        let slope = projection.freeSlope
        var needed = 20.0
        for corner in 0..<8 {
            let p = SIMD3(corner & 1 == 0 ? bounds.min.x : bounds.max.x, corner & 2 == 0 ? bounds.min.y : bounds.max.y, corner & 4 == 0 ? bounds.min.z : bounds.max.z) - target
            let depth = simd_dot(p, toEye)
            needed = max(needed, depth + abs(simd_dot(p, up)) / slope.y, depth + abs(simd_dot(p, right)) / slope.x)
        }
        distance = min(3000, needed * 1.12)
    }

    /// Shortest-way interpolation for animated view changes.
    func interpolated(to other: OrbitCamera, _ t: Double) -> OrbitCamera {
        var turn = (other.azimuth - azimuth).truncatingRemainder(dividingBy: 2 * .pi)
        if turn > .pi { turn -= 2 * .pi } else if turn < -.pi { turn += 2 * .pi }
        var result = self
        result.target += (other.target - target) * t
        result.azimuth += turn * t
        result.elevation += (other.elevation - elevation) * t
        result.distance *= pow(other.distance / distance, t)
        return result
    }
}

/// Camera plus view geometry: everything needed to go between points on the
/// screen and rays in the world. Drawing and picking share it, so what is
/// touched is always what is seen.
struct Projection {
    var camera: OrbitCamera
    var size: CGSize
    /// Area covered by bars and panels; the scene is centred in the rest.
    var insets: (top: Double, left: Double, bottom: Double, right: Double) = (0, 0, 0, 0)
    let matrix: simd_double4x4
    let inverse: simd_double4x4

    init(camera: OrbitCamera, size: CGSize, insets: (top: Double, left: Double, bottom: Double, right: Double) = (0, 0, 0, 0)) {
        self.camera = camera
        self.size = size
        self.insets = insets
        let width = max(1, Double(size.width)), height = max(1, Double(size.height))
        let near = max(1, camera.distance * 0.02), far = camera.distance + 3000
        let f = 1 / tan(OrbitCamera.fieldOfView / 2)
        let shiftX = (insets.left - insets.right) / width, shiftY = (insets.bottom - insets.top) / height
        let projection = simd_double4x4(columns: (SIMD4(f * height / width, 0, 0, 0), SIMD4(0, f, 0, 0),
                                                  SIMD4(-shiftX, -shiftY, far / (near - far), -1), SIMD4(0, 0, near * far / (near - far), 0)))
        matrix = projection * camera.view
        inverse = matrix.inverse
    }

    /// Tangent of the half opening angle of the unobstructed area.
    var freeSlope: SIMD2<Double> {
        let height = max(1, Double(size.height)), half = tan(OrbitCamera.fieldOfView / 2)
        let free = SIMD2(Double(size.width) - insets.left - insets.right, height - insets.top - insets.bottom)
        return simd_max(free / height, SIMD2(repeating: 0.2)) * half
    }

    func ray(through point: CGPoint) -> Ray {
        let x = 2 * Double(point.x) / max(1, Double(size.width)) - 1, y = 1 - 2 * Double(point.y) / max(1, Double(size.height))
        let far = inverse.apply(SIMD3(x, y, 1))
        return Ray(origin: camera.eye, direction: simd_normalize(far - camera.eye))
    }

    /// Screen position of a world point; nil behind the camera.
    func point(_ world: SIMD3<Double>) -> CGPoint? {
        let clip = matrix * SIMD4(world, 1)
        guard clip.w > 0 else { return nil }
        return CGPoint(x: (clip.x / clip.w + 1) / 2 * Double(size.width), y: (1 - clip.y / clip.w) / 2 * Double(size.height))
    }

    /// Millimetres per point at a world position, for handles of constant size.
    func millimetresPerPoint(at world: SIMD3<Double>) -> Double {
        let depth = max(1, simd_dot(camera.eye - world, camera.toEye))
        return 2 * depth * tan(OrbitCamera.fieldOfView / 2) / max(1, Double(size.height))
    }
}
