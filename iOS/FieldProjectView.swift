import RoomCore
import SwiftUI
import UniformTypeIdentifiers

struct FieldProjectView: View {
    private enum Layer: String, CaseIterable {
        case mesh = "网格", points = "点云", plan = "俯视", objects = "语义", calibrated = "校正"
    }
    private struct Inspection: Identifiable {
        let id = UUID()
        let model: SurfaceModel
        let range: [TwinAxis: ClosedRange<Double>]
        let photo: FieldPhotoPreview?
    }
    let store: FieldStore
    let id: String
    @State private var project: FieldProject?
    @State private var scene: FieldScene?
    @State private var layer = Layer.mesh
    @State private var hideCeiling = true
    @State private var selectedSubmap: String?
    @State private var isolatedModel: SurfaceModel?
    @State private var capture = false
    @AppStorage("field.capture.photos") private var photos = true
    @AppStorage("field.capture.roomPlan") private var roomPlan = false
    @AppStorage("field.capture.weightedFusion") private var weightedFusion = false
    @State private var busy = false
    @State private var message: String?
    @State private var pending: [FieldAnchor] = []
    @State private var picking = false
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
    @State private var showGaps = false
    @State private var inspection: Inspection?
    @State private var photoPreview: FieldPhotoPreview?
    @State private var photoLoading = false
    @State private var showPhoto = true
    @State private var photoStatus: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let message { Text(message).font(.callout).foregroundStyle(.orange) }
                if busy { ProgressView("正在处理工程…") }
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
        .task { await reload() }
        .task(id: scene?.mesh?.id) { await preparePhotoPreview() }
        .fullScreenCover(isPresented: $capture) {
            if let project {
                FieldCaptureFlow(store: store, project: project, photos: $photos,
                                 weightedFusion: $weightedFusion, roomPlan: $roomPlan, finish: commitCapture)
            }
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
        .sheet(item: $inspection) { request in FieldInspectionView(source: request.model, worldRange: request.range, photo: request.photo) }
        .fileImporter(isPresented: $resultImport, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url): loadModelResult(url)
            case .failure(let error): message = error.localizedDescription
            }
        }
    }

    private func capturePanel(_ project: FieldProject) -> some View {
        GroupBox("现场采集") {
            VStack(alignment: .leading, spacing: 9) {
                Button {
                    capture = true
                } label: {
                    Label(project.geometryPath == nil ? "开始采集" : "局部补扫", systemImage: "camera.viewfinder")
                }.buttonStyle(.borderedProminent).disabled(busy)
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
        if let model = selectedSubmap == nil ? scene?.mesh : isolatedModel {
            VStack(alignment: .leading, spacing: 8) {
                Picker("模型", selection: $layer) {
                    ForEach(Layer.allCases.filter { $0 != .calibrated || calibratedMesh != nil && selectedSubmap == nil },
                            id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                let display = layer == .calibrated ? calibratedMesh ?? model :
                    layer == .points && selectedSubmap == nil ? scene?.cloud ?? model : model
                let pointMode = layer == .points || !display.isMesh
                let main = selectedSubmap == nil
                let canAnnotate = main && layer != .calibrated
                let markerPoints = canAnnotate ? ((markedAnchor.flatMap { id in project.anchors.first { $0.id == id && $0.state == "bound" } }
                    .map { [$0.worldM] } ?? []) + pending.map(\.worldM)) : []
                let lines = canAnnotate ? visibleLines(project) : []
                let objects = main && layer == .objects ? project.objects.map(\.box) : []
                let gaps = main && showGaps ? scene?.coverage.unobservedFittedCells ?? [] : []
                let photo = showPhoto && main && layer == .mesh && photoPreview?.modelID == display.id ? photoPreview : nil
                let visibleGaps = gaps.filter { !hideCeiling || $0.fittedFace != 5 }.map(\.centerM)
                ModelViewport(model: display, mode: pointMode ? .points : .surface, hideCeiling: hideCeiling,
                              markers: markerPoints, boxes: objects, showSurface: layer != .objects || objects.isEmpty,
                              topDown: layer == .plan, markerLines: lines, gapPoints: visibleGaps, onSurfacePick: { p, normal in
                    if canAnnotate && layer != .objects && picking { pick(p, normal: normal, project: project) }
                }, photoColors: photo?.colors)
                .id("\(display.id)-\(layer.rawValue)-\(hideCeiling)-\(project.revision)-\(photo != nil)")
                .frame(height: 340).clipShape(RoundedRectangle(cornerRadius: 16))
                if main && layer == .mesh {
                    Toggle("实景照片融合（顶点颜色）", isOn: $showPhoto).font(.caption)
                    if photoLoading { ProgressView("正在融合 RGB-D 实景颜色…").font(.caption) }
                    if let photoStatus { Text(photoStatus).font(.caption).foregroundStyle(.secondary) }
                }
                Toggle("隐藏已分类的天花板", isOn: $hideCeiling).font(.caption)
                Button { inspect(display) } label: { Label("全屏检查与裁剪", systemImage: "viewfinder") }
                    .buttonStyle(.bordered).disabled(busy)
                if main && !(scene?.coverage.unobservedFittedCells.isEmpty ?? true) {
                    Toggle("标出拟合范围内缺少观测的区域", isOn: $showGaps).font(.caption)
                }
                if canAnnotate {
                    Toggle("在模型上选点", isOn: $picking)
                    if picking {
                        HStack {
                            Text("已选 \(pending.count) / \(FieldGeometry.maximumSelection) 点")
                            Spacer()
                            Button("撤销选点") { _ = pending.popLast() }.disabled(pending.isEmpty)
                            Button("记录") { editingMark = nil; markEditor = true }.disabled(pending.isEmpty || busy)
                        }.font(.subheadline)
                        if (2...3).contains(pending.count) && pending.allSatisfy({ $0.normal != nil }) {
                            Button(pending.count == 2 ? "以选定参考面求交线点" : "以选定参考面求角点") {
                                intersection(in: project)
                            }.font(.caption).buttonStyle(.bordered)
                        }
                        if let markedAnchor, pending.count == 1 {
                            Button("将已选点重新绑定到原锚点") {
                                let picked = pending[0]
                                let object = project.anchors.first(where: { $0.id == markedAnchor })?.objectId
                                applyEdit { p in
                                    try p.rebindAnchor(markedAnchor, to: picked.worldM, normal: picked.normal,
                                                       object: p.objects.first { $0.id == object })
                                }
                                pending = []
                            }.disabled(busy)
                        }
                    }
                } else if !main {
                    Text("独立坐标预览 · 未完成与主模型的配准").font(.caption).foregroundStyle(.orange)
                } else {
                    Text("应用轴向量具约束后的预览 · 请在原始坐标层记录新标注").font(.caption)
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
                Button("导入 .rpresult") { resultImport = true }.buttonStyle(.bordered).disabled(busy)
                Button("打开上次验收") { loadLastResult() }.buttonStyle(.bordered).disabled(busy)
                Text("先用已导出的版本生成模型包，再在本机核对项目、坐标及验收报告。").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pick(_ point: Point, normal: Point?, project: FieldProject) {
        guard pending.count < FieldGeometry.maximumSelection else { message = "先保存当前标注或撤销选点。"; return }
        var anchor = FieldAnchor(worldM: point, normal: normal, submapId: project.mainSubmap,
                                 geometryRevision: project.geometryRevision)
        anchor.evidenceRefs = project.geometryPath.map { [$0] } ?? []
        pending.append(anchor)
        message = nil
    }

    private func inspect(_ model: SurfaceModel) {
        busy = true
        Task {
            let extent = await Task.detached(priority: .userInitiated) {
                Dictionary(uniqueKeysWithValues: TwinAxis.allCases.map { ($0, SurfaceInspection.range(of: model, along: $0)) })
            }.value
            inspection = Inspection(model: model, range: extent, photo: photoPreview?.modelID == model.id ? photoPreview : nil)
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

    private func preparePhotoPreview() async {
        photoPreview = nil
        photoStatus = nil
        photoLoading = false
        guard let mesh = scene?.mesh, mesh.isMesh else { return }
        let store = store, projectID = id
        photoLoading = true
        let worker = Task.detached(priority: .utility) {
            try FieldPhotoPreview.build(mesh: mesh, projectID: projectID, store: store)
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, scene?.mesh?.id == mesh.id else { return }
            photoPreview = result.coverage > 0 ? result : nil
            photoStatus = result.frames == 0 ? "没有可配准的同步 RGB-D 照片；请开启照片采集后补扫。" : "有效照片 \(result.frames) 张 · 顶点着色覆盖 \(Int(result.coverage*100))% · 未观测区域为灰色"
        } catch {
            guard !Task.isCancelled, scene?.mesh?.id == mesh.id else { return }
            photoStatus = error.localizedDescription
        }
        if !Task.isCancelled, scene?.mesh?.id == mesh.id { photoLoading = false }
    }

    private func reload() async {
        let store = store, id = id
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let document = try store.load(id)
                return (document, try FieldScene.load(document, store: store))
            }.value
            project = loaded.0
            scene = loaded.1
        } catch { message = error.localizedDescription }
    }

    private func applyEdit(preserveReview: Bool = false, _ change: (inout FieldProject) throws -> Void) {
        guard let original = project, !busy else { return }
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
        performUpdate {
            try FieldScene.integrate(result, into: project, store: store)
        }
    }

    private func recoverAsMain(_ map: FieldSubmap) {
        guard let project else { return }
        let store = store
        performUpdate {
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
                layer = mesh.isMesh ? .mesh : .points
            } catch { message = error.localizedDescription }
        }
    }

    private func performUpdate(_ run: @escaping @Sendable () throws -> String?) {
        busy = true
        Task {
            do {
                let notice = try await Task.detached(priority: .userInitiated, operation: run).value
                await reload()
                message = notice
                previousEdit = nil
                clearCorrection()
                exported = nil
                pending = []
            } catch {
                await reload()
                message = error.localizedDescription
            }
            busy = false
        }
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
                layer = .objects
            } catch {
                busy = false
                message = "房间未满足固定轴向的六面结构条件。\(error.localizedDescription)"
            }
        }
    }

    private func clearCorrection() {
        correction = nil
        calibratedMesh = nil
        if layer == .calibrated { layer = .mesh }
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
                if result.1 != nil { layer = .calibrated; selectedSubmap = nil; message = nil }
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
