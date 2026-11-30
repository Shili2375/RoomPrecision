import Foundation

public struct FieldFrame: Identifiable, Codable, Sendable {
    public var id = RPContainer.newID()
    public let submapId: String
    public let timestamp: Double
    public let cameraToWorld: [Double]
    public let intrinsics: [Double]
    public let width: Int
    public let height: Int
    public let depthWidth: Int?
    public let depthHeight: Int?
    public var imageKind: String?
    public var photo: String?
    public var depth: String?
    public var confidence: String?
    public var smoothedDepth: String?
    public var motion: CaptureQuality.Motion?
    public var imageQuality: CaptureQuality.Image?
    public var imageDecision: String?

    public init(submapId: String, timestamp: Double, cameraToWorld: [Double], intrinsics: [Double],
                width: Int, height: Int, depthWidth: Int? = nil, depthHeight: Int? = nil, imageKind: String? = nil) {
        self.submapId = submapId
        self.timestamp = timestamp
        self.cameraToWorld = cameraToWorld
        self.intrinsics = intrinsics
        self.width = width
        self.height = height
        self.depthWidth = depthWidth
        self.depthHeight = depthHeight
        self.imageKind = imageKind
    }
}

public struct FieldSubmap: Identifiable, Codable, Sendable {
    public let id: String
    public let startedAt: String
    public var state: String
    public var worldFromSubmap: [Double]?
    public var reason: String
    public var frameCount: Int = 0
    public var droppedFrames: Int = 0
    public var meshCount: Int = 0
    public var loopGapMM: Double?
    public var calibration: DepthCalibration?
    public var registration: Alignment?
    public var fusionMode: String?
    public var captureProfile: String?

    public init(id: String = RPContainer.newID(), calibration: DepthCalibration? = nil) {
        self.id = id
        startedAt = FieldProject.now()
        state = "recording"
        reason = "采集结束后确定坐标范围"
        self.calibration = calibration
    }
}

public struct FieldCoverage: Codable, Sendable {
    public struct Gap: Codable, Sendable {
        public let centerM: Point
        public let fittedFace: Int
    }
    public var observedCells: Int
    public var cellSizeM: Double
    public var faces: [Face]?
    public var unobservedFittedCells: [Gap]
    public var warnings: [String]

    public init(model: SurfaceModel?, fit: RoomResult?, submaps: [FieldSubmap]) {
        let points = model?.vertices ?? []
        cellSizeM = 0.25
        let step = max(1, (points.count + 99_999) / 100_000)
        var cells: Set<SIMD3<Int>> = []
        for i in stride(from: 0, to: points.count, by: step) {
            let p = points[i]
            cells.insert(SIMD3(Int(floor(p.x/cellSizeM)), Int(floor(p.y/cellSizeM)), Int(floor(p.z/cellSizeM))))
        }
        observedCells = cells.count
        faces = fit?.faces
        unobservedFittedCells = []
        warnings = fit?.warnings ?? ["缺少充分结构数据，完整范围未知"]
        if submaps.contains(where: { $0.worldFromSubmap == nil }) { warnings.append("存在未配准的独立采集块") }
        if submaps.contains(where: { $0.droppedFrames > 0 }) { warnings.append("存在因热、负载或空间限制跳过的采集帧") }
        if let fit, fit.upAxis == .y, fit.faces.count == 6, !points.isEmpty {
            unobservedFittedCells = Self.gaps(points: points, step: step, fit: fit)
        }
    }

    private static func gaps(points: [Point], step: Int, fit: RoomResult) -> [Gap] {
        let theta = fit.yawDegrees * .pi/180
        let c = cos(theta), s = sin(theta)
        let low = [fit.faces[0].coordinateM, fit.faces[2].coordinateM, fit.faces[4].coordinateM]
        let high = [fit.faces[1].coordinateM, fit.faces[3].coordinateM, fit.faces[5].coordinateM]
        guard (0..<3).allSatisfy({ high[$0]-low[$0] > 0.3 }) else { return [] }
        let projected = stride(from: 0, to: points.count, by: step).map { i -> SIMD3<Double> in
            let p = points[i]
            return SIMD3(c*p.x+s*p.z, -s*p.x+c*p.z, p.y)
        }
        let grid = 6
        var missing: [Gap] = []
        for face in fit.faces.indices {
            let axis = face/2
            let coordinate = fit.faces[face].coordinateM
            let a = (axis+1)%3, b = (axis+2)%3
            let spanA = high[a]-low[a], spanB = high[b]-low[b]
            var seen: Set<Int> = []
            for p in projected where abs(p[axis]-coordinate) <= 0.06 {
                let u = (p[a]-low[a])/spanA, v = (p[b]-low[b])/spanB
                if (0...1).contains(u), (0...1).contains(v) {
                    seen.insert(min(grid-1, Int(u*Double(grid)))*grid + min(grid-1, Int(v*Double(grid))))
                }
            }
            for index in 0..<(grid*grid) where !seen.contains(index) {
                var p = SIMD3<Double>(repeating: 0)
                p[axis] = coordinate
                p[a] = low[a] + (Double(index/grid)+0.5)*spanA/Double(grid)
                p[b] = low[b] + (Double(index%grid)+0.5)*spanB/Double(grid)
                missing.append(Gap(centerM: Point(c*p[0]-s*p[1], p[2], s*p[0]+c*p[1]), fittedFace: face))
            }
        }
        return missing
    }
}

