import Foundation

/// Bounded spatial averaging. Reduces repeated samples, not tracking bias.
public struct DepthFusion: Sendable {
    private struct Key: Hashable, Sendable { let x:Int; let y:Int; let z:Int }
    private struct Cell: Sendable { var mean: Point; var weight: Double }
    private var cells:[Key:Cell]=[:]
    public let voxelM:Double
    public let capacity:Int
    public private(set) var rejectedAtCapacity=0
    public var count:Int { cells.count }
    public init(voxelM:Double=0.025,capacity:Int=250_000) {
        self.voxelM=voxelM.isFinite && voxelM>=0.001 ? voxelM : 0.025
        self.capacity=max(1,capacity)
    }
    public mutating func add(_ p: Point, weight: Double = 1) {
        guard p.finite, weight.isFinite, weight > 0, weight <= 1 else { return }
        let k=Key(x:Int(floor(p.x/voxelM)),y:Int(floor(p.y/voxelM)),z:Int(floor(p.z/voxelM)))
        if var cell = cells[k] {
            cell.weight += weight
            cell.mean = cell.mean + (p-cell.mean)*(weight/cell.weight)
            cells[k] = cell
        } else if cells.count < capacity { cells[k] = Cell(mean: p, weight: weight) }
        else {rejectedAtCapacity+=1}
    }
    public func points()->[Point] {cells.keys.sorted { a,b in a.x != b.x ? a.x < b.x : a.y != b.y ? a.y < b.y : a.z < b.z }.compactMap { cells[$0]?.mean }}
}
