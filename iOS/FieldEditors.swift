import ARKit
import ImageIO
import RoomCore
import SwiftUI
import UniformTypeIdentifiers
import UIKit

enum FieldLabels {
    static func kind(_ kind: FieldGeometry.Kind) -> String {
        switch kind {
        case .point: return "点位备注"
        case .distance: return "两点直线距离"
        case .horizontalDistance: return "水平净距"
        case .verticalDistance: return "垂直高差"
        case .polylineDistance: return "连续多点距离"
        case .axisDistance: return "轴向投影距离"
        case .planeDistance: return "平行面间距"
        case .angle: return "三点角度"
        case .area: return "平面区域面积"
        case .objectExtent: return "对象长宽高"
        case .featurePosition: return "参考面坐标"
        }
    }

    static func operation(_ operation: FieldDesign.Operation) -> String {
        switch operation {
        case .addFastener: return "新增紧固件"
        case .add: return "新增物体"
        case .remove: return "移除物体"
        case .move: return "移动物体"
        case .replace: return "替换物体"
        case .drill: return "开孔"
        }
    }

    static func feature(_ feature: FieldFeature, in project: FieldProject) -> String {
        let object = project.objects.first { $0.id == feature.objectId }?.box.name ?? "已移除对象"
        return "\(object) · \(feature.axis.rawValue.uppercased())\(feature.side == "max" ? "+" : "−")"
    }

    static func measurement(_ m: FieldMeasurement) -> String {
        let value = m.valueMM ?? m.valueDeg ?? m.valueMM2
        let label = m.role == .calibration ? "校正" : m.role == .validation ? "独立验证" : "观察"
        let unit = m.kind == .area ? "mm²" : m.kind == .angle ? "°" : "mm"
        let formatted = value.map { String(format: "%.2f", $0) } ?? "待补测"
        return "\(kind(m.kind)) · \(formatted) \(unit) · \(label)"
    }
}

struct CaptureSettings: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var photos: Bool
    @Binding var weightedFusion: Bool
    @Binding var roomPlan: Bool
    @Binding var intent: FieldScanIntent
    let begin: (DepthCalibration?) -> Void
    @AppStorage("field.calibration.enabled") private var enabled = false
    @AppStorage("calMeasuredNear") private var nearObserved = ""
    @AppStorage("calReferenceNear") private var nearReference = ""
    @AppStorage("calMeasuredFar") private var farObserved = ""
    @AppStorage("calReferenceFar") private var farReference = ""
    @AppStorage("field.calibration.instrument") private var instrument = ""
    @AppStorage("field.calibration.date") private var recordedAt = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("同会话采集") {
                    Picker("采集模式", selection: $intent) {
                        ForEach(FieldScanIntent.allCases.filter { lidarAvailable || $0 == .photographs }) {
                            Text($0.rawValue).tag($0)
                        }
                    }.pickerStyle(.inline)
                    if intent == .photographs {
                        Text("自动保存有重叠的图像、相机参数和位姿，可导出做外部摄影测量。").font(.caption)
                    } else {
                        Toggle("自动拍照并允许高清补拍", isOn: $photos)
                        Toggle("按距离、视角和运动加权融合", isOn: $weightedFusion)
                        if #available(iOS 17, *), intent == .space {
                            Toggle("同会话 RoomPlan 结构识别", isOn: $roomPlan)
                        }
                        Text(intent == .object ? "现场点云限用两米内的高置信观测，原始深度仍持续保存。" :
                             "深度、置信图和相机位姿持续保存在本机。").font(.caption)
                    }
                }
                if intent != .photographs {
                    Section("双点深度标定") {
                        Toggle("应用设备标定", isOn: $enabled)
                        if enabled {
                            number("近端中心原始深度 mm", $nearObserved)
                            number("近端独立测距 mm", $nearReference)
                            number("远端中心原始深度 mm", $farObserved)
                            number("远端独立测距 mm", $farReference)
                            TextField("量具型号或编号", text: $instrument)
                            TextField("标定日期（YYYY-MM-DD）", text: $recordedAt)
                            Text("关闭标定并使用平整目标记录中心原始读数。独立验证请使用额外的留出测量。").font(.caption)
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("采集设置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { if !lidarAvailable { intent = .photographs } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("开始") { start() } }
            }
        }
    }

    private var lidarAvailable: Bool { ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) }

    private func number(_ label: String, _ value: Binding<String>) -> some View {
        TextField(label, text: value).keyboardType(.decimalPad)
    }

    private func start() {
        if !enabled || intent == .photographs { begin(nil); return }
        do {
            guard let a = Double(nearObserved), let b = Double(nearReference),
                  let c = Double(farObserved), let d = Double(farReference) else { throw RoomError.invalid("请输入四项标定数据") }
            begin(try DepthCalibration(measuredNearM: a/1000, referenceNearM: b/1000, measuredFarM: c/1000, referenceFarM: d/1000,
                                       instrument: instrument.isEmpty ? nil : instrument, recordedAt: recordedAt.isEmpty ? nil : recordedAt))
        } catch { self.error = error.localizedDescription }
    }
}

