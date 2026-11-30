import Foundation
import RoomCore
import XCTest

final class PersistenceTests: XCTestCase {
    func testRebuildReopenImportAndRejectCorruptOrSupersededWork() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FieldStore(root: root)
        var p = FieldProject(name: "reconstruction fixture", device: "synthetic", os: "test")
        try store.create(p)
        let mesh = try SurfaceModel(vertices: [Point(0,0,0),Point(1,0,0),Point(1,1,0),Point(0,1,0)],
                                    triangles: [.init(0,1,2,classification: 1), .init(0,2,3,classification: 1)])
        p.geometryPath = try store.writeGeometry(mesh, project: p.id)
        p.geometryRevision = 1
        p.revision = 1
        try store.save(p)
        let first = try FieldReconstruction.rebuild(project: p, store: store)
        XCTAssertNil(first.photo)
        XCTAssertEqual(try FieldReconstruction.load(project: p, store: store)?.id, first.id)

        let old = FieldReconstruction.Control(projectID: p.id)
        let newer = FieldReconstruction.Control(projectID: p.id)
        XCTAssertThrowsError(try FieldReconstruction.rebuild(project: p, store: store, control: old)) {
            XCTAssertTrue($0 is CancellationError)
        }
        newer.cancel()
        XCTAssertThrowsError(try FieldReconstruction.rebuild(project: p, store: store, control: newer))
        let cache = try store.projectURL(p.id, "reconstruction/rev-1")
        let directory = cache.appendingPathComponent(first.id.uuidString.lowercased())
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let sources = files.map { RPContainer.Source("reconstruction/" + $0, directory.appendingPathComponent($0),
                                                    "application/octet-stream", "reconstruction_asset") }
        let export = root.appendingPathComponent("scan.rpscan")
        let sourceHash = try store.export(p, to: export, appVersion: "0.6.0", schema: nil, summary: false,
                                          includePhotos: false, coverage: nil, fit: nil)
        let (scan, _) = try RPContainer.inspect(export)
        XCTAssertFalse(scan.files.contains { $0.path.hasPrefix("reconstruction/") })
        var header = RPPackageManifest(kind: "result", projectId: p.id, captureRevision: p.revision,
                                       createdAt: p.createdAt, appVersion: "0.6.0", device: "synthetic",
                                       os: "test", worldFromCapture: p.worldFromCapture, missing: [],
                                       sources: ["algorithm_fitted"])
        header.state = "UNKNOWN"
        header.inputManifestHash = sourceHash
        header.tools = ["reconstruction":"test"]
        let result = root.appendingPathComponent("model.rprecon")
        try RPContainer.write(header, sources: sources, to: result)
        let destination = FieldStore(root: root.appendingPathComponent("reopened"))
        let opened = try destination.importScan(export)
        let imported = try FieldReconstruction.importDraft(result, project: opened, store: destination)
        XCTAssertEqual(try FieldReconstruction.load(project: opened, store: destination)?.id, imported.id)

        header.inputManifestHash = String(repeating: "0", count: 64)
        try RPContainer.write(header, sources: sources, to: result)
        XCTAssertThrowsError(try FieldReconstruction.importDraft(result, project: opened, store: destination))
        XCTAssertEqual(try FieldReconstruction.load(project: opened, store: destination)?.id, imported.id)
        let saved = try destination.projectURL(p.id, "reconstruction/rev-1/" + imported.id.uuidString.lowercased() + "/surface.ply")
        var data = try Data(contentsOf: saved)
        data[data.count-1] ^= 1
        try data.write(to: saved)
        XCTAssertThrowsError(try FieldReconstruction.load(project: opened, store: destination))
    }
}