public struct FieldStore: Sendable {
    public struct PackageReference: Codable, Sendable {
        public let revision: Int
        public let manifestHash: String

        public init(revision: Int, manifestHash: String) {
            self.revision = revision
            self.manifestHash = manifestHash
        }
    }
    public let root: URL
    public static let minCaptureSpace = UInt64(256 * RPContainer.block)
    private static let maxProjectJSON = 8 * RPContainer.block
    private static let revisionLock = NSLock()

    public init(root: URL) { self.root = root }

    public func directory(_ id: String) throws -> URL {
        guard RPContainer.isID(id) else { throw RoomError.invalid("工程 ID 无效") }
        return root.appendingPathComponent(id, isDirectory: true)
    }

    public func projectURL(_ id: String, _ path: String) throws -> URL {
        guard RPContainer.pathIsSafe(path) else { throw RoomError.invalid("工程路径无效") }
        return try directory(id).appendingPathComponent(path)
    }

    public func list() throws -> [FieldProject] {
        try library().projects
    }

    public func library() throws -> (projects: [FieldProject], unreadable: Int) {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            .filter { RPContainer.isID($0.lastPathComponent) }
        let projects = files.compactMap { try? load($0.lastPathComponent) }.sorted { $0.createdAt > $1.createdAt }
        return (projects, files.count-projects.count)
    }

    public func create(_ project: FieldProject) throws {
        try project.validate()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let path = try directory(project.id)
        let stage = root.appendingPathComponent(".new-" + RPContainer.newID())
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        try Self.writeJSON(project, to: stage.appendingPathComponent("project.json"))
        try fm.moveItem(at: stage, to: path)
    }

    public func load(_ id: String) throws -> FieldProject {
        let location = try directory(id).appendingPathComponent("project.json")
        let project = try Self.readJSON(FieldProject.self, from: location)
        try project.validate()
        guard id == project.id else { throw RoomError.invalid("工程目录与项目编号不匹配") }
        return project
    }

    /// Serialize a short derived-asset commit with edits to its source project.
    public func withCurrentGeometry(_ snapshot: FieldProject, requireProjectRevision: Bool, publish: () throws -> Void) throws {
        Self.revisionLock.lock()
        defer { Self.revisionLock.unlock() }
        let current = try load(snapshot.id)
        guard current.geometryRevision == snapshot.geometryRevision, current.geometryPath == snapshot.geometryPath,
              !requireProjectRevision || current.revision == snapshot.revision else {
            throw RoomError.invalid("工程版本已变化，请重新处理或导入")
        }
        try publish()
    }

    public func save(_ project: FieldProject) throws {
        try project.validate()
        Self.revisionLock.lock()
        defer { Self.revisionLock.unlock() }
        let location = try directory(project.id).appendingPathComponent("project.json")
        let onDisk = try load(project.id)
        guard project.revision == onDisk.revision + 1 else { throw RoomError.invalid("项目版本已变化，请重新打开工程") }
        try Self.writeJSON(project, to: location)
    }

