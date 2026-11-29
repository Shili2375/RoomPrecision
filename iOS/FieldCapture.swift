import ARKit
import AVFoundation
import CoreImage
import CoreVideo
import RoomCore
import RoomPlan
import SwiftUI
import UIKit
import simd

struct FieldCaptureResult: Sendable {
    let submap: FieldSubmap
    let mesh: SurfaceModel?
    let cloud: SurfaceModel?
    let anchors: [FieldAnchor]
    let triedRelocalization: Bool
    let uninterrupted: Bool
    let notice: String?
}

struct FieldCaptureView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var engine: FieldCaptureEngine
    @State private var stable = true
    let finish: (FieldCaptureResult) -> Void

    init(store: FieldStore, project: FieldProject, calibration: DepthCalibration?, photos: Bool, weightedFusion: Bool,
         finish: @escaping (FieldCaptureResult) -> Void) {
        _engine = StateObject(wrappedValue: FieldCaptureEngine(store: store, project: project, calibration: calibration,
                                                            photos: photos, weightedFusion: weightedFusion))
        self.finish = finish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
                FieldCamera(engine: engine, stable: stable)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(alignment: .center) {
                        Image(systemName: "plus").foregroundStyle(.white).shadow(radius: 2).allowsHitTesting(false)
                    }
                Text(engine.status).font(.subheadline)
                if let warning = engine.warning { Text(warning).font(.caption).foregroundStyle(.orange) }
                Text("\(engine.frames) 帧 · \(engine.meshCount) 网格块 · \(engine.markCount) 锚点 · 跳过 \(engine.skipped) 帧")
                    .font(.caption.monospacedDigit())
                if let depth = engine.rawCenterMM { Text("中心原始深度 \(depth, specifier: "%.1f") mm").font(.caption.monospacedDigit()) }
                if let result = engine.lastMeasurement {
                    Text("静态 \(result.frames) 帧 / \(result.sampleCount) 样本 · 极差 \(result.repeatabilityMM, specifier: "%.1f") mm · 绝对不确定度未知")
                        .font(.caption.monospacedDigit())
                }
                Toggle("点击画面时做静态多帧测量", isOn: $stable).font(.caption)
                HStack {
                    if engine.canTakePhoto {
                        Button { engine.takePhoto() } label: { Label("高清补拍", systemImage: "camera.aperture") }
                            .buttonStyle(.bordered).disabled(!engine.started || engine.closing)
                    }
                    Spacer()
                    Button(engine.closing ? "正在保存…" : "结束并保存") {
                        engine.finish { result in
                            if let result { finish(result) }
                            dismiss()
                        }
                    }.buttonStyle(.borderedProminent).disabled(engine.closing)
                }
            } else {
                Text("此设备没有可用的 ARKit LiDAR 深度采集。仍可打开工程和建模成果。")
                Button("返回") { dismiss() }
            }
        }.padding().interactiveDismissDisabled().onDisappear { engine.abandon() }
    }
}

private struct FieldCamera: UIViewRepresentable {
    let engine: FieldCaptureEngine
    let stable: Bool

    func makeCoordinator() -> Coordinator { Coordinator(engine: engine, stable: stable) }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pick(_:)))
        view.addGestureRecognizer(tap)
        engine.start(view.session)
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) { context.coordinator.stable = stable }

    final class Coordinator: NSObject {
        let engine: FieldCaptureEngine
        var stable: Bool
        init(engine: FieldCaptureEngine, stable: Bool) { self.engine = engine; self.stable = stable }

        @objc func pick(_ tap: UITapGestureRecognizer) {
            guard let view = tap.view as? ARSCNView, let frame = view.session.currentFrame,
                  view.bounds.width > 0, view.bounds.height > 0 else { return }
            let at = tap.location(in: view)
            let orientation = view.window?.windowScene?.interfaceOrientation ?? .portrait
            let normalized = CGPoint(x: at.x/view.bounds.width, y: at.y/view.bounds.height)
            let target = normalized.applying(frame.displayTransform(for: orientation, viewportSize: view.bounds.size).inverted())
            engine.measure(at: target, stable: stable)
        }
    }
}

