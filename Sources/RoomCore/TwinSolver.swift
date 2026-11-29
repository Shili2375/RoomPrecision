import Foundation

public enum TwinAxis:String,Codable,CaseIterable,Sendable {case x,y,z
    public var title:String {switch self{case .x:return "A / X";case .y:return "高度 / Y";case .z:return "B / Z"}}
    public func value(_ p:Point)->Double {switch self{case .x:return p.x;case .y:return p.y;case .z:return p.z}}
}
public enum ReferenceRole:String,Codable,CaseIterable,Sendable {case calibration,validation
    public var title:String {self == .calibration ? "校正" : "独立验证"}
}
public struct MeasuredSegment:Codable,Identifiable,Sendable {
    public var id=UUID()
    public var name:String
    public var a:Point,b:Point
    public var axis:TwinAxis
    public var referenceMM:Double
    public var sigmaMM:Double
    public var role:ReferenceRole
    public init(name:String,a:Point,b:Point,axis:TwinAxis,referenceMM:Double,sigmaMM:Double=3,role:ReferenceRole = .calibration){
        self.name=name;self.a=a;self.b=b;self.axis=axis;self.referenceMM=referenceMM;self.sigmaMM=sigmaMM;self.role=role
    }
    public var rawMM:Double {abs(axis.value(b)-axis.value(a))*1000}
}
public struct AxisWarp:Codable,Sendable {
    public let knots:[Double], offsets:[Double]
    public func apply(_ x:Double)->Double {
        guard let first=knots.first,let last=knots.last else{return x}
        if x<=first{return x+offsets[0]}
        if x>=last{return x+offsets[offsets.count-1]}
        var lo=0,hi=knots.count-1
        while hi-lo>1 {let m=(lo+hi)/2;if knots[m]<=x{lo=m}else{hi=m}}
        let t=(x-knots[lo])/(knots[hi]-knots[lo])
        return x+offsets[lo]*(1-t)+offsets[hi]*t
    }
}
public struct SegmentCheck:Codable,Identifiable,Sendable {
    public let id:UUID,name:String,axis:TwinAxis,role:ReferenceRole
    public let rawMM:Double,correctedMM:Double,referenceMM:Double,sigmaMM:Double
    public var residualMM:Double {correctedMM-referenceMM}
    public var inconsistent:Bool {abs(residualMM)>max(5,3*sigmaMM)}
}
public struct TwinCorrection:Codable,Sendable {
    public let x:AxisWarp,y:AxisWarp,z:AxisWarp
    public let checks:[SegmentCheck]
    public let warnings:[String]
    public func apply(_ p:Point)->Point {Point(x.apply(p.x),y.apply(p.y),z.apply(p.z))}
    public var consistent:Bool {!checks.contains{$0.role == .calibration && $0.inconsistent}}
    public func corrected(_ model:SurfaceModel)throws->SurfaceModel {
        guard consistent else {throw RoomError.invalid("校正约束冲突；请复核标注，不输出误导性校正模型")}
        return try SurfaceModel(vertices:model.vertices.map{apply($0)},triangles:model.triangles,up:.y,note:"按实测轴向距离进行分段几何校正；未测位置仍为扫描估计。")
    }
}

