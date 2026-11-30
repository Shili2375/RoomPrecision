import RoomCore
import SwiftUI

struct FieldModelWorkspace: View {
    enum Exit {
        case close, mark, crop(SurfaceModel), importDraft, supplement, rebind
    }
    enum Focus { case preferred, raw, structure, corrected }

    private enum Layer: String, CaseIterable, Identifiable {
        case scene = "实景", optimized = "优化", structure = "结构", raw = "原始", points = "点云", corrected = "校正"
        var id: Self { self }
    }

    let name: String
    let raw: SurfaceModel?
    let cloud: SurfaceModel?
    let reconstruction: FieldReconstruction?
    let corrected: SurfaceModel?
    let objects: [FieldObject]
    let markers: [Point]
    let lines: [[Point]]
    let fittedGaps: [FieldCoverage.Gap]
    let updating: Bool
    let independent: Bool
    let focus: Focus
    let canRebind: Bool
    @Binding var pending: [FieldAnchor]
    let finish: (Exit) -> Void
    let pick: (Point, Point?) -> Void
    let intersect: () -> Void
    let rebuild: () -> Void

    @State private var selection: Layer?
    @State private var topDown = false
    @State private var ceiling = false
    @State private var quality = false
    @State private var picking = false
    @State private var wire = false
    @State private var rawClasses = false
    @State private var reset = 0
    @State private var showDetails = false

    private var semanticBoxes: [TwinBox] {
        var boxes = objects.map(\.box).filter { $0.classification != 1 && $0.classification != 2 && $0.classification != 3 }
        for candidate in reconstruction?.metadata.candidates ?? [] {
            let box = candidate.box
            if !boxes.contains(where: { ($0.center-box.center).norm < 0.17 }) { boxes.append(box) }
        }
        return boxes
    }

    private var layers: [Layer] {
        Layer.allCases.filter {
            switch $0 {
            case .scene: return reconstruction?.photo != nil
            case .optimized: return reconstruction != nil
            case .structure: return reconstruction?.structure != nil || !semanticBoxes.isEmpty
            case .raw: return raw != nil
            case .points: return cloud != nil
            case .corrected: return corrected != nil
            }
        }
    }

    private var layer: Layer {
        if let selection, layers.contains(selection) { return selection }
        switch focus {
        case .structure where layers.contains(.structure): return .structure
        case .corrected where layers.contains(.corrected): return .corrected
        case .raw where layers.contains(.raw): return .raw
        default: return layers.first ?? .raw
        }
    }

    private var surface: SurfaceModel? {
        switch layer {
        case .scene, .optimized: return reconstruction?.surface
        case .structure: return reconstruction?.structure ?? reconstruction?.surface ?? raw
        case .raw: return raw
        case .points: return cloud
        case .corrected: return corrected
        }
    }

    private var style: ModelAppearance {
        if layer == .scene, !wire, let photo=reconstruction?.photo { return .photo(photo) }
        return layer == .raw && rawClasses ? .diagnostic : .neutral
    }

    private var measurable: Bool { !independent && layer != .corrected && (layer != .structure || reconstruction?.structure != nil) }

