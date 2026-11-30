import SwiftUI
import ARKit
import AVFoundation
import CoreVideo
import simd
import RoomCore

struct LiveScanView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var capture=LiveCapture()
    let calibration:DepthCalibration?
    let recordRGBD:Bool
    let onFinish:([[Point]],String,RGBDArchive?,SurfaceModel?)->Void
    var body:some View {
        VStack(spacing:12) {
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
                CameraPreview(capture:capture,calibration:calibration,recordRGBD:recordRGBD).clipShape(RoundedRectangle(cornerRadius:16))
                Text(capture.status).font(.subheadline)
                Text("实测网格块：\(capture.meshCount) · 完成后自动生成三维模型").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text("有效帧 \(capture.frames) · 本轮点 \(capture.pointCount) · 已保存 \(capture.lapCount) 轮").font(.caption.monospacedDigit())
                Text("缓慢沿墙移动，覆盖地板、天花板和四面墙；回到起点。透明、反光表面可能不可靠。") .font(.caption).foregroundStyle(.secondary)
                if let depth=capture.centerDepthM { Text("中心深度（原始）：\(depth*1000,specifier:"%.1f") mm").font(.caption.monospacedDigit()) }
                Button("保存本轮，开始重复扫描") {capture.nextLap()}.buttonStyle(.bordered).disabled(capture.pointCount<500 || capture.interrupted || capture.lapCount>=7)
                if recordRGBD {Text("RGB-D 关键帧：\(capture.keyframeCount) / 90").font(.caption)}
                Button("完成扫描 · 生成三维模型") { let mesh=capture.surface();let points=capture.finish();onFinish(points,capture.status,capture.archive(),mesh);dismiss() }
                    .buttonStyle(.borderedProminent).disabled((capture.pointCount<500 && capture.lapCount==0) || capture.interrupted)
            } else { Text("此设备不支持 ARKit LiDAR 深度采集。请使用 PLY 导入。").padding() }
            Button("取消") {capture.stop();dismiss()}
        }.padding().onDisappear{capture.stop()}
    }
}

struct CameraPreview: View {
    let capture:LiveCapture
    let calibration:DepthCalibration?
    let recordRGBD:Bool
    var body: some View {
        CameraFramePreview(frame: { capture.previewFrame }, onAttach: {
            capture.start(calibration: calibration, recordRGBD: recordRGBD)
        })
    }
}

final class LiveCapture:NSObject,ObservableObject,ARSessionDelegate {
    @Published private(set) var status="正在初始化追踪…"
    @Published private(set) var frames=0
    @Published private(set) var meshCount=0
    @Published private(set) var pointCount=0
    private var fusion=DepthFusion(voxelM:0.012,capacity:350_000)
    private var laps:[[Point]]=[]
    private var calibration:DepthCalibration?
    private var recorder:KeyframeRecorder?
    @Published private(set) var keyframeCount=0
    @Published private(set) var lapCount=0
    @Published private(set) var centerDepthM:Double?
    private var session: ARSession?
    private var permissionRequest: UUID?
    private var lastTime:TimeInterval = -.infinity
    private var active=false
    @Published private(set) var interrupted=false
    var previewFrame: ARFrame? { session?.currentFrame }

