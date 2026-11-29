import RoomCore
import SwiftUI

struct FieldModelResult: Identifiable, Sendable {
    let id: String
    let report: FieldResultReport
    let baseline: SurfaceModel
    let designed: SurfaceModel

    static func recordExport(_ hash: String, project: FieldProject, store: FieldStore) throws {
        let file = try store.projectURL(project.id, "export-references.json")
        let values = (try? FieldStore.readJSON([FieldStore.PackageReference].self, from: file)) ?? []
        let current = values.filter { $0.revision == project.revision && $0.manifestHash != hash }
        try FieldStore.writeJSON(Array(current.suffix(15)) + [.init(revision: project.revision, manifestHash: hash)], to: file)
    }

    static func load(_ url: URL, project: FieldProject, store: FieldStore) throws -> FieldModelResult {
        guard url.pathExtension.lowercased() == "rpresult" else { throw RoomError.invalid("请选择 .rpresult") }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let base = try store.projectURL(project.id, "results")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let staging = base.appendingPathComponent(".result-" + RPContainer.newID())
        defer { try? fm.removeItem(at: staging) }
        let (manifest, fingerprint) = try RPContainer.inspect(url, extractTo: staging)
        let loaded = try open(staging, fingerprint: fingerprint, manifest: manifest, project: project, store: store)
        let final = base.appendingPathComponent(fingerprint, isDirectory: true)
        if !fm.fileExists(atPath: final.path) { try fm.moveItem(at: staging, to: final) }
        return loaded
    }

    static func latest(project: FieldProject, store: FieldStore) throws -> FieldModelResult {
        let directory = try store.projectURL(project.id, "results")
        let folders = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.creationDateKey], options: [.skipsHiddenFiles])) ?? []
        let entries = folders.filter { RPContainer.isHash($0.lastPathComponent) }.sorted { a, b in
            let first = (try? a.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let second = (try? b.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return first > second
        }
        for path in entries {
            let raw = try Data(contentsOf: path.appendingPathComponent("manifest.json"), options: .mappedIfSafe)
            let manifest = try JSONDecoder().decode(RPPackageManifest.self, from: raw)
            guard manifest.captureRevision == project.revision else { continue }
            guard RPContainer.sha256(raw) == path.lastPathComponent else { throw RoomError.invalid("本地成果清单已变化") }
            for file in manifest.files {
                guard RPContainer.pathIsSafe(file.path),
                      try RPContainer.fileSHA256(path.appendingPathComponent(file.path)) == file.sha256 else {
                    throw RoomError.invalid("本地成果文件校验失败")
                }
            }
            return try open(path, fingerprint: path.lastPathComponent, manifest: manifest, project: project, store: store)
        }
        throw RoomError.invalid("没有与当前工程版本匹配的已导入成果")
    }

    private static func open(_ path: URL, fingerprint: String, manifest: RPPackageManifest,
                             project: FieldProject, store: FieldStore) throws -> FieldModelResult {
        let log = try store.projectURL(project.id, "export-references.json")
        let exports = (try? FieldStore.readJSON([FieldStore.PackageReference].self, from: log)) ?? []
        let sourceIsKnown = exports.contains { $0.revision == project.revision && $0.manifestHash == manifest.inputManifestHash }
        guard manifest.kind == "result", manifest.projectId == project.id, manifest.captureRevision == project.revision,
              manifest.coordinates.worldFromCapture == project.worldFromCapture, sourceIsKnown else {
            throw RoomError.invalid("成果来源与本机导出的工程、版本、坐标或摘要哈希不匹配")
        }
        let report = try FieldStore.readJSON(FieldResultReport.self, from: path.appendingPathComponent("review/validation_report.json"))
        try report.verifyAgainst(manifest)
        let asBuilt = try Data(contentsOf: path.appendingPathComponent("model/as_built.glb"), options: .mappedIfSafe)
        let designed = try Data(contentsOf: path.appendingPathComponent("model/designed.glb"), options: .mappedIfSafe)
        return FieldModelResult(id: fingerprint, report: report, baseline: try ResultGeometry.decode(asBuilt),
                                designed: try ResultGeometry.decode(designed))
    }
}

struct FieldResultScreen: View {
    @Environment(\.dismiss) private var dismiss
    let result: FieldModelResult
    @State private var design = false
    @State private var mode: ModelMode = .wire

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label("独立报告 \(result.report.status)", systemImage: result.report.status == "PASS" ? "checkmark.seal" : "exclamationmark.triangle")
                        .font(.title2.bold()).foregroundStyle(result.report.status == "PASS" ? Color.green : Color.orange)
                    Text("\(result.report.verifier) · 工程版本 \(result.report.captureRevision)")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("模型", selection: $design) {
                        Text("现状").tag(false)
                        Text("设计").tag(true)
                    }.pickerStyle(.segmented)
                    Picker("渲染", selection: $mode) {
                        ForEach(ModelMode.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    let model = design ? result.designed : result.baseline
                    ModelViewport(model: model, mode: mode, hideCeiling: false)
                        .id("\(model.id)-\(mode.rawValue)").frame(height: 340).clipShape(RoundedRectangle(cornerRadius: 16))
                    ForEach(Array(result.report.checks.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(item.status) · \(item.required ? "强制" : "可选") · \(item.id)")
                                .font(.subheadline.bold())
                            if let actual = item.actual, let expected = item.expected, let tolerance = item.tolerance {
                                Text("几何 \(actual, specifier: "%.3f") · 实测 \(expected, specifier: "%.3f") · 公差 \(tolerance, specifier: "%.3f") \(item.unit ?? "")")
                                    .font(.caption.monospacedDigit())
                            }
                            if let evidence = item.checks {
                                ForEach(evidence.keys.sorted(), id: \.self) { name in
                                    if let value = evidence[name] {
                                        Text("\(name) · \(value.actual, specifier: "%.3f") / \(value.expected, specifier: "%.3f")")
                                            .font(.caption2.monospacedDigit())
                                    }
                                }
                            }
                            if !item.reason.isEmpty { Text(item.reason).font(.caption) }
                        }
                    }
                }.padding()
            }.navigationTitle("建模成果验收")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
        }
    }
}
