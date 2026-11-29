import Foundation

public extension FieldStore {
    func axisConstraints(_ project: FieldProject) -> [MeasuredSegment] {
        let byId = Dictionary(uniqueKeysWithValues: project.anchors.map { ($0.id, $0) })
        return project.measurements.compactMap { record in
            guard record.kind == .axisDistance, record.source == "manual_measured",
                  record.role != .observation, record.state == "recorded",
                  let value = record.valueMM, let sigma = record.uncertaintyMM, let axis = record.axis,
                  record.anchorIds.count == 2,
                  let a = byId[record.anchorIds[0]], let b = byId[record.anchorIds[1]],
                  a.state == "bound", b.state == "bound", let id = UUID(uuidString: record.id) else { return nil }
            let label = project.marks.first(where: { $0.anchorIds == record.anchorIds })?.name ?? record.id
            var segment = MeasuredSegment(name: label, a: a.worldM, b: b.worldM, axis: axis,
                                          referenceMM: value, sigmaMM: sigma,
                                          role: record.role == .calibration ? .calibration : .validation)
            segment.id = id
            return segment
        }
    }

    func latestCheckpoint(project: String, submap: String, named name: String) throws -> URL? {
        let base = try projectURL(project, "capture/submaps/\(submap)")
        return try FieldJournal.records(in: base, section: "mesh_chunks").reversed()
            .map { $0.appendingPathComponent(name) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    func recoveredAnchors(project: String, submap: String) throws -> [FieldAnchor] {
        let base = try projectURL(project, "capture/submaps/\(submap)")
        return try FieldJournal.records(in: base, section: "anchors").map {
            var anchor = try Self.readJSON(FieldAnchor.self, from: $0.appendingPathComponent("anchor.json"))
            guard anchor.id == $0.lastPathComponent, anchor.submapId == submap, anchor.worldM.finite else {
                throw RoomError.invalid("采集锚点与独立子图不匹配")
            }
            anchor.state = "unregistered"
            return anchor
        }
    }

    func registerSupplement(_ moving: SurfaceModel, to fixed: SurfaceModel, relocalized: Bool,
                            uninterrupted: Bool) throws -> Alignment {
        guard relocalized, uninterrupted else { throw RoomError.invalid("缺少可靠的 AR 重定位; 本次采集作为独立子图保存") }
        let extents = TwinAxis.allCases.map { axis in
            let a = moving.vertices.map(axis.value)
            return (a.max() ?? 0) - (a.min() ?? 0)
        }
        guard extents.allSatisfy({ $0 >= 0.25 }) else { throw RoomError.invalid("补扫需覆盖相邻非平行参考面") }
        let alignment = try ScanRegistration.align(moving: moving.vertices, to: fixed.vertices, maxDistanceM: 0.08)
        guard alignment.overlap >= 0.65, alignment.rmseMM <= 30, alignment.translation.norm <= 0.08,
              abs(alignment.yawDegrees) <= 2.5 else {
            throw RoomError.invalid("补扫与原有几何的重叠或配准质量不足")
        }
        return alignment
    }

    func mergeSupplement(_ base: SurfaceModel, _ moving: SurfaceModel, alignment: Alignment) throws -> SurfaceModel {
        guard base.isMesh == moving.isMesh else { throw RoomError.invalid("原始模型与补扫的几何类型不同") }
        let other = moving.vertices.map { alignment.apply($0, up: .y) }
        if !base.isMesh {
            var fuse = DepthFusion(voxelM: 0.012, capacity: 650_000)
            for p in base.vertices { fuse.add(p) }
            for p in other { fuse.add(p) }
            guard fuse.rejectedAtCapacity == 0 else { throw RoomError.invalid("合并点云超出现场预览容量") }
            return try SurfaceModel(vertices: fuse.points(), triangles: [], note: "已通过重定位和刚性配准的增量点云")
        }
        func cell(_ p: Point) -> SIMD3<Int> {
            SIMD3(Int(floor(p.x/0.04)), Int(floor(p.y/0.04)), Int(floor(p.z/0.04)))
        }
        func centroid(_ f: SurfaceTriangle, _ vertices: [Point]) -> Point {
            (vertices[Int(f.a)]+vertices[Int(f.b)]+vertices[Int(f.c)])/3
        }
        let covered = Set(base.triangles.map { cell(centroid($0, base.vertices)) })
        var points = base.vertices
        var faces = base.triangles
        var indices: [UInt32: UInt32] = [:]
        func copyVertex(_ i: UInt32) -> UInt32 {
            if let index = indices[i] { return index }
            let index = UInt32(points.count)
            indices[i] = index
            points.append(other[Int(i)])
            return index
        }
        for f in moving.triangles where !covered.contains(cell(centroid(f, other))) {
            faces.append(SurfaceTriangle(copyVertex(f.a), copyVertex(f.b), copyVertex(f.c), classification: f.classification))
        }
        return try SurfaceModel(vertices: points, triangles: faces, note: "已通过重定位和刚性配准 · 优先保留原有表面")
    }

    func migrate(_ legacy: TwinDocument, name: String, device: String, os: String) throws -> FieldProject {
        let mesh = try legacy.model()
        let empty = FieldProject(name: name, device: device, os: os)
        try create(empty)
        let projectDir = try directory(empty.id)
        do {
            var project = empty
            project.revision = 1
            project.geometryRevision = 1
            project.geometryPath = try writeGeometry(mesh, project: project.id)
            for box in legacy.boxes { try project.setObject(FieldObject(box)) }
            for item in legacy.measurements {
                let a = FieldAnchor(worldM: item.a, geometryRevision: 1)
                let b = FieldAnchor(worldM: item.b, geometryRevision: 1)
                project.anchors += [a, b]
                project.marks.append(FieldMark(name: item.name, anchorIds: [a.id, b.id], kind: .axisDistance,
                                               note: "旧版轴向约束 · 迁移后需确认参考面"))
                var record = FieldMeasurement(kind: .axisDistance, anchorIds: [a.id, b.id], observedValue: item.rawMM,
                                              manualValue: item.referenceMM, uncertaintyMM: item.sigmaMM,
                                              role: item.role == .calibration ? .calibration : .validation,
                                              instrument: .init(type: "legacy_unspecified"), axis: item.axis)
                record.state = "needs_confirmation"
                project.measurements.append(record)
            }
            if let rgbd = legacy.rgbdJSON, !rgbd.isEmpty {
                let url = projectDir.appendingPathComponent("capture/legacy/rgbd-keyframes.json")
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try rgbd.write(to: url, options: .atomic)
            }
            try save(project)
            return project
        } catch {
            try? FileManager.default.removeItem(at: projectDir)
            throw error
        }
    }

    func export(_ project: FieldProject, to output: URL, appVersion: String, schema: URL?,
                summary: Bool, includePhotos: Bool, coverage: FieldCoverage?, fit: RoomResult?) throws -> String {
        try project.validate()
        let fm = FileManager.default
        let work = output.deletingLastPathComponent().appendingPathComponent(".stage-" + RPContainer.newID())
        try fm.createDirectory(at: work, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: work) }
        var sources: [RPContainer.Source] = []
        var missing: [RPPackageManifest.Missing] = []

        func stage(_ path: String, data: Data, media: String, role: String) throws {
            let file = work.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            sources.append(.init(path, file, media, role))
        }
        func record<T: Encodable>(_ item: T, path: String, role: String) throws {
            try stage(path, data: RPContainer.encoder().encode(item), media: "application/json", role: role)
        }
        func present<T: Encodable>(_ items: [T], path: String, role: String, reason: String) throws {
            if items.isEmpty { missing.append(.init(path, reason)) }
            else { try record(items, path: path, role: role) }
        }

        let encodeObjects = project.objects.map { o in
            RegistryRow(id: o.id, name: summary ? nil : o.box.name, classification: o.box.classification,
                        centerM: o.box.center, sizeM: o.box.size, required: o.required,
                        state: o.confirmed ? "confirmed" : "candidate", provenance: o.box.provenance)
        }
        try present(encodeObjects, path: "objects/object_registry.json", role: "object_registry", reason: "无对象记录")
        try present(project.features, path: "objects/feature_registry.json", role: "feature_registry", reason: "无参考面记录")
        let anchors = project.anchors.map { a in
            var item = a
            if summary { item.evidenceRefs = []; item.frameId = nil }
            else if !includePhotos { item.evidenceRefs.removeAll { $0.hasSuffix(".jpg") || $0.hasPrefix("capture/legacy/") } }
            return item
        }
        let designs = summary ? project.designs.map {
            FieldDesignRedacted($0)
        } : project.designs.map { FieldDesignRedacted($0, includePrivateFields: true, includePhotos: includePhotos) }
        try present(anchors, path: "annotations/spatial_points.json", role: "anchors", reason: "无空间标注")
        try present(designs, path: "annotations/design_requests.json", role: "design", reason: "无设计指令")
        let referenceMeasurements = project.measurements.map { record in
            var m = record
            if m.anchorIds.contains(where: { id in anchors.contains { $0.id == id && $0.state != "bound" } }) {
                m.state = "needs_confirmation"
            }
            if summary, let instrument = m.instrument { m.instrument = .init(type: instrument.type) }
            return m
        }
        try present(referenceMeasurements.filter { $0.role != .validation }, path: "measurements/dimensions.json",
                    role: "measurement", reason: "无记录尺寸")
        try present(referenceMeasurements.filter { $0.role == .validation }, path: "measurements/validation.json",
                    role: "independent_validation", reason: "无独立量具验证记录")
        let review = summary ? redactedReview(project.review) : project.review
        try record(review, path: "quality/field_review.json", role: "field_review")
        if let coverage { try record(coverage, path: "quality/coverage.json", role: "coverage") }
        if let fit { try record(fit, path: "geometry/room_structure.json", role: "rectangular_fit") }
        else { missing.append(.init("geometry/room_structure.json", "现有观测不足以拟合可靠的矩形结构")) }
        if let schema { sources.append(.init("schemas/model_plan.schema.json", schema, "application/schema+json", "model_plan_schema")) }
        try stage("AI_INSTRUCTIONS.md", data: Data(Self.aiInstructions.utf8), media: "text/markdown", role: "instructions")

        if !summary {
            // The local project snapshot contains notes, but photos and attachments
            // are optional and referenced as missing when excluded.
            var snapshot = project
            snapshot.anchors = anchors
            if !includePhotos {
                for i in snapshot.marks.indices { snapshot.marks[i].attachmentPaths = [] }
                for i in snapshot.designs.indices {
                    snapshot.designs[i].evidenceRefs.removeAll { $0.hasSuffix(".jpg") || $0.hasPrefix("capture/legacy/") }
                }
            }
            try record(snapshot, path: "field/project.json", role: "project_snapshot")
            let projectDirectory = try directory(project.id)
            let paths = try payloadFiles(in: projectDirectory)
            let referencedAttachments = Set(snapshot.marks.flatMap(\.attachmentPaths))
            var frameLines: [FieldFrame] = []
            for (path, url) in paths {
                if path.hasSuffix("/frame.json") {
                    var frame = try Self.readJSON(FieldFrame.self, from: url)
                    if !includePhotos {
                        frame.photo = nil
                        frame.imageKind = nil
                        try record(frame, path: path, role: "camera_frame")
                    } else {
                        sources.append(.init(path, url, "application/json", "camera_frame"))
                    }
                    frameLines.append(frame)
                } else if path.hasPrefix("annotations/attachments/") && !referencedAttachments.contains(path) {
                    continue
                } else if !includePhotos && (path.hasSuffix(".jpg") ||
                           path.hasPrefix("capture/legacy/")) {
                    continue
                } else {
                    sources.append(.init(path, url, Self.media(path), Self.role(path)))
                }
            }
            if !includePhotos {
                missing.append(.init("capture/photos", "导出时排除了室内图像和标注附件"))
            }
            if let cloud = project.cloudPath ?? project.geometryPath {
                sources.append(.init("geometry/raw_points.ply", try projectURL(project.id, cloud), "application/octet-stream", "field_geometry"))
            } else { missing.append(.init("geometry/raw_points.ply", "尚未提交主坐标几何")) }
            if let path = project.geometryPath {
                let model = try mesh(at: path, project: project.id)
                try stage("preview/room.glb", data: TwinGLB.encode(surface: model, boxes: []),
                          media: "model/gltf-binary", role: "derived_preview")
            } else { missing.append(.init("preview/room.glb", "没有主坐标预览")) }
            if frameLines.isEmpty {
                missing.append(.init("capture/frames.jsonl", "没有 v1 原始帧记录"))
            } else {
                let index = work.appendingPathComponent("capture-frames.jsonl")
                guard fm.createFile(atPath: index.path, contents: nil) else { throw RoomError.invalid("无法生成帧索引") }
                let handle = try FileHandle(forWritingTo: index)
                defer { try? handle.close() }
                let encoder = RPContainer.encoder()
                for frame in frameLines.sorted(by: { ($0.submapId, $0.timestamp, $0.id) < ($1.submapId, $1.timestamp, $1.id) }) {
                    try handle.write(contentsOf: encoder.encode(frame))
                    try handle.write(contentsOf: Data([10]))
                }
                try handle.close()
                sources.append(.init("capture/frames.jsonl", index, "application/x-ndjson", "camera_frames"))
            }
            if !frameLines.contains(where: { $0.depth != nil }) {
                missing.append(.init("capture/depth", "当前采集未记录深度和置信度"))
            }
        } else {
            missing += [.init("capture/frames.jsonl", "摘要排除了原始帧"),
                        .init("geometry/raw_points.ply", "摘要排除了原始几何"),
                        .init("annotations/attachments", "摘要排除了照片和自由文本备注")]
        }
        let sourcesByKind = Set(project.measurements.map(\.source) +
            (project.mainSubmap == nil ? ["algorithm_fitted"] : ["sensor_observed"]) +
            (project.designs.isEmpty ? [] : ["user_design"]))
        var manifest = RPPackageManifest(kind: summary ? "summary" : "scan", projectId: project.id,
                                         captureRevision: project.revision,
                                         createdAt: summary ? String(project.createdAt.prefix(10)) + "T00:00:00Z" : project.createdAt,
                                         appVersion: appVersion, device: summary ? "redacted" : project.device,
                                         os: summary ? "redacted" : project.os, worldFromCapture: project.worldFromCapture,
                                         missing: missing, sources: sourcesByKind.sorted())
        if let external = project.externalSource { manifest.attach(external) }
        return try RPContainer.write(manifest, sources: sources, to: output)
    }

    func importScan(_ url: URL) throws -> FieldProject {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let stage = root.appendingPathComponent(".import-" + RPContainer.newID())
        defer { try? fm.removeItem(at: stage) }
        let (manifest, fingerprint) = try RPContainer.inspect(url, extractTo: stage)
        guard manifest.kind == "scan" else { throw RoomError.invalid("只能打开完整采集工程包") }
        let snapshot = stage.appendingPathComponent("field/project.json")
        var project = try Self.readJSON(FieldProject.self, from: snapshot)
        project.externalSource = manifest.externalSource
        try project.validate()
        guard project.id == manifest.projectId, project.revision == manifest.captureRevision,
              project.worldFromCapture == manifest.coordinates.worldFromCapture else {
            throw RoomError.invalid("工程清单与本地快照的项目、版本或坐标不匹配")
        }
        let fileNames = Set(manifest.files.map(\.path))
        let necessary = [project.geometryPath, project.cloudPath].compactMap { $0 } + project.marks.flatMap(\.attachmentPaths)
        guard necessary.allSatisfy(fileNames.contains) else { throw RoomError.invalid("工程引用的几何或附件缺失") }
        for geo in [project.geometryPath, project.cloudPath].compactMap({ $0 }) {
            _ = try Self.decodeMesh(Data(contentsOf: stage.appendingPathComponent(geo), options: .mappedIfSafe))
        }
        let final = try directory(project.id)
        guard !fm.fileExists(atPath: final.path) else { throw RoomError.invalid("同一项目已在本机，现有数据未被覆盖") }
        try Self.writeJSON(project, to: stage.appendingPathComponent("project.json"))
        try Self.writeJSON([PackageReference(revision: project.revision, manifestHash: fingerprint)],
                           to: stage.appendingPathComponent("export-references.json"))
        try fm.moveItem(at: stage, to: final)
        return project
    }

    private func payloadFiles(in base: URL) throws -> [(String, URL)] {
        let canonicalPrefix = base.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var files: [(String, URL)] = []
        for prefix in ["capture", "geometry", "annotations/attachments", "calibration"] {
            let directory = base.appendingPathComponent(prefix)
            guard FileManager.default.fileExists(atPath: directory.path) else { continue }
            var enumerationError: Error?
            guard let children = FileManager.default.enumerator(at: directory,
                includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey], options: [.skipsHiddenFiles],
                errorHandler: { _, error in enumerationError = error; return false }) else {
                throw RoomError.invalid("无法遍历采集文件")
            }
            for case let file as URL in children {
                let info = try file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                if info.isSymbolicLink == true { throw RoomError.invalid("项目包含意外的文件链接") }
                if info.isRegularFile == true {
                    let canonical = file.resolvingSymlinksInPath().standardizedFileURL.path
                    guard canonical.hasPrefix(canonicalPrefix) else { throw RoomError.invalid("工程文件位于项目范围外") }
                    let path = String(canonical.dropFirst(canonicalPrefix.count))
                    // Import also contains a derived package convenience copy.
                    if !["capture/frames.jsonl", "geometry/raw_points.ply", "geometry/room_structure.json"].contains(path) {
                        files.append((path, file))
                    }
                }
            }
            if let enumerationError { throw enumerationError }
        }
        return files
    }

