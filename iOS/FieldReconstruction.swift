import CoreGraphics
import Foundation
import ImageIO
import RoomCore
import UniformTypeIdentifiers

struct FieldReconstruction: @unchecked Sendable {
    /// Create at request time. A newer request for the project supersedes the old one.
    final class Control: @unchecked Sendable {
        fileprivate let id = UUID()
        private let projectID: String
        private static let lock = NSLock()
        private static var latest = [String: UUID]()

        init(projectID: String) {
            self.projectID = projectID
            Self.lock.lock()
            Self.latest[projectID] = id
            Self.lock.unlock()
        }

        func cancel() {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            if Self.latest[projectID] == id { Self.latest.removeValue(forKey: projectID) }
        }

        fileprivate func whileCurrent<T>(_ project: String, _ body: () throws -> T) throws -> T {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            guard project == projectID, Self.latest[projectID] == id else { throw CancellationError() }
            return try body()
        }
    }

    private struct Index: Codable {
        let generation: UUID
        let source: String
        let assets: [String: String]
        let inputManifestHash: String?
        let captureRevision: Int?
    }
    private static let cacheLock = NSLock()
    struct Metadata: Codable, Sendable {
        let schemaVersion: Int
        let projectId: String
        let geometryRevision: Int
        let geometryPath: String?
        let geometrySource: String
        let metrics: ReconstructionMetrics
        let candidates: [ReconstructionCandidate]
        let openBoundaries: [Point]
        let textureWidth, textureHeight: Int?

        var sourceLabel: String {
            geometrySource == "offline_tsdf" ? "离线 RGB-D 体融合" : "现场 RGB-D 表面重建"
        }
    }

    struct Photo: @unchecked Sendable {
        let coordinates: [Float]
        let hasPhoto: Data
        let image: CGImage
    }

    private struct InputFrame {
        let frame: FieldFrame
        let submap: FieldSubmap
        let directory: URL
        let hasPhoto: Bool
    }

    let metadata: Metadata
    let surface: SurfaceModel
    let structure: SurfaceModel?
    let photo: Photo?
    let id: UUID

    static func load(project: FieldProject, store: FieldStore) throws -> Self? {
        let folder = try cache(project: project, store: store)
        let pointer = folder.appendingPathComponent("active.json")
        guard FileManager.default.fileExists(atPath: pointer.path) else { return nil }
        let source = try sourceDigest(project, store: store)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let active = try? FieldStore.readJSON(Index.self, from: pointer),
              active.source == source,
              active.inputManifestHash == nil || active.captureRevision == project.revision else {
            throw RoomError.invalid("重建来源已变化或是旧版缓存，请重新处理或导入")
        }
        let root = folder.appendingPathComponent(active.generation.uuidString.lowercased())
        guard try digests(root) == active.assets else { throw RoomError.invalid("重建缓存完整性检查失败") }
        return try read(root, project: project, generation: active.generation)
    }

    static func rebuild(project: FieldProject, store: FieldStore, control request: Control? = nil) throws -> Self {
        let control = request ?? Control(projectID: project.id)
        defer { control.cancel() }
        try control.whileCurrent(project.id) {}
        guard let raw = project.geometryPath else { throw RoomError.invalid("当前工程没有可重建的扫描网格") }
        let model = try store.mesh(at: raw, project: project.id)
        guard model.isMesh else { throw RoomError.invalid("当前只有原始点云，请导出 RGB-D 工程以生成外部 TSDF 表面") }
        let inputs = try inputFrames(project: project, store: store)
        let source = try sourceDigest(project, store: store, inputs: inputs)
        let engine = try SurveyReconstruction()
        for input in inputs {
            try control.whileCurrent(project.id) {}
            try add(input, to: engine)
        }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .critical { throw RoomError.invalid("设备温度过高，保留原始扫描，冷却后可重新处理") }
        let result = try engine.run(model, atlasResolution: thermal == .serious ? 1024 : 1536)
        try control.whileCurrent(project.id) {}
        let parent = try cache(project: project, store: store)
        let location = try stage(in: parent)
        defer { try? FileManager.default.removeItem(at: location) }
        let width = result.texture?.width, height = result.texture?.height
        let meta = Metadata(schemaVersion: 1, projectId: project.id, geometryRevision: project.geometryRevision,
                            geometryPath: project.geometryPath, geometrySource: "native_rgbd",
                            metrics: result.metrics, candidates: result.candidates, openBoundaries: result.openBoundaries,
                            textureWidth: width, textureHeight: height)
        try FieldStore.writeJSON(meta, to: location.appendingPathComponent("surface.json"))
        try result.surface.ply().write(to: location.appendingPathComponent("surface.ply"), options: .atomic)
        if let structure = result.structure {
            try structure.ply().write(to: location.appendingPathComponent("structure.ply"), options: .atomic)
        }
        if let texture = result.texture {
            let uv = texture.coordinates.withUnsafeBufferPointer { Data(buffer: $0) }
            try uv.write(to: location.appendingPathComponent("uv.f32"), options: .atomic)
            try texture.hasPhoto.write(to: location.appendingPathComponent("photo_mask.u8"), options: .atomic)
            try writePNG(texture, to: location.appendingPathComponent("atlas.png"))
        }
        let loaded = try read(location, project: project, generation: control.id)
        try publish(location, in: parent, project: project, store: store, source: source,
                    inputManifestHash: nil, control: control)
        return loaded
    }

