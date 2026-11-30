import RoomCore
import SwiftUI

struct FieldModelWorkspace: View {
    enum Exit {
        case close, mark, crop(SurfaceModel), importDraft, supplement, rebind
    }
    enum Focus { case preferred, raw, structure, corrected }
    enum PickSource { case raw, points, reconstructed }
    enum Processing {
        case running(String), saved(String), failed(String), cancelled

        var isRunning: Bool { if case .running = self { return true }; return false }
        var isFailure: Bool { if case .failed = self { return true }; return false }
        var text: String {
            switch self {
            case .running(let text), .saved(let text), .failed(let text): return text
            case .cancelled: return "处理已停止 · 已保存的成果可继续查看"
            }
        }
    }

    private enum Layer: String, CaseIterable, Identifiable {
        case scene = "实景", optimized = "优化", structure = "结构", raw = "原始", points = "点云", corrected = "校正"
        var id: Self { self }
    }

    let name: String
    let rawIdentity: String
    let raw: SurfaceModel?
    let cloud: SurfaceModel?
    let reconstruction: FieldReconstruction?
    let corrected: SurfaceModel?
    let objects: [FieldObject]
    let markers: [Point]
    let lines: [[Point]]
    let coverage: FieldCoverage?
    let submaps: [FieldSubmap]
    let processing: Processing?
    let cacheError: String?
    let busy: Bool
    let independent: Bool
    let focus: Focus
    let canRebind: Bool
    @Binding var pending: [FieldAnchor]
    let finish: (Exit) -> Void
    let pick: (Point, Point?, PickSource) -> Void
    let intersect: () -> Void
    let rebuild: () -> Void
    let stopProcessing: (() -> Void)?

    @State private var selection: Layer?
    @State private var topDown = false
    @State private var ceiling = false
    @State private var quality = false
    @State private var picking = false
    @State private var wire = false
    @State private var rawClasses = false
    @State private var reset = 0
    @State private var showDetails = false
    @State private var showSection = false
    @State private var sectionAxis = TwinAxis.y
    @State private var sectionExtents: [TwinAxis: ClosedRange<Double>] = [:]
    @State private var lower = 0.0
    @State private var upper = 1.0
    @State private var objectIndex: Int?

    private struct StructuralObject {
        let box: TwinBox
        let identity: String
        let state: String
    }

    private var structuralObjects: [StructuralObject] {
        var boxes = objects.map { object in
            StructuralObject(box: object.box, identity: object.id,
                             state: object.confirmed ? "已确认工程对象" : "待确认工程对象")
        }
        for (index, candidate) in (reconstruction?.metadata.candidates ?? []).enumerated() {
            let box = candidate.box
            if !boxes.contains(where: { $0.box.classification == box.classification && ($0.box.center-box.center).norm < 0.17 }) {
                boxes.append(StructuralObject(box: box, identity: "当前重建候选 \(index + 1)", state: "算法拟合 · 待确认"))
            }
        }
        return boxes
    }

    private var layers: [Layer] {
        Layer.allCases.filter {
            switch $0 {
            case .scene, .optimized, .structure, .raw: return true
            case .points: return cloud != nil
            case .corrected: return corrected != nil
            }
        }
    }

    private var layer: Layer {
        if let selection, layers.contains(selection) { return selection }
        switch focus {
        case .structure: return .structure
        case .corrected where layers.contains(.corrected): return .corrected
        case .raw: return .raw
        default:
            // Show saved observations during processing when no reconstruction is ready.
            if reconstruction?.photo != nil { return .scene }
            return reconstruction == nil ? .raw : .optimized
        }
    }

    private var surface: SurfaceModel? {
        switch layer {
        case .scene: return reconstruction?.photo == nil ? nil : reconstruction?.surface
        case .optimized: return reconstruction?.surface
        case .structure: return reconstruction?.structure
        case .raw: return raw ?? cloud
        case .points: return cloud
        case .corrected: return corrected
        }
    }

    private var style: ModelAppearance {
        if layer == .scene, !wire, let photo=reconstruction?.photo { return .photo(photo) }
        return layer == .structure || (layer == .raw && rawClasses) ? .diagnostic : .neutral
    }