struct FieldMarkEditor: View {
    @Environment(\.dismiss) private var dismiss
    let project: FieldProject
    let anchors: [FieldAnchor]
    let original: FieldMark?
    let store: FieldStore
    let save: (FieldMark, [FieldAnchor], FieldMeasurement?) -> Void
    @State private var name: String
    @State private var note: String
    @State private var kind: FieldGeometry.Kind
    @State private var role: FieldMeasurement.Role
    @State private var manual: String
    @State private var tolerance: String
    @State private var uncertainty: String
    @State private var instrument: String
    @State private var instrumentRef: String
    @State private var required: Bool
    @State private var axis: TwinAxis
    @State private var objectID: String
    @State private var featureA: String
    @State private var featureB: String
    @State private var attachments: [String]
    @State private var attaching = false
    @State private var error: String?

    init(project: FieldProject, anchors: [FieldAnchor], original: FieldMark?, store: FieldStore,
         save: @escaping (FieldMark, [FieldAnchor], FieldMeasurement?) -> Void) {
        self.project = project
        self.anchors = anchors
        self.original = original
        self.store = store
        self.save = save
        let m = project.measurements.first { $0.anchorIds == original?.anchorIds }
        _name = State(initialValue: original?.name ?? "")
        _note = State(initialValue: original?.note ?? "")
        let initial: FieldGeometry.Kind = anchors.count > 3 ? .polylineDistance :
            anchors.count == 3 ? .angle : anchors.count == 2 ? .distance : .point
        _kind = State(initialValue: original?.kind ?? initial)
        _role = State(initialValue: m?.role ?? .observation)
        _manual = State(initialValue: m?.source == "manual_measured" ? (m?.valueMM ?? m?.valueDeg ?? m?.valueMM2).map { String($0) } ?? "" : "")
        _uncertainty = State(initialValue: m?.uncertaintyMM.map { String($0) } ?? "")
        _tolerance = State(initialValue: (m?.toleranceMM ?? m?.toleranceDeg).map { String($0) } ?? "")
        _instrument = State(initialValue: m?.instrument?.type ?? "")
        _instrumentRef = State(initialValue: m?.instrument?.calibrationRef ?? "")
        _required = State(initialValue: m?.required ?? false)
        _axis = State(initialValue: m?.axis ?? .x)
        _objectID = State(initialValue: anchors.first?.objectId ?? "")
        _featureA = State(initialValue: m?.referenceFeatureIds.first ?? anchors.first?.referenceFeatureIds.first ?? "")
        _featureB = State(initialValue: m?.referenceFeatureIds.dropFirst().first ?? "")
        _attachments = State(initialValue: original?.attachmentPaths ?? [])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("空间标注") {
                    TextField("名称", text: $name)
                    Picker("类型", selection: $kind) {
                        ForEach(FieldGeometry.Kind.allCases.filter { $0.accepts(anchors.count) }, id: \.self) {
                            Text(FieldLabels.kind($0)).tag($0)
                        }
                    }
                    Picker("关联对象", selection: $objectID) {
                        Text("世界坐标").tag("")
                        ForEach(project.objects) { Text($0.box.name).tag($0.id) }
                    }
                    if kind == .axisDistance || kind == .objectExtent {
                        Picker("轴向", selection: $axis) {
                            ForEach(TwinAxis.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented)
                    }
                    referencePicker("起始参考面", selection: $featureA)
                    if anchors.count >= 2 { referencePicker("第二参考面", selection: $featureB) }
                    if let value = observation {
                        Text("从所选点计算 \(value, specifier: "%.2f") \(unit)").font(.caption.monospacedDigit())
                    }
                    if let measured = anchors.first?.staticSurvey {
                        Text("\(measured.frames) 帧 · \(measured.sampleCount) 样本 · 极差 \(measured.repeatabilityMM, specifier: "%.2f") mm")
                        Text("绝对不确定度未知").foregroundStyle(.secondary)
                    }
                    TextField("记录和现场备注", text: $note, axis: .vertical).lineLimit(2...6)
                }
                if kind != .point { referenceSection }
                Section("照片附件") {
                    Button("从文件关联照片") { attaching = true }.disabled(attachments.count >= 8)
                    ForEach(attachments, id: \.self) { path in
                        HStack {
                            if let url = try? store.projectURL(project.id, path), let image = UIImage(contentsOfFile: url.path) {
                                Image(uiImage: image).resizable().scaledToFit().frame(width: 48, height: 40)
                            }
                            Text("标注照片")
                            Spacer()
                            Button("移除", role: .destructive) { attachments.removeAll { $0 == path } }.buttonStyle(.borderless)
                        }
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(original == nil ? "记录空间标注" : "编辑标注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { commit() } }
            }
            .fileImporter(isPresented: $attaching, allowedContentTypes: [.image]) { result in
                do { attach(try result.get()) } catch { self.error = error.localizedDescription }
            }
        }
    }

    private var referenceSection: some View {
        Section("独立量具与公差") {
            Picker("用途", selection: $role) {
                Text("观察").tag(FieldMeasurement.Role.observation)
                Text("校正输入").tag(FieldMeasurement.Role.calibration)
                Text("独立验证").tag(FieldMeasurement.Role.validation)
            }
            TextField("量具读数 \(unit)", text: $manual).keyboardType(.numbersAndPunctuation)
            if kind != .area { TextField("允许偏差 \(unit)", text: $tolerance).keyboardType(.decimalPad) }
            TextField("参考不确定度 mm（可空）", text: $uncertainty).keyboardType(.decimalPad)
            TextField("量具名称", text: $instrument)
            TextField("标定编号或日期（可空）", text: $instrumentRef)
            Toggle("最终模型强制验收", isOn: $required)
        }
    }

    private var unit: String { kind == .area ? "mm²" : kind == .angle ? "°" : "mm" }
    private var observation: Double? {
        guard anchors.allSatisfy({ $0.state == "bound" }) else { return nil }
        return try? FieldGeometry.measure(kind, points: anchors.map(\.worldM), normals: anchors.map(\.normal), axis: axis)
    }

    private func referencePicker(_ label: String, selection: Binding<String>) -> some View {
        Picker(label, selection: selection) {
            Text("待确认").tag("")
            ForEach(project.features.filter { $0.state != "retired" || $0.id == selection.wrappedValue }) {
                Text(FieldLabels.feature($0, in: project)).tag($0.id)
            }
        }
    }

    private func attach(_ url: URL) {
        do {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...40_000_000).contains(size), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let result = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 1800,
                  ] as CFDictionary),
                  let data = UIImage(cgImage: result).jpegData(compressionQuality: 0.85) else {
                throw RoomError.invalid("照片为空、过大或格式不受支持")
            }
            let path = "annotations/attachments/\(RPContainer.newID()).jpg"
            let dest = try store.projectURL(project.id, path)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try RPContainer.requireSpace(at: dest.deletingLastPathComponent(), bytes: UInt64(data.count) + FieldStore.minCaptureSpace)
            try data.write(to: dest, options: .atomic)
            attachments.append(path)
        } catch { self.error = error.localizedDescription }
    }

    private func commit() {
        do {
            func optional(_ text: String) throws -> Double? {
                if text.isEmpty { return nil }
                guard let value = Double(text), value.isFinite else { throw RoomError.invalid("请输入有效数值") }
                return value
            }
            let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let refs = [featureA, featureB].filter { !$0.isEmpty }
            guard Set(refs).count == refs.count else { throw RoomError.invalid("请选择不同的参考面") }
            if let id = refs.first, !objectID.isEmpty, project.features.first(where: { $0.id == id })?.objectId != objectID {
                throw RoomError.invalid("首个参考面应属于选定的关联对象")
            }
            var revised = anchors
            for i in revised.indices {
                if revised[i].state == "bound" {
                    let iRef = i < refs.count ? refs[i] : nil
                    let boundID = iRef.flatMap { selected in project.features.first { $0.id == selected }?.objectId } ?? objectID
                    revised[i].bind(project.objects.first { $0.id == boundID }, features: iRef.map { [$0] } ?? [])
                }
            }
            var mark = FieldMark(name: label.isEmpty ? FieldLabels.kind(kind) : label, anchorIds: revised.map(\.id),
                                 kind: kind, note: note, attachmentPaths: attachments)
            if let original { mark.id = original.id }
            if kind == .point { save(mark, revised, nil); return }
            let manualValue = try optional(manual)
            guard (role == .observation && manualValue == nil) || (manualValue != nil && !instrument.trimmingCharacters(in: .whitespaces).isEmpty) else {
                throw RoomError.invalid("录入量具读数时须填写量具名称；校正及独立验证须有独立读数")
            }
            let unitTolerance = try optional(tolerance)
            var m = FieldMeasurement(kind: kind, anchorIds: mark.anchorIds, referenceFeatureIds: refs,
                                     observedValue: observation, manualValue: manualValue, tolerance: unitTolerance,
                                     uncertaintyMM: try optional(uncertainty), role: role, required: required,
                                     instrument: instrument.isEmpty ? nil : .init(type: instrument,
                                         calibrationRef: instrumentRef.isEmpty ? nil : instrumentRef),
                                     objectId: objectID.isEmpty ? nil : objectID, axis: axis)
            if let prior = project.measurements.first(where: { $0.anchorIds == mark.anchorIds }) { m.id = prior.id }
            if required && (manualValue == nil || unitTolerance == nil) { m.state = "needs_confirmation" }
            save(mark, revised, m)
        } catch { self.error = error.localizedDescription }
    }
}

