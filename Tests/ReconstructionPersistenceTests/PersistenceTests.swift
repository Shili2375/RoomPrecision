import Foundation
import RoomCore
import UIKit
import XCTest

final class PersistenceTests: XCTestCase {
    func testRebuildReopenImportAndRejectCorruptOrSupersededWork() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FieldStore(root: root)
        var p = FieldProject(name: "reconstruction fixture", device: "synthetic", os: "test")
        try store.create(p)
        let journal = try FieldJournal(store: store, project: p.id, calibration: nil)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format)
            .jpegData(withCompressionQuality: 1) { canvas in
                UIColor.red.setFill()
                canvas.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }
        let depths = Array(repeating: Float(1), count: 4096).withUnsafeBufferPointer { Data(buffer: $0) }
        for i in 0..<3 {
            var pose = RPContainer.identity
            pose[12] = Double(i)*0.04
            let frame = FieldFrame(submapId: journal.submap.id, timestamp: Double(i), cameraToWorld: pose,
                                   intrinsics: [46,46,32,32], width: 64, height: 64,
                                   depthWidth: 64, depthHeight: 64, imageKind: "rgbd_sensor")
            _ = try journal.append(frame, jpeg: jpeg, depth: depths, confidence: Data(repeating: 2, count: 4096))
        }
        journal.submap.worldFromSubmap = RPContainer.identity
        journal.submap.state = "primary"
        try journal.writeStatus()
        let mesh = try SurfaceModel(vertices: [Point(-0.4,-0.4,-1),Point(0.4,-0.4,-1),Point(0.4,0.4,-1),Point(-0.4,0.4,-1)],
                                    triangles: [.init(0,1,2,classification: 1), .init(0,2,3,classification: 1)])
        p.geometryPath = try store.writeGeometry(mesh, project: p.id)
        p.geometryRevision = 1
        p.revision = 1
        try store.save(p)
        let first = try FieldReconstruction.rebuild(project: p, store: store)
        XCTAssertEqual(first.photo?.hasPhoto, Data([1,1]))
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
        for summary in [false,true] {
            let redactedURL = root.appendingPathComponent(summary ? "summary.rpscan" : "without-photos.rpscan")
            _ = try store.export(p, to: redactedURL, appVersion: "0.6.0", schema: nil, summary: summary,
                                 includePhotos: false, coverage: nil, fit: nil)
            let (redacted, _) = try RPContainer.inspect(redactedURL)
            XCTAssertFalse(redacted.files.contains { $0.path.hasPrefix("reconstruction/") || $0.path.hasSuffix(".jpg") })
        }
        let sourceHash = try store.export(p, to: export, appVersion: "0.6.0", schema: nil, summary: false,
                                          includePhotos: true, coverage: nil, fit: nil)
        let (scan, _) = try RPContainer.inspect(export)
        XCTAssertEqual(scan.files.filter { $0.path.hasSuffix("photo.jpg") }.count, 3)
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
        XCTAssertEqual(imported.photo?.hasPhoto, first.photo?.hasPhoto)
        XCTAssertEqual(try FieldReconstruction.load(project: opened, store: destination)?.id, imported.id)
        let missing = root.appendingPathComponent("missing-atlas.rprecon")
        try RPContainer.write(header, sources: sources.filter { !$0.path.hasSuffix("atlas.png") }, to: missing)
        XCTAssertThrowsError(try FieldReconstruction.importDraft(missing, project: opened, store: destination))
        var changed = opened
        changed.revision += 1
        XCTAssertThrowsError(try FieldReconstruction.load(project: changed, store: destination))

        header.inputManifestHash = String(repeating: "0", count: 64)
        let wrongSource = root.appendingPathComponent("wrong-source.rprecon")
        try RPContainer.write(header, sources: sources, to: wrongSource)
        XCTAssertThrowsError(try FieldReconstruction.importDraft(wrongSource, project: opened, store: destination))
        XCTAssertEqual(try FieldReconstruction.load(project: opened, store: destination)?.id, imported.id)
        let saved = try destination.projectURL(p.id, "reconstruction/rev-1/" + imported.id.uuidString.lowercased() + "/surface.ply")
        var data = try Data(contentsOf: saved)
        data[data.count-1] ^= 1
        try data.write(to: saved)
        XCTAssertThrowsError(try FieldReconstruction.load(project: opened, store: destination))
    }
}
