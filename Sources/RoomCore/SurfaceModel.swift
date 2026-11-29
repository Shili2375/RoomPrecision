import Foundation

public struct SurfaceTriangle: Codable, Sendable {
    public let a:UInt32,b:UInt32,c:UInt32
    /// ARKit semantic class, zero means unknown.
    public let classification:UInt8
    public init(_ a:UInt32,_ b:UInt32,_ c:UInt32,classification:UInt8=0){self.a=a;self.b=b;self.c=c;self.classification=classification}
}
public struct SurfaceModel: Sendable, Identifiable {
    public let id=UUID()
    public let vertices:[Point]
    public let triangles:[SurfaceTriangle]
    public let up:UpAxis
    public let note:String
    public init(vertices:[Point],triangles:[SurfaceTriangle],up:UpAxis = .y,note:String="") throws {
        guard !vertices.isEmpty, vertices.count<=1_000_000, triangles.count<=2_000_000,
          vertices.allSatisfy({[$0.x,$0.y,$0.z].allSatisfy{$0.isFinite && abs($0)<10000}}) else {throw RoomError.invalid("无有效三维顶点或超出模型容量")}
        self.vertices=vertices;self.up=up;self.note=note
        self.triangles=triangles.filter{Int($0.a)<vertices.count && Int($0.b)<vertices.count && Int($0.c)<vertices.count && $0.a != $0.b && $0.b != $0.c && $0.a != $0.c}
    }
    public var isMesh:Bool {!triangles.isEmpty}
    public func yUp(_ p:Point)->Point {up == .y ? p : Point(p.x,p.z,-p.y)}
    public func obj()->Data {
        var data=Data("# RoomPrecision observed surface, metres, Y-up; not a certified survey\n".utf8)
        for p in vertices {let q=yUp(p);data.append(Data("v \(q.x) \(q.y) \(q.z)\n".utf8))}
        if isMesh {
            for group in Set(triangles.map(\.classification)).sorted() {
                data.append(Data("g class_\(group)\n".utf8))
                for f in triangles where f.classification==group {data.append(Data("f \(Int(f.a)+1) \(Int(f.b)+1) \(Int(f.c)+1)\n".utf8))}
            }
        } else {
            for i in vertices.indices {data.append(Data("p \(i+1)\n".utf8))}
        }
        return data
    }
    public func ply()->Data {
        let header="ply\nformat binary_little_endian 1.0\ncomment RoomPrecision observed surface metres Y-up\n element vertex \(vertices.count)\nproperty float x\nproperty float y\nproperty float z\n".replacingOccurrences(of:"\n element",with:"\nelement")+(isMesh ? "element face \(triangles.count)\nproperty list uchar uint vertex_indices\nproperty uchar classification\n":"")+"end_header\n"
        var data=Data(header.utf8)
        data.reserveCapacity(data.count+vertices.count*12+triangles.count*14)
        func add(_ x:UInt32){var b=x.littleEndian;withUnsafeBytes(of:&b){data.append(contentsOf:$0)}}
        for p in vertices {let q=yUp(p);add(Float(q.x).bitPattern);add(Float(q.y).bitPattern);add(Float(q.z).bitPattern)}
        for f in triangles {data.append(3);add(f.a);add(f.b);add(f.c);data.append(f.classification)}
        return data
    }
}
