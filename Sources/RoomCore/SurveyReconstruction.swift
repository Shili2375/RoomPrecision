import Foundation
import RoomReconstructionNative

public struct ReconstructionMetrics: Codable, Sendable {
    public let inputFaces, mergedVertices, invalidFaces, duplicateFaces, fragments, contradictedFaces: Int
    public let reorientedFaces, adjustedVertices, repairFaces, openEdges, structuralFaces, instances: Int
    public let depthFrames, photoFrames, texturedFaces, observedTexels, insideTexels: Int
    public let maxAdjustmentM, texturedAreaFraction, exposureMin, exposureMax: Double
    public let textureStatus: String?

    init(_ value: RPRStats, textureStatus: String?) {
        self.textureStatus = textureStatus
        inputFaces = Int(value.inputFaces)
        mergedVertices = Int(value.mergedVertices)
        invalidFaces = Int(value.invalidFaces)
        duplicateFaces = Int(value.duplicateFaces)
        fragments = Int(value.fragments)
        contradictedFaces = Int(value.contradictedFaces)
        reorientedFaces = Int(value.reorientedFaces)
        adjustedVertices = Int(value.adjustedVertices)
        repairFaces = Int(value.repairFaces)
        openEdges = Int(value.openEdges)
        structuralFaces = Int(value.structuralFaces)
        instances = Int(value.instances)
        depthFrames = Int(value.depthFrames)
        photoFrames = Int(value.photoFrames)
        texturedFaces = Int(value.texturedFaces)
        observedTexels = Int(value.observedTexels)
        insideTexels = Int(value.insideTexels)
        maxAdjustmentM = Double(value.maxAdjustmentM)
        texturedAreaFraction = Double(value.texturedAreaFraction)
        exposureMin = Double(value.exposureMin)
        exposureMax = Double(value.exposureMax)
    }
}

public struct ReconstructionTexture: Sendable {
    public let coordinates: [Float]
    public let hasPhoto: Data
    public let rgba: Data
    public let width, height: Int
}

public struct ReconstructionCandidate: Codable, Sendable {
    public let minimum, maximum: Point
    public let classification: UInt8

    public var box: TwinBox {
        TwinBox(name: classification == 0 ? "待确认实例" : TwinObjects.label(classification), classification: classification,
                center: (minimum+maximum)*0.5,
                size: Point(max(0.002, maximum.x-minimum.x), max(0.002, maximum.y-minimum.y),
                            max(0.002, maximum.z-minimum.z)))
    }
}

public struct ReconstructionOutput: Sendable {
    public let surface: SurfaceModel
    public let structure: SurfaceModel?
    public let texture: ReconstructionTexture?
    public let candidates: [ReconstructionCandidate]
    public let openBoundaries: [Point]
    public let metrics: ReconstructionMetrics
}

/// Construct and use the engine on a single worker. The journal's input bytes
/// are copied into bounded native working memory as each RGB-D frame is added.
public final class SurveyReconstruction {
    private let context: OpaquePointer

    public init() throws {
        guard let context = rpr_create() else { throw RoomError.invalid("无法分配重建内存") }
        self.context = context
    }

    deinit { rpr_destroy(context) }

    public func add(frame: FieldFrame, cameraToWorld: [Double], depth: [Float], confidence: Data,
                    rgba: Data? = nil, colorWidth: Int = 0, colorHeight: Int = 0) throws {
        guard RPContainer.rigid(cameraToWorld), frame.intrinsics.count == 4,
              let w = frame.depthWidth, let h = frame.depthHeight,
              (2...512).contains(w), (2...512).contains(h),
              (2...8192).contains(frame.width), (2...8192).contains(frame.height),
              depth.count == w*h, confidence.count == w*h,
              (0...1280).contains(colorWidth), (0...1280).contains(colorHeight),
              rgba.map({ colorWidth >= 2 && colorHeight >= 2 && $0.count == colorWidth*colorHeight*4 }) ?? (colorWidth == 0 && colorHeight == 0) else {
            throw RoomError.invalid("RGB-D 观测的姿态或数据长度无效")
        }
        let color = rgba ?? Data()
        let accepted = cameraToWorld.withUnsafeBufferPointer { world in
            frame.intrinsics.withUnsafeBufferPointer { intrinsics in
                depth.withUnsafeBufferPointer { pixels in
                    confidence.withUnsafeBytes { quality in
                        color.withUnsafeBytes { rgb in
                            rpr_add_frame(context, world.baseAddress, intrinsics.baseAddress,
                                          UInt32(frame.width), UInt32(frame.height), pixels.baseAddress,
                                          quality.bindMemory(to: UInt8.self).baseAddress, UInt32(w), UInt32(h),
                                          rgba == nil ? nil : rgb.bindMemory(to: UInt8.self).baseAddress,
                                          UInt32(colorWidth), UInt32(colorHeight))
                        }
                    }
                }
            }
        }
        guard accepted == 1 else { throw error() }
    }

