import Foundation

/// Bounded spatial averaging. Reduces repeated samples, not tracking bias.
public struct DepthFusion: Sendable {
    private struct Key: Hashable, Sendable { let x:Int; let y:Int; let z:Int }
    private struct Cell: Sendable { var mean:Point; var count:Int }
    private var cells:[Key:Cell]=[:]
    public let voxelM:Double
    public let capacity:Int
    public private(set) var rejectedAtCapacity=0
    public var count:Int { cells.count }
    public init(voxelM:Double=0.025,capacity:Int=250_000) {
        self.voxelM=voxelM.isFinite && voxelM>=0.001 ? voxelM : 0.025
        self.capacity=max(1,capacity)
    }
    public mutating func add(_ p:Point) {
        guard [p.x,p.y,p.z].allSatisfy({$0.isFinite && abs($0)<10000}) else{return}
        let k=Key(x:Int(floor(p.x/voxelM)),y:Int(floor(p.y/voxelM)),z:Int(floor(p.z/voxelM)))
        if var c=cells[k] {c.count+=1;let n=Double(c.count);c.mean.x+=(p.x-c.mean.x)/n;c.mean.y+=(p.y-c.mean.y)/n;c.mean.z+=(p.z-c.mean.z)/n;cells[k]=c}
        else if cells.count<capacity {cells[k]=Cell(mean:p,count:1)}
        else {rejectedAtCapacity+=1}
    }
    public func points()->[Point] {cells.keys.sorted { a,b in a.x != b.x ? a.x < b.x : a.y != b.y ? a.y < b.y : a.z < b.z }.compactMap { cells[$0]?.mean }}
}