private struct SampleRequest {
    let screen: CGPoint
    let stable: Bool
    var beginning: Double?
    var survey = StaticSurvey()
}

final class FieldCaptureEngine: NSObject, ObservableObject, ARSessionDelegate, RoomCaptureSessionDelegate {
    @Published private(set) var status = "请求相机访问…"
    @Published private(set) var warning: String?
    @Published private(set) var frames = 0
    @Published private(set) var meshCount = 0
    @Published private(set) var markCount = 0
    @Published private(set) var skipped = 0
    @Published private(set) var rawCenterMM: Double?
    @Published private(set) var lastMeasurement: StaticSurvey.Result?
    @Published private(set) var started = false
    @Published private(set) var closing = false
    @Published private(set) var canTakePhoto = false

    private let store: FieldStore
    private let project: FieldProject
    private let calibration: DepthCalibration?
    private let photos: Bool
    private let weightedFusion: Bool
    private let ingress = DispatchQueue(label: "roomprecision.capture.callback", qos: .userInitiated)
    private let writer = DispatchQueue(label: "roomprecision.capture.writer", qos: .userInitiated)
    private let slot = DispatchSemaphore(value: 1)
    // Only touched on ingress.
    private var accepting = false
    private var scheduledAt = -Double.infinity
    private var backpressure = 0
    private var sequenceInterrupted = false
    private var normalSeen = false
    // Only touched on writer.
    private var journal: FieldJournal?
    private var fusion = DepthFusion(voxelM: 0.012, capacity: 350_000)
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var sample: SampleRequest?
    private var latestRoom: CapturedRoom?
    private let roomSnapshotLock = NSLock()
    private var lastMesh: SurfaceModel?
    private var lastCheckpoint = -Double.infinity
    private var lastPhoto: (time: Double, pose: simd_float4x4)?
    private var lastEvidence: FieldFrame?
    private var lastPoseAt = -Double.infinity
    private var initialPose: simd_float4x4?
    private var lastPose: simd_float4x4?
    private var motionTime: Double?
    private var pendingAnchors: [FieldAnchor] = []
    private var ended = false
    private var writeFailure: String?
    private var worldMapRequested = false
    // Main-thread session lifecycle.
    private weak var session: ARSession?
    private var roomPlan: RoomCaptureSession?
    private var triedRelocalization = false
    private var shotPending = false

    init(store: FieldStore, project: FieldProject, calibration: DepthCalibration?, photos: Bool, weightedFusion: Bool) {
        self.store = store
        self.project = project
        self.calibration = calibration
        self.photos = photos
        self.weightedFusion = weightedFusion
    }