    public func run(_ input: SurfaceModel, atlasResolution: Int = 1536) throws -> ReconstructionOutput {
        guard input.isMesh, atlasResolution == 0 || (128...2048).contains(atlasResolution) else {
            throw RoomError.invalid("重建需要观测三角面，且纹理尺寸须在支持范围内")
        }
        var vertices: [Float] = []
        vertices.reserveCapacity(input.vertices.count*3)
        for point in input.vertices {
            let p = input.yUp(point)
            vertices.append(Float(p.x))
            vertices.append(Float(p.y))
            vertices.append(Float(p.z))
        }
        var indices: [UInt32] = []
        var classification: [UInt8] = []
        indices.reserveCapacity(input.triangles.count*3)
        classification.reserveCapacity(input.triangles.count)
        for face in input.triangles {
            indices.append(face.a)
            indices.append(face.b)
            indices.append(face.c)
            classification.append(face.classification)
        }
        let accepted = vertices.withUnsafeBufferPointer { xyz in
            indices.withUnsafeBufferPointer { faces in
                classification.withUnsafeBufferPointer { labels in
                    let native = RPRMesh(positions: xyz.baseAddress, indices: faces.baseAddress, classes: labels.baseAddress,
                                         vertexCount: input.vertices.count, faceCount: input.triangles.count)
                    return rpr_run(context, native, UInt32(atlasResolution))
                }
            }
        }
        guard accepted == 1 else { throw error() }
        guard let model = try Self.decode(rpr_surface(context), note: "深度支持的优化表面") else {
            throw RoomError.invalid("当前扫描没有可显示的优化三角面")
        }
        let structure = try Self.decode(rpr_structure(context), note: "结构平面候选 · 保留观测边界")
        let native = rpr_texture(context)
        let texture: ReconstructionTexture?
        if let uv = native.uv, let hasPhoto = native.hasPhoto, let pixels = native.rgba, native.width > 0, native.height > 0 {
            let width = Int(native.width), height = Int(native.height)
            texture = ReconstructionTexture(
                coordinates: Array(UnsafeBufferPointer(start: uv, count: model.triangles.count*6)),
                hasPhoto: Data(bytes: hasPhoto, count: model.triangles.count),
                rgba: Data(bytes: pixels, count: width*height*4), width: width, height: height)
        } else { texture = nil }

        var count = 0
        let p = rpr_gaps(context, &count)
        let points = p.map { p in (0..<count).map { Self.point(p, $0*3) } } ?? []
        let instances = rpr_instances(context, &count)
        let candidates: [ReconstructionCandidate] = instances.map { instances in
            (0..<count).map { i in
                let candidate = instances[i]
                let lo = candidate.minimum, hi = candidate.maximum
                return ReconstructionCandidate(minimum: Point(Double(lo.0),Double(lo.1),Double(lo.2)),
                                               maximum: Point(Double(hi.0),Double(hi.1),Double(hi.2)),
                                               classification: candidate.classification)
            }
        } ?? []
        return ReconstructionOutput(surface: model, structure: structure, texture: texture, candidates: candidates,
                                    openBoundaries: points, metrics: ReconstructionMetrics(rpr_stats(context),
                                        textureStatus: rpr_texture_status(context).map { String(cString: $0) }))
    }

    private func error() -> RoomError {
        let reason = rpr_error(context).map { String(cString: $0) } ?? "unknown"
        return .invalid("重建无法继续（\(reason)）")
    }

    private static func point(_ p: UnsafePointer<Float>, _ i: Int) -> Point {
        Point(Double(p[i]),Double(p[i+1]),Double(p[i+2]))
    }

    private static func decode(_ mesh: RPRMesh, note: String) throws -> SurfaceModel? {
        guard mesh.faceCount > 0, let xyz = mesh.positions, let faces = mesh.indices, let labels = mesh.classes else { return nil }
        return try SurfaceModel(vertices: (0..<mesh.vertexCount).map { point(xyz,$0*3) },
                                triangles: (0..<mesh.faceCount).map {
                                    let i = $0*3
                                    return SurfaceTriangle(faces[i],faces[i+1],faces[i+2],classification: labels[$0])
                                }, note: note)
    }
}
