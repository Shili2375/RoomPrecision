import Foundation
public enum UpAxis: String, Codable, Sendable { case y, z }
public struct Face: Codable, Sendable {public let coordinateM: Double; public let support: Int; public let medianResidualMM: Double; public let p95ResidualMM: Double; public let coverage: Double}
public struct RoomResult: Codable, Sendable {
    public let yawDegrees: Double; public let upAxis: UpAxis; public let pointCount: Int; public let faces: [Face]; public let dimensionsMM: [Double]; public let warnings: [String]
    public func csv() -> String { "dimension,estimate_mm\n" + zip(["length","width","height"],dimensionsMM).map { "\($0),\(String(format:"%.1f",$1))" }.joined(separator:"\n") + "\n" }
    public func svg() -> String { let l=dimensionsMM[0],w=dimensionsMM[1],s=480/max(l,w),a=l*s,b=w*s; return """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 640"><rect width="640" height="640" fill="white"/><g font-family="sans-serif" fill="#172b3b"><text x="32" y="34" font-size="20">RoomPrecision | fitted rectangle</text><rect x="80" y="80" width="\(a)" height="\(b)" fill="#e6f1f2" stroke="#145a63" stroke-width="3"/><text x="80" y="65" font-size="15">\(Int(l.rounded())) mm</text><text x="85" y="\(95+b)" font-size="15">Width: \(Int(w.rounded())) mm | Height: \(Int(dimensionsMM[2].rounded())) mm</text><text x="32" y="620" font-size="13">Estimated geometry; not certified accuracy.</text></g></svg>
    """ }
    public func validation(referenceMM: [Double?]) -> [Double?] { zip(dimensionsMM,referenceMM).map { value, reference in reference.flatMap { $0.isFinite && $0>0 ? value-$0 : nil } } }
}
public enum RoomFit {
    private static func quantile(_ sorted:[Double],_ q:Double)->Double {sorted[min(sorted.count-1,max(0,Int(Double(sorted.count-1)*q))) ]}
    private static func median(_ a:[Double])->Double {quantile(a.sorted(),0.5)}
    private static func projection(_ p:Point,_ up:UpAxis,_ c:Double,_ s:Double)->Point {let b=up == .y ? p.z : p.y; return Point(c*p.x+s*b,-s*p.x+c*b,up == .y ? p.y : p.z)}
    private static func outer(_ values:[Double],_ lower:Bool)->Double {
        let sorted=values.sorted(), lo=quantile(sorted,0.005), hi=quantile(sorted,0.995), span=hi-lo
        // Vote for the dominant 30 mm slab in the outer 20% of the observed extent.
        let start=lower ? lo-0.03 : hi-span*0.20, end=lower ? lo+span*0.20 : hi+0.03
        let bins=max(1,min(4000,Int(ceil((end-start)/0.03))+1)); var hist=Array(repeating:0,count:bins)
        for v in values where v>=start && v<=end {hist[min(bins-1,max(0,Int((v-start)/0.03)))]+=1}
        var best=0,bestScore=0
        for i in 0..<bins {let score=hist[i]+(i>0 ? hist[i-1]:0)+(i+1<bins ? hist[i+1]:0);if score>bestScore {best=i;bestScore=score}}
        return start+(Double(best)+0.5)*0.03
    }
    private static func face(_ pts:[Point], axis:Int, lower:Bool)->Face {
        func coord(_ p:Point,_ i:Int)->Double {i==0 ? p.x : i==1 ? p.y : p.z}
        let values=pts.map{coord($0,axis)}, seed=outer(values,lower)
        let near=pts.filter{abs(coord($0,axis)-seed)<=0.065}
        let center=near.isEmpty ? seed : median(near.map{coord($0,axis)})
        let inliers=near.filter{abs(coord($0,axis)-center)<=0.045}
        let residual=inliers.map{abs(coord($0,axis)-center)}.sorted()
        let others=[0,1,2].filter{$0 != axis}; var occupied=Set<Int>()
        if !inliers.isEmpty {
            let allA=pts.map{coord($0,others[0])}.sorted(),allB=pts.map{coord($0,others[1])}.sorted(); let a0=quantile(allA,0.01),a1=quantile(allA,0.99),b0=quantile(allB,0.01),b1=quantile(allB,0.99)
            for p in inliers {let u=(coord(p,others[0])-a0)/max(0.001,a1-a0),v=(coord(p,others[1])-b0)/max(0.001,b1-b0);if u>=0 && u<=1 && v>=0 && v<=1 {occupied.insert(min(5,Int(u*6))*6+min(5,Int(v*6)))}}
        }
        return Face(coordinateM:center,support:inliers.count,medianResidualMM:residual.isEmpty ? 45 : quantile(residual,0.5)*1000,p95ResidualMM:residual.isEmpty ? 45 : quantile(residual,0.95)*1000,coverage:Double(occupied.count)/36)
    }
    public static func fit(_ points:[Point], up:UpAxis = .y, yawDegrees:Double? = nil) throws ->RoomResult {
        guard points.count>=500, points.allSatisfy({$0.x.isFinite && $0.y.isFinite && $0.z.isFinite && abs($0.x)<10000 && abs($0.y)<10000 && abs($0.z)<10000}) else {throw RoomError.invalid("点云不足或坐标异常（应为米）")}
        if let yawDegrees, !yawDegrees.isFinite {throw RoomError.invalid("角度无效")}
        let step=max(1,(points.count-1)/12000+1), sample=Swift.stride(from:0,to:points.count,by:step).map{points[$0]}
        func project(_ a:Double,_ ps:[Point])->[Point] {let t=a*Double.pi/180;return ps.map{projection($0,up,cos(t),sin(t))}}
        func score(_ a:Double)->Double {let p=project(a,sample);var result=0.0;for v in [p.map{$0.x},p.map{$0.y}] {for low in [true,false] {let h=outer(v,low);result+=Double(v.filter{abs($0-h)<0.04}.count)/Double(v.count)}};return result}
        var angle=yawDegrees ?? 0
        if yawDegrees==nil {var best = -1.0;for a in Swift.stride(from:0.0,to:90.0,by:3.0) {let s=score(a);if s>best{best=s;angle=a}};let coarse=angle;for a in Swift.stride(from:coarse-3,through:coarse+3,by:0.25){let s=score(a);if s>best{best=s;angle=a}};angle=(angle.truncatingRemainder(dividingBy:90)+90).truncatingRemainder(dividingBy:90)}
        // Refine the coarse angle by minimizing robust residuals on the four structural walls.
        if yawDegrees == nil {
            let initial=angle
            let seed=project(initial,sample)
            let walls=(0..<2).flatMap { axis in [true,false].map { low in (axis,face(seed,axis:axis,lower:low).coordinateM) } }
            let groups=walls.map { axis,coord in sample.indices.filter { abs((axis==0 ? seed[$0].x:seed[$0].y)-coord)<0.05 }.map{sample[$0]} }
            func loss(_ a:Double)->Double {var sum=0.0;for (i,g) in groups.enumerated() where g.count>=50 {let projected=project(a,g),axis=walls[i].0;let v=projected.map{axis==0 ? $0.x:$0.y};let m=median(v);sum+=v.reduce(0){$0+min(0.025,abs($1-m))}/Double(v.count)};return sum}
            var best=loss(initial)
            for a in Swift.stride(from:initial-0.4,through:initial+0.4,by:0.025) {let l=loss(a);if l<best {best=l;angle=a}}
            angle=(angle.truncatingRemainder(dividingBy:90)+90).truncatingRemainder(dividingBy:90)
        }
        let p=project(angle,points);var f:[Face]=[];for axis in 0...2 {f.append(face(p,axis:axis,lower:true));f.append(face(p,axis:axis,lower:false))}
        let dims=(0...2).map{(f[$0*2+1].coordinateM-f[$0*2].coordinateM)*1000}
        guard dims.allSatisfy({$0>=300 && $0<=100000}) else {throw RoomError.invalid("无法识别六个合理边界：检查单位、重力轴或扫描覆盖")}
        var warnings=["仅适用于完整、近似矩形、重力对齐的房间；未验证绝对精度。", "平面残差仅衡量拟合一致性，不等于真实测距误差。"]
        for (i,h) in f.enumerated() {if h.coverage<0.30 || h.support<max(50,points.count/200) {warnings.append("边界 \(i+1) 覆盖或支持点不足，可能误识别家具或缺失墙面。")}; if h.p95ResidualMM>30 {warnings.append("边界 \(i+1) 离散度较高。")}}
        return RoomResult(yawDegrees:angle,upAxis:up,pointCount:points.count,faces:f,dimensionsMM:dims,warnings:warnings)
    }
}
