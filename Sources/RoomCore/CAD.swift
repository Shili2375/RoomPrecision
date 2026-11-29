import Foundation

public extension RoomResult {
    /// Closed rectangular structural envelope in millimetres; not a measured surface mesh.
    func dxf() -> String {
        let l=dimensionsMM[0],w=dimensionsMM[1],h=dimensionsMM[2]
        var s="0\nSECTION\n2\nHEADER\n9\n$ACADVER\n1\nAC1015\n9\n$INSUNITS\n70\n4\n0\nENDSEC\n0\nSECTION\n2\nENTITIES\n"
        func line(_ a:Point,_ b:Point) {s += "0\nLINE\n8\nSTRUCTURE\n10\n\(a.x)\n20\n\(a.y)\n30\n\(a.z)\n11\n\(b.x)\n21\n\(b.y)\n31\n\(b.z)\n"}
        let p=[Point(0,0,0),Point(l,0,0),Point(l,w,0),Point(0,w,0),Point(0,0,h),Point(l,0,h),Point(l,w,h),Point(0,w,h)]
        for i in 0..<4 {let j=(i+1)%4;line(p[i],p[j]);line(p[i+4],p[j+4]);line(p[i],p[i+4])}
        return s+"0\nENDSEC\n0\nEOF\n"
    }
    /// Wavefront OBJ in metres, local coordinates, Z-up.
    func obj() -> String {
        let l=dimensionsMM[0]/1000,w=dimensionsMM[1]/1000,h=dimensionsMM[2]/1000
        return "# RoomPrecision rectangular envelope; metres; Z-up\n" +
        "v 0 0 0\nv \(l) 0 0\nv \(l) \(w) 0\nv 0 \(w) 0\nv 0 0 \(h)\nv \(l) 0 \(h)\nv \(l) \(w) \(h)\nv 0 \(w) \(h)\n" +
        "f 4 3 2 1\nf 5 6 7 8\nf 1 2 6 5\nf 2 3 7 6\nf 3 4 8 7\nf 4 1 5 8\n"
    }
}