    private var frame: SurfaceModel? { raw ?? cloud ?? reconstruction?.surface ?? corrected ?? reconstruction?.structure }
    private var measurable: Bool { !independent && surface != nil && layer != .corrected }
    private var pickSource: PickSource {
        if layer == .scene || layer == .optimized || layer == .structure { return .reconstructed }
        return layer == .points || raw == nil ? .points : .raw
    }
    private var section: ModelViewport.Section? {
        guard let extent = sectionExtents[sectionAxis], lower > 0 || upper < 1 else { return nil }
        let span = extent.upperBound - extent.lowerBound
        let limit = Double(Float.greatestFiniteMagnitude)
        let start = lower == 0 ? -limit : extent.lowerBound + span * lower
        let end = upper == 1 ? limit : extent.lowerBound + span * upper
        return .init(axis: sectionAxis, range: start...end)
    }

    private func unavailable(_ layer: Layer) -> String? {
        switch layer {
        case .scene where reconstruction?.photo == nil:
            if let metrics = reconstruction?.metadata.metrics { return textureReason(metrics) }
        case .optimized where reconstruction == nil: break
        case .structure where reconstruction?.structure == nil && structuralObjects.isEmpty: break
        case .raw where raw == nil && cloud == nil: return "此工程尚无已保存的原始扫描。"
        default: return nil
        }
        if independent { return "独立子图需配准后才能参与工程重建。" }
        if processing?.isRunning == true { return "等待当前重建完成。" }
        if let cacheError { return "已保存的重建成果无法读取。\(cacheError)" }
        if let processing, processing.isFailure { return processing.text }
        if layer == .structure && reconstruction != nil { return "当前重建未提取出可显示的结构或对象。" }
        return "请先处理已保存的原始扫描，或导入匹配的外部重建。"
    }

    private func textureReason(_ metrics: ReconstructionMetrics) -> String {
        switch metrics.textureStatus {
        case "not_requested": return "此次处理未请求照片纹理。请启用纹理重建后重新处理。"
        case "no_photo_frames": return "没有可用的同帧照片和深度。请补采同帧 RGB-D 后重建。"
        case "no_visible_surface": return "照片与表面之间缺少可见性支持。请从无遮挡位置补扫目标区域。"
        case "no_sampled_texels": return "图集采样没有获得有效的照片颜色。请核对照片与对应深度的覆盖范围。"
        case "face_budget": return "表面三角面数超出纹理处理预算。可将含照片的工程交由工作站处理。"
        case "atlas_budget": return "纹理无法排入当前图集预算。可将含照片的工程交由工作站处理。"
        case "uv_unwrap_failed": return "UV 展开失败。请在工作站检查表面并重新生成纹理。"
        case "uv_layout_mismatch": return "展开后的 UV 与表面布局不匹配。请重新生成并导入匹配的成果。"
        case "ready": return "成果声明纹理已就绪，但图集当前无法读取。请重新处理或导入完整成果。"
        default: return "当前成果缺少可读的照片图集，生成原因未知。可查看优化几何或重新处理。"
        }
    }