    static func importDraft(_ url: URL, project: FieldProject, store: FieldStore, control request: Control? = nil) throws -> Self {
        let control = request ?? Control(projectID: project.id)
        defer { control.cancel() }
        try control.whileCurrent(project.id) {}
        let source = try sourceDigest(project, store: store)
        guard url.pathExtension.lowercased() == "rprecon" else { throw RoomError.invalid("请选择 .rprecon 三维重建成果") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let parent = try cache(project: project, store: store)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let extraction = parent.appendingPathComponent(".extract-" + RPContainer.newID(), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: extraction) }
        let (manifest, _) = try RPContainer.inspect(url, extractTo: extraction)
        let reference = try store.projectURL(project.id, "export-references.json")
        let exports = (try? FieldStore.readJSON([FieldStore.PackageReference].self, from: reference)) ?? []
        guard manifest.kind == "result", manifest.state == "UNKNOWN", manifest.projectId == project.id,
              manifest.captureRevision == project.revision, manifest.coordinates.worldFromCapture == project.worldFromCapture,
              exports.contains(where: { $0.revision == project.revision && $0.manifestHash == manifest.inputManifestHash }),
              manifest.files.allSatisfy({ $0.path.hasPrefix("reconstruction/") }) else {
            throw RoomError.invalid("重建成果的工程、版本或来源指纹不匹配")
        }
        let asset = extraction.appendingPathComponent("reconstruction", isDirectory: true)
        let loaded = try read(asset, project: project, generation: control.id)
        guard loaded.metadata.geometrySource == "offline_tsdf" || loaded.metadata.geometrySource == "native_rgbd" else {
            throw RoomError.invalid("重建成果来源不受支持")
        }
        try publish(asset, in: parent, project: project, store: store, source: source,
                    inputManifestHash: manifest.inputManifestHash, control: control)
        return loaded
    }

    private static func cache(project: FieldProject, store: FieldStore) throws -> URL {
        try store.projectURL(project.id, "reconstruction/rev-\(project.geometryRevision)")
    }

    private static func stage(in folder: URL) throws -> URL {
        let path = folder.appendingPathComponent(".build-" + RPContainer.newID(), isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        return path
    }

    private static func sourceDigest(_ project: FieldProject, store: FieldStore, inputs: [InputFrame]? = nil) throws -> String {
        var parts = ["rgbd-v1/selection-v1", project.id, String(project.geometryRevision), project.geometryPath ?? ""]
        parts.append(try RPContainer.sha256(RPContainer.encoder().encode(project.worldFromCapture)))
        if let path = project.geometryPath {
            parts.append(try RPContainer.fileSHA256(store.projectURL(project.id, path)))
        }
        let records = try inputs ?? inputFrames(project: project, store: store)
        for input in records {
            let f = input.frame
            parts.append(contentsOf: [input.submap.id, f.id])
            parts.append(try RPContainer.sha256(RPContainer.encoder().encode(input.submap.worldFromSubmap)))
            parts.append(try RPContainer.sha256(RPContainer.encoder().encode(input.submap.calibration)))
            for name in ["frame.json", "depth.f32", "confidence.u8"] + (input.hasPhoto ? ["photo.jpg"] : []) {
                let file = input.directory.appendingPathComponent(name)
                parts.append(FileManager.default.fileExists(atPath: file.path) ? try RPContainer.fileSHA256(file) : "missing")
            }
        }
        return try RPContainer.sha256(RPContainer.encoder().encode(parts))
    }

    private static func digests(_ directory: URL) throws -> [String: String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let allowed = Set(["surface.json","surface.ply","structure.ply","atlas.png","uv.f32","photo_mask.u8",
                           "tsdf-master.ply","tsdf-report.json"])
        guard Set(names).isSubset(of: allowed) else { throw RoomError.invalid("重建资产清单包含未知文件") }
        var hashes = [String: String]()
        for name in names { hashes[name] = try RPContainer.fileSHA256(directory.appendingPathComponent(name)) }
        return hashes
    }

    private static func publish(_ draft: URL, in folder: URL, project: FieldProject, store: FieldStore,
                                source: String, inputManifestHash: String?, control: Control) throws {
        let index = Index(generation: control.id, source: source, assets: try digests(draft),
                          inputManifestHash: inputManifestHash, captureRevision: project.revision)
        guard try sourceDigest(project, store: store) == source else { throw RoomError.invalid("处理期间采集来源已变化") }
        let active = folder.appendingPathComponent("active.json")
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let old = try? FieldStore.readJSON(Index.self, from: active)
        let destination = folder.appendingPathComponent(control.id.uuidString.lowercased(), isDirectory: true)
        try control.whileCurrent(project.id) {
            try store.withCurrentGeometry(project, requireProjectRevision: inputManifestHash != nil) {
                try FileManager.default.moveItem(at: draft, to: destination)
                do { try FieldStore.writeJSON(index, to: active) }
                catch {
                    try? FileManager.default.removeItem(at: destination)
                    throw error
                }
            }
        }
        if let old, old.generation != index.generation {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(old.generation.uuidString.lowercased()))
        }
    }

