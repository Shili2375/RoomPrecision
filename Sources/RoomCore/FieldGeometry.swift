import Foundation

public extension Point {
    var components: [Double] { [x, y, z] }
    var finite: Bool { components.allSatisfy { $0.isFinite && abs($0) < 10_000 } }
    func dot(_ p: Point) -> Double { x*p.x + y*p.y + z*p.z }
    func cross(_ p: Point) -> Point { Point(y*p.z-z*p.y, z*p.x-x*p.z, x*p.y-y*p.x) }
    var norm: Double { sqrt(dot(self)) }
    var unit: Point? { norm > 1e-9 && finite ? self / norm : nil }
    static func + (a: Point, b: Point) -> Point { Point(a.x+b.x, a.y+b.y, a.z+b.z) }
    static func - (a: Point, b: Point) -> Point { Point(a.x-b.x, a.y-b.y, a.z-b.z) }
    static func * (a: Point, b: Double) -> Point { Point(a.x*b, a.y*b, a.z*b) }
    static func / (a: Point, b: Double) -> Point { a * (1/b) }
}

public struct FieldPlane: Codable, Sendable {
    public let origin: Point
    public let normal: Point
    public let sampleCount: Int
    public let p95ResidualMM: Double

    public init?(origin: Point, surfaceNormal: Point) {
        guard origin.finite, let normalized = surfaceNormal.unit else { return nil }
        self.init(origin: origin, normal: normalized, sampleCount: 1, p95ResidualMM: 0)
    }

    init(origin: Point, normal: Point, sampleCount: Int, p95ResidualMM: Double) {
        self.origin = origin
        self.normal = normal
        self.sampleCount = sampleCount
        self.p95ResidualMM = p95ResidualMM
    }

    public func intersection(rayOrigin: Point, direction: Point) -> Point? {
        let denominator = normal.dot(direction)
        guard abs(denominator) > 0.12 else { return nil }
        let t = normal.dot(origin - rayOrigin) / denominator
        guard t.isFinite, t > 0 else { return nil }
        return rayOrigin + direction*t
    }
}

public enum FieldGeometry {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case point, distance, axisDistance = "axis_distance", planeDistance = "plane_distance", angle, area
        case objectExtent = "object_extent", featurePosition = "feature_position"
        case horizontalDistance = "horizontal_distance", verticalDistance = "vertical_distance"
        case polylineDistance = "polyline_distance"

        public var count: Int {
            switch self {
            case .point, .objectExtent, .featurePosition: return 1
            case .distance, .axisDistance, .planeDistance, .horizontalDistance, .verticalDistance, .polylineDistance: return 2
            case .angle, .area: return 3
            }
        }

