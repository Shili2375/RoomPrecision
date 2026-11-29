import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct RPPackageManifest: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let path: String
        public let bytes: UInt64
        public let sha256: String
        public let mediaType: String
        public let role: String
    }

    public struct Missing: Codable, Sendable {
        public let path: String
        public let reason: String

        public init(_ path: String, _ reason: String) {
            self.path = path
            self.reason = reason
        }
    }

    public struct Coordinates: Codable, Sendable {
        public var up = "Y"
        public var handedness = "right"
        public var matrixOrder = "column-major"
        public var cameraConvention = "ARKit +Y up, -Z forward; image origin top-left"
        public var roomAxes = "X/Z horizontal; Y vertical"
        public var worldFromCapture: [Double]?

        public init(worldFromCapture: [Double]?) {
            self.worldFromCapture = worldFromCapture
        }

        public func encode(to encoder: Encoder) throws {
            var out = encoder.container(keyedBy: CodingKeys.self)
            try out.encode(up, forKey: .up)
            try out.encode(handedness, forKey: .handedness)
            try out.encode(matrixOrder, forKey: .matrixOrder)
            try out.encode(cameraConvention, forKey: .cameraConvention)
            try out.encode(roomAxes, forKey: .roomAxes)
            try out.encode(worldFromCapture, forKey: .worldFromCapture)
        }
    }

    public var schemaVersion = 1
    public var kind: String
    public var projectId: String
    public var captureRevision: Int
    public var createdAt: String
    public var appVersion: String
    public var device: String
    public var os: String
    public var unit = ["geometry": "m", "measurement": "mm", "angle": "deg"]
    public var coordinates: Coordinates
    public var files: [Entry] = []
    public var missing: [Missing]
    public var sources: [String]
    public var state = "draft"
    public var inputManifestHash: String?
    public var tools: [String: String]?
    public var sourceProvider: String?
    public var sourceVersion: String?
    public var sourceExportFormat: String?
    public var sourceArchiveHash: String?
    public var importerVersion: String?
    public var conversionEvidence: [String: String]?
    public var transformSource: String?

    public struct ExternalSource: Codable, Sendable {
        public let sourceProvider: String
        public let sourceVersion: String
        public let sourceExportFormat: String
        public let sourceArchiveHash: String
        public let importerVersion: String
        public let conversionEvidence: [String: String]
        public let transformSource: String
    }

    public var externalSource: ExternalSource? {
        guard let sourceProvider, let sourceVersion, let sourceExportFormat, let sourceArchiveHash,
              let importerVersion, let conversionEvidence, let transformSource else { return nil }
        return ExternalSource(sourceProvider: sourceProvider, sourceVersion: sourceVersion,
                              sourceExportFormat: sourceExportFormat, sourceArchiveHash: sourceArchiveHash,
                              importerVersion: importerVersion, conversionEvidence: conversionEvidence, transformSource: transformSource)
    }

    public mutating func attach(_ source: ExternalSource) {
        sourceProvider = source.sourceProvider
        sourceVersion = source.sourceVersion
        sourceExportFormat = source.sourceExportFormat
        sourceArchiveHash = source.sourceArchiveHash
        importerVersion = source.importerVersion
        conversionEvidence = source.conversionEvidence
        transformSource = source.transformSource
    }

    public init(kind: String, projectId: String, captureRevision: Int, createdAt: String, appVersion: String,
                device: String, os: String, worldFromCapture: [Double]?, missing: [Missing], sources: [String]) {
        self.kind = kind
        self.projectId = projectId
        self.captureRevision = captureRevision
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.device = device
        self.os = os
        coordinates = Coordinates(worldFromCapture: worldFromCapture)
        self.missing = missing
        self.sources = sources
    }
}

public enum RPContainer {
    public struct Source: Sendable {
        public let path: String
        public let url: URL
        public let mediaType: String
        public let role: String

        public init(_ path: String, _ url: URL, _ mediaType: String, _ role: String) {
            self.path = path
            self.url = url
            self.mediaType = mediaType
            self.role = role
        }
    }

    public static let identity: [Double] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    public static let block = 1024 * 1024
    private static let magic = Data("RPSCAN1\n".utf8)
    private static let maxManifest = 8 * block
    private static let maxFile = UInt64(8) << 30
    private static let maxTotal = UInt64(32) << 30
    private static let reserved = Set(["con", "prn", "aux", "nul"] + (0...9).flatMap { ["com\($0)", "lpt\($0)"] })

    public static func newID() -> String { UUID().uuidString.lowercased() }

    public static func isID(_ value: String) -> Bool {
        UUID(uuidString: value)?.uuidString.lowercased() == value
    }

