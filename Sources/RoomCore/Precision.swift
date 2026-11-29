import Foundation

/// Two-point device depth correction. References must be measured along the optical axis.
public struct DepthCalibration: Codable, Sendable {
    public struct Reference: Codable, Sendable {
        public let observedNearM: Double
        public let measuredNearM: Double
        public let observedFarM: Double
        public let measuredFarM: Double
        public let instrument: String?
        public let recordedAt: String?
    }
    public let scale: Double
    public let offsetM: Double
    public let reference: Reference?
    public init(measuredNearM:Double, referenceNearM:Double, measuredFarM:Double, referenceFarM:Double,
                instrument: String? = nil, recordedAt: String? = nil) throws {
        let a=[measuredNearM,referenceNearM,measuredFarM,referenceFarM]
        guard a.allSatisfy({$0.isFinite && $0>=0.25 && $0<=4}), measuredFarM-measuredNearM>=0.5, referenceFarM-referenceNearM>=0.5 else {throw RoomError.invalid("标定需两个相距至少 0.5 m 的有效距离（0.25–4 m）")}
        let s=(referenceFarM-referenceNearM)/(measuredFarM-measuredNearM), b=referenceNearM-s*measuredNearM
        guard (0.9...1.1).contains(s),abs(b)<=0.10 else {throw RoomError.invalid("标定偏差过大，请复核参考值")}
        scale=s;offsetM=b
        reference = Reference(observedNearM: measuredNearM, measuredNearM: referenceNearM,
                              observedFarM: measuredFarM, measuredFarM: referenceFarM,
                              instrument: instrument, recordedAt: recordedAt)
    }
    public func corrected(_ raw:Double)->Double {scale*raw+offsetM}
}

public struct Alignment: Codable, Sendable {
    public let yawDegrees:Double
    public let translation:Point
    public let overlap:Double
    public let rmseMM:Double
    public let iterations:Int
    public func apply(_ p:Point,up:UpAxis)->Point {
        let t=yawDegrees * .pi/180, c=cos(t),s=sin(t)
        if up == .y {return Point(c*p.x-s*p.z+translation.x,p.y+translation.y,s*p.x+c*p.z+translation.z)}
        return Point(c*p.x-s*p.y+translation.x,s*p.x+c*p.y+translation.y,p.z+translation.z)
    }
}

