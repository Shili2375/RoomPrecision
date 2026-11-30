import RoomCore
import SwiftUI

struct FieldInspectionView: View {
    @Environment(\.dismiss) private var dismiss
    let source: SurfaceModel
    let worldRange: [TwinAxis: ClosedRange<Double>]
    var photo: FieldPhotoPreview? = nil
    @State private var usePhoto = true
    @State private var edited: SurfaceModel?
    @State private var axis = TwinAxis.y
    @State private var lower = 0.0
    @State private var upper = 1.0
    @State private var yaw = 0.0
    @State private var mode = ModelMode.surface
    @State private var top = false
    @State private var hideCeiling = false
    @State private var busy = false
    @State private var error: String?
    @State private var selected: Point?
    @State private var exported: [URL] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    viewport
                    Picker("显示", selection: $mode) {
                        ForEach(ModelMode.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    if let photo, edited == nil {
                        Toggle("实景照片融合（顶点颜色）", isOn: $usePhoto).font(.caption)
                        Text("有效照片 \(photo.frames) 张 · 顶点着色覆盖 \(Int(photo.coverage*100))% · 非 UV 纹理").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Toggle("俯视", isOn: $top)
                        Toggle("隐藏天花板", isOn: $hideCeiling)
                    }.font(.caption)
                    GroupBox("剖面与裁剪") { clipControls }
                    if let selected {
                        Text("X \(selected.x*1000, specifier: "%.1f") · Y \(selected.y*1000, specifier: "%.1f") · Z \(selected.z*1000, specifier: "%.1f") mm")
                            .font(.caption.monospacedDigit())
                    }
                    if let error { Text(error).font(.caption).foregroundStyle(.orange) }
                    if busy { ProgressView("正在处理三维几何…") }
                    HStack {
                        Button("导出当前几何") { export() }.buttonStyle(.bordered).disabled(busy)
                        if !exported.isEmpty { ShareLink(items: exported) { Label("分享文件", systemImage: "square.and.arrow.up") } }
                    }
                }.padding()
            }
            .navigationTitle("三维检查")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
    }

    private var viewport: some View {
        let shown = edited ?? source
        return VStack(alignment: .leading, spacing: 6) {
            ModelViewport(model: shown, mode: shown.isMesh ? mode : .points, hideCeiling: hideCeiling,
                          markers: selected.map { [$0] } ?? [], topDown: top,
                          onSurfacePick: { point, _ in selected = point }, photoColors: edited == nil && usePhoto ? photo?.colors : nil)
                .id("\(shown.id)-\(mode.rawValue)-\(top)-\(hideCeiling)-\(usePhoto)")
                .frame(height: 410).clipShape(RoundedRectangle(cornerRadius: 16))
            Text("\(shown.vertices.count.formatted()) 顶点 · \(shown.triangles.count.formatted()) 三角面")
                .font(.caption.monospacedDigit())
        }
    }

    private var clipControls: some View {
        let extent = worldRange[axis] ?? 0...0
        let span = extent.upperBound-extent.lowerBound
        let minValue = extent.lowerBound + span*lower
        let maxValue = extent.lowerBound + span*upper
        return VStack(alignment: .leading, spacing: 8) {
            Picker("剖面方向", selection: $axis) {
                ForEach(TwinAxis.allCases, id: \.self) { Text($0.title).tag($0) }
            }.pickerStyle(.segmented)
            Text("保留 \(minValue*1000, specifier: "%.0f") 到 \(maxValue*1000, specifier: "%.0f") mm")
                .font(.caption.monospacedDigit())
            Slider(value: Binding(get: { lower }, set: { lower = min($0, upper-0.005) }), in: 0...1)
                .accessibilityLabel("裁剪下界")
            Slider(value: Binding(get: { upper }, set: { upper = max($0, lower+0.005) }), in: 0...1)
                .accessibilityLabel("裁剪上界")
            Text("导出方向 \(yaw, specifier: "%.0f")°").font(.caption)
            Slider(value: $yaw, in: -180...180, step: 1).accessibilityLabel("水平旋转")
            HStack {
                Button("应用裁剪与方向") { apply(axis: axis, lowerM: minValue, upperM: maxValue) }
                    .buttonStyle(.borderedProminent).disabled(busy)
                Button("恢复原始视图") {
                    edited = nil; selected = nil; lower = 0; upper = 1; yaw = 0; exported = []; error = nil
                }.buttonStyle(.bordered).disabled(busy)
            }
        }
    }

    private func apply(axis: TwinAxis, lowerM: Double, upperM: Double) {
        let raw = source, rotation = yaw
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                edited = try await Task.detached(priority: .userInitiated) {
                    let clipped = try SurfaceInspection.clip(raw, along: axis, lowerM: lowerM, upperM: upperM)
                    return rotation == 0 ? clipped : try TwinSolver.aligned(clipped, yawDegrees: rotation)
                }.value
                selected = nil
                exported = []
            } catch { self.error = error.localizedDescription }
        }
    }

    private func export() {
        let geometry = edited ?? source
        busy = true
        error = nil
        exported = []
        Task {
            defer { busy = false }
            do {
                exported = try await Task.detached(priority: .userInitiated) {
                    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("inspection-" + RPContainer.newID())
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    let ply = directory.appendingPathComponent("field-inspection.ply")
                    let glb = directory.appendingPathComponent("field-inspection.glb")
                    try geometry.ply().write(to: ply, options: .atomic)
                    try TwinGLB.encode(surface: geometry, boxes: []).write(to: glb, options: .atomic)
                    return [ply, glb]
                }.value
            } catch { self.error = error.localizedDescription }
        }
    }
}
