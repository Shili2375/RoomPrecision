import ARKit
import AVFoundation
import CoreImage
import CoreVideo
import RoomCore
import RoomPlan
import SwiftUI
import UIKit
import simd

enum FieldScanIntent: String, CaseIterable, Identifiable {
    case space = "空间 LiDAR"
    case object = "近距离物体 LiDAR"
    case photographs = "摄影测量照片"
    var id: Self { self }
}

struct FieldCaptureResult: Sendable {
    let submap: FieldSubmap
    let mesh: SurfaceModel?
    let cloud: SurfaceModel?
    let anchors: [FieldAnchor]
    let triedRelocalization: Bool
    let uninterrupted: Bool
    let notice: String?
}

struct FieldCaptureFlow: View {
    private struct Configuration {
        let calibration: DepthCalibration?
        let photos: Bool
        let weightedFusion: Bool
        let roomPlan: Bool
        let intent: FieldScanIntent
    }

    let store: FieldStore
    let project: FieldProject
    @Binding var photos: Bool
    @Binding var weightedFusion: Bool
    @Binding var roomPlan: Bool
    let finish: (FieldCaptureResult) -> Void
    @State private var configuration: Configuration?
    @State private var intent: FieldScanIntent = .space

    var body: some View {
        if let configuration {
            FieldCaptureView(store: store, project: project, calibration: configuration.calibration,
                             photos: configuration.photos, weightedFusion: configuration.weightedFusion,
                             roomPlan: configuration.roomPlan, intent: configuration.intent, finish: finish)
        } else {
            CaptureSettings(photos: $photos, weightedFusion: $weightedFusion, roomPlan: $roomPlan, intent: $intent) { calibration in
                configuration = Configuration(calibration: calibration, photos: photos, weightedFusion: weightedFusion,
                                              roomPlan: roomPlan, intent: intent)
            }
        }
    }
}

struct FieldCaptureView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var engine: FieldCaptureEngine
    @State private var stable = true
    let intent: FieldScanIntent
    let finish: (FieldCaptureResult) -> Void

    init(store: FieldStore, project: FieldProject, calibration: DepthCalibration?, photos: Bool, weightedFusion: Bool, roomPlan: Bool,
         intent: FieldScanIntent,
         finish: @escaping (FieldCaptureResult) -> Void) {
        _engine = StateObject(wrappedValue: FieldCaptureEngine(store: store, project: project, calibration: calibration,
                                                            photos: photos, weightedFusion: weightedFusion, useRoomPlan: roomPlan,
                                                            intent: intent))
        self.intent = intent
        self.finish = finish
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if ARWorldTrackingConfiguration.isSupported {
                let preview = engine.preview
                CameraFramePreview(frame: { engine.previewFrame }, onAttach: engine.attachPreview,
                                   onFirstPicture: { engine.pictureShown(at: preview.attempt) },
                                   onPick: { engine.measure(at: $0, stable: stable) }, prefersSoftware: preview.usesSoftware)
                    .id(preview.attempt)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(alignment: .center) {
                        if preview.drawn {
                            Image(systemName: "plus").foregroundStyle(.white).shadow(radius: 2).allowsHitTesting(false)
                        } else if !engine.canRetry {
                            ProgressView("打开相机").tint(.white).foregroundStyle(.white).allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if let footprint = engine.footprint {
                            LiveFootprint(footprint: footprint)
                                .frame(width: 132, height: 100).padding(10).allowsHitTesting(false)
                        }
                    }
                    .frame(minHeight: 180, maxHeight: .infinity)
                Text(engine.status).font(.subheadline)
                if let warning = engine.warning { Text(warning).font(.caption).foregroundStyle(.orange) }
                if let tip = engine.captureGuidance, engine.started {
                    Text(tip).font(.caption).foregroundStyle(.secondary)
                }
                Text("\(engine.videoReady ? "相机已送帧" : "等待相机") · \(intent == .photographs ? "照片与位姿" : engine.depthReady ? "深度可用" : "深度待确认") · \(engine.frames) 帧已保存")
                    .font(.caption.monospacedDigit())
                if engine.started && intent != .photographs {
                    Text("\(engine.meshCount) 网格块 · \(engine.markCount) 锚点 · 跳过 \(engine.skipped) 帧")
                        .font(.caption.monospacedDigit())
                }
                if let depth = engine.rawCenterMM { Text("中心原始深度 \(depth, specifier: "%.1f") mm").font(.caption.monospacedDigit()) }
                if let result = engine.lastMeasurement {
                    Text("静态 \(result.frames) 帧 / \(result.sampleCount) 样本 · 极差 \(result.repeatabilityMM, specifier: "%.1f") mm · 绝对不确定度未知")
                        .font(.caption.monospacedDigit())
                }
                if engine.depthReady && engine.started {
                    Toggle("点击画面时做静态多帧测量", isOn: $stable).font(.caption)
                }
                if engine.canRetry || engine.permissionBlocked {
                    HStack {
                        if engine.permissionBlocked, let settings = URL(string: UIApplication.openSettingsURLString) {
                            Link("打开系统设置", destination: settings).buttonStyle(.bordered)
                        }
                        Button("重试相机") { engine.retryCamera() }.buttonStyle(.bordered).disabled(engine.closing)
                    }
                }
                HStack {
                    if engine.canTakePhoto {
                        Button { engine.takePhoto() } label: { Label("补拍", systemImage: "camera.aperture") }
                            .buttonStyle(.bordered).disabled(!engine.started || engine.closing)
                    }
                    Spacer()
                    if engine.videoReady || engine.canRetry {
                        ShareLink(item: engine.diagnosticSummary) { Image(systemName: "square.and.arrow.up") }
                            .accessibilityLabel("分享相机诊断")
                    }
                    Button(engine.closing ? "正在保存…" : engine.started ? "结束并保存" : "返回") {
                        engine.finish { result in
                            if let result { finish(result) }
                            dismiss()
                        }
                    }.buttonStyle(.borderedProminent).disabled(engine.closing)
                }
            } else {
                Text("此设备没有可用的 ARKit 相机会话。仍可打开工程和建模成果。")
                Button("返回") { dismiss() }
            }
        }.padding().interactiveDismissDisabled()
            .onChange(of: scenePhase) { phase in if phase == .active { engine.applicationActive() } }
            .onDisappear { engine.abandon() }
    }
}

