import Foundation
import RoomCore
import RoomPlan
import simd

struct FieldScene: Sendable {
    let mesh: SurfaceModel?
    let cloud: SurfaceModel?
    let submaps: [FieldSubmap]
    let fit: RoomResult?
    let coverage: FieldCoverage
    let reconstruction: FieldReconstruction?
    let reconstructionError: String?

    static func load(_ project: FieldProject, store: FieldStore) throws -> FieldScene {
        let mesh = try project.geometryPath.map { try store.mesh(at: $0, project: project.id) }
        let cloud = try project.cloudPath.map { try store.mesh(at: $0, project: project.id) }
        let submaps = try store.submaps(project.id)
        let source = cloud ?? mesh
        let reconstructed: FieldReconstruction?
        let reconstructionError: String?
        do {
            reconstructed = try FieldReconstruction.load(project: project, store: store)
            reconstructionError = nil
        } catch {
            reconstructed = nil
            reconstructionError = error.localizedDescription
        }
        let fit = source.flatMap { model -> RoomResult? in
            let step = max(1, (model.vertices.count + 79_999) / 80_000)
            let subset = stride(from: 0, to: model.vertices.count, by: step).map { model.vertices[$0] }
            return try? RoomFit.fit(subset)
        }
        return FieldScene(mesh: mesh, cloud: cloud, submaps: submaps, fit: fit,
                          coverage: FieldCoverage(model: source, fit: fit, submaps: submaps),
                          reconstruction: reconstructed, reconstructionError: reconstructionError)
    }

    static func submap(_ id: String, project: String, store: FieldStore) throws -> (SurfaceModel?, SurfaceModel?) {
        func checkpoint(_ name: String) throws -> SurfaceModel? {
            guard let path = try store.latestCheckpoint(project: project, submap: id, named: name) else { return nil }
            return try FieldStore.decodeMesh(Data(contentsOf: path, options: .mappedIfSafe))
        }
        return (try checkpoint("mesh.ply"), try checkpoint("cloud.ply"))
    }

    static func integrate(_ result: FieldCaptureResult, into original: FieldProject, store: FieldStore) throws -> String? {
        var updated = original
        updated.revision += 1
        updated.review = FieldReview()
        var submap = result.submap
        let statusURL = try store.projectURL(original.id, "capture/submaps/\(submap.id)/submap.json")
        let candidate = result.mesh ?? result.cloud
        var alignment: Alignment?
        var accepted: SurfaceModel?
        var acceptedCloud: SurfaceModel?
        var notice = result.notice
        if let candidate, result.uninterrupted {
            if original.geometryPath == nil {
                accepted = candidate
                acceptedCloud = result.cloud
                updated.mainSubmap = submap.id
                updated.worldFromCapture = RPContainer.identity
                submap.state = "primary"
                submap.worldFromSubmap = RPContainer.identity
                submap.reason = "主坐标采集"
            } else {
                do {
                    guard let path = original.geometryPath, let cloudPath = original.cloudPath,
                          let newCloud = result.cloud else { throw RoomError.invalid("缺少配准点云") }
                    let base = try store.mesh(at: path, project: original.id)
                    let fixedCloud = try store.mesh(at: cloudPath, project: original.id)
                    let aligned = try store.registerSupplement(newCloud, to: fixedCloud, relocalized: result.triedRelocalization,
                                                               uninterrupted: result.uninterrupted)
                    let combined = try store.mergeSupplement(base, candidate, alignment: aligned)
                    let combinedCloud = try store.mergeSupplement(fixedCloud, newCloud, alignment: aligned)
                    accepted = combined
                    acceptedCloud = combinedCloud
                    alignment = aligned
                    submap.registration = aligned
                    submap.state = "registered"
                    submap.worldFromSubmap = matrix(aligned)
                    submap.reason = "重定位与几何核验通过，已补入表面"
                } catch {
                    submap.reason = "独立子图：\(error.localizedDescription)"
                    notice = submap.reason
                }
            }
        } else if result.uninterrupted {
            submap.reason = submap.captureProfile == CaptureStartup.Profile.photographs.rawValue
                ? "照片和位姿已保存，可导出进行外部摄影测量"
                : "原始帧已保留，当前数据未达到现场预览条件"
            notice = notice ?? submap.reason
        }

        if let accepted {
            updated.geometryRevision += 1
            updated.geometryPath = try store.writeGeometry(accepted, project: original.id)
            if let acceptedCloud { updated.cloudPath = try store.writeGeometry(acceptedCloud, project: original.id) }
            if original.geometryPath == nil {
                let classified = try roomObjects(project: original.id, submap: submap.id, store: store)
                let proposals = classified.isEmpty ? TwinObjects.propose(accepted) : classified
                for item in proposals.prefix(250 - updated.objects.count) { try updated.setObject(FieldObject(item)) }
            }
        }
        let existing = Set(updated.anchors.map(\.id))
        for var a in result.anchors where !existing.contains(a.id) {
            if a.state == "unregistered", submap.worldFromSubmap != nil {
                if let alignment {
                    a.worldM = alignment.apply(a.worldM, up: .y)
                    a.normal = a.normal.map { alignment.apply($0, up: .y)-alignment.translation }
                }
                a.state = "bound"
                a.geometryRevision = updated.geometryRevision
            }
            updated.anchors.append(a)
            updated.marks.append(FieldMark(name: "现场锚点 \(updated.marks.count+1)", anchorIds: [a.id], kind: .point,
                                          note: a.staticSurvey == nil ? "" : "静态多帧拟合"))
        }
        // The submap is persisted independently so recovery can surface it even
        // if publishing the derived preview fails.
        try FieldStore.writeJSON(submap, to: statusURL)
        try store.save(updated)
        return notice
    }

