import Foundation

public struct TwinBox:Codable,Identifiable,Sendable {
    public var id=UUID()
    public var name:String
    public var classification:UInt8
    public var center:Point
    /// Width X, height Y, depth Z, metres.
    public var size:Point
    public var measured:Bool
    public var provenance:String
    public init(name:String,classification:UInt8=0,center:Point,size:Point,measured:Bool=false,provenance:String="用户标注的包络"){
        self.name=name;self.classification=classification;self.center=center;self.size=size;self.measured=measured;self.provenance=provenance
    }
    public func validate()throws{
        guard !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
          [center.x,center.y,center.z].allSatisfy({$0.isFinite && abs($0)<10000}),
          [size.x,size.y,size.z].allSatisfy({$0.isFinite && (0.005...100).contains($0)}) else {throw RoomError.invalid("对象尺寸或位置无效")}
    }
    public static func between(_ a:Point,_ b:Point,name:String="新建对象",classification:UInt8=0)->TwinBox {
        TwinBox(name:name,classification:classification,center:Point((a.x+b.x)/2,(a.y+b.y)/2,(a.z+b.z)/2),size:Point(max(0.02,abs(a.x-b.x)),max(0.02,abs(a.y-b.y)),max(0.02,abs(a.z-b.z))))
    }
}
public enum TwinObjects {
    public static func label(_ code:UInt8)->String {switch code{case 1:return "墙";case 2:return "地板";case 3:return "天花板";case 4:return "桌";case 5:return "座椅";case 6:return "窗";case 7:return "门";default:return "其他"}}
    private struct Key:Hashable{let x:Int,y:Int,z:Int,c:UInt8}
    private struct Bounds {
        var lo:Point,hi:Point
        var count=0
        init(_ p:Point){lo=p;hi=p}
        mutating func add(_ p:Point){lo=Point(min(lo.x,p.x),min(lo.y,p.y),min(lo.z,p.z));hi=Point(max(hi.x,p.x),max(hi.y,p.y),max(hi.z,p.z))}
        mutating func merge(_ b:Bounds){add(b.lo);add(b.hi);count+=b.count}
    }
    /// Semantic connected components; proposals only. Nearby objects can merge.
    public static func propose(_ model:SurfaceModel)->[TwinBox]{
        let cell=0.12
        var bins:[Key:Bounds]=[:]
        for f in model.triangles where (4...7).contains(f.classification){
            let a=model.vertices[Int(f.a)],b=model.vertices[Int(f.b)],c=model.vertices[Int(f.c)]
            let k=Key(x:Int(floor((a.x+b.x+c.x)/3/cell)),y:Int(floor((a.y+b.y+c.y)/3/cell)),z:Int(floor((a.z+b.z+c.z)/3/cell)),c:f.classification)
            var bounds=bins[k] ?? Bounds(a);bounds.add(a);bounds.add(b);bounds.add(c);bounds.count+=1;bins[k]=bounds
        }
        var found:[(TwinBox,Int)]=[]
        while let seed=bins.keys.first {
            guard var bounds=bins.removeValue(forKey:seed) else{continue}
            var queue=[seed],cursor=0
            while cursor<queue.count {
                let p=queue[cursor];cursor+=1
                for x in -1...1{for y in -1...1{for z in -1...1{
                    let k=Key(x:p.x+x,y:p.y+y,z:p.z+z,c:p.c)
                    if let b=bins.removeValue(forKey:k){bounds.merge(b);queue.append(k)}
                }}}
            }
            guard bounds.count>=12 else{continue}
            var box=TwinBox.between(bounds.lo,bounds.hi,name:label(seed.c),classification:seed.c)
            guard max(box.size.x,max(box.size.y,box.size.z))>=0.15,(try? box.validate()) != nil else{continue}
            box.provenance="ARKit 语义网格连通区域的估计包络，需人工核对"
            found.append((box,bounds.count))
        }
        return found.sorted{$0.1>$1.1}.prefix(100).enumerated().map{i,p in var b=p.0;b.name+=" \(i+1)";return b}
    }
    /// Separate planar panels estimated from a rectangular fit; no claim about wall thickness.
    public static func shell(_ result:RoomResult,correction:TwinCorrection)throws->[TwinBox]{
        guard result.faces.count==6,result.faces.allSatisfy({$0.coverage>=0.3 && $0.support>=50}) else{throw RoomError.invalid("六面覆盖不足，不能生成可信矩形结构；可手工添加对象")}
        // Caller must supply a Y-up fit with yaw fixed at zero in the aligned frame.
        guard result.upAxis == .y,abs(result.yawDegrees)<0.001 else{throw RoomError.invalid("结构拟合与模型坐标系不一致")}
        let x0=correction.x.apply(result.faces[0].coordinateM),x1=correction.x.apply(result.faces[1].coordinateM)
        let z0=correction.z.apply(result.faces[2].coordinateM),z1=correction.z.apply(result.faces[3].coordinateM)
        let y0=correction.y.apply(result.faces[4].coordinateM),y1=correction.y.apply(result.faces[5].coordinateM)
        let x=(x0+x1)/2,y=(y0+y1)/2,z=(z0+z1)/2,l=x1-x0,h=y1-y0,w=z1-z0,t=0.02
        func p(_ name:String,_ kind:UInt8,_ c:Point,_ s:Point)->TwinBox{TwinBox(name:name,classification:kind,center:c,size:s,provenance:"矩形结构拟合；20 mm 为展示厚度，非实测墙厚；未自动切割门窗")}
        let out=[p("墙 A−",1,Point(x0-t/2,y,z),Point(t,h,w)),p("墙 A+",1,Point(x1+t/2,y,z),Point(t,h,w)),p("墙 B−",1,Point(x,y,z0-t/2),Point(l,h,t)),p("墙 B+",1,Point(x,y,z1+t/2),Point(l,h,t)),p("地板",2,Point(x,y0-t/2,z),Point(l,t,w)),p("天花板",3,Point(x,y1+t/2,z),Point(l,t,w))]
        for b in out{try b.validate()};return out
    }
}
public struct TwinDocument:Codable,Sendable {
    public var version=1
    public var vertices:[Point]
    public var triangles:[SurfaceTriangle]
    public var note:String
    public var sourceYawDegrees:Double
    public var rgbdJSON:Data?
    public var measurements:[MeasuredSegment]
    public var boxes:[TwinBox]
    public init(model:SurfaceModel,measurements:[MeasuredSegment],boxes:[TwinBox],sourceYawDegrees:Double=0,rgbdJSON:Data?=nil){
        vertices=model.vertices;triangles=model.triangles;note=model.note;self.measurements=measurements;self.boxes=boxes;self.sourceYawDegrees=sourceYawDegrees;self.rgbdJSON=rgbdJSON
    }
    public func model()throws->SurfaceModel{
        guard version==1,sourceYawDegrees.isFinite,(rgbdJSON?.count ?? 0)<250_000_000,measurements.count<=64,boxes.count<=250,Set(boxes.map(\.id)).count==boxes.count else{throw RoomError.invalid("项目版本或容量无效")}
        for b in boxes{try b.validate()}
        _=try TwinSolver.solve(measurements)
        return try SurfaceModel(vertices:vertices,triangles:triangles,up:.y,note:note)
    }
}