private struct LiveFootprint: View {
    let footprint: LiveSurveyCoverage.Preview

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Canvas { context, size in
                for cell in footprint.cells {
                    let rect = CGRect(x: cell.x*size.width-2, y: cell.y*size.height-2, width: 4, height: 4)
                    context.fill(Path(rect), with: .color(.teal))
                }
                let origin = CGPoint(x: footprint.camera.x*size.width, y: footprint.camera.y*size.height)
                let tip = CGPoint(x: origin.x+CGFloat(footprint.direction.x)*12, y: origin.y+CGFloat(footprint.direction.y)*12)
                var line = Path()
                line.move(to: origin); line.addLine(to: tip)
                context.stroke(line, with: .color(.white), lineWidth: 2)
                context.fill(Path(ellipseIn: CGRect(x: origin.x-3, y: origin.y-3, width: 6, height: 6)), with: .color(.white))
            }
            Text("已观测 \(footprint.count) 格").font(.caption2).foregroundStyle(.white)
        }.padding(8).background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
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
    @Published private(set) var videoReady = false
    @Published private(set) var depthReady = false
    @Published private(set) var preview = CapturePreview()
    @Published private(set) var canRetry = false
    @Published private(set) var permissionBlocked = false
    @Published private(set) var footprint: LiveSurveyCoverage.Preview?
    @Published private(set) var captureGuidance: String?

    private let store: FieldStore
    private let project: FieldProject
    private let calibration: DepthCalibration?
    private let photos: Bool
    private let weightedFusion: Bool
    private let useRoomPlan: Bool
    private let intent: FieldScanIntent
    private let ingress = DispatchQueue(label: "roomprecision.capture.callback", qos: .userInitiated)
    private let writer = DispatchQueue(label: "roomprecision.capture.writer", qos: .userInitiated)
    private let slot = DispatchSemaphore(value: 1)
    // Only touched on ingress.
    private var ingressSession: ObjectIdentifier?
    private var recordingProfile: CaptureStartup.Profile = .video
    private var accepting = false
    private var scheduledAt = -Double.infinity
    private var backpressure = 0
    private var sequenceInterrupted = false
    private var normalSeen = false
    private var lastReport: SensorReport?
    // Only touched on writer.
    private var journal: FieldJournal?
    private var fusion = DepthFusion(voxelM: 0.012, capacity: 350_000)
    private var coverageGrid = LiveSurveyCoverage()
    private var lastCoverageAt = -Double.infinity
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
    private var session: ARSession?
    private var roomPlan: RoomCaptureSession?
    private var triedRelocalization = false
    private var shotPending = false
    private var attached = false
    private var authorizationPending = false
    private var startup: CaptureStartup?
    private var watchdog: Timer?
    private var attemptAt = 0.0
    private var lastFrameAt = 0.0
    private var lastFrameTimestamp: Double?
    private var diagnostic: [String] = []

    private struct SensorReport: Equatable {
        let depth: Bool
        let tracking: Bool
    }

    init(store: FieldStore, project: FieldProject, calibration: DepthCalibration?, photos: Bool, weightedFusion: Bool,
         useRoomPlan: Bool, intent: FieldScanIntent) {
        self.store = store
        self.project = project
        self.calibration = calibration
        self.photos = photos
        self.weightedFusion = weightedFusion
        self.useRoomPlan = useRoomPlan
        self.intent = intent
    }

    var previewFrame: ARFrame? { session?.currentFrame }

    var diagnosticSummary: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return (["RoomPrecision \(version), \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                 "authorization=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)",
                 "worldTracking=\(ARWorldTrackingConfiguration.isSupported)",
                 "sceneDepth=\(ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth))",
                 "frames=\(frames), video=\(videoReady), displayed=\(preview.drawn), depth=\(depthReady), softwareFallback=\(preview.usesSoftware)"]
                + diagnostic).joined(separator: "\n")
    }

    func attachPreview() {
        guard !attached, !closing else { return }
        attached = true
        authorize(preferCompatibility: false, restoreMap: true)
    }

    func pictureShown(at attempt: Int) {
        guard preview.didDraw(at: attempt) else { return }
        log("preview rendered")
        if warning == "相机已送帧，正在切换兼容预览。" || warning == "兼容预览等待绘制。可使用相机诊断分享状态。" {
            warning = nil
        }
    }

    func applicationActive() {
        if permissionBlocked, AVCaptureDevice.authorizationStatus(for: .video) == .authorized { retryCamera() }
    }

    func retryCamera() {
        guard attached, !closing, startup?.surveyStarted != true else { return }
        authorize(preferCompatibility: startup != nil, restoreMap: startup == nil)
    }

    private func authorize(preferCompatibility: Bool, restoreMap: Bool) {
        guard !authorizationPending else { return }
        let profile: CaptureStartup.Profile
        if intent == .photographs {
            profile = .photographs
        } else {
            profile = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
                ? (preferCompatibility ? .depth : .meshDepth) : .video
        }
        canRetry = false
        permissionBlocked = false
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            prepare(profile, restoreMap: restoreMap)
        case .notDetermined:
            status = "请求相机访问…"
            authorizationPending = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, !self.closing else { return }
                    self.authorizationPending = false
                    if granted { self.prepare(profile, restoreMap: restoreMap) }
                    else { self.permissionDenied() }
                }
            }
        default:
            permissionDenied()
        }
    }

    private func permissionDenied() {
        permissionBlocked = true
        canRetry = true
        status = "相机访问未授权。"
        log("camera authorization denied or restricted")
    }

    private func prepare(_ profile: CaptureStartup.Profile, restoreMap: Bool) {
        guard profile.usesDepth, restoreMap, let submap = project.mainSubmap else {
            configure(profile, map: nil)
            return
        }
        status = "读取补扫定位地图…"
        writer.async { [self] in
            var prior: ARWorldMap?
            if let url = try? store.projectURL(project.id, "capture/submaps/\(submap)/world-map.bin"),
               let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
               (1..<(32 * RPContainer.block)).contains(size), let data = try? Data(contentsOf: url) {
                prior = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: data)
            }
            let map = prior
            DispatchQueue.main.async { [self] in
                guard !closing else { return }
                configure(profile, map: map)
            }
        }
    }

    private func configure(_ profile: CaptureStartup.Profile, map: ARWorldMap?) {
        closeSession()
        let session = ARSession()
        self.session = session
        let identifier = ObjectIdentifier(session)
        startup = CaptureStartup(profile: profile, restoringMap: map != nil)
        videoReady = false
        depthReady = false
        preview.restart()
        canRetry = false
        canTakePhoto = false
        let now = ProcessInfo.processInfo.systemUptime
        attemptAt = now
        lastFrameAt = now
        lastFrameTimestamp = nil
        triedRelocalization = map != nil
        status = "正在打开相机…"
        log("starting \(profile.rawValue), worldMap=\(map != nil), default video format")
        if profile.usesDepth, project.mainSubmap != nil, map == nil {
            warning = "本次没有恢复上次的世界地图，采集会先保存为独立子图。"
        }
        let config = ARWorldTrackingConfiguration()
        config.worldAlignment = .gravity
        if profile.usesDepth { config.frameSemantics.insert(.sceneDepth) }
        if profile == .meshDepth {
            if ARWorldTrackingConfiguration.supportsFrameSemantics([.sceneDepth, .smoothedSceneDepth]) {
                config.frameSemantics.insert(.smoothedSceneDepth)
            }
            if ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
                config.sceneReconstruction = .meshWithClassification
            } else if ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) {
                config.sceneReconstruction = .mesh
            }
        }
        config.initialWorldMap = map
        session.delegateQueue = ingress
        session.delegate = self
        ingress.async { [self] in
            ingressSession = identifier
            recordingProfile = profile
            accepting = false
            scheduledAt = -.infinity
            backpressure = 0
            sequenceInterrupted = false
            normalSeen = false
            lastReport = nil
        }
        session.run(config, options: [.resetTracking, .removeExistingAnchors])
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.checkCamera() }
        watchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkCamera() {
        guard !closing, UIApplication.shared.applicationState == .active, let session, let startup else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let timestamp = session.currentFrame?.timestamp, timestamp != lastFrameTimestamp {
            lastFrameTimestamp = timestamp
            lastFrameAt = now
        }
        if !startup.video, now-attemptAt >= 7 {
            recover(from: .noVideo, note: "等待相机首帧超时。")
        } else if startup.profile.usesDepth, startup.video, !startup.depth, now-attemptAt >= 10 {
            recover(from: .noDepth, note: "相机已有画面，但未收到可用深度和置信图。")
        } else if startup.restoringMap, !startup.surveyStarted, now-attemptAt >= 18 {
            recover(from: .noTracking, note: "未能及时恢复上次扫描的坐标。")
        } else if startup.video, now-lastFrameAt >= 7 {
            recover(from: .noVideo, note: "相机会话已停止发送新帧。")
        } else if startup.video, !preview.drawn, now-attemptAt >= 6 {
            if preview.fallBackToSoftware() {
                log("preview timed out while frames were available; switched to CPU")
                warning = "相机已送帧，正在切换兼容预览。"
            } else {
                warning = "兼容预览等待绘制。可使用相机诊断分享状态。"
            }
        }
    }

    private func observe(_ report: SensorReport, from identifier: ObjectIdentifier) {
        guard !closing, session.map(ObjectIdentifier.init) == identifier, var state = startup else { return }
        if !state.video { log("received camera frame") }
        if report.depth, !state.depth { log("received sceneDepth + confidenceMap") }
        state.observe(video: true, depth: report.depth, tracking: report.tracking)
        startup = state
        videoReady = true
        depthReady = report.depth
        if state.profile == .video {
            status = "仅相机预览。此会话未进入 LiDAR 采集。"
            canRetry = intent == .photographs || ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        } else if state.profile.usesDepth && !report.depth {
            status = "相机已打开，正在等待 LiDAR 深度与置信图。"
        } else if !report.tracking {
            status = state.restoringMap ? "请对准上次扫描中可辨识的表面。" : "请对准有纹理的表面并缓慢移动，以稳定空间追踪。"
        } else if state.beginSurvey() {
            startup = state
            createJournal(identifier: identifier, profile: state.profile)
        }
    }

    private func createJournal(identifier: ObjectIdentifier, profile: CaptureStartup.Profile) {
        status = "定位已就绪，正在准备采集记录…"
        writer.async { [self] in
            do {
                let sink = try FieldJournal(store: store, project: project.id, calibration: calibration)
                if profile.usesDepth { sink.submap.fusionMode = weightedFusion ? "incidence_range_motion" : "uniform" }
                sink.submap.captureProfile = intent == .object ? "object_\(profile.rawValue)" : profile.rawValue
                try sink.writeStatus()
                journal = sink
                DispatchQueue.main.async { [self] in
                    guard !closing, session.map(ObjectIdentifier.init) == identifier else { return }
                    started = true
                    canTakePhoto = photos || profile == .photographs
                    status = profile.usesDepth ? "正在采集深度和相机位姿。" : "绕物体缓慢移动，正在采集照片和位姿。"
                    ingress.async { [self] in
                        if ingressSession == identifier, !sequenceInterrupted { accepting = true }
                    }
                    startRoomPlan()
                }
            } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async {
                    self.status = "相机已打开，无法创建采集记录。"
                    self.warning = message
                    let cause = error as NSError
                    self.log("capture storage: \(cause.domain) \(cause.code)")
                }
            }
        }
    }

    private func startRoomPlan() {
        guard useRoomPlan, intent == .space, startup?.profile == .meshDepth, let session,
              #available(iOS 17, *), RoomCaptureSession.isSupported else { return }
        let capture = RoomCaptureSession(arSession: session)
        capture.delegate = self
        roomPlan = capture
        capture.run(configuration: RoomCaptureSession.Configuration())
        if session.delegate !== self {
            stopRoomPlan()
            session.delegateQueue = ingress
            session.delegate = self
            warning = "同会话结构识别未能保留采集回调，继续使用 ARKit 分类。"
        }
    }

    private func recover(from failure: CaptureStartup.Failure, note: String) {
        guard let startup else { return }
        log(note)
        warning = note
        switch startup.recover(from: failure) {
        case .restart(let profile, let restoreMap):
            prepare(profile, restoreMap: restoreMap)
        case .preserveSurvey:
            watchdog?.invalidate()
            watchdog = nil
            ingress.async { [self] in sequenceInterrupted = true; accepting = false }
            stopRoomPlan()
            status = "采集已中止，可保存已完成的数据。"
        case .showFailure:
            closeSession()
            status = "相机未能持续工作。"
            canRetry = true
        }
    }

    private func log(_ message: String) {
        if diagnostic.count >= 20 { diagnostic.removeFirst() }
        diagnostic.append(message)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let identifier = ObjectIdentifier(session)
        guard ingressSession == identifier, !sequenceInterrupted else { return }
        let tracking: Bool
        if case .normal = frame.camera.trackingState {
            tracking = true
            normalSeen = true
        } else {
            tracking = false
            if accepting, normalSeen, case .limited(.relocalizing) = frame.camera.trackingState {
                stopped(session, note: "采集中进入重新定位，当前坐标连续性无法确认。")
                return
            }
        }
        let depth = frame.sceneDepth.map(DepthAccess.supports) == true
        let report = SensorReport(depth: depth, tracking: tracking)
        if lastReport != report {
            lastReport = report
            DispatchQueue.main.async { self.observe(report, from: identifier) }
        }
        let profile = recordingProfile
        guard accepting, tracking, (depth || !profile.usesDepth), frame.timestamp-scheduledAt >= 0.16 else { return }
        scheduledAt = frame.timestamp
        guard slot.wait(timeout: .now()) == .success else { backpressure += 1; return }
        let skipped = backpressure
        let contiguous = !sequenceInterrupted
        writer.async { [self] in
            defer { slot.signal() }
            guard let journal, !ended, writeFailure == nil else { return }
            do {
                if profile == .photographs {
                    try capturePhotogrammetryFrame(frame, journal: journal)
                } else {
                    try consume(frame, journal: journal, skipped: skipped, contiguous: contiguous)
                }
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

    func sessionWasInterrupted(_ session: ARSession) {
        stopped(session, note: "iOS 中断了相机会话。", interruption: true)
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let cause = error as NSError
        stopped(session, note: "ARKit \(cause.domain) \(cause.code) · \(cause.localizedDescription)")
    }

    private func stopped(_ session: ARSession, note: String, interruption: Bool = false) {
        let identifier = ObjectIdentifier(session)
        guard ingressSession == identifier else { return }
        sequenceInterrupted = true
        accepting = false
        DispatchQueue.main.async { [self] in
            guard !closing, self.session.map(ObjectIdentifier.init) == identifier else { return }
            if interruption, startup?.surveyStarted != true {
                log(note)
                closeSession()
                status = "系统暂时占用了相机。返回应用后可重试。"
                canRetry = true
            } else {
                recover(from: .session, note: note)
            }
        }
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
        guard started, depthReady, !closing, (0...1).contains(point.x), (0...1).contains(point.y) else { return }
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
        let coverageStep = step * 4
        let calibration = self.calibration
        for y in stride(from: 1, to: depth.height-1, by: step) {
            for x in stride(from: 1, to: depth.width-1, by: step) {
                guard let d = depth.sample(x, y, edgeFilter: true) else { continue }
                let corrected = calibration?.corrected(Double(d)) ?? Double(d)
                guard corrected >= 0.25, corrected <= (intent == .object ? 2 : 4) else { continue }
                var weight = 1.0
                if weightedFusion {
                    guard let incidence = observation.incidence(x, y, center: d, depth: depth),
                          let quality = CaptureQuality.fusionWeight(depthM: corrected, incidenceCosine: incidence, motion: motion) else { continue }
                    weight = quality
                }
                let point = observation.unproject(x, y, z: corrected)
                fusion.add(point, weight: weight)
                if (x-1)%coverageStep == 0 && (y-1)%coverageStep == 0 { coverageGrid.observe(point) }
            }
        }
        let rawPatch = depth.patch(depth.width/2, depth.height/2).map { Double($0.z) * 1000 }.sorted()
        let rawMM = rawPatch.count >= 20 ? rawPatch[rawPatch.count/2] : nil
        let guide: String?
        if let motion, motion.speedMPS > 0.65 || motion.angularDegreesPerSecond > 50 {
            guide = "移动较快，请降低速度，保持相邻视角重叠。"
        } else if let rawMM, rawMM < 350 {
            guide = "目标过近，稍微后移再采集表面。"
        } else if let rawMM, rawMM > (intent == .object ? 1800 : 3300) {
            guide = "目标较远，靠近目标有助于获得更密的深度观测。"
        } else if rawMM == nil {
            guide = "中心缺少稳定深度，请对准清楚、少反光的表面。"
        } else {
            guide = nil
        }
        let pose = frame.camera.transform
        var preview: LiveSurveyCoverage.Preview?
        if frame.timestamp-lastCoverageAt >= 0.6 {
            let forward = -pose.columns.2
            preview = coverageGrid.preview(camera: observation.camera,
                                           bearing: Point(Double(forward.x), Double(forward.y), Double(forward.z)))
            lastCoverageAt = frame.timestamp
        }
        let dt = frame.timestamp-(lastPhoto?.time ?? -.infinity)
        let moved = lastPhoto.map { simd_length(pose.columns.3-$0.pose.columns.3) >= (intent == .object ? 0.08 : 0.16) ||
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
        let liveMap = preview
        DispatchQueue.main.async {
            self.rawCenterMM = rawMM
            self.frames = stored
            self.meshCount = triangles
            self.markCount = marks
            self.skipped = skipped
            self.captureGuidance = guide
            if let liveMap { self.footprint = liveMap }
            self.status = depthCap ? "现场点云达到内存预算，原始记录继续写盘。" : caption
            if rawPhotoMissing && thermal != .serious {
                self.warning = "有关键帧只保存深度和位姿。可按需高清补拍。"
            }
        }
    }

    private func capturePhotogrammetryFrame(_ frame: ARFrame, journal: FieldJournal) throws {
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .critical { throw RoomError.invalid("设备温度过高，请保存照片并冷却") }
        let pose = frame.camera.transform
        let motion = frameMotion(frame)
        lastPose = pose
        motionTime = frame.timestamp
        let elapsed = frame.timestamp-(lastPhoto?.time ?? -.infinity)
        let moved = lastPhoto.map { simd_length(pose.columns.3-$0.pose.columns.3) >= 0.07 ||
            simd_dot(pose.columns.2, $0.pose.columns.2) < 0.99 } ?? true
        guard moved, elapsed >= (thermal == .serious ? 2 : 0.65) else { return }
        let quality = imageQuality(frame.capturedImage)
        let decision = CaptureQuality.photoDecision(enabled: true, thermalPaused: false, motion: motion, image: quality)
        guard decision == "eligible", let photo = jpeg(frame, dimension: 2800) else {
            DispatchQueue.main.async { self.status = "画面曝光或运动条件不佳，请稳住手机再缓慢移动。" }
            return
        }
        var record = frameRecord(frame, submap: journal.submap.id, jpeg: photo, depth: nil, kind: "photogrammetry_rgb")
        record.motion = motion
        record.imageQuality = quality
        record.imageDecision = "saved"
        _ = try journal.append(record, jpeg: photo.data)
        lastPhoto = (frame.timestamp, pose)
        let count = journal.submap.frameCount
        DispatchQueue.main.async {
            self.frames = count
            self.status = "照片和位姿已保存。围绕目标移动，保持前后画面重叠。"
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
            DispatchQueue.main.async {
                guard let self, !self.closing else { return }
                let regular = self.session?.currentFrame
                guard let shot = frame ?? regular else {
                    self.shotPending = false
                    self.warning = "相机会话未返回补拍画面。"
                    return
                }
                let image = shot.capturedImage
                let larger = regular.map {
                    CVPixelBufferGetWidth(image) * CVPixelBufferGetHeight(image) >
                        CVPixelBufferGetWidth($0.capturedImage) * CVPixelBufferGetHeight($0.capturedImage)
                } ?? false
                self.savePhoto(shot, highResolution: frame != nil && larger, usedStillAPI: frame != nil)
            }
        }
    }

    private func savePhoto(_ frame: ARFrame, highResolution: Bool, usedStillAPI: Bool) {
        writer.async { [self] in
            defer { DispatchQueue.main.async { self.shotPending = false } }
            guard let journal, !ended, writeFailure == nil else { return }
            guard let image = jpeg(frame, dimension: nil) else {
                DispatchQueue.main.async { self.warning = "补拍照片编码失败。" }
                return
            }
            do {
                let depth = frame.sceneDepth.flatMap(DepthAccess.init)
                let ratio = Double(image.width)/Double(image.height)
                let aligned = depth.flatMap { abs(Double($0.width)/Double($0.height)-ratio) < 0.015 ? $0 : nil }
                let kind = aligned == nil ? (highResolution ? "high_resolution_still" : "manual_video_still") :
                    (highResolution ? "high_resolution_rgbd" : "manual_rgbd_sensor")
                let metadata = frameRecord(frame, submap: journal.submap.id, jpeg: image, depth: aligned, kind: kind)
                _ = try journal.append(metadata, jpeg: image.data, depth: aligned?.depthBytes(), confidence: aligned?.confidenceBytes())
                let message = usedStillAPI ? "照片已保存 \(image.width) × \(image.height)。" :
                    "系统高清补拍未返回图像。已保存实际相机帧 \(image.width) × \(image.height)。"
                DispatchQueue.main.async { self.warning = message }
            } catch {
                DispatchQueue.main.async { self.warning = error.localizedDescription }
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
        watchdog?.invalidate()
        watchdog = nil
        stopRoomPlan()
        session?.pause()
        session?.delegate = nil
        session = nil
    }

    private func stopRoomPlan() {
        let capture = roomPlan
        roomPlan = nil
        capture?.delegate = nil
        if #available(iOS 17, *) { capture?.stop(pauseARSession: false) }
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

    static func supports(_ depth: ARDepthData) -> Bool {
        let map = depth.depthMap
        guard let confidence = depth.confidenceMap else { return false }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        return (3...1024).contains(w) && (3...1024).contains(h) && CVPixelBufferGetWidth(confidence) == w
            && CVPixelBufferGetHeight(confidence) == h && CVPixelBufferGetPixelFormatType(map) == kCVPixelFormatType_DepthFloat32
            && CVPixelBufferGetPixelFormatType(confidence) == kCVPixelFormatType_OneComponent8
    }

    init?(_ depth: ARDepthData) {
        let map = depth.depthMap
        guard Self.supports(depth), let confidence = depth.confidenceMap,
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
        width = CVPixelBufferGetWidth(map); height = CVPixelBufferGetHeight(map)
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