        public func accepts(_ points: Int) -> Bool {
            switch self {
            case .polylineDistance, .area: return (count...FieldGeometry.maximumSelection).contains(points)
            default: return count == points
            }
        }
    }

    public static let maximumSelection = 12

    public static func measure(_ kind: Kind, points: [Point], normals: [Point?] = [], axis: TwinAxis = .x) throws -> Double {
        guard kind.accepts(points.count), points.allSatisfy(\.finite) else { throw RoomError.invalid("测点数量或坐标无效") }
        let delta = points.count > 1 ? points[1]-points[0] : Point(0, 0, 0)
        let value: Double
        switch kind {
        case .point, .objectExtent, .featurePosition:
            throw RoomError.invalid("此记录需要选点或输入独立量具读数")
        case .distance: value = delta.norm * 1000
        case .horizontalDistance: value = hypot(delta.x, delta.z) * 1000
        case .verticalDistance: value = abs(delta.y) * 1000
        case .polylineDistance:
            let segments = zip(points, points.dropFirst()).map { ($0.1-$0.0).norm }
            guard segments.allSatisfy({ $0 > 1e-6 }) else { throw RoomError.invalid("相邻测点重复") }
            value = segments.reduce(0, +) * 1000
        case .axisDistance: value = abs(axis.value(delta)) * 1000
        case .planeDistance:
            guard normals.count >= 2, let a = normals[0]?.unit, let b = normals[1]?.unit,
                  abs(a.dot(b)) >= cos(Double.pi/90) else { throw RoomError.invalid("需要两个近似平行且具有法向的参考面") }
            value = abs(delta.dot(a)) * 1000
        case .angle:
            guard let a = (points[0]-points[1]).unit, let b = (points[2]-points[1]).unit else {
                throw RoomError.invalid("角度需要三个不同的点")
            }
            value = acos(min(1, max(-1, a.dot(b)))) * 180 / .pi
        case .area:
            value = try polygonArea(points)
        }
        guard value.isFinite, value >= 0 else { throw RoomError.invalid("测量结果超出范围") }
        return value
    }

    private static func polygonArea(_ points: [Point]) throws -> Double {
        let local = points.map { $0-points[0] }
        let size = local.count
        let vectors = local.indices.map { local[($0+1)%size]-local[$0] }
        guard vectors.allSatisfy({ $0.norm > 1e-6 }), let tangent = vectors[0].unit else {
            throw RoomError.invalid("区域边界含重复顶点")
        }
        let areaVector = local.indices.reduce(Point(0, 0, 0)) { $0 + local[$1].cross(local[($1+1)%size]) }
        let length = areaVector.norm
        guard length > 1e-10 else { throw RoomError.invalid("区域共线、交叠或面积不足") }
        let normal = areaVector / length
        guard local.allSatisfy({ abs($0.dot(normal)) <= 0.005 }) else { throw RoomError.invalid("区域点不在同一平面") }
        let bitangent = normal.cross(tangent)
        let planar = local.map { SIMD2($0.dot(tangent), $0.dot(bitangent)) }
        for i in 0..<size {
            for j in (i+1)..<size where (i+1)%size != j && (j+1)%size != i {
                if intersects(planar[i], planar[(i+1)%size], planar[j], planar[(j+1)%size]) {
                    throw RoomError.invalid("区域边界自交，请按周边顺序选点")
                }
            }
        }
        return length * 500_000
    }

    private static func intersects(_ a: SIMD2<Double>, _ b: SIMD2<Double>, _ c: SIMD2<Double>, _ d: SIMD2<Double>) -> Bool {
        func side(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Int {
            let v = q-p, w = r-p
            let cross = v.x*w.y-v.y*w.x
            return cross > 1e-10 ? 1 : cross < -1e-10 ? -1 : 0
        }
        func onSegment(_ p: SIMD2<Double>, _ q: SIMD2<Double>, _ r: SIMD2<Double>) -> Bool {
            (min(p.x, q.x)-1e-7...max(p.x, q.x)+1e-7).contains(r.x)
                && (min(p.y, q.y)-1e-7...max(p.y, q.y)+1e-7).contains(r.y)
        }
        let ac = side(a, b, c), ad = side(a, b, d), ca = side(c, d, a), cb = side(c, d, b)
        return ac*ad < 0 && ca*cb < 0 || ac == 0 && onSegment(a, b, c) || ad == 0 && onSegment(a, b, d) ||
            ca == 0 && onSegment(c, d, a) || cb == 0 && onSegment(c, d, b)
    }

    public static func fitPlane(_ points: [Point]) throws -> FieldPlane {
        guard (12...8192).contains(points.count), points.allSatisfy(\.finite) else {
            throw RoomError.invalid("平面拟合的有效样本不足")
        }
        var kept: [Point] = []
        if let initial = try? leastSquaresPlane(points) {
            let distances = points.map { abs(($0-initial.origin).dot(initial.normal)) }
            let cutoff = min(0.018, max(0.003, median(distances) * 3))
            kept = zip(points, distances).compactMap { $0.1 <= cutoff ? $0.0 : nil }
        }
        if kept.count < 12 || kept.count*10 < points.count*7 {
            kept = planeConsensus(points)
        }
        guard kept.count >= 12, kept.count * 10 >= points.count * 7 else {
            throw RoomError.invalid("深度样本跨越多个表面")
        }
        let refined = try leastSquaresPlane(kept)
        let sorted = kept.map { abs(($0-refined.origin).dot(refined.normal)) * 1000 }.sorted()
        return FieldPlane(origin: refined.origin, normal: refined.normal, sampleCount: kept.count,
                          p95ResidualMM: sorted[min(sorted.count-1, Int(Double(sorted.count)*0.95))])
    }

    /// Bounded deterministic RANSAC fallback for isolated occlusion samples.
    private static func planeConsensus(_ points: [Point]) -> [Point] {
        var state: UInt64 = 13
        func index() -> Int {
            state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
            return Int((state >> 32) % UInt64(points.count))
        }
        var best: [Point] = []
        var bestError = Double.infinity
        for _ in 0..<80 {
            let a = points[index()], b = points[index()], c = points[index()]
            let area = (b-a).cross(c-a)
            guard area.norm > 1e-5, let normal = area.unit else { continue }
            var inliers: [Point] = []
            var error = 0.0
            for point in points {
                let residual = abs((point-a).dot(normal))
                if residual <= 0.008 {
                    inliers.append(point)
                    error += residual
                }
            }
            if inliers.count > best.count || inliers.count == best.count && error < bestError {
                best = inliers
                bestError = error
            }
        }
        return best
    }

    private static func leastSquaresPlane(_ points: [Point]) throws -> FieldPlane {
        let center = points.reduce(Point(0, 0, 0), +) / Double(points.count)
        var covariance = Array(repeating: Array(repeating: 0.0, count: 3), count: 3)
        for p in points {
            let d = (p-center).components
            for i in 0..<3 { for j in 0..<3 { covariance[i][j] += d[i]*d[j] / Double(points.count) } }
        }
        var basis = [[1.0, 0, 0], [0, 1, 0], [0, 0, 1]]
        for _ in 0..<24 {
            let pairs = [(0, 1), (0, 2), (1, 2)]
            guard let (i, j) = pairs.max(by: { abs(covariance[$0.0][$0.1]) < abs(covariance[$1.0][$1.1]) }),
                  abs(covariance[i][j]) > 1e-13 else { break }
            let angle = atan2(2*covariance[i][j], covariance[j][j]-covariance[i][i])/2
            let c = cos(angle), s = sin(angle)
            for k in 0..<3 {
                let a = covariance[k][i], b = covariance[k][j]
                covariance[k][i] = c*a-s*b
                covariance[k][j] = s*a+c*b
                let u = basis[k][i], v = basis[k][j]
                basis[k][i] = c*u-s*v
                basis[k][j] = s*u+c*v
            }
            for k in 0..<3 {
                let a = covariance[i][k], b = covariance[j][k]
                covariance[i][k] = c*a-s*b
                covariance[j][k] = s*a+c*b
            }
        }
        let order = (0..<3).sorted { covariance[$0][$0] < covariance[$1][$1] }
        let n = order[0]
        guard covariance[order[1]][order[1]] >= 2.5e-6,
              let normal = Point(basis[0][n], basis[1][n], basis[2][n]).unit else {
            throw RoomError.invalid("平面样本缺少二维覆盖")
        }
        return FieldPlane(origin: center, normal: normal, sampleCount: points.count, p95ResidualMM: 0)
    }

    public static func edge(_ a: FieldPlane, _ b: FieldPlane) -> (point: Point, direction: Point)? {
        let cross = a.normal.cross(b.normal)
        guard cross.norm > 0.17, let direction = cross.unit else { return nil }
        let p = (b.normal.cross(cross)*a.normal.dot(a.origin) + cross.cross(a.normal)*b.normal.dot(b.origin)) / cross.dot(cross)
        return (p, direction)
    }

    public static func corner(_ a: FieldPlane, _ b: FieldPlane, _ c: FieldPlane) -> Point? {
        guard let line = edge(a, b) else { return nil }
        let dot = c.normal.dot(line.direction)
        guard abs(dot) > 0.17 else { return nil }
        return line.point + line.direction * (c.normal.dot(c.origin-line.point)/dot)
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let i = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[i-1] + sorted[i])/2 : sorted[i]
    }
}