/// Gravity-constrained ICP. Requires approximate common coordinate frame and overlap.
public enum ScanRegistration {
    private struct Key:Hashable {let x:Int;let y:Int;let z:Int}
    private static func dist2(_ a:Point,_ b:Point)->Double {let x=a.x-b.x,y=a.y-b.y,z=a.z-b.z;return x*x+y*y+z*z}
    private static func centroid(_ ps:[Point])->Point {let n=Double(ps.count);return Point(ps.reduce(0){$0+$1.x}/n,ps.reduce(0){$0+$1.y}/n,ps.reduce(0){$0+$1.z}/n)}
    private static func sampled(_ ps:[Point],voxel:Double)->[Point] {var f=DepthFusion(voxelM:voxel,capacity:350_000);let stride=max(1,(ps.count-1)/50_000+1);for i in Swift.stride(from:0,to:ps.count,by:stride) {f.add(ps[i])};return f.points()}
    public static func align(moving:[Point],to fixed:[Point],up:UpAxis = .y, maxDistanceM:Double=0.12) throws ->Alignment {
        guard (0.04...0.3).contains(maxDistanceM),moving.count>=500,fixed.count>=500 else {throw RoomError.invalid("配准点数或搜索距离无效")}
        let a=sampled(moving,voxel:0.035), b=sampled(fixed,voxel:0.035), cell=maxDistanceM
        guard a.count>=200,b.count>=200 else {throw RoomError.invalid("配准有效体素不足")}
        func key(_ p:Point)->Key {Key(x:Int(floor(p.x/cell)),y:Int(floor(p.y/cell)),z:Int(floor(p.z/cell)))}
        var grid:[Key:[Point]]=[:];for p in b {grid[key(p),default:[]].append(p)}
        func nearest(_ p:Point)->(Point,Double)? {let k=key(p);var best=maxDistanceM*maxDistanceM, winner:Point?;for x in -1...1 {for y in -1...1 {for z in -1...1 {for q in grid[Key(x:k.x+x,y:k.y+y,z:k.z+z)] ?? [] {let d=dist2(p,q);if d<best {best=d;winner=q}}}}};return winner.map{($0,best)}}
        var estimate=Alignment(yawDegrees:0,translation:Point(0,0,0),overlap:0,rmseMM:0,iterations:0)
        func pairs(_ e:Alignment)->[(Point,Point,Double)] {a.compactMap {p in let w=e.apply(p,up:up);return nearest(w).map{(p,$0.0,$0.1)}}}
        for i in 0..<30 {
            let matches=pairs(estimate), overlap=Double(matches.count)/Double(a.count)
            guard overlap>=0.45,matches.count>=200 else {throw RoomError.invalid("扫描重叠不足，无法安全配准")}
            let kept=Array(matches.sorted{$0.2<$1.2}.prefix(max(200,Int(Double(matches.count)*0.85))))
            let ca=centroid(kept.map{$0.0}),cb=centroid(kept.map{$0.1});var cross=0.0,dot=0.0
            for (p,q,_) in kept {let x=p.x-ca.x,y=(up == .y ? p.z-ca.z:p.y-ca.y),u=q.x-cb.x,v=(up == .y ? q.z-cb.z:q.y-cb.y);cross+=x*v-y*u;dot+=x*u+y*v}
            guard hypot(cross,dot)>1e-6 else {throw RoomError.invalid("配准几何退化")}
            let yaw=atan2(cross,dot)*180 / .pi
            let rot=Alignment(yawDegrees:yaw,translation:Point(0,0,0),overlap:0,rmseMM:0,iterations:0).apply(ca,up:up)
            let tr=Point(cb.x-rot.x,cb.y-rot.y,cb.z-rot.z)
            guard abs(yaw)<=12,dist2(tr,Point(0,0,0))<=0.35*0.35 else {throw RoomError.invalid("配准修正超过安全范围；请重新对齐扫描坐标")}
            let done=abs(yaw-estimate.yawDegrees)<0.003 && dist2(tr,estimate.translation)<0.0001*0.0001
            estimate=Alignment(yawDegrees:yaw,translation:tr,overlap:overlap,rmseMM:0,iterations:i+1)
            if done {break}
        }
        let final=pairs(estimate), overlap=Double(final.count)/Double(a.count),rmse=sqrt(final.reduce(0){$0+$1.2}/Double(max(1,final.count)))*1000
        guard overlap>=0.55,rmse<=maxDistanceM*1000*0.55 else {throw RoomError.invalid("配准质量不足，拒绝融合")}
        return Alignment(yawDegrees:estimate.yawDegrees,translation:estimate.translation,overlap:overlap,rmseMM:rmse,iterations:estimate.iterations)
    }
}

public struct RepeatSurvey: Codable, Sendable {
    public let combined:RoomResult
    public let scans:[RoomResult]
    public let spreadMM:[Double]
    public let alignments:[Alignment]
    public let rejected:[String]
    public let graphEdges:Int
    public let graphClosureRMSMM:Double?
}
public enum PrecisionSurvey {
    /// Register scans to the first scan, never silently merge a failed registration.
    public static func combine(_ clouds:[[Point]],up:UpAxis = .y,yawDegrees:Double?=nil) throws ->RepeatSurvey {
        guard let first=clouds.first,clouds.count<=8 else {throw RoomError.invalid("需要 1–8 份点云")}
        let base=try RoomFit.fit(first,up:up,yawDegrees:yawDegrees)
        var accepted=[first], initial:[Alignment]=[],rejected:[String]=[]
        for (index, cloud) in clouds.dropFirst().enumerated() {
            do {let a=try ScanRegistration.align(moving:cloud,to:first,up:up);_ = try RoomFit.fit(cloud.map{a.apply($0,up:up)},up:up,yawDegrees:base.yawDegrees);accepted.append(cloud);initial.append(a)} catch {rejected.append("扫描 \(index+2)：\(error.localizedDescription)")}
        }
        // Each edge maps scan j into scan i; the first scan is fixed as the gauge.
        var edges=initial.enumerated().map{PoseEdge(i:0,j:$0.offset+1,relative:$0.element)}
        if accepted.count>2 {for j in 2..<accepted.count {if let a=try? ScanRegistration.align(moving:accepted[j],to:accepted[j-1],up:up) {edges.append(PoseEdge(i:j-1,j:j,relative:a))} else {rejected.append("轮间约束 \(j)→\(j+1) 不可靠，已忽略")}}}
        let graph=ScanGraph.optimize(initial:initial,edges:edges,up:up)
        var scans=[base],fusion=DepthFusion(voxelM:0.012,capacity:500_000);for p in first {fusion.add(p)}
        for (index, cloud) in accepted.dropFirst().enumerated() {let corrected=cloud.map{graph.poses[index].apply($0,up:up)};scans.append(try RoomFit.fit(corrected,up:up,yawDegrees:base.yawDegrees));for p in corrected {fusion.add(p)}}
        if fusion.rejectedAtCapacity>0 {rejected.append("融合达到容量限制，后续点可能丢失")}
        let spread=(0..<3).map {i in let values=scans.map{$0.dimensionsMM[i]};return values.max()!-values.min()!}
        return RepeatSurvey(combined:try RoomFit.fit(fusion.points(),up:up,yawDegrees:base.yawDegrees),scans:scans,spreadMM:spread,alignments:graph.poses,rejected:rejected,graphEdges:edges.count,graphClosureRMSMM:graph.rmsMM)
    }
}