    private static func inputFrames(project: FieldProject, store: FieldStore) throws -> [InputFrame] {
        var all: [InputFrame] = []
        for map in try store.submaps(project.id) where map.worldFromSubmap != nil {
            let path = try store.projectURL(project.id, "capture/submaps/\(map.id)")
            for dir in try FieldJournal.records(in: path, section: "frames") {
                guard let frame = try? FieldStore.readJSON(FieldFrame.self, from: dir.appendingPathComponent("frame.json")),
                      frame.submapId == map.id, let w=frame.depthWidth, let h=frame.depthHeight,
                      (2...512).contains(w), (2...512).contains(h), frame.depth != nil, frame.confidence != nil,
                      RPContainer.rigid(frame.cameraToWorld) else { continue }
                let relative = "capture/submaps/\(map.id)/frames/\(dir.lastPathComponent)/"
                guard (dir.lastPathComponent == frame.id || dir.lastPathComponent.hasSuffix("-" + frame.id)),
                      frame.depth == relative + "depth.f32", frame.confidence == relative + "confidence.u8",
                      frame.photo == nil || frame.photo == relative + "photo.jpg" else {
                    throw RoomError.invalid("深度、置信度或照片与帧标识不符")
                }
                let paired = ["rgbd_sensor", "manual_rgbd_sensor", "high_resolution_rgbd"].contains(frame.imageKind ?? "")
                all.append(InputFrame(frame: frame, submap: map, directory: dir, hasPhoto: frame.photo != nil && paired))
            }
        }
        let photos = evenly(all.filter(\.hasPhoto), maximum: 54)
        let depth = evenly(all.filter { !$0.hasPhoto }, maximum: 78-photos.count)
        return (photos+depth).sorted { ($0.submap.startedAt,$0.frame.timestamp) < ($1.submap.startedAt,$1.frame.timestamp) }
    }

    private static func evenly<T>(_ source: [T], maximum: Int) -> [T] {
        guard maximum > 1, source.count > maximum else { return Array(source.prefix(maximum)) }
        return (0..<maximum).map { source[$0*(source.count-1)/(maximum-1)] }
    }

