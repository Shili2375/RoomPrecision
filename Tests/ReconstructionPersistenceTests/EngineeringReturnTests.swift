import Foundation
import RoomCore
import XCTest

final class EngineeringReturnTests: XCTestCase {
    func testOfflineModelCanBeOpenedAndReopened() throws {
        let resources = Bundle(for: Self.self)
        let scan = try XCTUnwrap(resources.url(forResource: "synthetic", withExtension: "rpscan", subdirectory: "EngineeringFixture"))
        let result = try XCTUnwrap(resources.url(forResource: "design", withExtension: "rpresult", subdirectory: "EngineeringFixture"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = FieldStore(root: root)
        let project = try store.importScan(scan)
        let opened = try FieldModelResult.load(result, project: project, store: store)
        XCTAssertEqual(opened.report.status, "PASS")
        XCTAssertTrue(opened.baseline.isMesh)
        XCTAssertTrue(opened.designed.isMesh)
        XCTAssertEqual(try FieldModelResult.latest(project: project, store: FieldStore(root: root)).id, opened.id)
    }
}