    func start(_ session: ARSession) {
        self.session = session
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: prepare()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, !self.closing else { return }
                    if granted { self.prepare() } else { self.status = "相机权限已拒绝，可从系统设置重新授权。" }
                }
            }
        default: status = "相机权限未授权，可从系统设置重新授权。"
        }
    }

    private func prepare() {
        writer.async { [self] in
            do {
                journal = try FieldJournal(store: store, project: project.id, calibration: calibration)
                journal?.submap.fusionMode = weightedFusion ? "incidence_range_motion" : "uniform"
                try journal?.writeStatus()
                var prior: ARWorldMap?
                if let id = project.mainSubmap {
                    let url = try store.projectURL(project.id, "capture/submaps/\(id)/world-map.bin")
                    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 32 * RPContainer.block,
                       let data = try? Data(contentsOf: url) {
                        prior = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data)
                    }
                }
                let map = prior
                DispatchQueue.main.async { [self] in
                    guard !closing, let session else { return }
                    configure(session, map: map)
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.status = "无法开始扫描：\(message)" }
            }
        }
    }

    private func configure(_ session: ARSession, map: ARWorldMap?) {
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        config.frameSemantics.insert(.sceneDepth)
        if ARWorldTrackingConfiguration.supportsFrameSemantics([.sceneDepth, .smoothedSceneDepth]) {
            config.frameSemantics.insert(.smoothedSceneDepth)
        }
        if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            config.sceneReconstruction = .meshWithClassification
        } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
            config.sceneReconstruction = .mesh
        }
        if photos, let preferred = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing {
            config.videoFormat = preferred
            canTakePhoto = true
        }
        config.initialWorldMap = map
        triedRelocalization = map != nil
        session.delegateQueue = ingress
        session.delegate = self
        ingress.async { self.accepting = true }
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        if #available(iOS 17, *), RoomCaptureSession.isSupported {
            let capture = RoomCaptureSession(arSession: session)
            capture.delegate = self
            capture.run(configuration: RoomCaptureSession.Configuration())
            roomPlan = capture
        } else {
            warning = "使用 ARKit 分类和后处理识别结构与对象。"
        }
        started = true
        status = project.mainSubmap == nil ? "等待稳定追踪…" :
            (map == nil ? "没有可用的原始世界地图，本次先保存为独立子图。" : "请对准上次扫描中可辨识的原有表面。")
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard accepting, frame.timestamp-scheduledAt >= 0.16 else { return }
        scheduledAt = frame.timestamp
        if case .normal = frame.camera.trackingState {
            normalSeen = true
        } else {
            if normalSeen, case .limited(.relocalizing) = frame.camera.trackingState {
                sequenceInterrupted = true
                accepting = false
                DispatchQueue.main.async { self.status = "追踪进入重新定位。请结束并保存当前独立数据块。" }
            } else {
                DispatchQueue.main.async { self.status = "追踪未稳定，保持画面有纹理并缓慢移动。" }
            }
            return
        }
        guard slot.wait(timeout: .now()) == .success else { backpressure += 1; return }
        let skipped = backpressure
        let contiguous = !sequenceInterrupted
        writer.async { [self] in
            defer { slot.signal() }
            guard let journal, !ended, writeFailure == nil else { return }
            do {
                try consume(frame, journal: journal, skipped: skipped, contiguous: contiguous)
            } catch {
                writeFailure = error.localizedDescription
                ingress.async { self.accepting = false }
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.status = "已暂停写入，已完成记录可恢复。"
                    self.warning = message
                }
            }
        }
    }

    func sessionWasInterrupted(_ session: ARSession) { interrupted("系统中断追踪。请结束并保留已采集数据。") }

    func session(_ session: ARSession, didFailWithError error: Error) {
        interrupted("ARKit 采集停止：\(error.localizedDescription)")
    }

    private func interrupted(_ message: String) {
        sequenceInterrupted = true
        accepting = false
        DispatchQueue.main.async { self.status = message }
    }

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        roomSnapshotLock.lock()
        latestRoom = room
        roomSnapshotLock.unlock()
    }

    func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: Error?) {
        if let error {
            let message = error.localizedDescription
            DispatchQueue.main.async {
                self.warning = "RoomPlan 更新停止，仍保留深度、网格与 ARKit 分类。\(message)"
            }
        }
    }

    func measure(at point: CGPoint, stable: Bool) {
        guard started, !closing, (0...1).contains(point.x), (0...1).contains(point.y) else { return }
        writer.async {
            self.sample = SampleRequest(screen: point, stable: stable)
        }
        status = stable ? "保持手机与目标静止，正在采集多帧…" : "正在记录表面点…"
    }

    private func consume(_ frame: ARFrame, journal: FieldJournal, skipped: Int, contiguous: Bool) throws {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .critical { throw RoomError.invalid("设备温度过高，请保存本次扫描并冷却") }
        guard let sceneDepth = frame.sceneDepth, let depth = DepthAccess(sceneDepth) else {
            DispatchQueue.main.async { self.status = "当前配置未返回深度或置信图，等待有效帧。" }
            return
        }
        if initialPose == nil { initialPose = frame.camera.transform }
        let motion = frameMotion(frame)
        lastPose = frame.camera.transform
        motionTime = frame.timestamp
        let observation = Projector(frame: frame, depthWidth: depth.width, depthHeight: depth.height)
        let step = thermal == .serious ? 5 : 3
        let calibration = self.calibration
        for y in stride(from: 1, to: depth.height-1, by: step) {
            for x in stride(from: 1, to: depth.width-1, by: step) {
                guard let d = depth.sample(x, y, edgeFilter: true) else { continue }
                let corrected = calibration?.corrected(Double(d)) ?? Double(d)
                guard (0.25...4).contains(corrected) else { continue }
                var weight = 1.0
                if weightedFusion {
                    guard let incidence = observation.incidence(x, y, center: d, depth: depth),
                          let quality = CaptureQuality.fusionWeight(depthM: corrected, incidenceCosine: incidence, motion: motion) else { continue }
                    weight = quality
                }
                fusion.add(observation.unproject(x, y, z: corrected), weight: weight)
            }
        }
        let rawPatch = depth.patch(depth.width/2, depth.height/2).map { Double($0.z) * 1000 }.sorted()
        let rawMM = rawPatch.count >= 20 ? rawPatch[rawPatch.count/2] : nil
        let pose = frame.camera.transform
        let dt = frame.timestamp-(lastPhoto?.time ?? -.infinity)
        let moved = lastPhoto.map { simd_length(pose.columns.3-$0.pose.columns.3) >= 0.16 ||
            simd_dot(pose.columns.2, $0.pose.columns.2) < 0.98 } ?? true
        let recordDepth = dt >= (thermal == .serious ? 2.5 : 0.75) && (moved || dt >= 4)
        if recordDepth {
            let image = photos && thermal != .serious ? imageQuality(frame.capturedImage) : nil
            let decision = CaptureQuality.photoDecision(enabled: photos, thermalPaused: thermal == .serious, motion: motion, image: image)
            let photo = decision == "eligible" ? jpeg(frame, dimension: 2600) : nil
            var metadata = frameRecord(frame, submap: journal.submap.id, jpeg: photo, depth: depth,
                                       kind: photo == nil ? nil : "rgbd_sensor")
            metadata.motion = motion
            metadata.imageQuality = image
            metadata.imageDecision = decision == "eligible" ? (photo == nil ? "codec_error" : "saved") : decision
            let smooth = frame.smoothedSceneDepth.flatMap { smoothedBytes($0.depthMap, width: depth.width, height: depth.height) }
            metadata = try journal.append(metadata, jpeg: photo?.data, depth: depth.depthBytes(), confidence: depth.confidenceBytes(),
                                          smoothed: smooth)
            lastEvidence = metadata
            lastPhoto = (frame.timestamp, pose)
            lastPoseAt = frame.timestamp
        } else if frame.timestamp-lastPoseAt >= 0.5 {
            var poseOnly = frameRecord(frame, submap: journal.submap.id, jpeg: nil, depth: nil, kind: nil)
            poseOnly.motion = motion
            _ = try journal.append(poseOnly)
            lastPoseAt = frame.timestamp
        }
        if sample != nil { try samplePoint(frame, depth: depth, projector: observation, journal: journal) }
        journal.submap.droppedFrames = max(journal.submap.droppedFrames, skipped)
        if (fusion.count >= 500 && lastCheckpoint == -.infinity) || frame.timestamp-lastCheckpoint >= 25 {
            if fusion.count >= 500 {
                try writeCheckpoint(frame, journal: journal)
                lastCheckpoint = frame.timestamp
            }
        }
        if !worldMapRequested, project.mainSubmap == nil, contiguous,
           frame.worldMappingStatus == .mapped, journal.submap.frameCount > 20 {
            worldMapRequested = true
            DispatchQueue.main.async { [weak self] in self?.requestWorldMap() }
        }
        let stored = journal.submap.frameCount
        let triangles = frame.anchors.filter { $0 is ARMeshAnchor }.count
        let marks = pendingAnchors.count
        let waiting = sample.map { request in "稳持测量 \(request.survey.sampleFrames)/9 帧" }
        let caption = waiting ?? (thermal == .serious ? "设备温度偏高，已降低采集负载。" : "正在持续采集深度和位姿。")
        let rawPhotoMissing = photos && recordDepth && lastEvidence?.photo == nil
        let depthCap = fusion.rejectedAtCapacity > 0
        DispatchQueue.main.async {
            self.rawCenterMM = rawMM
            self.frames = stored
            self.meshCount = triangles
            self.markCount = marks
            self.skipped = skipped
            self.status = depthCap ? "现场点云达到内存预算，原始记录继续写盘。" : caption
            if rawPhotoMissing && thermal != .serious {
                self.warning = "有关键帧只保存深度和位姿。可按需高清补拍。"
            }
        }
    }

    private func samplePoint(_ frame: ARFrame, depth: DepthAccess, projector: Projector, journal: FieldJournal) throws {
        guard var request = sample else { return }
        if request.beginning == nil { request.beginning = frame.timestamp }
        if frame.timestamp - (request.beginning ?? frame.timestamp) > 8 {
            sample = nil
            DispatchQueue.main.async { self.warning = "取点超时，选择可见的平整区域后重试。" }
            return
        }
        let x = min(depth.width-1, Int(request.screen.x*CGFloat(depth.width)))
        let y = min(depth.height-1, Int(request.screen.y*CGFloat(depth.height)))
        let points = depth.patch(x, y).map { p in
            projector.unproject(Int(p.x), Int(p.y), z: calibration?.corrected(Double(p.z)) ?? Double(p.z))
        }
        let camera = projector.camera
        let ray = projector.unproject(x, y, z: 1)-camera
        var report: StaticSurvey.Result?
        var anchor: FieldAnchor?
        if request.stable {
            _ = request.survey.add(camera: camera, ray: ray, patch: points)
            sample = request
            guard request.survey.sampleFrames >= request.survey.desiredFrames else { return }
            do {
                let result = try request.survey.result()
                anchor = FieldAnchor(worldM: result.point, normal: result.normal, submapId: journal.submap.id,
                                     geometryRevision: project.geometryRevision)
                report = result
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.warning = message }
            }
        } else if let plane = try? FieldGeometry.fitPlane(points), let point = plane.intersection(rayOrigin: camera, direction: ray),
                  plane.p95ResidualMM <= 12 {
            let normal = plane.normal.dot(ray) > 0 ? plane.normal * -1 : plane.normal
            anchor = FieldAnchor(worldM: point, normal: normal, submapId: journal.submap.id,
                                 geometryRevision: project.geometryRevision)
        } else {
            DispatchQueue.main.async { self.warning = "局部深度不稳定，未建立锚点。" }
        }
        sample = nil
        guard var anchor else { return }
        if let evidence = lastEvidence, abs(frame.timestamp-evidence.timestamp) < 1 {
            anchor.frameId = evidence.id
            anchor.evidenceRefs = [evidence.depth, evidence.photo].compactMap { $0 }
        }
        anchor.source = "algorithm_fitted"
        anchor.staticSurvey = report
        anchor.state = "unregistered"
        try journal.addLiveAnchor(anchor)
        pendingAnchors.append(anchor)
        let result = report
        DispatchQueue.main.async { self.lastMeasurement = result }
    }

    private func requestWorldMap() {
        session?.getCurrentWorldMap { [weak self] map, _ in
            guard let self, let map else { return }
            writer.async {
                guard let journal = self.journal, !self.ended, self.writeFailure == nil else { return }
                do {
                    let data = try NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true)
                    if data.count < 32 * RPContainer.block {
                        try RPContainer.requireSpace(at: journal.base, bytes: FieldStore.minCaptureSpace + UInt64(data.count))
                        try data.write(to: journal.base.appendingPathComponent("world-map.bin"), options: .atomic)
                    }
                } catch {
                    DispatchQueue.main.async { self.warning = "无法保存补扫用世界地图。\(error.localizedDescription)" }
                }
            }
        }
    }

    func takePhoto() {
        guard canTakePhoto, started, !closing, !shotPending, let session else { return }
        guard ProcessInfo.processInfo.thermalState != .critical else { warning = "设备温度过高，高清补拍暂不可用。"; return }
        shotPending = true
        session.captureHighResolutionFrame { [weak self] frame, error in
            guard let self else { return }
            guard let frame else {
                DispatchQueue.main.async {
                    self.shotPending = false
                    self.warning = "高清捕获失败：\(error?.localizedDescription ?? "相机未返回照片")"
                }
                return
            }
            self.writer.async {
                defer { DispatchQueue.main.async { self.shotPending = false } }
                guard let journal = self.journal, !self.ended, self.writeFailure == nil else { return }
                guard let image = self.jpeg(frame, dimension: nil) else {
                    DispatchQueue.main.async { self.warning = "高清照片编码失败。" }
                    return
                }
                do {
                    let metadata = self.frameRecord(frame, submap: journal.submap.id, jpeg: image, depth: nil, kind: "high_resolution_still")
                    _ = try journal.append(metadata, jpeg: image.data)
                    DispatchQueue.main.async { self.warning = "高清照片已保存，并记录该曝光帧的相机参数。" }
                } catch {
                    DispatchQueue.main.async { self.warning = error.localizedDescription }
                }
            }
        }
    }

    func finish(_ callback: @escaping (FieldCaptureResult?) -> Void) {
        guard !closing else { return }
        closing = true
        let frame = session?.currentFrame
        let wantedRelocalization = triedRelocalization
        closeSession()
        ingress.async { [self] in
            accepting = false
            let continuous = !sequenceInterrupted
            let skipped = backpressure
            let relocalized = wantedRelocalization && normalSeen
            writer.async { [self] in
                ended = true
                guard let journal else { DispatchQueue.main.async { callback(nil) }; return }
                finalize(frame, journal: journal, relocalized: relocalized,
                         continuous: continuous, skipped: skipped, callback: callback)
            }
        }
    }

    func abandon() {
        if !closing { finish { _ in } }
    }

    private func closeSession() {
        if #available(iOS 17, *) { roomPlan?.stop(pauseARSession: false) }
        roomPlan?.delegate = nil
        roomPlan = nil
        session?.pause()
        session?.delegate = nil
    }

    private func finalize(_ frame: ARFrame?, journal: FieldJournal, relocalized: Bool, continuous: Bool, skipped: Int,
                          callback: @escaping (FieldCaptureResult?) -> Void) {
        var notice = writeFailure
        let cloud = fusedCloud()
        if writeFailure == nil {
            do {
                try writeCheckpoint(continuous ? frame : nil, journal: journal, cloud: cloud)
            } catch { notice = error.localizedDescription }
        }
        if let initialPose, let lastPose {
            journal.submap.loopGapMM = Double(simd_length(lastPose.columns.3-initialPose.columns.3)) * 1000
        }
        journal.submap.droppedFrames = max(journal.submap.droppedFrames, skipped)
        journal.submap.state = continuous ? "isolated" : "interrupted"
        journal.submap.reason = continuous ? "已提交原始数据，等待导入现场模型" : "追踪中断，保留独立子图"
        do { try journal.writeStatus() } catch { notice = error.localizedDescription }
        let result = FieldCaptureResult(submap: journal.submap, mesh: lastMesh, cloud: cloud, anchors: pendingAnchors,
                                        triedRelocalization: relocalized, uninterrupted: continuous, notice: notice)
        DispatchQueue.main.async { callback(result) }
    }

    private func fusedCloud() -> SurfaceModel? {
        guard fusion.count >= 500 else { return nil }
        return try? SurfaceModel(vertices: fusion.points(), triangles: [], note: "高置信度场景深度融合点云")
    }

    private func writeCheckpoint(_ frame: ARFrame?, journal: FieldJournal, cloud: SurfaceModel? = nil) throws {
        let model = MeshCapture.snapshot(frame) ?? lastMesh
        let points = cloud ?? fusedCloud()
        roomSnapshotLock.lock()
        let snapshot = latestRoom
        roomSnapshotLock.unlock()
        let room = try snapshot.map { try RPContainer.encoder().encode($0) }
        try journal.checkpoint(mesh: model, cloud: points, structure: room)
        lastMesh = model
    }

    private struct JPEG {
        let data: Data
        let width: Int
        let height: Int
    }

    private func jpeg(_ frame: ARFrame, dimension: CGFloat?) -> JPEG? {
        let image = CIImage(cvPixelBuffer: frame.capturedImage)
        let scale = min(1, (dimension ?? max(image.extent.width, image.extent.height)) /
                           max(image.extent.width, image.extent.height))
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let picture = ci.createCGImage(scaled, from: scaled.extent.integral),
              let data = UIImage(cgImage: picture).jpegData(compressionQuality: dimension == nil ? 0.9 : 0.8)
        else { return nil }
        return JPEG(data: data, width: picture.width, height: picture.height)
    }

    private func frameRecord(_ frame: ARFrame, submap: String, jpeg: JPEG?, depth: DepthAccess?, kind: String?) -> FieldFrame {
        let r = frame.camera.imageResolution
        let k = frame.camera.intrinsics
        let width = jpeg?.width ?? Int(r.width), height = jpeg?.height ?? Int(r.height)
        let sx = Double(width)/Double(r.width), sy = Double(height)/Double(r.height)
        let pose = frame.camera.transform
        let matrix = (0..<4).flatMap { col in (0..<4).map { row in Double(pose[col][row]) } }
        return FieldFrame(submapId: submap, timestamp: frame.timestamp, cameraToWorld: matrix,
                          intrinsics: [Double(k.columns.0.x)*sx, Double(k.columns.1.y)*sy,
                                       Double(k.columns.2.x)*sx, Double(k.columns.2.y)*sy],
                          width: width, height: height, depthWidth: depth?.width, depthHeight: depth?.height,
                          imageKind: kind)
    }

    private func frameMotion(_ frame: ARFrame) -> CaptureQuality.Motion? {
        guard let prior = lastPose, let motionTime else { return nil }
        let dt = frame.timestamp-motionTime
        guard dt > 0, dt <= 1 else { return nil }
        let next = frame.camera.transform
        let speed = Double(simd_length(prior.columns.3-next.columns.3))/dt
        let trace = Double(simd_dot(prior.columns.0, next.columns.0) + simd_dot(prior.columns.1, next.columns.1) +
                           simd_dot(prior.columns.2, next.columns.2))
        let angle = acos(min(1, max(-1, (trace-1)/2))) * 180 / .pi
        return CaptureQuality.Motion(speedMPS: speed, angularDegreesPerSecond: angle/dt)
    }

    private func imageQuality(_ image: CVPixelBuffer) -> CaptureQuality.Image? {
        guard [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            .contains(CVPixelBufferGetPixelFormatType(image)), CVPixelBufferGetPlaneCount(image) > 0 else { return nil }
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let bytes = CVPixelBufferGetBaseAddressOfPlane(image, 0)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let row = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard width >= 64, height >= 64 else { return nil }
        var luma: [UInt8] = [], gradients: [Int] = []
        for i in 1...15 {
            for j in 1...15 {
                let at = (height*i/16)*row + width*j/16
                let value = bytes[at]
                luma.append(value)
                gradients.append(abs(Int(bytes[at+2])-Int(value)))
                gradients.append(abs(Int(bytes[at+2*row])-Int(value)))
            }
        }
        return CaptureQuality.Image(samples: luma, neighborDifferences: gradients)
    }

    private func smoothedBytes(_ buffer: CVPixelBuffer, width: Int, height: Int) -> Data? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let pointer = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        return DepthAccess.pack(pointer, stride: CVPixelBufferGetBytesPerRow(buffer), rowBytes: width*4, rows: height)
    }
}