    private static func add(_ input: InputFrame, to engine: SurveyReconstruction) throws {
        let dir = input.directory, f = input.frame
        guard let w=f.depthWidth, let h=f.depthHeight, let map=input.submap.worldFromSubmap else { return }
        guard let depth = try? bounded(dir.appendingPathComponent("depth.f32"), max: w*h*4), depth.count == w*h*4,
              let quality = try? bounded(dir.appendingPathComponent("confidence.u8"), max: w*h), quality.count == w*h else { return }
        let calibration = input.submap.calibration
        let values = depth.withUnsafeBytes { raw in
            (0..<w*h).map { i -> Float in
                let x = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i*4, as: UInt32.self)))
                return x > 0 ? Float(calibration?.corrected(Double(x)) ?? Double(x)) : 0
            }
        }
        let photo = input.hasPhoto ? decodePhoto(dir.appendingPathComponent("photo.jpg"), frame: f) : nil
        let pose = (0..<16).map { index -> Double in
            let col=index/4, row=index%4
            return map[row]*f.cameraToWorld[col*4] + map[row+4]*f.cameraToWorld[col*4+1]
                 + map[row+8]*f.cameraToWorld[col*4+2] + map[row+12]*f.cameraToWorld[col*4+3]
        }
        try engine.add(frame: f, cameraToWorld: pose, depth: values, confidence: quality,
                       rgba: photo?.data, colorWidth: photo?.width ?? 0, colorHeight: photo?.height ?? 0)
    }

    private static func decodePhoto(_ url: URL, frame: FieldFrame) -> (data: Data, width: Int, height: Int)? {
        guard let data = try? bounded(url, max: 24*RPContainer.block),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == frame.width,
              properties[kCGImagePropertyPixelHeight] as? Int == frame.height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: 720
              ] as CFDictionary), let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let w=image.width, h=image.height
        var pixels = Data(count:w*h*4)
        let ok = pixels.withUnsafeMutableBytes { data in
            guard let context=CGContext(data: data.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,
                                       space:srgb,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            return true
        }
        return ok ? (pixels,w,h) : nil
    }

    private static func writePNG(_ texture: ReconstructionTexture, to path: URL) throws {
        guard let colors = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: texture.rgba as CFData),
              let image = CGImage(width: texture.width, height: texture.height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: texture.width*4, space: colors,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(path as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw RoomError.invalid("照片纹理图集编码失败")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw RoomError.invalid("照片纹理图集未能保存") }
    }

    private static func read(_ root: URL, project: FieldProject, generation: UUID) throws -> Self {
        let meta = try FieldStore.readJSON(Metadata.self, from: root.appendingPathComponent("surface.json"))
        guard meta.schemaVersion == 1, meta.projectId == project.id, meta.geometryRevision == project.geometryRevision,
              meta.geometryPath == project.geometryPath, meta.openBoundaries.count <= 1200, meta.candidates.count <= 150,
              meta.openBoundaries.allSatisfy(\.finite), meta.candidates.allSatisfy({ $0.minimum.finite && $0.maximum.finite }) else {
            throw RoomError.invalid("重建索引或模型坐标与现有工程不匹配")
        }
        let surface = try FieldStore.decodeMesh(bounded(root.appendingPathComponent("surface.ply"), max: 42*RPContainer.block))
        guard surface.isMesh else { throw RoomError.invalid("重建结果没有三角面") }
        let structurePath = root.appendingPathComponent("structure.ply")
        let structure = FileManager.default.fileExists(atPath: structurePath.path)
            ? try FieldStore.decodeMesh(bounded(structurePath, max: 42*RPContainer.block)) : nil
        let photo: Photo?
        let textureFiles = ["uv.f32","photo_mask.u8","atlas.png"].filter {
            FileManager.default.fileExists(atPath: root.appendingPathComponent($0).path)
        }
        guard (meta.textureWidth == nil) == (meta.textureHeight == nil),
              meta.textureWidth == nil ? textureFiles.isEmpty : textureFiles.count == 3,
              (meta.metrics.texturedFaces > 0) == (meta.textureWidth != nil),
              meta.metrics.structuralFaces == (structure?.triangles.count ?? 0) else {
            throw RoomError.invalid("结构或照片纹理的文件与声明不一致")
        }
        if let w=meta.textureWidth, let h=meta.textureHeight {
            guard (1...2048).contains(w), (1...2048).contains(h) else { throw RoomError.invalid("纹理图集超出容量") }
            let facets=surface.triangles.count
            let uv=try bounded(root.appendingPathComponent("uv.f32"), max: facets*24)
            let mask=try bounded(root.appendingPathComponent("photo_mask.u8"), max: facets)
            let png=try bounded(root.appendingPathComponent("atlas.png"), max: 24*RPContainer.block)
            guard uv.count==facets*24, mask.count==facets, mask.allSatisfy({ $0==0 || $0==1 }), mask.contains(1),
                  let source=CGImageSourceCreateWithData(png as CFData,nil),
                  let p=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
                  p[kCGImagePropertyPixelWidth] as? Int==w, p[kCGImagePropertyPixelHeight] as? Int==h,
                  let image=CGImageSourceCreateImageAtIndex(source,0,nil) else { throw RoomError.invalid("照片图集或 UV 数据无效") }
            let coordinates=uv.withUnsafeBytes { data in
                (0..<facets*6).map { Float(bitPattern: UInt32(littleEndian: data.loadUnaligned(fromByteOffset: $0*4, as: UInt32.self))) }
            }
            guard coordinates.allSatisfy({ $0.isFinite && (-0.001...1.001).contains($0) }) else {
                throw RoomError.invalid("UV 范围无效")
            }
            photo = Photo(coordinates: coordinates,hasPhoto: mask,image: image)
        } else { photo = nil }
        return Self(metadata: meta,surface: surface,structure: structure,photo: photo,id: generation)
    }

    private static func bounded(_ url: URL, max: Int) throws -> Data {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= max else { throw RoomError.invalid("重建数据大小无效") }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }
}