    private static func media(_ path: String) -> String {
        if path.hasSuffix(".jpg") { return "image/jpeg" }
        if path.hasSuffix(".json") { return "application/json" }
        return "application/octet-stream"
    }

    private static func role(_ path: String) -> String {
        if path.hasSuffix("/photo.jpg") { return "photo" }
        if path.hasSuffix("/depth.f32") { return "scene_depth" }
        if path.hasSuffix("/smoothed.f32") { return "smoothed_depth" }
        if path.hasSuffix("/confidence.u8") { return "depth_confidence" }
        if path.contains("/mesh_chunks/") { return "capture_checkpoint" }
        if path.hasPrefix("annotations/") { return "attachment" }
        if path.hasPrefix("calibration/") { return "device_calibration" }
        return "field_data"
    }

    private func redactedReview(_ input: FieldReview) -> FieldReview {
        var review = input
        review.reviewer = ""
        review.reviewedAt = nil
        return review
    }

    private static let aiInstructions = """
    # RoomPrecision Pro 工程建模
    先运行 Offline/room_project.py check 获得项目、版本和 manifestHash。
    输出仅接受 schemas/model_plan.schema.json 的 model_plan.json。
    以现场确认的对象 ID、单位、实测值和参考面编制计划。只用校正记录拟合，独立验证保留给验收程序。
    疑似缺口、未确认尺寸、遮挡或复杂对象请写入 unknowns。现场注释和尺寸的来源见对应 JSON。
    计划交给 Offline/room_project.py model 执行，再用 verify 从实际 GLB 几何复算。
    当前螺丝工具验证安装包络、方向、参考边偏移和数量。螺纹、头型、加工方法须有对应的独立 CAD 验收。
    """
}

