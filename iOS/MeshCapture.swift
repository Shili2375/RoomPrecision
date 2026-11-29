import ARKit
import RoomCore
import simd

enum MeshCapture {
    // Copy the final ARKit anchor buffers while the session is still alive.
    // Anchors are the system's fused surface, not triangles invented from the bounding rectangle.
    static func snapshot(_ frame:ARFrame?) -> SurfaceModel? {
        guard let frame else{return nil}
        let anchors=frame.anchors.compactMap{$0 as? ARMeshAnchor}.sorted{$0.identifier.uuidString<$1.identifier.uuidString}
        var vertices:[Point]=[], faces:[SurfaceTriangle]=[], skipped=0
        for anchor in anchors {
            let g=anchor.geometry,v=g.vertices,f=g.faces
            guard v.count>0,f.count>0,f.indexCountPerPrimitive==3,
              f.bytesPerIndex==2 || f.bytesPerIndex==4,
              v.stride>=12, v.offset>=0, v.offset+(v.count-1)*v.stride+12<=v.buffer.length,
              f.count*3*f.bytesPerIndex<=f.buffer.length else {skipped+=1;continue}
            guard vertices.count+v.count<=600_000,faces.count+f.count<=1_000_000 else {skipped+=1;continue}
            let offset=UInt32(vertices.count), vp=UnsafeRawPointer(v.buffer.contents()), fp=UnsafeRawPointer(f.buffer.contents())
            var local:[Point]=[]
            local.reserveCapacity(v.count)
            for i in 0..<v.count {
                let k=v.offset+i*v.stride
                let x=vp.loadUnaligned(fromByteOffset:k,as:Float.self),y=vp.loadUnaligned(fromByteOffset:k+4,as:Float.self),z=vp.loadUnaligned(fromByteOffset:k+8,as:Float.self)
                let p=anchor.transform*SIMD4<Float>(x,y,z,1)
                local.append(Point(Double(p.x),Double(p.y),Double(p.z)))
            }
            guard local.allSatisfy({[$0.x,$0.y,$0.z].allSatisfy{$0.isFinite && abs($0)<10000}}) else {skipped+=1;continue}
            vertices.append(contentsOf:local)
            func index(_ i:Int)->UInt32 {
                let o=i*f.bytesPerIndex
                return f.bytesPerIndex==2 ? UInt32(fp.loadUnaligned(fromByteOffset:o,as:UInt16.self)) : fp.loadUnaligned(fromByteOffset:o,as:UInt32.self)
            }
            for i in 0..<f.count {
                let a=index(i*3),b=index(i*3+1),c=index(i*3+2)
                guard Int(a)<v.count,Int(b)<v.count,Int(c)<v.count,a != b,b != c,a != c else{continue}
                var semantic:UInt8=0
                if let cls=g.classification, i<cls.count {
                    let byte=cls.offset+i*cls.stride
                    if byte>=0,byte<cls.buffer.length {semantic=cls.buffer.contents().load(fromByteOffset:byte,as:UInt8.self)}
                }
                faces.append(SurfaceTriangle(offset+a,offset+b,offset+c,classification:semantic))
            }
        }
        guard !faces.isEmpty else{return nil}
        let note="ARKit 实测表面网格 · 语义着色非照片纹理 · 未应用自定义深度标定/轮间配准。"+(skipped>0 ? " 有 \(skipped) 个网格块因容量或数据异常未保存。":"")
        return try? SurfaceModel(vertices:vertices,triangles:faces,note:note)
    }
}