struct FieldDesignEditor: View {
    @Environment(\.dismiss) private var dismiss
    let project: FieldProject
    let original: FieldDesign?
    let save: (FieldDesign) -> Void
    @State private var operation: FieldDesign.Operation
    @State private var anchor: String
    @State private var object: String
    @State private var note: String
    @State private var quantity: String
    @State private var designation: String
    @State private var length: String
    @State private var diameterOnly: Bool
    @State private var adoption: String
    @State private var edgeA: String
    @State private var edgeB: String
    @State private var offsetA: String
    @State private var offsetB: String
    @State private var tolerance: String
    @State private var angleTolerance: String
    @State private var direction: String
    @State private var required: Bool
    @State private var pitch: String
    @State private var head: String
    @State private var material: String
    @State private var hole: String
    @State private var destination: [String]
    @State private var failure: String?

    init(project: FieldProject, original: FieldDesign?, save: @escaping (FieldDesign) -> Void) {
        self.project = project; self.original = original; self.save = save
        _operation = State(initialValue: original?.operation ?? .addFastener)
        _anchor = State(initialValue: original?.anchorId ?? "")
        _object = State(initialValue: original?.objectId ?? "")
        _note = State(initialValue: original?.originalNote ?? "")
        _quantity = State(initialValue: original?.quantity.map { String($0) } ?? "")
        _designation = State(initialValue: original?.parameters.designation ?? "")
        _length = State(initialValue: original?.parameters.lengthMM.map { String($0) } ?? "")
        _diameterOnly = State(initialValue: original?.parameters.geometryScope == "installation_envelope")
        _adoption = State(initialValue: original?.parameters.baseFeatureId ?? "")
        _edgeA = State(initialValue: original?.offsets.first?.referenceFeatureId ?? "")
        _edgeB = State(initialValue: original?.offsets.dropFirst().first?.referenceFeatureId ?? "")
        _offsetA = State(initialValue: original?.offsets.first.map { String($0.valueMM) } ?? "")
        _offsetB = State(initialValue: original?.offsets.dropFirst().first.map { String($0.valueMM) } ?? "")
        _tolerance = State(initialValue: original?.toleranceMM.map { String($0) } ?? "")
        _angleTolerance = State(initialValue: original?.parameters.angleToleranceDeg.map { String($0) } ?? "")
        _direction = State(initialValue: Self.directionLabel(original?.parameters.axisLocal))
        _required = State(initialValue: original?.required ?? true)
        _pitch = State(initialValue: original?.parameters.threadPitchMM.map { String($0) } ?? "")
        _head = State(initialValue: original?.parameters.headStyle ?? "")
        _material = State(initialValue: original?.parameters.material ?? "")
        _hole = State(initialValue: original?.parameters.holeType ?? "")
        _destination = State(initialValue: original?.parameters.targetWorldM?.map { String($0*1000) } ?? ["", "", ""])
    }

