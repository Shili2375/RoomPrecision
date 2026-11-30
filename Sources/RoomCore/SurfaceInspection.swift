import Foundation

public enum SurfaceInspection {
    public static func range(of model: SurfaceModel, along axis: TwinAxis) -> ClosedRange<Double> {
        let first = axis.value(model.yUp(model.vertices[0]))
        var low = first, high = first
        for vertex in model.vertices.dropFirst() {
            let value = axis.value(model.yUp(vertex))
            low = min(low, value)
            high = max(high, value)
        }
        return low...high
    }

    /// Clips real triangles at the chosen boundaries and preserves their
    /// classifications. The clipped edge is left open for inspection.
    public static func clip(_ model: SurfaceModel, along axis: TwinAxis,
                            lowerM: Double, upperM: Double) throws -> SurfaceModel {
        guard lowerM.isFinite, upperM.isFinite, lowerM <= upperM else {
            throw RoomError.invalid("裁剪范围无效")
        }
        let canonical = try SurfaceModel(vertices: model.vertices.map { model.yUp($0) }, triangles: model.triangles, note: model.note)
        let extent = range(of: canonical, along: axis)
        guard lowerM <= extent.upperBound, upperM >= extent.lowerBound else { throw RoomError.invalid("裁剪范围没有观测几何") }
        if !canonical.isMesh {
            let vertices = canonical.vertices.filter { (lowerM...upperM).contains(axis.value($0)) }
            return try SurfaceModel(vertices: vertices, triangles: [], note: "视图裁剪 · 米制 Y-up")
        }
        let bottom = lowerM > extent.lowerBound ? try halfspace(canonical, axis: axis, at: lowerM, keepGreater: true) : canonical
        return upperM < extent.upperBound ? try halfspace(bottom, axis: axis, at: upperM, keepGreater: false) : bottom
    }

    private struct Edge: Hashable {
        let first: UInt32
        let second: UInt32

        init(_ a: UInt32, _ b: UInt32) { first = min(a, b); second = max(a, b) }
    }

    private static func halfspace(_ model: SurfaceModel, axis: TwinAxis, at value: Double, keepGreater: Bool) throws -> SurfaceModel {
        var vertices: [Point] = []
        var triangles: [SurfaceTriangle] = []
        var original: [UInt32: UInt32] = [:]
        var intersections: [Edge: UInt32] = [:]
        let distances = model.vertices.map { axis.value($0)-value }
        let sign = keepGreater ? 1.0 : -1.0

        func use(_ index: UInt32) -> UInt32 {
            if let prior = original[index] { return prior }
            let current = UInt32(vertices.count)
            vertices.append(model.vertices[Int(index)])
            original[index] = current
            return current
        }

        func cross(_ a: UInt32, _ b: UInt32) -> UInt32 {
            let key = Edge(a, b)
            if let prior = intersections[key] { return prior }
            let da = distances[Int(key.first)], db = distances[Int(key.second)]
            if da == 0 { return use(key.first) }
            if db == 0 { return use(key.second) }
            let p = model.vertices[Int(key.first)], q = model.vertices[Int(key.second)]
            var cut = p + (q-p)*(da/(da-db))
            switch axis {
            case .x: cut.x = value
            case .y: cut.y = value
            case .z: cut.z = value
            }
            let current = UInt32(vertices.count)
            vertices.append(cut)
            intersections[key] = current
            return current
        }

        for f in model.triangles {
            let polygon = [f.a, f.b, f.c]
            var output: [UInt32] = []
            var prev = f.c
            var wasInside = distances[Int(prev)]*sign >= 0
            for i in polygon {
                let inside = distances[Int(i)]*sign >= 0
                if wasInside != inside { output.append(cross(prev, i)) }
                if inside { output.append(use(i)) }
                prev = i
                wasInside = inside
            }
            if output.count >= 3 {
                for i in 1..<(output.count-1) {
                    let a = output[0], b = output[i], c = output[i+1]
                    let u = vertices[Int(b)]-vertices[Int(a)], v = vertices[Int(c)]-vertices[Int(a)]
                    if u.cross(v).norm > 1e-12 {
                        triangles.append(SurfaceTriangle(a, b, c, classification: f.classification))
                    }
                }
            }
            guard vertices.count <= 1_000_000, triangles.count <= 2_000_000 else {
                throw RoomError.invalid("裁剪结果超出预览容量")
            }
        }
        guard !triangles.isEmpty else { throw RoomError.invalid("裁剪范围没有可显示的三角面") }
        return try SurfaceModel(vertices: vertices, triangles: triangles, note: "视图裁剪 · 保留原有三角面类别与开放截面")
    }
}
