import RoomCore
import OSLog
import SwiftUI
import UniformTypeIdentifiers

struct FieldProjectView: View {
    let store: FieldStore
    let id: String

    var body: some View {
        ProjectWorkspace(store: store, id: id).id(id)
    }
}

private struct ProjectWorkspace: View {
    private static let timings = OSLog(subsystem: "RoomPrecision", category: "FieldViewer")
    private struct Inspection: Identifiable {
        let id = UUID()
        let model: SurfaceModel
        let range: [TwinAxis: ClosedRange<Double>]
    }
    let store: FieldStore
    let id: String
    @State private var project: FieldProject?
    @State private var scene: FieldScene?
    @State private var selectedSubmap: String?
    @State private var isolatedModel: SurfaceModel?
    @State private var capture = false
    @AppStorage("field.capture.photos") private var photos = true
    @AppStorage("field.capture.roomPlan") private var roomPlan = false
    @AppStorage("field.capture.weightedFusion") private var weightedFusion = false
    @State private var busy = false
    @State private var message: String?
    @State private var pending: [FieldAnchor] = []
    @State private var editingMark: FieldMark?
    @State private var markEditor = false
    @State private var designEditor: FieldDesign?
    @State private var newDesign = false
    @State private var editingObject: FieldObject?
    @State private var review = false
    @State private var exportPhotos = false
    @State private var exported: URL?
    @State private var resultImport = false
    @State private var modelResult: FieldModelResult?
    @State private var previousEdit: FieldProject?
    @State private var markedAnchor: String?
    @State private var correction: TwinCorrection?
    @State private var calibratedMesh: SurfaceModel?
    @State private var inspection: Inspection?
    @State private var viewerOpen = false
    @State private var viewerFocus: FieldModelWorkspace.Focus = .preferred
    @State private var viewerExit: FieldModelWorkspace.Exit = .close
    @State private var openAfterCapture = false
    @State private var rebuilding = false
    @State private var processing: FieldModelWorkspace.Processing?
    @State private var activeControl: FieldReconstruction.Control?
    @State private var stopRequested = false
    @State private var inProject = false
    @State private var reloadRequest: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let message { Text(message).font(.callout).foregroundStyle(.orange) }
                if busy { ProgressView("正在处理工程…") }
                if let processing {
                    HStack {
                        Text(processing.text).font(.callout)
                        if canStop { Button("停止", action: stopProcessing) }
                    }
                }
                if let project {
                    capturePanel(project)
                    scenePanel(project)
                    marksPanel(project)
                    objectsPanel(project)
                    reviewPanel(project)
                    handoffPanel(project)
                }
            }.padding()
        }
        .navigationTitle(project?.name ?? "现场工程")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { inProject = true }
        .onDisappear {
            if !viewerOpen && !capture && !resultImport && !markEditor && !newDesign && !review &&
                editingObject == nil && inspection == nil && modelResult == nil {
                inProject = false
                stopProcessing()
            }
        }
        .task { _ = await reload() }
        .fullScreenCover(isPresented: $capture, onDismiss: restoreViewerAfterCapture) {
            if let project {
                FieldCaptureFlow(store: store, project: project, photos: $photos,
                                 weightedFusion: $weightedFusion, roomPlan: $roomPlan, finish: commitCapture)
            }
        }
        .fullScreenCover(isPresented:$viewerOpen,onDismiss:completeViewerExit) {
            if let project, project.id == id { workspace(project).id(project.id + (selectedSubmap ?? "")) }
        }
        .sheet(isPresented: $markEditor, onDismiss: { editingMark = nil }) {
            if let project {
                FieldMarkEditor(project: project, anchors: pending, original: editingMark, store: store, save: saveMark)
            }
        }
        .sheet(isPresented: $newDesign, onDismiss: { designEditor = nil }) {
            if let project { FieldDesignEditor(project: project, original: designEditor, save: saveDesign) }
        }
        .sheet(item: $editingObject) { value in
            FieldObjectEditor(object: value) { object in applyEdit { try $0.setObject(object) } }
        }
        .sheet(isPresented: $review) {
            if let project { FieldReviewEditor(review: project.review) { edited in
                applyEdit(preserveReview: true) { $0.review = edited }
            } }
        }
        .sheet(item: $modelResult) { result in FieldResultScreen(result: result) }
        .sheet(item: $inspection) { request in FieldInspectionView(source: request.model, worldRange: request.range) }
        .fileImporter(isPresented: $resultImport, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                if url.pathExtension.lowercased()=="rprecon" { importReconstruction(url) }
                else { loadModelResult(url) }
            case .failure(let error): message = error.localizedDescription
            }
        }
    }

    private func workspace(_ project: FieldProject) -> some View {
        let main = selectedSubmap == nil
        let marker = project.anchors.first(where: { $0.id == markedAnchor && $0.state == "bound" })
        let maps = scene?.submaps ?? []
        let identity = selectedSubmap.map { "子图 \($0.prefix(8))" } ?? "采集几何 r\(project.geometryRevision)"
        return FieldModelWorkspace(name:project.name,rawIdentity:identity,raw:main ? scene?.mesh : isolatedModel,cloud:main ? scene?.cloud : nil,
                                   reconstruction:main ? scene?.reconstruction : nil,corrected:main ? calibratedMesh : nil,
                                   objects:main ? project.objects : [], markers:marker.map { [$0.worldM] } ?? [],
                                   lines:visibleLines(project),coverage:main ? scene?.coverage : nil,
                                   submaps:main ? maps : maps.filter { $0.id == selectedSubmap },
                                   processing:main ? processing : nil,cacheError:main ? scene?.reconstructionError : nil,
                                   busy:busy || rebuilding,independent:!main,focus:viewerFocus,canRebind:markedAnchor != nil,
                                   pending:$pending,finish:{ action in viewerExit=action; viewerOpen=false },
                                   pick:{ p,n,source in pick(p,normal:n,source:source,project:project) },intersect:{ intersection(in:project) },
                                   rebuild:rebuildCurrent,stopProcessing:canStop ? stopProcessing : nil)
    }

    private func completeViewerExit() {
        let action=viewerExit
        viewerExit = .close
        switch action {
        case .close: break
        case .mark: editingMark=nil; markEditor=true
        case .crop(let model): inspect(model)
        case .importDraft: resultImport=true
        case .supplement: capture=true
        case .rebind:
            guard !busy, !rebuilding, let markedAnchor, let point=pending.first, pending.count==1,
                  let project else { return }
            let object=project.anchors.first(where: { $0.id==markedAnchor })?.objectId
            applyEdit { p in
                try p.rebindAnchor(markedAnchor,to:point.worldM,normal:point.normal,
                                   object:p.objects.first { $0.id==object })
                // This selection replaces the original observation as the location evidence.
                if let index = p.anchors.firstIndex(where: { $0.id == markedAnchor }) {
                    p.anchors[index].source = point.source
                    p.anchors[index].evidenceRefs = point.evidenceRefs
                    p.anchors[index].frameId = point.frameId
                    p.anchors[index].staticSurvey = point.staticSurvey
                }
            }
            if message==nil { pending=[] }
        }
    }

    private func restoreViewerAfterCapture() {
        if openAfterCapture {
            openAfterCapture=false
            viewerOpen=true
        }
    }

    private func capturePanel(_ project: FieldProject) -> some View {
        GroupBox("现场采集") {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    capture = true
                } label: {
                    Label(project.geometryPath == nil ? "开始采集" : "局部补扫", systemImage: "camera.viewfinder")
                }.buttonStyle(.borderedProminent).disabled(busy || rebuilding)
                if project.geometryPath != nil {
                    Text("补扫先定位到原有表面。重定位或几何核验失败时，采集会出现在独立子图中。").font(.caption)
                }
                ForEach(scene?.submaps ?? []) { map in
                    VStack(alignment: .leading) {
                        Text("\(map.frameCount) 帧 · \(map.meshCount) 检查点 · \(map.reason)").font(.caption)
                        if let gap = map.loopGapMM { Text("起终位置间距 \(gap, specifier: "%.0f") mm").font(.caption2) }
                        if let aligned = map.registration {
                            Text("重叠 \(aligned.overlap * 100, specifier: "%.0f")% · 配准残差 \(aligned.rmseMM, specifier: "%.1f") mm")
                                .font(.caption2)
                        }
                        if map.worldFromSubmap == nil {
                            HStack {
                                Button("查看独立子图") { openSubmap(map) }.disabled(busy)
                                if project.geometryPath == nil {
                                    Button("设为主坐标") { recoverAsMain(map) }.disabled(busy)
                                }
                            }.buttonStyle(.bordered).font(.caption)
                        }
                    }
                }
                if selectedSubmap != nil { Button("返回主坐标预览") { selectedSubmap = nil; isolatedModel = nil } }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func scenePanel(_ project: FieldProject) -> some View {
        let main=selectedSubmap==nil
        let draft=main ? scene?.reconstruction : nil
        let raw=main ? scene?.mesh : isolatedModel
        if draft != nil || raw != nil || scene?.cloud != nil {
            GroupBox {
                VStack(alignment:.leading,spacing:10) {
                    HStack {
                        Label("三维工作台",systemImage:"cube.transparent").font(.headline)
                        Spacer()
                        if rebuilding { ProgressView() }
                    }
                    Text(draft?.photo != nil ? "实景照片、结构与原始扫描可切换" :
                         draft != nil ? "已有优化几何 · 照片覆盖不足" : "可查看原始诊断并处理现有扫描")
                        .font(.caption).foregroundStyle(.secondary)
                    if let error=scene?.reconstructionError,main { Text(error).font(.caption).foregroundStyle(.orange) }
                    HStack {
                        Button { viewerFocus=main ? .preferred : .raw; viewerOpen=true } label: {
                            Label("打开三维查看器",systemImage:"arrow.up.left.and.arrow.down.right")
                        }.buttonStyle(.borderedProminent)
                        if main && draft==nil && raw?.isMesh==true {
                            Button("重建现有扫描",action:rebuildCurrent).buttonStyle(.bordered).disabled(rebuilding || busy)
                        }
                    }
                }
            }
        }
    }

    private func marksPanel(_ project: FieldProject) -> some View {
        GroupBox("空间标注与设计") {
            VStack(alignment: .leading, spacing: 10) {
                if project.marks.isEmpty { Text("在相机或模型中选点以添加标注。").font(.caption).foregroundStyle(.secondary) }
                ForEach(project.marks) { mark in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(mark.name)
                            if let m = project.measurements.first(where: { $0.anchorIds == mark.anchorIds }) {
                                Text(FieldLabels.measurement(m)).font(.caption.monospacedDigit())
                            }
                            if !mark.note.isEmpty { Text(mark.note).font(.caption).lineLimit(2) }
                            if let id = mark.anchorIds.first, let anchor = project.anchors.first(where: { $0.id == id }),
                               anchor.state != "bound" {
                                Text(anchor.state == "unregistered" ? "独立子图坐标" : "待重绑").font(.caption).foregroundStyle(.orange)
                            }
                        }
                        Spacer()
                        Button {
                            markedAnchor = mark.anchorIds.first
                            pending = project.anchors.filter { mark.anchorIds.contains($0.id) }
                                .sorted { (mark.anchorIds.firstIndex(of: $0.id) ?? 0) < (mark.anchorIds.firstIndex(of: $1.id) ?? 0) }
                            editingMark = mark
                            markEditor = true
                        } label: { Image(systemName: "pencil") }
                        .accessibilityLabel("编辑标注")
                        Button(role: .destructive) {
                            applyEdit { p in
                                p.marks.removeAll { $0.id == mark.id }
                                let orphaned = Set(mark.anchorIds).subtracting(p.marks.flatMap(\.anchorIds))
                                    .subtracting(p.designs.compactMap(\.anchorId))
                                p.measurements.removeAll { $0.anchorIds == mark.anchorIds }
                                p.anchors.removeAll { orphaned.contains($0.id) }
                            }
                        } label: { Image(systemName: "trash") }.accessibilityLabel("删除标注")
                    }.buttonStyle(.borderless)
                }
                ForEach(project.designs) { design in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(FieldLabels.operation(design.operation))
                            Text(design.state == "recorded" ? "参数已记录 · 待模型验收" : "待补全设计参数")
                                .font(.caption).foregroundStyle(.secondary)
                            if !design.originalNote.isEmpty { Text(design.originalNote).font(.caption).lineLimit(2) }
                        }
                        Spacer()
                        Button {
                            designEditor = design; newDesign = true
                        } label: { Image(systemName: "pencil") }.accessibilityLabel("编辑设计")
                        Button(role: .destructive) {
                            applyEdit { $0.designs.removeAll { $0.id == design.id } }
                        } label: { Image(systemName: "trash") }.accessibilityLabel("删除设计")
                    }.buttonStyle(.borderless)
                }
                HStack {
                    Button("添加设计指令") { designEditor = nil; newDesign = true }.disabled(project.anchors.isEmpty || busy)
                    Button("撤销上次编辑") { undo() }.disabled(previousEdit == nil || busy)
                }.buttonStyle(.bordered)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func objectsPanel(_ project: FieldProject) -> some View {
        GroupBox("对象与参考面") {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(project.objects) { o in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(o.box.name)
                            Text("\(String(o.id.prefix(8))) · \(o.confirmed ? "参考面已确认" : "待现场核对") · \(o.box.provenance)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            editingObject = o
                        } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel("编辑对象")
                        Button(role: .destructive) {
                            applyEdit { $0.deleteObject(o.id) }
                        } label: { Image(systemName: "trash") }.accessibilityLabel("移除对象")
                    }.buttonStyle(.borderless)
                }
                HStack {
                    Button("添加对象") {
                        let center = pending.first?.worldM ?? Point(0, 0, 0)
                        editingObject = FieldObject(TwinBox(name: "新对象", center: center, size: Point(0.5, 0.5, 0.5)))
                    }
                    Button("拟合六面结构") { estimateStructure() }.disabled(scene?.mesh == nil || busy)
                }.buttonStyle(.bordered)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func reviewPanel(_ project: FieldProject) -> some View {
        GroupBox("现场验收") {
            VStack(alignment: .leading, spacing: 6) {
                if let scene {
                    Text("观测体素 \(scene.coverage.observedCells) · 体素边长 250 mm").font(.caption)
                    ForEach(scene.coverage.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.orange) }
                    if let fit = scene.fit {
                        Text("结构轴相对采集坐标旋转 \(fit.yawDegrees, specifier: "%.2f")°").font(.caption)
                        ForEach(Array(zip(["A−", "A+", "B−", "B+", "地板", "天花板"], fit.faces)), id: \.0) { side, face in
                            Text("\(side) 面 · 拟合面覆盖 \(face.coverage * 100, specifier: "%.0f")% · 残差 P95 \(face.p95ResidualMM, specifier: "%.1f") mm")
                                .font(.caption.monospacedDigit())
                        }
                    }
                }
                Text("待确认对象 \(project.objects.filter { !$0.confirmed }.count) · 待重绑或独立锚点 \(project.anchors.filter { $0.state != "bound" }.count)")
                    .font(.caption)
                Text("已记录独立量具约束 \(project.measurements.filter { $0.role == .validation }.count) · 全屋覆盖率未知")
                    .font(.caption)
                Button("计算量具约束校正") { calculateCorrection(project) }.buttonStyle(.bordered)
                    .disabled(busy || scene?.mesh == nil || !project.measurements.contains { $0.role == .calibration && $0.kind == .axisDistance })
                if let correction {
                    ForEach(correction.checks) { check in
                        Text("\(check.name) · \(check.role.title) · 几何差 \(check.residualMM, specifier: "%+.2f") mm")
                            .font(.caption.monospacedDigit())
                    }
                }
                if let when = project.review.reviewedAt {
                    Text("\(project.review.reviewer) · \(when) · 已检查 \(project.review.checks.values.filter { $0 }.count)/4")
                        .font(.caption2)
                }
                Button("记录现场检查") { review = true }.buttonStyle(.bordered).disabled(busy)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func handoffPanel(_ project: FieldProject) -> some View {
        GroupBox("工程交付") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("完整包包含室内照片和附件", isOn: $exportPhotos)
                HStack {
                    Button("生成 .rpscan") { export(summary: false) }
                    Button("生成脱敏摘要") { export(summary: true) }
                }.buttonStyle(.bordered).disabled(busy)
                Text("摘要保留尺寸、坐标、对象及结构化设计参数。请核对后分享。").font(.caption).foregroundStyle(.secondary)
                if let exported { ShareLink(item: exported) { Label("分享已生成工程包", systemImage: "square.and.arrow.up") } }
                Button("导入 .rpresult 或 .rprecon") { resultImport = true }.buttonStyle(.bordered).disabled(busy || rebuilding)
                Button("打开上次验收") { loadLastResult() }.buttonStyle(.bordered).disabled(busy)
                Text("先用已导出的版本生成模型包，再在本机核对项目、坐标及验收报告。").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pick(_ point: Point, normal: Point?, source: FieldModelWorkspace.PickSource, project: FieldProject) {
        guard pending.count < FieldGeometry.maximumSelection else { message = "先保存当前标注或撤销选点。"; return }
        var anchor = FieldAnchor(worldM: point, normal: normal, submapId: project.mainSubmap,
                                 geometryRevision: project.geometryRevision)
        switch source {
        case .raw: anchor.evidenceRefs = project.geometryPath.map { [$0] } ?? []
        case .points: anchor.evidenceRefs = project.cloudPath.map { [$0] } ?? []
        case .reconstructed:
            // The checkpoint contract has no stable reconstruction asset reference for anchors.
            anchor.source = "algorithm_fitted"
        }
        pending.append(anchor)
        message = nil
    }

    private func inspect(_ model: SurfaceModel) {
        busy = true
        Task {
            let extent = await Task.detached(priority: .userInitiated) {
                Dictionary(uniqueKeysWithValues: TwinAxis.allCases.map { ($0, SurfaceInspection.range(of: model, along: $0)) })
            }.value
            inspection = Inspection(model: model, range: extent)
            busy = false
        }
    }

    private func visibleLines(_ project: FieldProject) -> [[Point]] {
        let anchors = Dictionary(uniqueKeysWithValues: project.anchors.filter { $0.state == "bound" }.map { ($0.id, $0.worldM) })
        var lines = project.marks.prefix(250).compactMap { mark -> [Point]? in
            guard mark.anchorIds.count > 1 else { return nil }
            var points = mark.anchorIds.compactMap { anchors[$0] }
            guard points.count == mark.anchorIds.count else { return nil }
            if mark.kind == .area, let first = points.first { points.append(first) }
            return points
        }
        if pending.count >= 2 { lines.append(pending.map(\.worldM)) }
        return lines
    }

    private func intersection(in project: FieldProject) {
        let planes = pending.compactMap { anchor in anchor.normal.flatMap { FieldPlane(origin: anchor.worldM, surfaceNormal: $0) } }
        let center = pending.map(\.worldM).reduce(Point(0, 0, 0), +) / Double(max(1, pending.count))
        var point: Point?
        if planes.count == 2, let line = FieldGeometry.edge(planes[0], planes[1]) {
            point = line.point + line.direction*(center-line.point).dot(line.direction)
        } else if planes.count == 3 {
            point = FieldGeometry.corner(planes[0], planes[1], planes[2])
        }
        guard let point, point.finite, (point-center).norm < 0.35 else {
            message = "所选参考面夹角不足，或交点离观测区太远。请在交界附近重新选点。"
            return
        }
        let sources = Array(Set(pending.flatMap(\.evidenceRefs))).sorted()
        var a = FieldAnchor(worldM: point, submapId: project.mainSubmap, geometryRevision: project.geometryRevision,
                            evidenceRefs: sources)
        a.source = "algorithm_fitted"
        pending = [a]
        message = "已生成待确认的参考面交点。"
    }

    @discardableResult private func reload(expectedGeometry: Int? = nil) async -> Bool {
        let store = store, id = id
        let request = UUID()
        reloadRequest = request
        let timing = OSSignpostID(log: Self.timings)
        os_signpost(.begin, log: Self.timings, name: "ReloadPreview", signpostID: timing)
        defer { os_signpost(.end, log: Self.timings, name: "ReloadPreview", signpostID: timing) }
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let document = try store.load(id)
                return (document, try FieldScene.load(document, store: store))
            }.value
            guard !Task.isCancelled, reloadRequest == request, loaded.0.id == id else { return false }
            if let expectedGeometry, loaded.0.geometryRevision != expectedGeometry { return false }
            // Preserve newer local edits made while the same immutable geometry was loading.
            if let current = project, current.revision > loaded.0.revision {
                guard current.geometryRevision == loaded.0.geometryRevision else { return false }
            } else {
                project = loaded.0
            }
            scene = loaded.1
            return true
        } catch {
            if !Task.isCancelled, reloadRequest == request { message = error.localizedDescription }
            return false
        }
    }

    private func applyEdit(preserveReview: Bool = false, _ change: (inout FieldProject) throws -> Void) {
        guard !busy else {
            message = "工程正在更新。请在完成后保存修改。"
            return
        }
        guard let original = project else { return }
        do {
            var revised = original
            try change(&revised)
            if !preserveReview { revised.review = FieldReview() }
            revised.revision += 1
            try store.save(revised)
            previousEdit = original
            project = revised
            clearCorrection()
            exported = nil
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func undo() {
        guard let before = previousEdit, let current = project, before.geometryRevision == current.geometryRevision else { return }
        do {
            var restored = before
            restored.revision = current.revision + 1
            try store.save(restored)
            previousEdit = nil
            exported = nil
            project = restored
            clearCorrection()
        } catch { message = error.localizedDescription }
    }

    private func saveMark(_ mark: FieldMark, anchors: [FieldAnchor], measurement: FieldMeasurement?) {
        applyEdit { p in
            for a in anchors {
                if let i = p.anchors.firstIndex(where: { $0.id == a.id }) { p.anchors[i] = a }
                else { p.anchors.append(a) }
            }
            if let i = p.marks.firstIndex(where: { $0.id == mark.id }) { p.marks[i] = mark }
            else { p.marks.append(mark) }
            p.measurements.removeAll { $0.anchorIds == mark.anchorIds }
            if let measurement { p.measurements.append(measurement) }
        }
        if message == nil { pending = []; markedAnchor = mark.anchorIds.first; markEditor = false }
    }

    private func saveDesign(_ design: FieldDesign) {
        applyEdit { p in
            if let i = p.designs.firstIndex(where: { $0.id == design.id }) { p.designs[i] = design }
            else { p.designs.append(design) }
        }
        if message == nil { newDesign = false }
    }

    private func commitCapture(_ result: FieldCaptureResult) {
        guard let project else { return }
        let store = store
        performUpdate(rebuildChangedGeometry:true) {
            try FieldScene.integrate(result, into: project, store: store)
        }
    }

    private func recoverAsMain(_ map: FieldSubmap) {
        guard let project else { return }
        let store = store
        performUpdate(rebuildChangedGeometry:true) {
            let recovered = try FieldScene.submap(map.id, project: project.id, store: store)
            let anchors = try store.recoveredAnchors(project: project.id, submap: map.id)
            let report = FieldCaptureResult(submap: map, mesh: recovered.0, cloud: recovered.1, anchors: anchors,
                                            triedRelocalization: false, uninterrupted: true,
                                            notice: "已将选定的检查点设为主坐标，请核对范围和追踪质量。")
            return try FieldScene.integrate(report, into: project, store: store)
        }
    }

    private func openSubmap(_ map: FieldSubmap) {
        guard let project else { return }
        let store = store
        busy = true
        Task {
            defer { busy = false }
            do {
                let pair = try await Task.detached(priority: .userInitiated) {
                    try FieldScene.submap(map.id, project: project.id, store: store)
                }.value
                guard let mesh = pair.0 ?? pair.1 else { throw RoomError.invalid("此子图已保存帧，但没有可恢复的网格检查点。") }
                isolatedModel = mesh
                selectedSubmap = map.id
                viewerFocus = .raw
                viewerOpen = true
            } catch { message = error.localizedDescription }
        }
    }

    private func performUpdate(rebuildChangedGeometry: Bool = false, _ run: @escaping @Sendable () throws -> String?) {
        guard let original = project, original.id == id, !busy, !rebuilding else { return }
        busy = true
        if rebuildChangedGeometry { processing = .running("采集完成 · 正在保存原始观测") }
        Task {
            defer { busy = false }
            do {
                let notice = try await Task.detached(priority: .userInitiated) {
                    let timing = OSSignpostID(log: Self.timings)
                    os_signpost(.begin, log: Self.timings, name: "SaveCapture", signpostID: timing)
                    defer { os_signpost(.end, log: Self.timings, name: "SaveCapture", signpostID: timing) }
                    return try run()
                }.value
                guard inProject, !Task.isCancelled, project?.id == original.id else { return }
                guard await reload() else {
                    if rebuildChangedGeometry { processing = .failed("采集已保存 · 预览读取失败") }
                    return
                }
                message = notice
                previousEdit = nil
                clearCorrection()
                exported = nil
                pending = []
                if rebuildChangedGeometry, let project {
                    if project.geometryRevision != original.geometryRevision {
                        selectedSubmap=nil
                        isolatedModel=nil
                        viewerFocus = .preferred
                        if capture { openAfterCapture=true } else { viewerOpen=true }
                        if scene?.mesh?.isMesh == true {
                            let control = beginProcessing(project)
                            rebuilding = true
                            await rebuild(project, control: control)
                        }
                        else { processing = .saved("采集已保存 · 原始观测可预览") }
                    } else {
                        processing = .saved("采集已保存 · 主工程几何未更新，请检查子图")
                    }
                }
            } catch {
                guard !Task.isCancelled, project?.id == original.id else { return }
                await reload()
                message = error.localizedDescription
                if rebuildChangedGeometry { processing = .failed("采集保存未完成 · \(error.localizedDescription)") }
            }
        }
    }

    private func rebuildCurrent() {
        guard let project, !busy, !rebuilding, inProject else { return }
        let control = beginProcessing(project)
        rebuilding = true
        Task { await rebuild(project, control: control) }
    }

    private var canStop: Bool { activeControl != nil && !stopRequested }

    private func stopProcessing() {
        guard canStop, let activeControl else { return }
        activeControl.cancel()
        stopRequested = true
        processing = .running("已请求停止 · 等待当前处理步骤结束")
    }

    private func beginProcessing(_ project: FieldProject) -> FieldReconstruction.Control {
        let control = FieldReconstruction.Control(projectID: project.id)
        stopRequested = false
        activeControl = control
        return control
    }

    private func rebuild(_ project: FieldProject, control: FieldReconstruction.Control) async {
        defer { rebuilding = false; activeControl = nil }
        if !stopRequested { processing = .running("原始扫描已保存 · 正在处理几何与照片") }
        let store=store
        do {
            let generation = try await Task.detached(priority:.userInitiated) {
                let timing = OSSignpostID(log: Self.timings)
                os_signpost(.begin, log: Self.timings, name: "LocalRebuild", signpostID: timing)
                defer { os_signpost(.end, log: Self.timings, name: "LocalRebuild", signpostID: timing) }
                return try FieldReconstruction.rebuild(project:project,store:store,control:control).id
            }.value
            guard isCurrent(project) else { return }
            activeControl = nil
            await refreshReconstruction(project, generation: generation)
        } catch is CancellationError {
            if isCurrent(project) { processing = .cancelled }
        } catch {
            guard isCurrent(project) else { return }
            processing = .failed("原始扫描已保存 · 重建未完成。\(error.localizedDescription)")
        }
    }

    private func importReconstruction(_ url: URL) {
        guard let project, project.id == id, !busy, !rebuilding, inProject else { return }
        let store=store
        busy=true
        let control = beginProcessing(project)
        processing = .running("正在校验外部成果")
        Task {
            defer { busy=false; activeControl = nil }
            do {
                let generation = try await Task.detached(priority:.userInitiated) {
                    let timing = OSSignpostID(log: Self.timings)
                    os_signpost(.begin, log: Self.timings, name: "ImportReconstruction", signpostID: timing)
                    defer { os_signpost(.end, log: Self.timings, name: "ImportReconstruction", signpostID: timing) }
                    return try FieldReconstruction.importDraft(url,project:project,store:store,control:control).id
                }.value
                activeControl = nil
                guard inProject, isCurrent(project), await refreshReconstruction(project, generation: generation) else { return }
                message=nil
                selectedSubmap=nil
                isolatedModel=nil
                viewerFocus = .preferred
                viewerOpen=true
            } catch is CancellationError {
                if isCurrent(project) { processing = .cancelled }
            } catch {
                guard isCurrent(project) else { return }
                processing = .failed("外部重建未导入。\(error.localizedDescription)")
            }
        }
    }

    private func isCurrent(_ snapshot: FieldProject) -> Bool {
        !Task.isCancelled && snapshot.id == id && project?.id == snapshot.id && project?.geometryRevision == snapshot.geometryRevision
    }

    @discardableResult private func refreshReconstruction(_ snapshot: FieldProject, generation: UUID) async -> Bool {
        processing = .running("重建已保存 · 正在读取预览")
        let loaded = await reload(expectedGeometry: snapshot.geometryRevision)
        guard isCurrent(snapshot) else { return false }
        guard loaded, let reconstruction = scene?.reconstruction else {
            let reason = scene?.reconstructionError ?? message ?? "工程中没有可读的重建成果"
            processing = .failed("重建预览读取失败。\(reason)")
            return false
        }
        guard reconstruction.id == generation else {
            processing = .saved("此成果已被后续处理取代，已载入当前工程成果")
            return false
        }
        processing = .saved(reconstruction.photo == nil ? "优化几何已保存，可预览 · 实景未生成" : "重建已保存，可预览")
        return true
    }

    private func estimateStructure() {
        guard let model = scene?.mesh else { return }
        busy = true
        Task {
            do {
                let boxes = try await Task.detached(priority: .userInitiated) {
                    let step = max(1, (model.vertices.count+119_999)/120_000)
                    let vertices = stride(from: 0, to: model.vertices.count, by: step).map { model.vertices[$0] }
                    let fit = try RoomFit.fit(vertices, yawDegrees: 0)
                    return try TwinObjects.shell(fit, correction: TwinSolver.solve([]))
                }.value
                busy = false
                applyEdit { p in
                    for box in boxes where p.objects.count < 250 {
                        if !p.objects.contains(where: { $0.box.name == box.name && $0.box.provenance == box.provenance }) {
                            try p.setObject(FieldObject(box))
                        }
                    }
                }
                viewerFocus = .structure
                viewerOpen=true
            } catch {
                busy = false
                message = "房间未满足固定轴向的六面结构条件。\(error.localizedDescription)"
            }
        }
    }

    private func clearCorrection() {
        correction = nil
        calibratedMesh = nil
        if case .corrected = viewerFocus { viewerFocus = .preferred }
    }

    private func calculateCorrection(_ project: FieldProject) {
        guard let model = scene?.mesh else { return }
        let store = store
        busy = true
        clearCorrection()
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    let input = store.axisConstraints(project)
                    guard input.contains(where: { $0.role == .calibration }) else {
                        throw RoomError.invalid("需提供带有效锚点、独立量具、不确定度的轴向校正记录")
                    }
                    let fit = try TwinSolver.solve(input)
                    return (fit, fit.consistent ? try fit.corrected(model) : nil)
                }.value
                correction = result.0
                calibratedMesh = result.1
                if result.1 != nil { viewerFocus = .corrected; selectedSubmap = nil; message = nil; viewerOpen=true }
                else { message = "校正约束相互冲突，请复核测量基准和读数。" }
            } catch { message = error.localizedDescription }
        }
    }

    private func export(summary: Bool) {
        guard let project else { return }
        let store = store, includePhotos = exportPhotos
        let coverage = scene?.coverage, fit = scene?.fit
        let schema = Bundle.main.url(forResource: "model_plan.schema", withExtension: "json")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.0"
        busy = true
        exported = nil
        Task {
            defer { busy = false }
            do {
                let url = try await Task.detached(priority: .userInitiated) {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("delivery-" + RPContainer.newID())
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                    let output = folder.appendingPathComponent(summary ? "RoomPrecision-summary.rpscan" : "RoomPrecision.rpscan")
                    let hash = try store.export(project, to: output, appVersion: version, schema: schema, summary: summary,
                                                includePhotos: includePhotos, coverage: coverage, fit: fit)
                    try FieldModelResult.recordExport(hash, project: project, store: store)
                    return output
                }.value
                exported = url
                message = nil
            } catch { message = error.localizedDescription }
        }
    }

    private func loadModelResult(_ url: URL) {
        guard let project else { return }
        busy = true
        let store = store
        Task {
            defer { busy = false }
            do {
                modelResult = try await Task.detached(priority: .userInitiated) {
                    try FieldModelResult.load(url, project: project, store: store)
                }.value
            } catch { message = error.localizedDescription }
        }
    }

    private func loadLastResult() {
        guard let project else { return }
        busy = true
        let store = store
        Task {
            defer { busy = false }
            do {
                modelResult = try await Task.detached(priority: .userInitiated) {
                    try FieldModelResult.latest(project: project, store: store)
                }.value
                message = nil
            } catch { message = error.localizedDescription }
        }
    }
}
