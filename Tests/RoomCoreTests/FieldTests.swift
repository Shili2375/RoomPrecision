import Foundation
import XCTest
@testable import RoomCore

final class FieldTests: XCTestCase {
    private func workspace() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(RPContainer.newID())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testPackageIntegrityAndPathChecks() throws {
        XCTAssertEqual(RPContainer.sha256(Data()), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(RPContainer.sha256(Data("abc".utf8)), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        for path in ["a/../../b", "z\\bad", "a/Con.json", "file.", "/tmp/a", "manifest.json/file"] {
            XCTAssertFalse(RPContainer.pathIsSafe(path), path)
        }
        let dir = try workspace()
        let project = FieldProject(name: "Test", device: "synthetic", os: "synthetic")
        let input = dir.appendingPathComponent("fixture")
        try Data(repeating: 42, count: RPContainer.block+42).write(to: input)
        let package = dir.appendingPathComponent("test.rpscan")
        let manifest = RPPackageManifest(kind: "scan", projectId: project.id, captureRevision: 0,
                                         createdAt: project.createdAt, appVersion: "0.5.0", device: "synthetic",
                                         os: "synthetic", worldFromCapture: nil, missing: [], sources: ["synthetic"])
        let hash = try RPContainer.write(manifest, sources: [.init("geometry/a.ply", input, "application/octet-stream", "fixture")],
                                         to: package)
        let output = dir.appendingPathComponent("opened")
        let (read, readHash) = try RPContainer.inspect(package, extractTo: output)
        XCTAssertEqual(hash, readHash)
        XCTAssertEqual(read.projectId, project.id)
        XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("geometry/a.ply")), try Data(contentsOf: input))
        var bytes = try Data(contentsOf: package)
        bytes[bytes.count-1] ^= 1
        try bytes.write(to: package)
        let damage = dir.appendingPathComponent("damaged")
        XCTAssertThrowsError(try RPContainer.inspect(package, extractTo: damage))
        XCTAssertFalse(FileManager.default.fileExists(atPath: damage.path))
    }

    func testJournalRecoveryAndPrivateExport() throws {
        let dir = try workspace()
        let store = FieldStore(root: dir.appendingPathComponent("projects"))
        var project = FieldProject(name: "勘测", device: "synthetic", os: "synthetic")
        try store.create(project)
        let journal = try FieldJournal(store: store, project: project.id, calibration: nil)
        let frame = FieldFrame(submapId: journal.submap.id, timestamp: 200, cameraToWorld: RPContainer.identity,
                               intrinsics: [2, 2, 1, 1], width: 2, height: 2, depthWidth: 2, depthHeight: 2)
        XCTAssertThrowsError(try journal.append(frame, depth: Data([1]), confidence: Data([1])))
        let saved = try journal.append(frame, jpeg: Data([9, 1]), depth: Data(repeating: 0, count: 16),
                                      confidence: Data([2, 2, 2, 2]))
        XCTAssertNotNil(saved.photo)
        let abandoned = journal.base.appendingPathComponent("frames/.writing-incomplete")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: false)
        XCTAssertEqual(try FieldJournal.records(in: journal.base, section: "frames").count, 1)
        XCTAssertEqual(try store.submaps(project.id).first?.state, "interrupted")
        let model = try SurfaceModel(vertices: [Point(0, 0, 0), Point(1, 0, 0), Point(0, 1, 0)],
                                     triangles: [.init(0, 1, 2, classification: 7)])
        try journal.checkpoint(mesh: model, cloud: nil)
        project.geometryPath = try store.writeGeometry(model, project: project.id)
        project.revision = 1
        project.geometryRevision = 1
        try store.save(project)
        XCTAssertThrowsError(try store.save(project))
        let restored = try XCTUnwrap(store.list().first)
        XCTAssertEqual(try store.mesh(at: XCTUnwrap(restored.geometryPath), project: project.id).triangles.first?.classification, 7)
        let archive = dir.appendingPathComponent("private.rpscan")
        _ = try store.export(project, to: archive, appVersion: "0.5.0", schema: nil, summary: false,
                         includePhotos: false, coverage: nil, fit: nil)
        let (manifest, _) = try RPContainer.inspect(archive)
        XCTAssertTrue(manifest.files.contains { $0.path == "capture/frames.jsonl" })
        XCTAssertTrue(manifest.files.contains { $0.path.hasSuffix("depth.f32") })
        XCTAssertFalse(manifest.files.contains { $0.path.hasSuffix(".jpg") })
        let destination = FieldStore(root: dir.appendingPathComponent("restored"))
        let opened = try destination.importScan(archive)
        XCTAssertEqual(opened.id, project.id)
        XCTAssertThrowsError(try destination.importScan(archive))
    }

    func testMeasurementsAndStaticRepeatability() throws {
        let points = [Point(0, 0, 0), Point(0.3, 0, 0.4)]
        XCTAssertEqual(try FieldGeometry.measure(.distance, points: points), 500, accuracy: 1e-8)
        XCTAssertEqual(try FieldGeometry.measure(.axisDistance, points: points, axis: .z), 400, accuracy: 1e-8)
        XCTAssertEqual(try FieldGeometry.measure(.angle, points: [Point(1, 0, 0), Point(0, 0, 0), Point(0, 0, -1)]),
                       90, accuracy: 1e-8)
        XCTAssertThrowsError(try FieldGeometry.measure(.planeDistance, points: points, normals: [Point(1, 0, 0), Point(0, 0, 1)]))
        var survey = StaticSurvey()
        let flat = (0..<7).flatMap { x in (0..<7).map { y in Point(Double(x-3)*0.004, Double(y-3)*0.004, -1) } }
        XCTAssertTrue(survey.add(camera: Point(0, 0, 0), ray: Point(0, 0, -1), patch: flat))
        XCTAssertFalse(survey.add(camera: Point(0.02, 0, 0), ray: Point(0, 0, -1), patch: flat))
        for i in 1..<survey.desiredFrames {
            let patch = flat.map { p in Point(p.x, p.y, p.z+Double(i)*0.0002) }
            XCTAssertTrue(survey.add(camera: Point(0, 0, 0), ray: Point(0, 0, -1), patch: patch))
        }
        let result = try survey.result()
        XCTAssertEqual(result.frames, 9)
        XCTAssertEqual(result.repeatabilityMM, 1.6, accuracy: 1e-6)
        XCTAssertEqual(result.point.z, -0.9992, accuracy: 1e-7)
        XCTAssertNil(result.absoluteUncertaintyMM)
    }

    func testAnchorInvalidatesWhenItsObjectMoves() throws {
        var project = FieldProject(name: "台面", device: "synthetic", os: "synthetic")
        let box = TwinBox(name: "台面", center: Point(1, 0.7, 1), size: Point(1.2, 0.03, 0.6))
        var object = FieldObject(box, confirmed: true)
        try project.setObject(object)
        var anchor = FieldAnchor(worldM: Point(1, 0.715, 1), geometryRevision: 0)
        anchor.bind(object, features: [project.features[0].id])
        project.anchors = [anchor]
        object.box.center.x += 0.1
        try project.setObject(object)
        XCTAssertEqual(project.anchors.first?.state, "needs_rebind")
        try project.rebindAnchor(anchor.id, to: Point(1.1, 0.715, 1), normal: Point(0, 1, 0), object: object)
        XCTAssertEqual(project.anchors.first?.state, "bound")
        XCTAssertEqual(project.anchors.first?.objectLocalM?.x, 0)
        try project.validate()
    }
}