public enum TwinSolver {
    /// Coordinates in aligned Y-up metres. Observations measure axis-projected distances,
    /// not arbitrary Euclidean distances. Never use hold-out measurements to fit.
    public static func solve(_ segments:[MeasuredSegment])throws->TwinCorrection {
        guard segments.count<=64 else{throw RoomError.invalid("最多 64 条测量约束")}
        guard Set(segments.map(\.id)).count==segments.count else{throw RoomError.invalid("测量编号重复")}
        for s in segments {
            let p=[s.a.x,s.a.y,s.a.z,s.b.x,s.b.y,s.b.z]
            guard p.allSatisfy({$0.isFinite && abs($0)<10000}),s.rawMM>=30,s.referenceMM.isFinite,(30...100_000).contains(s.referenceMM),s.sigmaMM.isFinite,(0.5...100).contains(s.sigmaMM) else{throw RoomError.invalid("测量 \(s.name) 的距离或精度参数无效")}
            if s.role == .calibration {
                let ratio=s.referenceMM/s.rawMM
                guard (0.75...1.25).contains(ratio) else{throw RoomError.invalid("测量 \(s.name) 与扫描差异过大，检查点位、方向和毫米单位")}
            }
        }
        let fitting=segments.filter{$0.role == .calibration}
        let x=try warp(fitting.filter{$0.axis == .x},axis:.x),y=try warp(fitting.filter{$0.axis == .y},axis:.y),z=try warp(fitting.filter{$0.axis == .z},axis:.z)
        let warps:[TwinAxis:AxisWarp]=[.x:x,.y:y,.z:z]
        let checks=segments.map{s -> SegmentCheck in
            let w=warps[s.axis]!
            let value=abs(w.apply(s.axis.value(s.b))-w.apply(s.axis.value(s.a)))*1000
            return SegmentCheck(id:s.id,name:s.name,axis:s.axis,role:s.role,rawMM:s.rawMM,correctedMM:value,referenceMM:s.referenceMM,sigmaMM:s.sigmaMM)
        }
        var warnings:[String]=[]
        for axis in TwinAxis.allCases where !fitting.contains(where:{$0.axis==axis}) {warnings.append("\(axis.title) 无校正基准，保留原始坐标。")}
        if !segments.contains(where:{$0.role == .validation}) {warnings.append("未录入独立验证数据，不能评估绝对精度。")}
        for c in checks where c.inconsistent {warnings.append("\(c.name) \(c.role.title) 残差超出阈值，请复核测点。")}
        return TwinCorrection(x:x,y:y,z:z,checks:checks,warnings:warnings)
    }
    private static func warp(_ rows:[MeasuredSegment],axis:TwinAxis)throws->AxisWarp {
        if rows.isEmpty{return AxisWarp(knots:[],offsets:[])}
        // 1 mm endpoint bin prevents almost coincident observations from creating tiny intervals.
        func key(_ d:Double)->Int{Int((d*1000).rounded())}
        let keys=Set(rows.flatMap{[key(axis.value($0.a)),key(axis.value($0.b))]}).sorted()
        let knots=keys.map{Double($0)/1000}
        let lookup=Dictionary(uniqueKeysWithValues:keys.enumerated().map{($0.element,$0.offset)})
        let n=knots.count-1
        guard n>0 else{throw RoomError.invalid("测点重合")}
        var h=Array(repeating:Array(repeating:0.0,count:n),count:n), b=Array(repeating:0.0,count:n)
        func add(_ coefficients:[(Int,Double)],target:Double,weight:Double){
            let cs=coefficients.filter{$0.0>0}.map{($0.0-1,$0.1)}
            for (i,a) in cs {b[i]+=weight*a*target;for(j,c) in cs {h[i][j]+=weight*a*c}}
        }
        // Gauge fixed at first knot; strain prior keeps unconstrained intervals near their original geometry.
        for i in 0..<n {
            let gap=knots[i+1]-knots[i]
            add([(i,-1),(i+1,1)],target:0,weight:1/pow(max(0.002,0.10*gap),2))
        }
        for s in rows {
            let av=axis.value(s.a),bv=axis.value(s.b)
            let low=min(av,bv),high=max(av,bv),i=lookup[key(low)]!,j=lookup[key(high)]!
            // Fit the true measured endpoint span; quantized knots only locate unknown offsets.
            add([(i,-1),(j,1)],target:s.referenceMM/1000-(high-low),weight:1/pow(s.sigmaMM/1000,2))
        }
        for i in 0..<n {
            var pivot=i
            for k in i..<n where abs(h[k][i])>abs(h[pivot][i]) {pivot=k}
            guard abs(h[pivot][i])>1e-9 else{throw RoomError.invalid("约束系统退化")}
            if pivot != i {h.swapAt(pivot,i);b.swapAt(pivot,i)}
            let d=h[i][i]
            for j in i..<n {h[i][j]/=d};b[i]/=d
            for k in 0..<n where k != i {
                let f=h[k][i];if abs(f)<1e-15{continue}
                for j in i..<n {h[k][j]-=f*h[i][j]};b[k]-=f*b[i]
            }
        }
        let offsets=[0.0]+b
        for i in 0..<n {
            let slope=1+(offsets[i+1]-offsets[i])/(knots[i+1]-knots[i])
            guard slope.isFinite,(0.70...1.30).contains(slope),abs(offsets[i+1])<=1 else {throw RoomError.invalid("局部形变过大或发生折叠，检查同一区域的测量约束")}
        }
        return AxisWarp(knots:knots,offsets:offsets)
    }
    public static func aligned(_ model:SurfaceModel,yawDegrees:Double)throws->SurfaceModel {
        guard yawDegrees.isFinite else{throw RoomError.invalid("方向角无效")}
        let t=yawDegrees * .pi/180,c=cos(t),s=sin(t)
        return try SurfaceModel(vertices:model.vertices.map {p in let q=model.yUp(p);return Point(c*q.x+s*q.z,q.y,-s*q.x+c*q.z)},triangles:model.triangles,up:.y,note:model.note)
    }
}