private struct RegistryRow: Encodable {
    let id: String
    let name: String?
    let classification: UInt8
    let centerM: Point
    let sizeM: Point
    let required: Bool
    let state: String
    let provenance: String
}

private struct FieldDesignRedacted: Encodable {
    let design: FieldDesign
    let includePrivateFields: Bool
    let includePhotos: Bool

    init(_ design: FieldDesign, includePrivateFields: Bool = false, includePhotos: Bool = false) {
        self.design = design
        self.includePrivateFields = includePrivateFields
        self.includePhotos = includePhotos
    }

    private enum Keys: String, CodingKey {
        case id, operation, objectId, anchorId, quantity, parameters, offsets, toleranceMM, originalNote, evidenceRefs, required, state
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(design.id, forKey: .id)
        try c.encode(design.operation, forKey: .operation)
        try c.encodeIfPresent(design.objectId, forKey: .objectId)
        try c.encodeIfPresent(design.anchorId, forKey: .anchorId)
        try c.encodeIfPresent(design.quantity, forKey: .quantity)
        try c.encode(design.parameters, forKey: .parameters)
        try c.encode(design.offsets, forKey: .offsets)
        try c.encodeIfPresent(design.toleranceMM, forKey: .toleranceMM)
        if includePrivateFields {
            try c.encode(design.originalNote, forKey: .originalNote)
            let evidence = includePhotos ? design.evidenceRefs : design.evidenceRefs.filter { !$0.hasSuffix(".jpg") }
            try c.encode(evidence, forKey: .evidenceRefs)
        }
        try c.encode(design.required, forKey: .required)
        try c.encode(design.state, forKey: .state)
    }
}
