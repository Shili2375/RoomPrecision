import Foundation

public struct Point: Sendable, Codable { public var x: Double; public var y: Double; public var z: Double
    public init(_ x: Double, _ y: Double, _ z: Double) { self.x=x; self.y=y; self.z=z }
}
public enum RoomError: Error, LocalizedError {
    case invalid(String)
    public var errorDescription: String? { switch self { case .invalid(let s): return s } }
}
public enum PLY {
    private enum Scalar: String { case char, uchar, short, ushort, int, uint, float, double
        init?(_ s: String) { self.init(rawValue: ["int8":"char","uint8":"uchar","int16":"short","uint16":"ushort","int32":"int","uint32":"uint","float32":"float","float64":"double"][s] ?? s) }
        var size: Int { switch self { case .char,.uchar: return 1; case .short,.ushort: return 2; case .int,.uint,.float: return 4; case .double: return 8 } }
        func read(_ p: UnsafeRawBufferPointer, _ i: Int, big: Bool) -> Double {
            var n: UInt64=0
            for k in 0..<size { n |= UInt64(p[i+k]) << (8*(big ? size-1-k : k)) }
            switch self { case .char: return Double(Int8(bitPattern: UInt8(n))); case .uchar: return Double(n); case .short: return Double(Int16(bitPattern: UInt16(n))); case .ushort: return Double(n); case .int: return Double(Int32(bitPattern: UInt32(n))); case .uint: return Double(n); case .float: return Double(Float(bitPattern: UInt32(n))); case .double: return Double(bitPattern:n) }
        }
    }
    public static func load(url: URL, maxPoints: Int = 350_000) throws -> [Point] { try decode(Data(contentsOf:url, options:.mappedIfSafe), maxPoints:maxPoints) }
    public static func decode(_ data: Data, maxPoints: Int = 350_000) throws -> [Point] {
        guard maxPoints > 0 else { throw RoomError.invalid("采样数量无效") }
        let prefix = data.prefix(1_048_576)
        guard let end = prefix.range(of:Data("end_header\n".utf8)) ?? prefix.range(of:Data("end_header\r\n".utf8)), let header=String(data:data[..<end.upperBound],encoding:.ascii) else { throw RoomError.invalid("PLY 文件头无效") }
        var format="", element="", count=0, props:[(String,Scalar)]=[], seenElement=false
        let lines=header.components(separatedBy:.newlines)
        guard lines.first=="ply" else { throw RoomError.invalid("不是 PLY 文件") }
        for line in lines { let a=line.split(whereSeparator:{$0.isWhitespace}).map(String.init); guard !a.isEmpty else {continue}
            if a[0]=="format",a.count==3 {format=a[1]}
            if a[0]=="element",a.count==3 { element=a[1]; if element=="vertex" { guard !seenElement, let n=Int(a[2]), n>0 else {throw RoomError.invalid("仅支持顶点为首个元素的 PLY")}; count=n }; seenElement=true }
            if a[0]=="property",element=="vertex" {guard a.count==3,let t=Scalar(a[1]) else {throw RoomError.invalid("不支持此顶点属性")}; props.append((a[2],t))}
        }
        guard count>0,let x=props.firstIndex(where:{$0.0=="x"}),let y=props.firstIndex(where:{$0.0=="y"}),let z=props.firstIndex(where:{$0.0=="z"}) else {throw RoomError.invalid("缺少 XYZ 顶点")}
        let step=max(1,(count-1)/maxPoints+1); var out:[Point]=[]; out.reserveCapacity(min(count,maxPoints))
        func append(_ a:Double,_ b:Double,_ c:Double) {if a.isFinite && b.isFinite && c.isFinite {out.append(Point(a,b,c))}}
        if format=="ascii" {
            // Iterate bytes by line to avoid materializing all rows as strings.
            var cursor=end.upperBound
            for i in 0..<count { guard cursor<data.endIndex else {throw RoomError.invalid("PLY 顶点数据截断")}; let start=cursor; while cursor<data.endIndex && data[cursor] != 10 {cursor+=1}; if i%step==0 {guard let line=String(data:data[start..<cursor],encoding:.ascii) else {throw RoomError.invalid("PLY 文本错误")}; let a=line.split(whereSeparator:{$0.isWhitespace}); guard a.count==props.count,let xx=Double(a[x]),let yy=Double(a[y]),let zz=Double(a[z]) else {throw RoomError.invalid("PLY 顶点格式错误")}; append(xx,yy,zz)}; if cursor<data.endIndex {cursor+=1} }
        } else if format=="binary_little_endian" || format=="binary_big_endian" {
            var offsets:[Int]=[], stride=0; for (_,t) in props {offsets.append(stride);stride+=t.size}
            guard count <= (data.count-end.upperBound)/stride else {throw RoomError.invalid("PLY 二进制顶点数据截断")}
            data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in for i in Swift.stride(from:0,to:count,by:step) {let k=end.upperBound+i*stride; let big=format=="binary_big_endian";append(props[x].1.read(p,k+offsets[x],big:big),props[y].1.read(p,k+offsets[y],big:big),props[z].1.read(p,k+offsets[z],big:big))} }
        } else {throw RoomError.invalid("不支持的 PLY 编码")}
        guard out.count>=500 else {throw RoomError.invalid("有效点数不足 500")}; return out
    }
}