    private static func matrix(_ alignment: Alignment) -> [Double] {
        let theta = alignment.yawDegrees * .pi/180
        let c = cos(theta), s = sin(theta)
        return [c, 0, s, 0, 0, 1, 0, 0, -s, 0, c, 0,
                alignment.translation.x, alignment.translation.y, alignment.translation.z, 1]
    }

    private static func roomObjects(project: String, submap: String, store: FieldStore) throws -> [TwinBox] {
        guard let file = try store.latestCheckpoint(project: project, submap: submap, named: "room_structure.json"),
              let room = try? FieldStore.readJSON(CapturedRoom.self, from: file) else { return [] }
        func bounds(_ dimensions: SIMD3<Float>, transform: simd_float4x4, name: String, kind: UInt8) -> TwinBox {
            let basis = [transform.columns.0, transform.columns.1, transform.columns.2]
            let sizes = (0..<3).map { row in
                Double((0..<3).reduce(Float(0)) { $0 + abs(basis[$1][row])*dimensions[$1] })
            }
            let p = transform.columns.3
            var b = TwinBox(name: name, classification: kind, center: Point(Double(p.x), Double(p.y), Double(p.z)),
                            size: Point(max(0.02, sizes[0]), max(0.02, sizes[1]), max(0.02, sizes[2])))
            b.provenance = "同会话 RoomPlan 候选包络"
            return b
        }
        let pairs: [([CapturedRoom.Surface], UInt8)] = [(room.walls, 1), (room.doors, 7), (room.windows, 6), (room.openings, 0)]
        var candidates: [TwinBox] = []
        for (surfaces, kind) in pairs {
            candidates += surfaces.enumerated().map { i, s in
                bounds(s.dimensions, transform: s.transform, name: "\(kind == 0 ? "开口" : TwinObjects.label(kind)) \(i+1)", kind: kind)
            }
        }
        candidates += room.objects.enumerated().map { i, o in
            let category = String(describing: o.category)
            return bounds(o.dimensions, transform: o.transform, name: "\(category) \(i+1)",
                          kind: category == "table" ? 4 : category == "chair" ? 5 : 0)
        }
        return candidates.filter { (try? $0.validate()) != nil }
    }
}