    private static let axes: [(String, [Double])] =
        [("X+", [1, 0, 0]), ("X−", [-1, 0, 0]), ("Y+", [0, 1, 0]),
         ("Y−", [0, -1, 0]), ("Z+", [0, 0, 1]), ("Z−", [0, 0, -1])]

    private static func directionLabel(_ vector: [Double]?) -> String {
        axes.first { $0.1 == vector }?.0 ?? ""
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("设计意图") {
                    Picker("操作", selection: $operation) {
                        ForEach(FieldDesign.Operation.allCases, id: \.self) { Text(FieldLabels.operation($0)).tag($0) }
                    }
                    Picker("物体", selection: $object) {
                        Text("待确认").tag("")
                        ForEach(project.objects) { Text($0.box.name).tag($0.id) }
                    }
                    Picker("空间锚点", selection: $anchor) {
                        Text("待确认").tag("")
                        ForEach(Array(project.marks.flatMap { mark in mark.anchorIds.enumerated().map {
                            (title: "\(mark.name) · 点 \($0.offset + 1)", id: $0.element)
                        }}), id: \.id) { point in Text(point.title).tag(point.id) }
                    }
                    TextField("安装、移动、替换或加工备注", text: $note, axis: .vertical).lineLimit(2...6)
                    Toggle("最终成果强制验收", isOn: $required)
                }
                if operation == .move {
                    Section("目标中心世界坐标（mm）") {
                        ForEach(0..<3, id: \.self) { axis in
                            TextField(["X", "Y", "Z"][axis], text: $destination[axis]).keyboardType(.numbersAndPunctuation)
                        }
                        TextField("位置公差 mm", text: $tolerance).keyboardType(.decimalPad)
                    }
                }
                if operation == .addFastener || operation == .drill || operation == .add || operation == .replace {
                    configuration
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .navigationTitle("设计指令")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { commit() } }
            }
        }
    }

    private var configuration: some View {
        Section("规格及基准") {
                    TextField("规格，例如 M4", text: $designation)
                    TextField("数量", text: $quantity).keyboardType(.numberPad)
                    TextField("长度 mm", text: $length).keyboardType(.decimalPad)
                    feature("安装参考面", $adoption)
                    Picker("安装方向", selection: $direction) {
                        Text("待确认").tag("")
                        ForEach(Self.axes, id: \.0) { Text($0.0).tag($0.0) }
                    }
                    feature("参考边 1", $edgeA)
                    TextField("距参考边 1 的毫米数", text: $offsetA).keyboardType(.decimalPad)
                    feature("参考边 2", $edgeB)
                    TextField("距参考边 2 的毫米数", text: $offsetB).keyboardType(.decimalPad)
                    TextField("位置及尺寸公差 mm", text: $tolerance).keyboardType(.decimalPad)
                    TextField("方向公差 °", text: $angleTolerance).keyboardType(.decimalPad)
                    if operation == .addFastener {
                        Toggle("本项仅验收安装包络", isOn: $diameterOnly)
                        Text("安装包络验收覆盖名义直径、长度、位置、方向和数量。螺纹、头型及加工要求需要另行验收。")
                            .font(.caption)
                        DisclosureGroup("制造参数") {
                            TextField("螺距 mm", text: $pitch).keyboardType(.decimalPad)
                            TextField("头型", text: $head)
                            TextField("材料", text: $material)
                            TextField("孔型", text: $hole)
                        }
                    }
        }
    }

    private func feature(_ label: String, _ selected: Binding<String>) -> some View {
        Picker(label, selection: selected) {
            Text("待确认").tag("")
            ForEach(project.features.filter { ($0.objectId == object && $0.state != "retired") || $0.id == selected.wrappedValue }) {
                Text(FieldLabels.feature($0, in: project)).tag($0.id)
            }
        }
    }

    private func commit() {
        do {
            func positive(_ text: String) throws -> Double? {
                if text.isEmpty { return nil }
                guard let n = Double(text), n.isFinite, n > 0 else { throw RoomError.invalid("尺寸及公差须为正数") }
                return n
            }
            var offsets: [FieldDesign.Offset] = []
            for (feature, text) in [(edgeA, offsetA), (edgeB, offsetB)] {
                if let value = try positive(text), !feature.isEmpty { offsets.append(.init(referenceFeatureId: feature, valueMM: value)) }
                else if !text.isEmpty { throw RoomError.invalid("偏移值须关联参考边") }
            }
            let quantityValue = Int(quantity)
            if !quantity.isEmpty && (quantityValue == nil || !(1...1000).contains(quantityValue ?? 0)) {
                throw RoomError.invalid("数量无效")
            }
            let parent = project.anchors.first { $0.id == anchor }
            let axis = Self.axes.first { $0.0 == direction }?.1
            let names = [adoption, edgeA, edgeB].filter { !$0.isEmpty }
            let features = project.features.filter { names.contains($0.id) && $0.objectId == object && $0.state == "confirmed" }
            let value = try positive(length)
            let t = try positive(tolerance), angle = try positive(angleTolerance)
            var position: [Double]?
            if operation == .move && destination.contains(where: { !$0.isEmpty }) {
                let parsed = destination.compactMap(Double.init)
                guard parsed.count == 3, parsed.allSatisfy(\.isFinite) else { throw RoomError.invalid("请给出完整目标中心 X/Y/Z") }
                position = parsed.map { $0/1000 }
            }
            let thread = try positive(pitch)
            let manufacturing = thread != nil || [head, material, hole].contains { !$0.isEmpty }
            let fastenerConfirmed = operation == .addFastener && diameterOnly && !manufacturing && designation.uppercased() == "M4" &&
                parent?.state == "bound" && parent?.objectId == object && value != nil && quantityValue != nil &&
                t != nil && angle != nil && axis != nil && offsets.count == 2 &&
                features.count == 3 && Set(features.map(\.axis)).count == 3
            let subject = project.objects.first { $0.id == object }
            let objectConfirmed = subject?.confirmed == true &&
                (operation == .remove || operation == .move && position != nil && t != nil)
            let params = FieldDesign.Parameters(designation: designation.isEmpty ? nil : designation.uppercased(),
                geometryScope: diameterOnly && !manufacturing ? "installation_envelope" : nil, lengthMM: value,
                axisLocal: axis, baseFeatureId: adoption.isEmpty ? nil : adoption, angleToleranceDeg: angle,
                threadPitchMM: thread, headStyle: head.isEmpty ? nil : head, material: material.isEmpty ? nil : material,
                holeType: hole.isEmpty ? nil : hole, targetWorldM: position)
            var d = FieldDesign(operation: operation, objectId: object.isEmpty ? nil : object,
                                anchorId: anchor.isEmpty ? nil : anchor, quantity: quantityValue,
                                parameters: params, offsets: offsets, toleranceMM: t,
                                originalNote: note, evidenceRefs: parent?.evidenceRefs ?? [], required: required,
                                confirmed: fastenerConfirmed || objectConfirmed)
            if let original { d.id = original.id }
            save(d)
        } catch { failure = error.localizedDescription }
    }
}