    public static func pathIsSafe(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        func simple(_ c: UInt8) -> Bool {
            (48...57).contains(c) || (65...90).contains(c) || (97...122).contains(c) || c == 45 || c == 95
        }
        return !path.isEmpty && path.utf8.count <= 512 && parts.first?.lowercased() != "manifest.json"
            && parts.allSatisfy { part in
                let bytes = part.utf8
                guard let first = bytes.first, simple(first), bytes.count <= 128, bytes.last != 46,
                      let stem = part.split(separator: ".").first, !reserved.contains(stem.lowercased()) else { return false }
                return bytes.allSatisfy { simple($0) || $0 == 46 }
            }
    }

    public static func rigid(_ value: [Double]) -> Bool {
        guard value.count == 16, value.allSatisfy({ $0.isFinite && abs($0) < 10_000 }),
              abs(value[3]) < 1e-5, abs(value[7]) < 1e-5, abs(value[11]) < 1e-5, abs(value[15]-1) < 1e-5 else { return false }
        for i in 0..<3 {
            for j in 0..<3 {
                let dot = (0..<3).reduce(0.0) { $0 + value[4*i+$1]*value[4*j+$1] }
                if abs(dot - (i == j ? 1 : 0)) >= 1e-4 { return false }
            }
        }
        let a = SIMD3(value[0], value[1], value[2])
        let b = SIMD3(value[4], value[5], value[6])
        let c = SIMD3(value[8], value[9], value[10])
        let volume = a.x*(b.y*c.z-b.z*c.y) + a.y*(b.z*c.x-b.x*c.z) + a.z*(b.x*c.y-b.y*c.x)
        return volume > 0.999
    }

    public static func isHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func validate(_ m: RPPackageManifest) throws -> UInt64 {
        func text(_ s: String, limit: Int = 256) -> Bool {
            !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && s.count <= limit
        }
        let sourceTypes = Set(["manual_measured", "sensor_observed", "algorithm_fitted", "ai_estimated", "user_design", "synthetic"])
        let time = ISO8601DateFormatter()
        let date = time.date(from: m.createdAt)
        time.formatOptions.insert(.withFractionalSeconds)
        guard m.schemaVersion == 1, isID(m.projectId), (0...Int(Int32.max)).contains(m.captureRevision),
              date != nil || time.date(from: m.createdAt) != nil,
              [m.appVersion, m.device, m.os].allSatisfy({ text($0) }),
              m.unit == ["geometry": "m", "measurement": "mm", "angle": "deg"],
              m.coordinates.up == "Y", m.coordinates.handedness == "right", m.coordinates.matrixOrder == "column-major",
              m.coordinates.cameraConvention == "ARKit +Y up, -Z forward; image origin top-left",
              m.coordinates.roomAxes == "X/Z horizontal; Y vertical",
              m.coordinates.worldFromCapture.map(rigid) ?? true,
              !m.sources.isEmpty, Set(m.sources).count == m.sources.count, Set(m.sources).isSubset(of: sourceTypes),
              (1...50_000).contains(m.files.count), m.missing.count <= 50_000 else {
            throw RoomError.invalid("无效的工程清单、单位、坐标约定或版本")
        }
        if m.kind == "result" {
            guard ["PASS", "FAIL", "UNKNOWN"].contains(m.state), m.inputManifestHash.map(isHash) == true,
                  let tools = m.tools, !tools.isEmpty, tools.allSatisfy({ text($0.key) && text($0.value) }) else {
                throw RoomError.invalid("无效的建模成果清单")
            }
        } else {
            guard ["scan", "summary"].contains(m.kind), m.state == "draft", m.tools == nil, m.inputManifestHash == nil else {
                throw RoomError.invalid("无效的采集工程状态")
            }
        }
        if [m.sourceProvider, m.sourceVersion, m.sourceExportFormat, m.sourceArchiveHash, m.importerVersion, m.transformSource]
            .contains(where: { $0 != nil }) || m.conversionEvidence != nil {
            guard let source = m.externalSource, isHash(source.sourceArchiveHash),
                  [source.sourceProvider, source.sourceVersion, source.sourceExportFormat, source.importerVersion, source.transformSource]
                    .allSatisfy({ text($0) }),
                  let status = source.conversionEvidence["status"], ["SYNTHETIC", "UNKNOWN"].contains(status),
                  source.conversionEvidence.allSatisfy({ text($0.key) && text($0.value, limit: 2048) }) else {
                throw RoomError.invalid("第三方采集转换记录无效")
            }
        }

        var names: Set<String> = []
        var parents: Set<String> = []
        var total: UInt64 = 0
        for entry in m.files {
            let name = entry.path.lowercased()
            guard pathIsSafe(entry.path), names.insert(name).inserted, !parents.contains(name),
                  entry.bytes > 0, entry.bytes <= maxFile, isHash(entry.sha256), text(entry.mediaType), text(entry.role) else {
                throw RoomError.invalid("无效或重复的工程路径：\(entry.path)")
            }
            var parent = ""
            for part in name.split(separator: "/").dropLast() {
                parent = parent.isEmpty ? String(part) : parent + "/" + part
                guard !names.contains(parent) else { throw RoomError.invalid("工程路径冲突：\(parent)") }
                parents.insert(parent)
            }
            total += entry.bytes
            guard total <= maxTotal else { throw RoomError.invalid("工程数据超过 32 GiB") }
        }
        for missing in m.missing {
            guard pathIsSafe(missing.path), names.insert(missing.path.lowercased()).inserted, text(missing.reason, limit: 2048) else {
                throw RoomError.invalid("无效的缺失记录：\(missing.path)")
            }
        }
        return total
    }

