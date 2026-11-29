import ARKit
import CoreImage
import CoreVideo
import Foundation
import RoomCore
import simd

struct RGBDKeyframe: Codable {
    let timestamp:Double
    let width:Int, height:Int, depthWidth:Int, depthHeight:Int
    let intrinsics:[Double] // fx, fy, cx, cy at JPEG resolution
    let cameraToWorld:[Double] // column-major ARKit camera coordinates
    let jpeg:Data, depthLE:Data, confidence:Data
}
struct RGBDArchive: Codable {
    var version:Int = 1
    let frames:[RGBDKeyframe]
    let calibration:DepthCalibration?
}
final class KeyframeRecorder {
    private let context=CIContext(options:[.cacheIntermediates:false])
    private(set) var frames:[RGBDKeyframe]=[]
    private var last = -Double.infinity
    let capacity=90
    // Caller has locked the depth/confidence buffers for read access.
    func record(_ frame:ARFrame, width:Int,height:Int,depth:UnsafeMutableRawPointer,confidence:UnsafeMutableRawPointer,depthStride:Int,confidenceStride:Int) {
        guard frames.count<capacity,frame.timestamp-last>=0.9 else{return}
        let image=CIImage(cvPixelBuffer:frame.capturedImage)
        let scale=min(1,1600/max(image.extent.width,image.extent.height))
        let scaled=image.transformed(by:CGAffineTransform(scaleX:scale,y:scale))
        let bounds=scaled.extent.integral
        guard let cg=context.createCGImage(scaled,from:bounds),let jpeg=context.jpegRepresentation(of:CIImage(cgImage:cg),colorSpace:CGColorSpaceCreateDeviceRGB(),options:[.lossyCompressionQuality:0.82]) else{return}
        var d=Data(capacity:width*height*4),c=Data(capacity:width*height)
        for y in 0..<height {d.append(depth.advanced(by:y*depthStride).assumingMemoryBound(to:UInt8.self),count:width*4);c.append(confidence.advanced(by:y*confidenceStride).assumingMemoryBound(to:UInt8.self),count:width)}
        let k=frame.camera.intrinsics, r=frame.camera.imageResolution, sx=Double(cg.width)/Double(r.width),sy=Double(cg.height)/Double(r.height)
        let t=frame.camera.transform
        var pose:[Double]=[];for col in 0..<4 {for row in 0..<4 {pose.append(Double(t[col][row]))}}
        frames.append(RGBDKeyframe(timestamp:frame.timestamp,width:cg.width,height:cg.height,depthWidth:width,depthHeight:height,intrinsics:[Double(k.columns.0.x)*sx,Double(k.columns.1.y)*sy,Double(k.columns.2.x)*sx,Double(k.columns.2.y)*sy],cameraToWorld:pose,jpeg:jpeg,depthLE:d,confidence:c));last=frame.timestamp
    }
    func archive(calibration:DepthCalibration?) -> RGBDArchive? {frames.isEmpty ? nil : RGBDArchive(frames:frames,calibration:calibration)}
}
