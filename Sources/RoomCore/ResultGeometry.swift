import Foundation

public enum ResultGeometry {
    private struct Document: Decodable {
        let asset: Asset
        let scene: Int
        let scenes: [Scene]
        let nodes: [Node]
        let meshes: [Mesh]
        let accessors: [Accessor]
        let bufferViews: [BufferView]
        let buffers: [Buffer]
        let extensionsRequired: [String]?
    }
    private struct Asset: Decodable { let version: String }
    private struct Scene: Decodable { let nodes: [Int] }
    private struct Node: Decodable {
        let mesh: Int
        let extras: Extras
        let translation: [Double]?
        let rotation: [Double]?
        let scale: [Double]?
        let matrix: [Double]?
        let children: [Int]?
    }
    private struct Extras: Decodable { let id: String }
    private struct Mesh: Decodable { let primitives: [Primitive] }
    private struct Primitive: Decodable {
        let attributes: [String: Int]
        let indices: Int
        let mode: Int?
    }
    private struct Accessor: Decodable {
        let bufferView: Int
        let componentType: Int
        let count: Int
        let type: String
        let byteOffset: Int?
    }
    private struct BufferView: Decodable {
        let buffer: Int
        let byteOffset: Int
        let byteLength: Int
        let byteStride: Int?
    }
    private struct Buffer: Decodable { let byteLength: Int; let uri: String? }

    /// World-baked uncompressed triangle profile produced by the v1 deterministic worker.
    public static func decode(_ data: Data) throws -> SurfaceModel {
        let error = RoomError.invalid("成果 GLB 格式、坐标或模型容量不受支持")
        guard (28...128 * 1024 * 1024).contains(data.count) else { throw error }
        return try data.withUnsafeBytes { raw in
            func read(_ i: Int) -> UInt32 { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i, as: UInt32.self)) }
            guard read(0) == 0x46546c67, read(4) == 2, Int(read(8)) == data.count, read(16) == 0x4e4f534a else { throw error }
            let jsonLength = Int(read(12))
            let binary = 28 + jsonLength
            guard jsonLength % 4 == 0, binary <= data.count, read(24+jsonLength) == 0x004e4942,
                  Int(read(20+jsonLength)) == data.count-binary else { throw error }
            let doc = try JSONDecoder().decode(Document.self, from: Data(raw[20..<20+jsonLength]))
            guard doc.asset.version == "2.0", doc.scenes.indices.contains(doc.scene), doc.nodes.count <= 4096,
                  doc.buffers.count == 1, doc.buffers[0].uri == nil,
                  doc.buffers[0].byteLength >= 0, doc.buffers[0].byteLength <= data.count-binary,
                  data.count-binary-doc.buffers[0].byteLength < 4, doc.extensionsRequired?.isEmpty ?? true else { throw error }
            let scene = doc.scenes[doc.scene]
            var points: [Point] = [], faces: [SurfaceTriangle] = []
            var ids: Set<String> = []

            func offset(_ number: Int, type: String, bytes: Int, component: Int, limit: Int) throws -> (Int, Int) {
                guard doc.accessors.indices.contains(number) else { throw error }
                let a = doc.accessors[number]
                guard doc.bufferViews.indices.contains(a.bufferView), a.componentType == component, a.type == type,
                      a.count > 0, a.count <= limit else { throw error }
                let v = doc.bufferViews[a.bufferView]
                let inner = a.byteOffset ?? 0
                guard v.buffer == 0, v.byteStride == nil, v.byteOffset >= 0, v.byteOffset <= doc.buffers[0].byteLength,
                      v.byteLength >= 0, v.byteLength <= doc.buffers[0].byteLength-v.byteOffset,
                      inner >= 0, inner <= v.byteLength, bytes*a.count <= v.byteLength-inner else { throw error }
                return (binary+v.byteOffset+inner, a.count)
            }

            for index in scene.nodes {
                guard doc.nodes.indices.contains(index) else { throw error }
                let n = doc.nodes[index]
                guard doc.meshes.indices.contains(n.mesh), RPContainer.isID(n.extras.id), ids.insert(n.extras.id).inserted,
                      n.matrix == nil, n.translation == nil, n.rotation == nil, n.scale == nil, n.children?.isEmpty ?? true
                else { throw error }
                let primitives = doc.meshes[n.mesh].primitives
                guard (1...64).contains(primitives.count) else { throw error }
                for p in primitives {
                    guard p.mode == nil || p.mode == 4, let pos = p.attributes["POSITION"] else { throw error }
                    let (start, count) = try offset(pos, type: "VEC3", bytes: 12, component: 5126, limit: 1_000_000-points.count)
                    let (first, indices) = try offset(p.indices, type: "SCALAR", bytes: 4, component: 5125, limit: (2_000_000-faces.count)*3)
                    guard indices % 3 == 0 else { throw error }
                    let base = UInt32(points.count)
                    for i in 0..<count {
                        let k = start + i*12
                        points.append(Point(Double(Float(bitPattern: read(k))), Double(Float(bitPattern: read(k+4))),
                                            Double(Float(bitPattern: read(k+8)))))
                    }
                    for i in stride(from: 0, to: indices, by: 3) {
                        let a = read(first+i*4), b = read(first+i*4+4), c = read(first+i*4+8)
                        guard a < count, b < count, c < count, a != b, b != c, a != c else { throw error }
                        faces.append(SurfaceTriangle(base+a, base+b, base+c))
                    }
                }
            }
            guard !faces.isEmpty else { throw error }
            return try SurfaceModel(vertices: points, triangles: faces, note: "RoomPrecision 外部验收成果")
        }
    }
}

public struct FieldResultReport: Decodable, Sendable {
    public struct Check: Decodable, Sendable {
        public let id: String
        public let required: Bool
        public let status: String
        public let reason: String
        public let expected: Double?
        public let actual: Double?
        public let delta: Double?
        public let tolerance: Double?
        public let unit: String?
        public let checks: [String: Evidence]?
    }

    public struct Evidence: Decodable, Sendable {
        public let expected: Double
        public let actual: Double
        public let delta: Double?
        public let tolerance: Double?
    }

    public let schemaVersion: Int
    public let projectId: String
    public let captureRevision: Int
    public let inputManifestHash: String
    public let modelHashes: [String: String]
    public let verifier: String
    public let status: String
    public let checks: [Check]

    public func verifyAgainst(_ manifest: RPPackageManifest) throws {
        let mandatory = checks.filter(\.required)
        let computed = mandatory.contains(where: { $0.status == "FAIL" }) ? "FAIL" :
            mandatory.isEmpty || mandatory.contains(where: { $0.status == "UNKNOWN" }) ? "UNKNOWN" : "PASS"
        guard schemaVersion == 1, projectId == manifest.projectId, captureRevision == manifest.captureRevision,
              inputManifestHash == manifest.inputManifestHash, status == computed, status == manifest.state,
              !verifier.isEmpty, (1...4096).contains(checks.count),
              checks.allSatisfy({ ["PASS", "FAIL", "UNKNOWN", "NOT_APPLICABLE"].contains($0.status) &&
                  ($0.status != "NOT_APPLICABLE" || !$0.reason.isEmpty) }),
              let asBuilt = modelHashes["as_built"], let designed = modelHashes["designed"],
              manifest.files.first(where: { $0.path == "model/as_built.glb" })?.sha256 == asBuilt,
              manifest.files.first(where: { $0.path == "model/designed.glb" })?.sha256 == designed else {
            throw RoomError.invalid("验收报告与成果几何或工程版本不一致")
        }
    }
}