private struct Projector {
    let pose: simd_float4x4
    let fx: Float
    let fy: Float
    let cx: Float
    let cy: Float

    init(frame: ARFrame, depthWidth: Int, depthHeight: Int) {
        let k = frame.camera.intrinsics
        let resolution = frame.camera.imageResolution
        let sx = Float(depthWidth)/Float(resolution.width), sy = Float(depthHeight)/Float(resolution.height)
        (fx, fy, cx, cy) = (k.columns.0.x*sx, k.columns.1.y*sy, k.columns.2.x*sx, k.columns.2.y*sy)
        pose = frame.camera.transform
    }

    var camera: Point { Point(Double(pose.columns.3.x), Double(pose.columns.3.y), Double(pose.columns.3.z)) }

    func unproject(_ x: Int, _ y: Int, z: Double) -> Point {
        let d = Float(z)
        let p = pose * SIMD4((Float(x)-cx)*d/fx, -(Float(y)-cy)*d/fy, -d, 1)
        return Point(Double(p.x), Double(p.y), Double(p.z))
    }

    func incidence(_ x: Int, _ y: Int, center: Float, depth: DepthAccess) -> Double? {
        guard let left = depth.sample(x-1, y, edgeFilter: false), let right = depth.sample(x+1, y, edgeFilter: false),
              let up = depth.sample(x, y-1, edgeFilter: false), let down = depth.sample(x, y+1, edgeFilter: false),
              [left, right, up, down].allSatisfy({ abs($0-center) <= max(0.02, center*0.025) }) else { return nil }
        func projected(_ i: Int, _ j: Int, _ z: Float) -> SIMD3<Float> {
            SIMD3((Float(i)-cx)*z/fx, -(Float(j)-cy)*z/fy, -z)
        }
        let normal = simd_cross(projected(x+1, y, right)-projected(x-1, y, left),
                                projected(x, y+1, down)-projected(x, y-1, up))
        guard simd_length_squared(normal) > 1e-12 else { return nil }
        return Double(abs(simd_dot(simd_normalize(normal), simd_normalize(projected(x, y, center)))))
    }
}

