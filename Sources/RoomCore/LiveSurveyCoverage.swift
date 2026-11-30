import Foundation

/// Running footprint of accepted depth observations. Total room extent is unknown.
public struct LiveSurveyCoverage: Sendable {
    public struct Preview: Sendable {
        public let cells: [SIMD2<Double>]
        public let camera: SIMD2<Double>
        public let direction: SIMD2<Double>
        public let count: Int
    }

    private let capacity: Int
    private let cellM: Double
    private var occupied: Set<SIMD2<Int>> = []

    public init(cellM: Double = 0.25, capacity: Int = 10_000) {
        self.cellM = cellM.isFinite && cellM > 0.01 ? cellM : 0.25
        self.capacity = max(1, capacity)
    }

    public mutating func observe(_ point: Point) {
        guard point.finite, occupied.count < capacity,
              let x = Int(exactly: floor(point.x/cellM)),
              let z = Int(exactly: floor(point.z/cellM)) else { return }
        occupied.insert(SIMD2(x, z))
    }

    public func preview(camera: Point, bearing: Point, radiusM: Double = 4) -> Preview {
        let origin = SIMD2(camera.x, camera.z)
        let radius = max(0.1, radiusM.isFinite ? radiusM : 4)
        let nearby = occupied.compactMap { key -> SIMD2<Double>? in
            let delta = SIMD2((Double(key.x)+0.5)*cellM, (Double(key.y)+0.5)*cellM) - origin
            return max(abs(delta.x), abs(delta.y)) <= radius ? delta/(2*radius) + SIMD2(0.5, 0.5) : nil
        }
        let length = hypot(bearing.x, bearing.z)
        let direction = length > 0.05 ? SIMD2(bearing.x/length, bearing.z/length) : SIMD2<Double>(0, 0)
        return Preview(cells: nearby, camera: SIMD2(0.5, 0.5), direction: direction, count: occupied.count)
    }
}