    public static func writeJSON<T: Encodable>(_ item: T, to url: URL) throws {
        let data = try RPContainer.encoder().encode(item)
        guard data.count <= maxProjectJSON else { throw RoomError.invalid("工程记录过大") }
        try data.write(to: url, options: .atomic)
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...maxProjectJSON).contains(size) else { throw RoomError.invalid("工程记录大小无效") }
        return try JSONDecoder().decode(type, from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public func mesh(at path: String, project id: String) throws -> SurfaceModel {
        let raw = try Data(contentsOf: projectURL(id, path), options: .mappedIfSafe)
        return try Self.decodeMesh(raw)
    }

    /// The binary little-endian classified triangle profile emitted by SurfaceModel.ply().
    public static func decodeMesh(_ data: Data) throws -> SurfaceModel {
        let marker = Data("end_header\n".utf8)
        guard let end = data.prefix(4096).range(of: marker)?.upperBound,
              let header = String(data: data[..<end], encoding: .ascii) else { throw RoomError.invalid("无效的 PLY 网格头") }
        let lines = header.split(separator: "\n")
        func count(_ prefix: String) -> Int? {
            lines.first(where: { $0.hasPrefix(prefix) }).flatMap { Int($0.dropFirst(prefix.count)) }
        }
        let faceCount = count("element face ") ?? 0
        guard lines.starts(with: ["ply", "format binary_little_endian 1.0"]),
              let vertexCount = count("element vertex "), (1...1_000_000).contains(vertexCount),
              (0...2_000_000).contains(faceCount), data.count == end + vertexCount*12 + faceCount*14,
              lines.contains("property float x"), lines.contains("property float y"), lines.contains("property float z"),
              faceCount == 0 || (lines.contains("property list uchar uint vertex_indices") && lines.contains("property uchar classification")) else {
            throw RoomError.invalid("PLY 网格超限或不是 RoomPrecision 分类格式")
        }
        return try data.withUnsafeBytes { raw in
            func u32(_ offset: Int) -> UInt32 {
                UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            func float(_ offset: Int) -> Double { Double(Float(bitPattern: u32(offset))) }
            var vertices: [Point] = []
            vertices.reserveCapacity(vertexCount)
            for i in 0..<vertexCount {
                let offset = end + i*12
                vertices.append(Point(float(offset), float(offset+4), float(offset+8)))
            }
            let faceStart = end + vertexCount*12
            var triangles: [SurfaceTriangle] = []
            triangles.reserveCapacity(faceCount)
            for i in 0..<faceCount {
                let o = faceStart + i*14
                let a = u32(o+1), b = u32(o+5), c = u32(o+9)
                guard raw[o] == 3, a < vertexCount, b < vertexCount, c < vertexCount, a != b, b != c, a != c else {
                    throw RoomError.invalid("无效的网格三角面")
                }
                triangles.append(SurfaceTriangle(a, b, c, classification: raw[o+13]))
            }
            return try SurfaceModel(vertices: vertices, triangles: triangles, note: "项目保存的实测几何 · 米制 Y-up")
        }
    }

    @discardableResult
    public func writeGeometry(_ model: SurfaceModel, project id: String) throws -> String {
        let path = "geometry/derived-\(RPContainer.newID()).ply"
        let file = try projectURL(id, path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try model.ply().write(to: file, options: .atomic)
        return path
    }

    public func submaps(_ id: String) throws -> [FieldSubmap] {
        let parent = try directory(id).appendingPathComponent("capture/submaps")
        guard FileManager.default.fileExists(atPath: parent.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { RPContainer.isID($0.lastPathComponent) }
            .compactMap { url in
                let file = url.appendingPathComponent("submap.json")
                guard FileManager.default.fileExists(atPath: file.path) else { return nil }
                var map = try Self.readJSON(FieldSubmap.self, from: file)
                guard map.id == url.lastPathComponent, map.worldFromSubmap.map(RPContainer.rigid) ?? true else {
                    throw RoomError.invalid("子图坐标或身份无效")
                }
                if map.state == "recording" {
                    map.state = "interrupted"
                    map.reason = "扫描未正常提交，保留已完成的数据块为独立子图"
                    map.frameCount = try FieldJournal.records(in: url, section: "frames").count
                    map.meshCount = try FieldJournal.records(in: url, section: "mesh_chunks").count
                }
                return map
            }.sorted { ($0.startedAt, $0.id) < ($1.startedAt, $1.id) }
    }
}

/// A single serial owner appends immutable records. A hidden temporary directory
/// never counts as a committed frame, even if the app stopped mid-write.
public final class FieldJournal {
    public let base: URL
    public let relative: String
    public var submap: FieldSubmap
    private let fm = FileManager.default
    private var committedBytes: UInt64 = 0
    private let budget: UInt64 = 2 << 30

    public init(store: FieldStore, project: String, calibration: DepthCalibration?) throws {
        submap = FieldSubmap(calibration: calibration)
        relative = "capture/submaps/\(submap.id)"
        base = try store.projectURL(project, relative)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        try RPContainer.requireSpace(at: base, bytes: FieldStore.minCaptureSpace)
        try writeStatus()
    }

    public func writeStatus() throws {
        try FieldStore.writeJSON(submap, to: base.appendingPathComponent("submap.json"))
    }

    public static func records(in base: URL, section: String) throws -> [URL] {
        let parent = base.appendingPathComponent(section, isDirectory: true)
        guard FileManager.default.fileExists(atPath: parent.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @discardableResult
    private func commit(section: String, name: String, payload: [String: Data]) throws -> String {
        guard payload.keys.allSatisfy(RPContainer.pathIsSafe) else { throw RoomError.invalid("采集文件路径无效") }
        let bytes = payload.values.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        guard committedBytes + bytes <= budget else { throw RoomError.invalid("本次扫描达到 2 GiB 上限，请保留已完成的采集") }
        try RPContainer.requireSpace(at: base, bytes: FieldStore.minCaptureSpace + bytes)
        let parent = base.appendingPathComponent(section, isDirectory: true)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".writing-" + RPContainer.newID(), isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        for (key, data) in payload { try data.write(to: stage.appendingPathComponent(key), options: .atomic) }
        try fm.moveItem(at: stage, to: parent.appendingPathComponent(name))
        committedBytes += bytes
        return "\(relative)/\(section)/\(name)"
    }

    @discardableResult
    public func append(_ frame: FieldFrame, jpeg: Data? = nil, depth: Data? = nil, confidence: Data? = nil,
                       smoothed: Data? = nil) throws -> FieldFrame {
        guard frame.submapId == submap.id, RPContainer.isID(frame.id), frame.timestamp.isFinite, frame.timestamp >= 0,
              RPContainer.rigid(frame.cameraToWorld), frame.intrinsics.count == 4,
              frame.intrinsics.allSatisfy(\.isFinite), frame.intrinsics[0] > 0, frame.intrinsics[1] > 0,
              (1...8192).contains(frame.width), (1...8192).contains(frame.height), submap.frameCount < 12_000,
              (jpeg?.count ?? 0) <= 24 * RPContainer.block else { throw RoomError.invalid("采集帧的数据或容量无效") }
        var saved = frame
        let name = String(format: "%06d", submap.frameCount) + "-" + frame.id
        let path = "\(relative)/frames/\(name)"
        var files: [String: Data] = [:]
        if let jpeg, !jpeg.isEmpty { files["photo.jpg"] = jpeg; saved.photo = path + "/photo.jpg" }
        if let depth, let confidence, let w = frame.depthWidth, let h = frame.depthHeight,
           (1...1024).contains(w), (1...1024).contains(h), depth.count == w*h*4, confidence.count == w*h {
            files["depth.f32"] = depth; saved.depth = path + "/depth.f32"
            files["confidence.u8"] = confidence; saved.confidence = path + "/confidence.u8"
            if let smoothed, smoothed.count == depth.count {
                files["smoothed.f32"] = smoothed
                saved.smoothedDepth = path + "/smoothed.f32"
            }
        } else if depth != nil || confidence != nil || smoothed != nil {
            throw RoomError.invalid("深度、平滑深度或置信图尺寸不匹配")
        }
        files["frame.json"] = try RPContainer.encoder().encode(saved)
        try commit(section: "frames", name: name, payload: files)
        submap.frameCount += 1
        if submap.frameCount % 10 == 0 { try writeStatus() }
        return saved
    }

    public func checkpoint(mesh: SurfaceModel?, cloud: SurfaceModel?, structure: Data? = nil) throws {
        var files: [String: Data] = [:]
        if let mesh { files["mesh.ply"] = mesh.ply() }
        if let cloud { files["cloud.ply"] = cloud.ply() }
        if let structure { files["room_structure.json"] = structure }
        guard !files.isEmpty else { return }
        let name = String(format: "%06d", submap.meshCount) + "-" + RPContainer.newID()
        try commit(section: "mesh_chunks", name: name, payload: files)
        submap.meshCount += 1
        try writeStatus()
    }

    public func addLiveAnchor(_ anchor: FieldAnchor) throws {
        guard anchor.submapId == submap.id, RPContainer.isID(anchor.id), anchor.worldM.finite else {
            throw RoomError.invalid("实时锚点无效")
        }
        try commit(section: "anchors", name: anchor.id, payload: ["anchor.json": try RPContainer.encoder().encode(anchor)])
    }
}