private final class DepthAccess {
    let width: Int
    let height: Int
    private let map: CVPixelBuffer
    private let confidence: CVPixelBuffer
    private let dp: UnsafeMutableRawPointer
    private let cp: UnsafeMutableRawPointer
    private let ds: Int
    private let cs: Int

    init?(_ depth: ARDepthData) {
        let map = depth.depthMap
        guard let confidence = depth.confidenceMap else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        guard (3...1024).contains(w), (3...1024).contains(h), CVPixelBufferGetWidth(confidence) == w,
              CVPixelBufferGetHeight(confidence) == h, CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32,
              CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(map, .readOnly) == kCVReturnSuccess else { return nil }
        guard CVPixelBufferLockBaseAddress(confidence, .readOnly) == kCVReturnSuccess else {
            CVPixelBufferUnlockBaseAddress(map, .readOnly)
            return nil
        }
        guard let dp = CVPixelBufferGetBaseAddress(map), let cp = CVPixelBufferGetBaseAddress(confidence) else {
            CVPixelBufferUnlockBaseAddress(confidence, .readOnly)
            CVPixelBufferUnlockBaseAddress(map, .readOnly)
            return nil
        }
        self.width = w; self.height = h
        self.map = map; self.confidence = confidence; self.dp = dp; self.cp = cp
        ds = CVPixelBufferGetBytesPerRow(map); cs = CVPixelBufferGetBytesPerRow(confidence)
    }

