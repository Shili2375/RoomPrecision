import RoomCore
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct FieldHome: View {
    @State private var projects: [FieldProject] = []
    @State private var route: [String] = []
    @State private var name = ""
    @State private var newProject = false
    @State private var importing = false
    @State private var legacy = false
    @State private var busy = false
    @State private var failure: String?
    private let store = FieldStore(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("RoomPrecision/Projects", isDirectory: true))

    var body: some View {
        NavigationStack(path: $route) {
            List {
                Section {
                    Button { name = ""; newProject = true } label: { Label("新建勘测工程", systemImage: "plus.circle") }
                    Button { importing = true } label: { Label("打开 .rpscan 或迁移 .rptwin", systemImage: "folder") }
                }
                Section("本机工程") {
                    if projects.isEmpty { Text("暂无工程").foregroundStyle(.secondary) }
                    ForEach(projects) { project in
                        NavigationLink(value: project.id) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(project.name)
                                Text("版本 \(project.revision) · \(project.marks.count) 条标注")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if busy { ProgressView("正在读取工程…") }
                if let failure { Text(failure).foregroundStyle(.red) }
                Section {
                    Button { legacy = true } label: { Label("旧版 PLY、CAD 报告与数字孪生工具", systemImage: "cube.transparent") }
                }
            }
            .navigationTitle("RoomPrecision Pro")
            .navigationDestination(for: String.self) { id in FieldProjectView(store: store, id: id) }
            .task { await list() }
            .onChange(of: route) { path in
                if path.isEmpty { Task { await list() } }
            }
        }
        .alert("新建勘测工程", isPresented: $newProject) {
            TextField("工程名称", text: $name)
            Button("创建") { create() }
            Button("取消", role: .cancel) {}
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url): importProject(url)
            case .failure(let error): failure = error.localizedDescription
            }
        }
        .sheet(isPresented: $legacy) { SurveyView() }
    }

    private var os: String { UIDevice.current.systemName + " " + UIDevice.current.systemVersion }
    private var hardware: String {
        var id = utsname()
        uname(&id)
        return withUnsafeBytes(of: id.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    private func list() async {
        do {
            let storage = store
            let result = try await Task.detached(priority: .userInitiated) { try storage.library() }.value
            projects = result.projects
            if result.unreadable > 0 { failure = "\(result.unreadable) 个工程记录不可读取，已保留各自的本机文件。" }
        } catch { failure = error.localizedDescription }
    }

    private func create() {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { failure = "请输入工程名称。"; return }
        let project = FieldProject(name: title, device: hardware, os: os)
        Task {
            do {
                let storage = store
                try await Task.detached(priority: .userInitiated) { try storage.create(project) }.value
                await list()
                route.append(project.id)
            } catch { failure = error.localizedDescription }
        }
    }

    private func importProject(_ url: URL) {
        guard !busy else { return }
        failure = nil
        busy = true
        let storage = store, device = hardware, system = os
        Task {
            defer { busy = false }
            do {
                let restored = try await Task.detached(priority: .userInitiated) {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    switch url.pathExtension.lowercased() {
                    case "rpscan":
                        return try storage.importScan(url)
                    case "rptwin":
                        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        guard size > 0, size <= 350_000_000 else { throw RoomError.invalid("旧版工程过大或不可读") }
                        let data = try Data(contentsOf: url, options: .mappedIfSafe)
                        let legacy = try PropertyListDecoder().decode(TwinDocument.self, from: data)
                        return try storage.migrate(legacy, name: String(url.deletingPathExtension().lastPathComponent.prefix(120)),
                                                   device: device, os: system)
                    default: throw RoomError.invalid("请选择 .rpscan 或 .rptwin 工程。")
                    }
                }.value
                await list()
                route.append(restored.id)
            } catch { failure = error.localizedDescription }
        }
    }
}