public struct StaticSurvey: Sendable {
    public struct Result: Codable, Sendable {
        public let point: Point
        public let normal: Point
        public let frames: Int
        public let sampleCount: Int
        public let repeatabilityMM: Double
        public let planeP95MM: Double
        public let absoluteUncertaintyMM: Double?
    }

    public let desiredFrames = 9
    public private(set) var sampleFrames = 0
    public private(set) var rejectedFrames = 0
    private var origin: Point?
    private var direction: Point?
    private var patches: [[Point]] = []
    private var estimates: [Point] = []

    public init() {}

    public mutating func add(camera: Point, ray: Point, patch: [Point]) -> Bool {
        guard sampleFrames < desiredFrames, camera.finite, let normalRay = ray.unit else { return false }
        if let origin, let direction,
           (camera-origin).norm > 0.006 || direction.dot(normalRay) < cos(Double.pi/225) {
            rejectedFrames += 1
            return false
        }
        guard (12...256).contains(patch.count), let plane = try? FieldGeometry.fitPlane(patch),
              plane.p95ResidualMM <= 12, let reference = plane.intersection(rayOrigin: camera, direction: normalRay) else {
            rejectedFrames += 1
            return false
        }
        if let first = estimates.first, (reference-first).norm > 0.03 {
            rejectedFrames += 1
            return false
        }
        if origin == nil { origin = camera; direction = normalRay }
        patches.append(patch)
        estimates.append(reference)
        sampleFrames += 1
        return true
    }

    public func result() throws -> Result {
        guard sampleFrames == desiredFrames, let origin, let direction else { throw RoomError.invalid("静态有效帧不足") }
        let plane = try FieldGeometry.fitPlane(patches.flatMap { $0 })
        guard let point = plane.intersection(rayOrigin: origin, direction: direction),
              plane.p95ResidualMM <= 12 else { throw RoomError.invalid("静态拟合质量不足") }
        let depths = estimates.map { ($0-origin).dot(direction) }
        let repeatability = ((depths.max() ?? 0) - (depths.min() ?? 0)) * 1000
        guard repeatability <= 20 else { throw RoomError.invalid("重复极差过大，请补测") }
        let normal = plane.normal.dot(direction) > 0 ? plane.normal * -1 : plane.normal
        return Result(point: point, normal: normal, frames: sampleFrames, sampleCount: plane.sampleCount,
                      repeatabilityMM: repeatability, planeP95MM: plane.p95ResidualMM, absoluteUncertaintyMM: nil)
    }
}