struct PoseEdge {let i:Int;let j:Int;let relative:Alignment}
/// Small gravity-aligned pose graph for complete repeated laps, not a frame-level SLAM engine.
enum ScanGraph {
    private static let identity=Alignment(yawDegrees:0,translation:Point(0,0,0),overlap:1,rmseMM:0,iterations:0)
    private static func compose(_ a:Alignment,_ b:Alignment,up:UpAxis)->Alignment {
        Alignment(yawDegrees:a.yawDegrees+b.yawDegrees,translation:a.apply(b.translation,up:up),overlap:b.overlap,rmseMM:b.rmseMM,iterations:b.iterations)
    }
    private static func inverse(_ a:Alignment,up:UpAxis)->Alignment {
        let r=Alignment(yawDegrees:-a.yawDegrees,translation:Point(0,0,0),overlap:a.overlap,rmseMM:a.rmseMM,iterations:a.iterations)
        return Alignment(yawDegrees:r.yawDegrees,translation:r.apply(Point(-a.translation.x,-a.translation.y,-a.translation.z),up:up),overlap:a.overlap,rmseMM:a.rmseMM,iterations:a.iterations)
    }
    static func optimize(initial:[Alignment],edges:[PoseEdge],up:UpAxis)->(poses:[Alignment],rmsMM:Double?) {
        var p=[identity]+initial
        guard !edges.isEmpty else{return(initial,nil)}
        // Robust weighted relaxation of SE(2)+height constraints; anchor index 0.
        for _ in 0..<50 {var next=p;for k in 1..<p.count {
            var wsum=0.0,x=0.0,y=0.0,z=0.0,yaw=0.0
            for e in edges where e.i==k || e.j==k {
                let q=e.j==k ? compose(p[e.i],e.relative,up:up):compose(p[e.j],inverse(e.relative,up:up),up:up)
                let dx=q.translation.x-p[k].translation.x,dy=q.translation.y-p[k].translation.y,dz=q.translation.z-p[k].translation.z
                let norm=hypot(hypot(dx,dy),dz)+abs(q.yawDegrees-p[k].yawDegrees)*0.035
                let w=e.relative.overlap/max(4,e.relative.rmseMM)*min(1,0.03/max(norm,0.000001))
                wsum+=w;x+=w*q.translation.x;y+=w*q.translation.y;z+=w*q.translation.z;yaw+=w*q.yawDegrees
            }
            if wsum>0 {let a=p[k];next[k]=Alignment(yawDegrees:(a.yawDegrees+yaw/wsum)/2,translation:Point((a.translation.x+x/wsum)/2,(a.translation.y+y/wsum)/2,(a.translation.z+z/wsum)/2),overlap:a.overlap,rmseMM:a.rmseMM,iterations:a.iterations)}
        };p=next}
        let sum=edges.reduce(0.0){total,e in let q=compose(p[e.i],e.relative,up:up),b=p[e.j],dx=q.translation.x-b.translation.x,dy=q.translation.y-b.translation.y,dz=q.translation.z-b.translation.z;return total+dx*dx+dy*dy+dz*dz}
        return(Array(p.dropFirst()),sqrt(sum/Double(edges.count))*1000)
    }
}