    public static func requireSpace(at directory: URL, bytes: UInt64) throws {
        let space = try directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space, space >= 0, UInt64(space) < bytes { throw RoomError.invalid("磁盘空间不足") }
    }

    private static func read(_ file: FileHandle, count: Int) throws -> Data {
        let bytes = try file.read(upToCount: count) ?? Data()
        guard bytes.count == count else { throw RoomError.invalid("工程包被截断") }
        return bytes
    }

    private static func copy(_ input: FileHandle, count: UInt64, to out: FileHandle? = nil) throws -> String {
        var hash = RPHash()
        var left = count
        while left > 0 {
            let data = try read(input, count: Int(min(left, UInt64(block))))
            hash.update(data)
            try out?.write(contentsOf: data)
            left -= UInt64(data.count)
        }
        return hash.hexDigest()
    }

    public static func sha256(_ data: Data) -> String {
        var hash = RPHash()
        hash.update(data)
        return hash.hexDigest()
    }

    public static func fileSHA256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        try file.seek(toOffset: 0)
        return try copy(file, count: size)
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    @discardableResult
    public static func write(_ metadata: RPPackageManifest, sources: [Source], to output: URL) throws -> String {
        guard (1...50_000).contains(sources.count) else { throw RoomError.invalid("工程文件数量无效") }
        var manifest = metadata
        let sorted = sources.sorted { $0.path < $1.path }
        var payloadBytes: UInt64 = 0
        manifest.files = try sorted.map { source in
            guard pathIsSafe(source.path) else { throw RoomError.invalid("无效的工程文件路径") }
            let info = try source.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true,
                  let size = info.fileSize, size > 0, UInt64(size) <= maxFile else {
                throw RoomError.invalid("工程来源文件无效：\(source.path)")
            }
            payloadBytes += UInt64(size)
            guard payloadBytes <= maxTotal else { throw RoomError.invalid("工程数据超过 32 GiB") }
            return RPPackageManifest.Entry(path: source.path, bytes: UInt64(size), sha256: try fileSHA256(source.url),
                                           mediaType: source.mediaType, role: source.role)
        }
        let size = try validate(manifest)
        let encoded = try encoder().encode(manifest)
        guard encoded.count <= maxManifest else { throw RoomError.invalid("工程清单超过 8 MiB") }
        let fm = FileManager.default
        let directory = output.deletingLastPathComponent()
        try requireSpace(at: directory, bytes: size + UInt64(encoded.count + 32 * block))
        let staging = directory.appendingPathComponent(".rpscan-" + newID())
        guard fm.createFile(atPath: staging.path, contents: nil) else { throw RoomError.invalid("无法创建工程包") }
        defer { try? fm.removeItem(at: staging) }
        let out = try FileHandle(forWritingTo: staging)
        defer { try? out.close() }
        try out.write(contentsOf: magic)
        var length = UInt64(encoded.count).littleEndian
        try out.write(contentsOf: withUnsafeBytes(of: &length) { Data($0) })
        try out.write(contentsOf: encoded)
        for (entry, source) in zip(manifest.files, sorted) {
            let input = try FileHandle(forReadingFrom: source.url)
            defer { try? input.close() }
            guard try copy(input, count: entry.bytes, to: out) == entry.sha256,
                  (try input.read(upToCount: 1) ?? Data()).isEmpty else {
                throw RoomError.invalid("导出时文件变化：\(entry.path)")
            }
        }
        try out.synchronize()
        try out.close()
        // Each export URL is unique. A conflicting name stays untouched.
        try fm.moveItem(at: staging, to: output)
        return sha256(encoded)
    }