    func start(calibration: DepthCalibration?, recordRGBD: Bool) {
        guard session == nil, permissionRequest == nil, ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            open(calibration: calibration, recordRGBD: recordRGBD)
        case .notDetermined:
            let token = UUID()
            permissionRequest = token
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.permissionRequest == token else { return }
                    self.permissionRequest = nil
                    if granted { self.open(calibration: calibration, recordRGBD: recordRGBD) }
                    else { self.status = "相机访问未授权。" }
                }
            }
        default:
            status = "相机访问未授权。"
        }
    }

    private func open(calibration: DepthCalibration?, recordRGBD: Bool) {
        let session = ARSession()
        self.calibration=calibration;self.recorder=recordRGBD ? KeyframeRecorder():nil;self.session=session;session.delegate=self;session.delegateQueue=DispatchQueue.main
        let config=ARWorldTrackingConfiguration();config.worldAlignment = .gravity;config.frameSemantics.insert(.sceneDepth)
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {config.sceneReconstruction = .meshWithClassification}
        else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {config.sceneReconstruction = .mesh}
        active=true;session.run(config,options:[.resetTracking,.removeExistingAnchors])
    }
    func stop(){active=false;permissionRequest=nil;session?.pause();session?.delegate=nil;session=nil}
    func nextLap(){guard fusion.count>=500,laps.count<7 else{return};laps.append(fusion.points());lapCount=laps.count;fusion=DepthFusion(voxelM:0.012,capacity:350_000);pointCount=0;status="开始下一轮，保持同一追踪会话。"}
    func archive()->RGBDArchive? {recorder?.archive(calibration:calibration)}
    func surface()->SurfaceModel? {MeshCapture.snapshot(session?.currentFrame)}
    func finish()->[[Point]] {stop();if fusion.count>=500 {laps.append(fusion.points())};return laps}
    func sessionWasInterrupted(_ session:ARSession){interrupted=true;status="扫描中断，请取消并重新扫描。"}
    func session(_ session:ARSession,didFailWithError error:Error){interrupted=true;status="采集失败：\(error.localizedDescription)"}
    func session(_ session:ARSession,didUpdate frame:ARFrame) {
        guard active,!interrupted,frame.timestamp-lastTime>=0.5 else{return};lastTime=frame.timestamp
        guard case .normal=frame.camera.trackingState else {status="追踪不稳定，暂停融合；请放慢移动。";return}
        guard let depth=frame.sceneDepth,let confidence=depth.confidenceMap else {status="等待有效深度数据…";return}
        let map=depth.depthMap,w=CVPixelBufferGetWidth(map),h=CVPixelBufferGetHeight(map)
        guard CVPixelBufferGetPixelFormatType(map)==kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetWidth(confidence)==w,CVPixelBufferGetHeight(confidence)==h,
              CVPixelBufferGetPixelFormatType(confidence)==kCVPixelFormatType_OneComponent8 else{return}
        guard CVPixelBufferLockBaseAddress(map,.readOnly)==kCVReturnSuccess else{return}
        defer{CVPixelBufferUnlockBaseAddress(map,.readOnly)}
        guard CVPixelBufferLockBaseAddress(confidence,.readOnly)==kCVReturnSuccess else{return}
        defer{CVPixelBufferUnlockBaseAddress(confidence,.readOnly)}
        guard let db=CVPixelBufferGetBaseAddress(map),let cb=CVPixelBufferGetBaseAddress(confidence) else{return}
        let ds=CVPixelBufferGetBytesPerRow(map),cs=CVPixelBufferGetBytesPerRow(confidence)
        let k=frame.camera.intrinsics, resolution=frame.camera.imageResolution
        let sx=Float(w)/Float(resolution.width),sy=Float(h)/Float(resolution.height)
        let fx=k.columns.0.x*sx,fy=k.columns.1.y*sy,cx=k.columns.2.x*sx,cy=k.columns.2.y*sy
        guard fx>0,fy>0 else{return}
        let pose=frame.camera.transform
        var central:[Double]=[]
        for yy in max(0,h/2-4)..<min(h,h/2+5) {let dr=db.advanced(by:yy*ds).assumingMemoryBound(to:Float32.self),cr=cb.advanced(by:yy*cs).assumingMemoryBound(to:UInt8.self);for xx in max(0,w/2-4)..<min(w,w/2+5) {let v=dr[xx];if cr[xx]==UInt8(ARConfidenceLevel.high.rawValue),v.isFinite,v>=0.25,v<=4 {central.append(Double(v))}}}
        central.sort();centerDepthM=central.count>=20 ? central[central.count/2]:nil
        for y in stride(from:0,to:h,by:3) {let dr=db.advanced(by:y*ds).assumingMemoryBound(to:Float32.self),cr=cb.advanced(by:y*cs).assumingMemoryBound(to:UInt8.self)
            for x in stride(from:0,to:w,by:3) {
                let raw=dr[x];guard cr[x]==UInt8(ARConfidenceLevel.high.rawValue),raw.isFinite,raw>=0.25,raw<=4 else{continue}
                let d=Float(calibration?.corrected(Double(raw)) ?? Double(raw));guard d>=0.25,d<=4 else{continue}
                // Suppress mixed-depth pixels at occlusion edges.
                if x>0 && x+1<w {let l=dr[x-1],r=dr[x+1];guard l.isFinite,r.isFinite,abs(l-raw)<0.08,abs(r-raw)<0.08 else{continue}}
                // Depth image is sensor-oriented; ARKit camera coordinates are +Y up, -Z forward.
                let world=pose*SIMD4<Float>((Float(x)-cx)*d/fx,-(Float(y)-cy)*d/fy,-d,1)
                fusion.add(Point(Double(world.x),Double(world.y),Double(world.z)))
            }
        }
        recorder?.record(frame,width:w,height:h,depth:db,confidence:cb,depthStride:ds,confidenceStride:cs);keyframeCount=recorder?.frames.count ?? 0
        frames+=1;pointCount=fusion.count;meshCount=frame.anchors.filter{$0 is ARMeshAnchor}.count
        status=fusion.rejectedAtCapacity>0 ? "达到容量限制；请结束扫描，结果可能覆盖不完整。" : "高置信度深度采集中"
    }
}