    var body: some View {
        ZStack {
            Color(red:0.055,green:0.075,blue:0.10).ignoresSafeArea()
            if let frame {
                let displayed = surface ?? frame
                let showMarks = !independent && layer != .corrected && unavailable(layer) == nil
                ModelViewport(model:displayed, mode:layer == .points || !displayed.isMesh ? .points : wire ? .wire : .surface,
                              hideCeiling:!ceiling, markers:showMarks ? markers+pending.map(\.worldM) : [],
                              boxes:layer == .structure ? structuralObjects.map(\.box) : [], showSurface:surface != nil,
                              topDown:topDown, markerLines:showMarks ? lines : [], gapPoints:quality && unavailable(layer) == nil ? gapPoints : [],
                              onSurfacePick:picking && measurable ? { p,n in pick(p,n,pickSource) } : nil,
                              appearance:style, framingModel:frame, section:section,
                              onBoxPick:layer == .structure && !picking ? { objectIndex = $0 } : nil)
                    .id(reset)
                    .ignoresSafeArea(edges:.bottom)
            }
            VStack(spacing:12) {
                navigation
                if let processing {
                    HStack(spacing:10) {
                        if processing.isRunning { ProgressView().tint(.white) }
                        Text(processing.text).font(.footnote)
                        if let stopProcessing { Button("停止", action: stopProcessing).font(.footnote) }
                    }.padding(10).background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
                }
                if quality {
                    Text(gapPoints.isEmpty ? "当前无可定位的缺口标记" : "橙点：开放边界及拟合面待补扫位置")
                        .font(.caption).padding(8).background(.regularMaterial,in:Capsule())
                }
                Spacer()
                if let reason = unavailable(layer) {
                    VStack(spacing:6) {
                        Text("\(layer.rawValue)未生成").font(.headline)
                        Text(reason).font(.footnote).foregroundStyle(.secondary)
                    }.multilineTextAlignment(.center).padding(14).background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
                }
                Spacer(minLength:0)
                if picking && measurable { measurementTray }
                if layer == .structure, let objectIndex, structuralObjects.indices.contains(objectIndex) {
                    objectNote(structuralObjects[objectIndex])
                }
                if showSection { sectionControls }
                if unavailable(layer) == nil {
                    Text(layerNote)
                        .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(0.9))
                        .padding(.horizontal,12).padding(.vertical,7)
                        .background(.black.opacity(0.65),in:Capsule())
                }
                tools
            }
            .padding(.horizontal,14).padding(.vertical,8)
        }
        .preferredColorScheme(.dark)
        .onChange(of: reconstruction?.id) { _ in
            objectIndex = nil
        }
        .sheet(isPresented:$showDetails) { details }
    }

    private var navigation: some View {
        VStack(spacing:9) {
            HStack(spacing:12) {
                Button { finish(.close) } label: {
                    Image(systemName:"chevron.down").frame(width:36,height:36).background(.regularMaterial,in:Circle())
                }.accessibilityLabel("返回工程")
                VStack(alignment:.leading,spacing:2) {
                    Text(name).font(.headline).lineLimit(1)
                    Text(independent ? "独立子图" : "模型工作台").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button { showDetails=true } label: { Label("重建与观测报告",systemImage:"info.circle") }
                    Button { ceiling.toggle() } label: { Label(ceiling ? "隐藏已识别天花板" : "显示已识别天花板",systemImage:"square.3.layers.3d") }
                    if layer == .raw {
                        Button { rawClasses.toggle() } label: { Label(rawClasses ? "关闭分类显示" : "显示 ARKit 分类",systemImage:"paintpalette") }
                    }
                    if surface?.isMesh == true {
                        if layer != .scene {
                            Button { wire.toggle() } label: { Label(wire ? "实体表面" : "网格线框",systemImage:"triangle") }
                        }
                    }
                    if let surface {
                        Button { finish(.crop(surface)) } label: { Label("裁剪与导出几何",systemImage:"crop") }
                    }
                    if !independent {
                        Button(action:rebuild) { Label("重新处理本机扫描",systemImage:"arrow.triangle.2.circlepath") }.disabled(busy || raw?.isMesh != true)
                        Button { finish(.importDraft) } label: { Label("导入外部重建",systemImage:"square.and.arrow.down") }.disabled(busy)
                    }
                } label: {
                    Image(systemName:"ellipsis").frame(width:36,height:36).background(.regularMaterial,in:Circle())
                }.accessibilityLabel("模型显示设置")
            }
            ScrollView(.horizontal,showsIndicators:false) {
                HStack(spacing:4) {
                    ForEach(layers) { item in
                        Button {
                            selection=item
                            wire=false
                            objectIndex=nil
                        } label: {
                            Text(item.rawValue).font(.subheadline.weight(.semibold))
                                .opacity(unavailable(item) == nil || layer == item ? 1 : 0.55)
                                .padding(.horizontal,13).padding(.vertical,8)
                                .foregroundStyle(layer == item ? .black : .white)
                                .background(layer == item ? Color(red:0.48,green:0.89,blue:0.83) : .clear,in:Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(layer == item ? .isSelected : [])
                            .accessibilityHint(unavailable(item) == nil ? "切换图层" : "查看未生成原因")
                    }
                }.padding(5)
            }.background(.regularMaterial,in:Capsule())
        }
    }

    private var tools: some View {
        HStack(spacing:4) {
            tool("俯视", icon:"viewfinder", active:topDown) { topDown.toggle() }
            tool("选点", icon:"ruler", active:picking) { picking.toggle() }.disabled(!measurable)
            tool("缺口", icon:"point.3.connected.trianglepath.dotted", active:quality) { quality.toggle() }
            tool("剖切", icon:"crop", active:showSection || section != nil) {
                if sectionExtents.isEmpty, let frame {
                    sectionExtents = Dictionary(uniqueKeysWithValues: TwinAxis.allCases.map { ($0, SurfaceInspection.range(of: frame, along: $0)) })
                }
                showSection.toggle()
            }.disabled(frame == nil)
            tool("复位", icon:"arrow.counterclockwise", active:false) { reset += 1 }
        }.padding(6).background(.regularMaterial,in:RoundedRectangle(cornerRadius:22))
    }

    private func tool(_ title: String, icon: String, active: Bool, action: @escaping ()->Void) -> some View {
        Button(action:action) {
            VStack(spacing:5) {
                Image(systemName:icon).font(.system(size:17,weight:.medium))
                Text(title).font(.caption2.weight(.semibold))
            }.frame(maxWidth:.infinity,minHeight:45)
                .foregroundStyle(active ? Color(red:0.48,green:0.89,blue:0.83) : .white)
        }.buttonStyle(.plain)
    }

    private var measurementTray: some View {
        VStack(alignment:.leading,spacing:6) {
            if pending.count == 2 {
                let distance = (pending[1].worldM - pending[0].worldM).norm * 1000
                Text("模型点间距 \(distance, specifier: "%.1f") mm · 现场估读")
                    .font(.caption.monospacedDigit())
            }
            measurementActions
        }.padding(10).background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
    }

    private var measurementActions: some View {
        HStack(spacing:10) {
            Text("\(pending.count)/\(FieldGeometry.maximumSelection) 点").font(.caption.monospacedDigit())
            Spacer()
            Button("撤销") { _ = pending.popLast() }.disabled(pending.isEmpty)
            if (2...3).contains(pending.count) && pending.allSatisfy({ $0.normal != nil }) {
                Button("参考面求交",action:intersect)
            }
            if canRebind && pending.count == 1 { Button("重新绑定") { finish(.rebind) }.disabled(busy) }
            Button("记录") { finish(.mark) }.buttonStyle(.borderedProminent).disabled(pending.isEmpty || busy)
        }.font(.caption)
    }

    private var gapPoints: [Point] {
        let existing = (coverage?.unobservedFittedCells ?? []).filter { ceiling || $0.fittedFace != 5 }.map(\.centerM)
        return (reconstruction?.metadata.openBoundaries ?? [])+existing
    }

    private var layerNote: String {
        let version = reconstruction.map { "几何 r\($0.metadata.geometryRevision) · 格式 v\($0.metadata.schemaVersion)" } ?? rawIdentity
        switch layer {
        case .scene:
            return "照片 UV 图集 · \(version)"
        case .optimized: return "\(reconstruction?.metadata.sourceLabel ?? "优化几何") · \(version)"
        case .structure: return "\(surface == nil ? "工程对象与候选" : "拟合结构面与对象") · \(version)"
        case .raw: return "\(rawClasses && surface?.isMesh == true ? "ARKit 分类" : surface?.isMesh == true ? "原始采集网格" : "原始深度点云") · \(rawIdentity)"
        case .points: return "深度观测点云 · \(rawIdentity)"
        case .corrected: return "外部实测约束校正预览 · \(rawIdentity)"
        }
    }

    private var sectionControls: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Text("工程坐标剖切").font(.caption.weight(.semibold))
                Spacer()
                Button("清除") { lower = 0; upper = 1 }.font(.caption).disabled(section == nil)
            }
            Picker("工程轴", selection:$sectionAxis) {
                ForEach(TwinAxis.allCases,id:\.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
                .onChange(of:sectionAxis) { _ in lower = 0; upper = 1 }
            if let extent = sectionExtents[sectionAxis], extent.upperBound > extent.lowerBound {
                let start = lower == 0 ? "不限" : (section?.range.lowerBound ?? 0).formatted(.number.precision(.fractionLength(2))) + " m"
                let end = upper == 1 ? "不限" : (section?.range.upperBound ?? 0).formatted(.number.precision(.fractionLength(2))) + " m"
                Text("下界 \(start) · 上界 \(end)").font(.caption.monospacedDigit())
                Slider(value:Binding(get:{ lower },set:{ lower=min($0,upper-0.005) }),in:0...1).accessibilityLabel("剖切下界")
                Slider(value:Binding(get:{ upper },set:{ upper=max($0,lower+0.005) }),in:0...1).accessibilityLabel("剖切上界")
            }
        }.padding(10).background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
    }

    private func objectNote(_ item: StructuralObject) -> some View {
        HStack {
            VStack(alignment:.leading,spacing:3) {
                Text(item.box.name).font(.subheadline.weight(.semibold))
                Text("\(item.state) · \(item.box.provenance)")
                Text(item.identity).textSelection(.enabled)
            }.font(.caption)
            Spacer()
            Button { objectIndex = nil } label: { Image(systemName:"xmark.circle.fill") }
                .accessibilityLabel("关闭对象信息")
        }.padding(10).background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
    }

    private var details: some View {
        NavigationStack {
            List {
                if let cacheError { Section("重建缓存") { Text(cacheError).foregroundStyle(.orange) } }
                if let coverage {
                    Section("现场观测") {
                        LabeledContent("已观测体素",value:"\(coverage.observedCells)")
                        LabeledContent("体素边长",value:"\((coverage.cellSizeM * 1_000).formatted()) mm")
                        LabeledContent("拟合面待补扫位置",value:"\(coverage.unobservedFittedCells.count)")
                        ForEach(Array(coverage.warnings.enumerated()), id:\.offset) { item in
                            Text(item.element).foregroundStyle(.orange)
                        }
                    }
                }
                if !submaps.isEmpty {
                    Section("追踪与配准") {
                        ForEach(submaps) { map in
                            VStack(alignment:.leading,spacing:4) {
                                Text(map.worldFromSubmap == nil ? "未配准 · 独立子图" : "已在工程坐标定位")
                                    .font(.subheadline.weight(.semibold))
                                Text(map.reason)
                                Text("\(map.frameCount) 帧 · 跳过 \(map.droppedFrames) 帧")
                                if let registration = map.registration {
                                    Text("重叠 \(registration.overlap.formatted(.percent.precision(.fractionLength(1)))) · 配准 RMSE \(registration.rmseMM, specifier: "%.1f") mm")
                                }
                            }.font(.caption)
                        }
                    }
                }
                if let meta = reconstruction?.metadata {
                    Section(meta.sourceLabel) {
                        LabeledContent("成果版本",value:"几何 r\(meta.geometryRevision) · 格式 v\(meta.schemaVersion)")
                        if let generation = reconstruction?.id {
                            LabeledContent("本次成果 ID") {
                                Text(generation.uuidString.lowercased()).font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        LabeledContent("有效深度帧",value:"\(meta.metrics.depthFrames)")
                        LabeledContent("同帧照片",value:"\(meta.metrics.photoFrames)")
                        LabeledContent("移除重复面",value:"\(meta.metrics.duplicateFaces)")
                        LabeledContent("移除孤立碎片三角面",value:"\(meta.metrics.fragments)")
                        LabeledContent("有深度支持的修补面",value:"\(meta.metrics.repairFaces)")
                        LabeledContent("开放边界",value:"\(meta.metrics.openEdges)")
                        if let width = meta.textureWidth, let height = meta.textureHeight, reconstruction?.photo != nil {
                            LabeledContent("照片 UV 图集",value:"\(width) × \(height)")
                            LabeledContent("有照片支持的优化网格面积",value:meta.metrics.texturedAreaFraction.formatted(.percent.precision(.fractionLength(1))))
                            Text("实景图层的灰色表面待补拍。面积比例以当前优化网格总表面积为分母。")
                        } else {
                            Text(textureReason(meta.metrics))
                        }
                        LabeledContent("拟合结构面三角形",value:"\(meta.metrics.structuralFaces)")
                        Text("现场精度需用独立量具和真机样本验证。").font(.caption)
                    }
                } else {
                    Text("当前无可用重建成果。可重新处理保存的扫描，或导入匹配的外部重建。")
                }
                if !independent {
                    Button {
                        quality = true
                        showDetails = false
                    } label: { Label("在模型中定位待补扫区域",systemImage:"scope") }
                        .disabled(gapPoints.isEmpty)
                    Button { showDetails=false; finish(.supplement) } label: { Label("进行局部补扫",systemImage:"camera.viewfinder") }
                        .disabled(busy)
                }
            }
            .navigationTitle("质量与观测")
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { showDetails=false } } }
        }
    }
}