    public static func inspect(_ url: URL, extractTo destination: URL? = nil) throws -> (RPPackageManifest, String) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard try read(input, count: magic.count) == magic else { throw RoomError.invalid("不支持的工程容器") }
        let length = try read(input, count: 8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard length > 0, length <= maxManifest else { throw RoomError.invalid("清单大小无效") }
        let raw = try read(input, count: Int(length))
        let manifest = try JSONDecoder().decode(RPPackageManifest.self, from: raw)
        let total = try validate(manifest)
        let start = UInt64(magic.count + 8) + length
        guard try input.seekToEnd() == start + total else { throw RoomError.invalid("工程包数据长度不匹配") }
        try input.seek(toOffset: start)
        let fm = FileManager.default
        var staging: URL?
        if let destination {
            let parent = destination.deletingLastPathComponent()
            try requireSpace(at: parent, bytes: total + UInt64(32 * block))
            let stage = parent.appendingPathComponent(".extract-" + newID(), isDirectory: true)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            staging = stage
        }
        defer { if let staging { try? fm.removeItem(at: staging) } }
        for entry in manifest.files {
            var digest: String
            if let staging {
                let path = staging.appendingPathComponent(entry.path)
                try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard fm.createFile(atPath: path.path, contents: nil) else { throw RoomError.invalid("无法写入 \(entry.path)") }
                let out = try FileHandle(forWritingTo: path)
                defer { try? out.close() }
                digest = try copy(input, count: entry.bytes, to: out)
            } else {
                digest = try copy(input, count: entry.bytes)
            }
            guard digest == entry.sha256 else { throw RoomError.invalid("SHA-256 校验失败：\(entry.path)") }
        }
        guard (try input.read(upToCount: 1) ?? Data()).isEmpty else { throw RoomError.invalid("工程包含额外数据") }
        if let staging, let destination {
            try raw.write(to: staging.appendingPathComponent("manifest.json"), options: .atomic)
            try fm.moveItem(at: staging, to: destination)
        }
        return (manifest, sha256(raw))
    }
}

#if canImport(CryptoKit)
private struct RPHash {
    private var hash = SHA256()

    mutating func update(_ data: Data) { hash.update(data: data) }
    func hexDigest() -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
}
#else
// FIPS 180-4 SHA-256 for SwiftPM hosts without CryptoKit.
private struct RPHash {
    private static let constants: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]
    private var state: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private var remainder = Data()
    private var received: UInt64 = 0

    mutating func update(_ data: Data) {
        received += UInt64(data.count)
        let combined = remainder.isEmpty ? data : remainder + data
        let end = combined.count / 64 * 64
        combined.withUnsafeBytes { bytes in
            for start in stride(from: 0, to: end, by: 64) { compress(bytes, start: start) }
        }
        remainder = Data(combined.dropFirst(end))
    }

    func hexDigest() -> String {
        var final = self
        var tail = Data([0x80])
        while (remainder.count + tail.count) % 64 != 56 { tail.append(0) }
        var bits = (received * 8).bigEndian
        Swift.withUnsafeBytes(of: &bits) { tail.append(contentsOf: $0) }
        final.update(tail)
        return final.state.map { String(format: "%08x", $0) }.joined()
    }

    private mutating func compress(_ data: UnsafeRawBufferPointer, start: Int) {
        func rotate(_ value: UInt32, _ by: UInt32) -> UInt32 { (value >> by) | (value << (32-by)) }
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 { w[i] = UInt32(bigEndian: data.loadUnaligned(fromByteOffset: start + i*4, as: UInt32.self)) }
        for i in 16..<64 {
            let x = w[i-15], y = w[i-2]
            let s0 = rotate(x, 7) ^ rotate(x, 18) ^ (x >> 3)
            let s1 = rotate(y, 17) ^ rotate(y, 19) ^ (y >> 10)
            w[i] = w[i-16] &+ s0 &+ w[i-7] &+ s1
        }
        var a = state[0], b = state[1], c = state[2], d = state[3]
        var e = state[4], f = state[5], g = state[6], h = state[7]
        for i in 0..<64 {
            let t1 = h &+ (rotate(e, 6) ^ rotate(e, 11) ^ rotate(e, 25)) &+ ((e & f) ^ (~e & g)) &+ Self.constants[i] &+ w[i]
            let t2 = (rotate(a, 2) ^ rotate(a, 13) ^ rotate(a, 22)) &+ ((a & b) ^ (a & c) ^ (b & c))
            h = g; g = f; f = e; e = d &+ t1
            d = c; c = b; b = a; a = t1 &+ t2
        }
        for (i, value) in [a, b, c, d, e, f, g, h].enumerated() { state[i] = state[i] &+ value }
    }
}
#endif