struct FieldObjectEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var object: FieldObject
    let save: (FieldObject) -> Void
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("对象资料") {
                    TextField("名称", text: $object.box.name)
                    Picker("分类", selection: $object.box.classification) {
                        ForEach(0..<8) { index in Text(TwinObjects.label(UInt8(index))).tag(UInt8(index)) }
                    }
                    Toggle("确认这些世界轴参考面", isOn: $object.confirmed)
                    Toggle("最终模型必须包含此对象", isOn: $object.required)
                }
                Section("尺寸（mm）") {
                    number("X", $object.box.size.x)
                    number("Y / 高度", $object.box.size.y)
                    number("Z", $object.box.size.z)
                }
                Section("中心坐标（mm）") {
                    number("X", $object.box.center.x)
                    number("Y / 高度", $object.box.center.y)
                    number("Z", $object.box.center.z)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("绑定对象")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        do { try object.box.validate(); save(object); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                }
            }
        }
    }

    private func number(_ label: String, _ meters: Binding<Double>) -> some View {
        TextField(label, value: Binding(get: { meters.wrappedValue*1000 }, set: { meters.wrappedValue = $0/1000 }),
                  format: .number.precision(.fractionLength(0...2)))
            .keyboardType(.numbersAndPunctuation)
    }
}

struct FieldReviewEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var review: FieldReview
    let save: (FieldReview) -> Void
    private let checks = [
        ("coverage", "已检查覆盖缺口及独立子图"),
        ("objects", "已核对关键物体、窗门及墙面"),
        ("dimensions", "已核对必需实测尺寸及独立基准"),
        ("design", "已核对安装位置、规格及公差"),
    ]

    var body: some View {
        NavigationStack {
            Form {
                TextField("检查人", text: $review.reviewer)
                ForEach(checks, id: \.0) { item in
                    Toggle(item.1, isOn: Binding(get: { review.checks[item.0] ?? false }, set: { review.checks[item.0] = $0 }))
                }
            }
            .navigationTitle("现场检查记录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { review.reviewedAt = FieldProject.now(); save(review); dismiss() }
                        .disabled(review.reviewer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
