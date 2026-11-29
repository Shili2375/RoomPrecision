import Foundation

/// Strict handoff schema for external AI. Imported boxes are always estimates.
public struct TwinProposal:Codable,Sendable {
    public let name:String
    public let classification:UInt8
    public let centerMM:[Double]
    public let sizeMM:[Double]
    public init(name:String,classification:UInt8,centerMM:[Double],sizeMM:[Double]){
        self.name=name;self.classification=classification;self.centerMM=centerMM;self.sizeMM=sizeMM
    }
}
public struct TwinProposalDocument:Codable,Sendable {
    public let version:Int
    public let objects:[TwinProposal]
    public init(version:Int=1,objects:[TwinProposal]){self.version=version;self.objects=objects}
    public func validated()throws->[TwinBox]{
        guard version==1,objects.count<=250 else{throw RoomError.invalid("AI 对象格式版本或数量无效")}
        return try objects.map{p in
            guard p.classification<=7,p.centerMM.count==3,p.sizeMM.count==3,p.name.count<=120 else{throw RoomError.invalid("AI 对象字段无效")}
            let c=p.centerMM,s=p.sizeMM
            let b=TwinBox(name:p.name,classification:p.classification,center:Point(c[0]/1000,c[1]/1000,c[2]/1000),size:Point(s[0]/1000,s[1]/1000,s[2]/1000),measured:false,provenance:"外部 AI 建模建议；非实测，必须人工核对")
            try b.validate();return b
        }
    }
}
public extension TwinObjects {
    static func roomMeasurements(_ fit:RoomResult,valuesMM:[Double?],sigmaMM:Double)throws->[MeasuredSegment]{
        guard fit.upAxis == .y,abs(fit.yawDegrees)<0.001,fit.faces.count==6,valuesMM.count==3 else{throw RoomError.invalid("结构坐标系不一致")}
        let pairs=[(0,TwinAxis.x),(2,TwinAxis.z),(4,TwinAxis.y)]
        var result:[MeasuredSegment]=[]
        for (i,pair) in pairs.enumerated(){
            guard let value=valuesMM[i] else{continue}
            let k=pair.0,axis=pair.1,lo=fit.faces[k],hi=fit.faces[k+1]
            guard [lo,hi].allSatisfy({$0.coverage>=0.3 && $0.support>=50}) else{throw RoomError.invalid("所选房间轴的扫描覆盖不足，请用手动点位标注")}
            func point(_ v:Double)->Point{switch axis{case .x:return Point(v,0,0);case .y:return Point(0,v,0);case .z:return Point(0,0,v)}}
            result.append(MeasuredSegment(name:"房间 \(axis.title) 结构实测",a:point(lo.coordinateM),b:point(hi.coordinateM),axis:axis,referenceMM:value,sigmaMM:sigmaMM))
        }
        guard !result.isEmpty else{throw RoomError.invalid("至少输入一个实测尺寸")}
        _=try TwinSolver.solve(result)
        return result
    }
}
