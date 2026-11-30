import Foundation

/// Photo evidence fused onto observed vertices. Geometry is never modified.
public struct RGBDColorFusion: Sendable {
    private let vertices: [SIMD3<Float>]
    private var sums: [SIMD4<Float>]
    public private(set) var contributingFrames = 0
    private static let linear = (0...255).map { v -> Float in
        let s = Float(v)/255
        return s <= 0.04045 ? s/12.92 : pow((s+0.055)/1.055, 2.4)
    }

    public init(vertices: [Point]) {
        self.vertices = vertices.map { SIMD3(Float($0.x), Float($0.y), Float($0.z)) }
        sums = Array(repeating: .zero, count: vertices.count)
    }

    /// Column-major rigid transform inverse, for ARKit Y-up / camera -Z forward.
    private static func inverse(_ p: SIMD3<Float>, _ t: [Float]) -> SIMD3<Float> {
        let x = p.x-t[12], y = p.y-t[13], z = p.z-t[14]
        return SIMD3(t[0]*x+t[1]*y+t[2]*z, t[4]*x+t[5]*y+t[6]*z, t[8]*x+t[9]*y+t[10]*z)
    }

    @discardableResult
    public mutating func add(cameraToSubmap: [Double], worldFromSubmap: [Double], intrinsics: [Double],
                             imageWidth: Int, imageHeight: Int, rgba: [UInt8],
                             depthWidth: Int, depthHeight: Int, depthLE: Data, confidence: Data,
                             originalWidth: Int, originalHeight: Int) -> Int {
        guard RPContainer.rigid(cameraToSubmap), RPContainer.rigid(worldFromSubmap),
              intrinsics.count == 4, intrinsics.allSatisfy(\.isFinite), intrinsics[0] > 0, intrinsics[1] > 0,
              (1...4096).contains(imageWidth), (1...4096).contains(imageHeight),
              (1...8192).contains(originalWidth), (1...8192).contains(originalHeight),
              (1...1024).contains(depthWidth), (1...1024).contains(depthHeight),
              rgba.count == imageWidth*imageHeight*4, depthLE.count == depthWidth*depthHeight*4,
              confidence.count == depthWidth*depthHeight else { return 0 }
        let cam = cameraToSubmap.map(Float.init), world = worldFromSubmap.map(Float.init)
        let k = intrinsics.map(Float.init)
        let ow = Float(originalWidth), oh = Float(originalHeight)
        let dw = Float(depthWidth)/ow, dh = Float(depthHeight)/oh
        let iw = Float(imageWidth)/ow, ih = Float(imageHeight)/oh
        var used = 0
        depthLE.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            confidence.withUnsafeBytes { (conf: UnsafeRawBufferPointer) in
                for i in vertices.indices {
                    let q = Self.inverse(Self.inverse(vertices[i], world), cam)
                    let d = -q.z
                    guard d >= 0.25, d <= 4 else { continue }
                    let u = k[0]*q.x/d+k[2], v = k[3]-k[1]*q.y/d
                    guard u >= 0, v >= 0, u < ow, v < oh else { continue }
                    let dx = Int(u*dw), dy = Int(v*dh)
                    guard dx < depthWidth, dy < depthHeight else { continue }
                    let index = dy*depthWidth+dx
                    guard conf[index] == 2 else { continue }
                    let measured = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: index*4, as: UInt32.self)))
                    let tolerance: Float = 0.025+0.012*d
                    let error = abs(measured-d)
                    guard measured.isFinite, measured >= 0.25, measured <= 4, error < tolerance else { continue }
                    // Reject depth discontinuities so occluding objects do not paint background geometry.
                    if dx > 0 && dx+1 < depthWidth && dy > 0 && dy+1 < depthHeight {
                        let neighbours = [index-1,index+1,index-depthWidth,index+depthWidth]
                        var coherent = 0
                        for n in neighbours where conf[n] == 2 {
                            let nd = Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: n*4, as: UInt32.self)))
                            if nd.isFinite && abs(nd-measured) < tolerance*2 { coherent += 1 }
                        }
                        if coherent < 2 { continue }
                    }
                    let px = Int(u*iw), py = Int(v*ih)
                    guard px < imageWidth, py < imageHeight else { continue }
                    let j = (py*imageWidth+px)*4
                    let weight = (1-error/tolerance)/max(0.25,d*d)
                    let r = Self.linear[Int(rgba[j])], g = Self.linear[Int(rgba[j+1])], b = Self.linear[Int(rgba[j+2])]
                    sums[i] += SIMD4(r*weight,g*weight,b*weight,weight)
                    used += 1
                }
            }
        }
        if used > 0 { contributingFrames += 1 }
        return used
    }

    public func result() -> (colors: [SIMD4<Float>], coverage: Double) {
        var observed = 0
        let colors = sums.map { s -> SIMD4<Float> in
            guard s.w > 0 else { return SIMD4(0.32,0.32,0.32,1) }
            observed += 1
            // SceneKit color source uses normalized display color values.
            func encode(_ linear: Float) -> Float {
                let x = min(1,max(0,linear))
                return x <= 0.0031308 ? 12.92*x : 1.055*pow(x,1/2.4)-0.055
            }
            return SIMD4(encode(s.x/s.w),encode(s.y/s.w),encode(s.z/s.w),1)
        }
        return (colors, Double(observed)/Double(max(1,sums.count)))
    }
}