    deinit {
        CVPixelBufferUnlockBaseAddress(confidence, .readOnly)
        CVPixelBufferUnlockBaseAddress(map, .readOnly)
    }

    func sample(_ x: Int, _ y: Int, edgeFilter: Bool) -> Float? {
        let row = dp.advanced(by: y*ds).assumingMemoryBound(to: Float32.self)
        let c = cp.load(fromByteOffset: y*cs+x, as: UInt8.self)
        let v = row[x]
        guard c == UInt8(ARConfidenceLevel.high.rawValue), v.isFinite, (0.25...4).contains(v) else { return nil }
        if edgeFilter, x > 0, x+1 < width {
            let before = row[x-1], after = row[x+1]
            guard before.isFinite, after.isFinite, abs(before-v) < 0.08, abs(after-v) < 0.08 else { return nil }
        }
        return v
    }

    func patch(_ x: Int, _ y: Int) -> [SIMD3<Float>] {
        var points: [SIMD3<Float>] = []
        for j in max(0, y-4)...min(height-1, y+4) {
            for i in max(0, x-4)...min(width-1, x+4) {
                if let z = sample(i, j, edgeFilter: true) { points.append(SIMD3(Float(i), Float(j), z)) }
            }
        }
        return points
    }

    func depthBytes() -> Data { Self.pack(dp, stride: ds, rowBytes: width*4, rows: height) }
    func confidenceBytes() -> Data { Self.pack(cp, stride: cs, rowBytes: width, rows: height) }

    static func pack(_ pointer: UnsafeRawPointer, stride: Int, rowBytes: Int, rows: Int) -> Data {
        var result = Data(capacity: rowBytes*rows)
        for i in 0..<rows { result.append(pointer.advanced(by: i*stride).assumingMemoryBound(to: UInt8.self), count: rowBytes) }
        return result
    }
}