    var body: some View {
        ZStack {
            Color(red:0.055,green:0.075,blue:0.10).ignoresSafeArea()
            if let surface {
                ModelViewport(model:surface, mode:layer == .points || !surface.isMesh ? .points : wire ? .wire : .surface,
                              hideCeiling:!ceiling, markers:measurable ? markers+pending.map(\.worldM) : [],
                              boxes:layer == .structure ? semanticBoxes : [], showSurface:layer != .structure || reconstruction?.structure != nil,
                              topDown:topDown, markerLines:measurable ? lines : [], gapPoints:quality ? gapPoints : [],
                              onSurfacePick:{ p,n in if picking && measurable { pick(p,n) } },appearance:style)
                    .id(reset)
                    .ignoresSafeArea(edges:.bottom)
            }
            VStack(spacing:12) {
                navigation
                if updating {
                    HStack(spacing:10) {
                        ProgressView().tint(.white)
                        Text("正在处理深度、几何和照片纹理").font(.footnote)
                    }.padding(10).background(.regularMaterial,in:Capsule())
                } else if quality {
                    Text(independent ? "独立子图" : "橙色标记为开放边界及疑似缺失区域")
                        .font(.caption).padding(8).background(.regularMaterial,in:Capsule())
                }
                Spacer()
                if picking && measurable { measurementTray }
                Text(layerNote)
                    .font(.caption2.monospacedDigit()).foregroundStyle(.white.opacity(.9))
                    .padding(.horizontal,12).padding(.vertical,7)
                    .background(.black.opacity(.65),in:Capsule())
                tools
            }
            .padding(.horizontal,14).padding(.vertical,8)
        }
        .preferredColorScheme(.dark)
        .onChange(of: reconstruction?.id) { _ in
            selection = nil
            wire = false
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
                        Button { wire.toggle() } label: { Label(wire ? "实体表面" : "网格线框",systemImage:"triangle") }
                    }
                    if !independent {
                        Button(action:rebuild) { Label("重新处理本机扫描",systemImage:"arrow.triangle.2.circlepath") }.disabled(updating || raw?.isMesh != true)
                        Button { finish(.importDraft) } label: { Label("导入外部重建",systemImage:"square.and.arrow.down") }.disabled(updating)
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
                        } label: {
                            Text(item.rawValue).font(.subheadline.weight(.semibold))
                                .padding(.horizontal,13).padding(.vertical,8)
                                .foregroundStyle(layer == item ? .black : .white)
                                .background(layer == item ? Color(red:0.48,green:0.89,blue:0.83) : .clear,in:Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(layer == item ? .isSelected : [])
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
            tool("裁剪", icon:"crop", active:false) {
                if let surface { finish(.crop(surface)) }
            }.disabled(surface == nil)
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
        HStack(spacing:10) {
            Text("\(pending.count)/\(FieldGeometry.maximumSelection) 点").font(.caption.monospacedDigit())
            Spacer()
            Button("撤销") { _ = pending.popLast() }.disabled(pending.isEmpty)
            if (2...3).contains(pending.count) && pending.allSatisfy({ $0.normal != nil }) {
                Button("参考面求交",action:intersect)
            }
            if canRebind && pending.count == 1 { Button("重新绑定") { finish(.rebind) } }
            Button("记录") { finish(.mark) }.buttonStyle(.borderedProminent).disabled(pending.isEmpty)
        }.font(.caption).padding(10).background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
    }

    private var gapPoints: [Point] {
        let existing = fittedGaps.filter { ceiling || $0.fittedFace != 5 }.map(\.centerM)
        return (reconstruction?.metadata.openBoundaries ?? [])+existing
    }

    private var layerNote: String {
        switch layer {
        case .scene:
            let coverage = reconstruction?.metadata.metrics.texturedAreaFraction ?? 0
            return "\(coverage.formatted(.percent.precision(.fractionLength(0)))) 表面积有照片支持 · 灰色为未覆盖"
        case .optimized: return reconstruction?.metadata.sourceLabel ?? "优化几何"
        case .structure: return "观测平面 · 对象与开口候选"
        case .raw: return rawClasses ? "ARKit 分类诊断" : "原始扫描诊断"
        case .points: return "深度观测点云"
        case .corrected: return "实测约束校正"
        }
    }

    private var details: some View {
        NavigationStack {
            List {
                if let meta = reconstruction?.metadata {
                    Section(meta.sourceLabel) {
                        LabeledContent("有效深度帧",value:"\(meta.metrics.depthFrames)")
                        LabeledContent("同帧照片",value:"\(meta.metrics.photoFrames)")
                        LabeledContent("移除重复面",value:"\(meta.metrics.duplicateFaces)")
                        LabeledContent("移除孤立碎片三角面",value:"\(meta.metrics.fragments)")
                        LabeledContent("有深度支持的修补面",value:"\(meta.metrics.repairFaces)")
                        LabeledContent("开放边界",value:"\(meta.metrics.openEdges)")
                        LabeledContent("照片支持面积",value:meta.metrics.texturedAreaFraction.formatted(.percent.precision(.fractionLength(1))))
                        Text("现场精度需用独立量具和真机样本验证。").font(.caption)
                    }
                } else {
                    Text("当前仅有原始扫描，重新处理后可切换优化和实景图层。")
                }
                if !independent {
                    Button { showDetails=false; finish(.supplement) } label: { Label("进行局部补扫",systemImage:"camera.viewfinder") }
                }
            }
            .navigationTitle("质量与观测")
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("完成") { showDetails=false } } }
        }
    }
}
