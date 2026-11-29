import XCTest
import Foundation
@testable import RoomCore

final class SurfaceModelTests:XCTestCase {
    func testMeshExportAndInvalidFaces() throws {
        let m=try SurfaceModel(vertices:[Point(0,0,0),Point(1,0,0),Point(0,1,0)],triangles:[SurfaceTriangle(0,1,2,classification:1),SurfaceTriangle(0,1,9),SurfaceTriangle(0,0,1)])
        XCTAssertEqual(m.triangles.count,1)
        XCTAssertTrue(m.isMesh)
        let obj=String(decoding:m.obj(),as:UTF8.self)
        XCTAssertTrue(obj.contains("f 1 2 3\n"))
        let ply=m.ply(), header=Data("end_header\n".utf8)
        let end=try XCTUnwrap(ply.range(of:header)).upperBound
        XCTAssertEqual(ply.count-end,36+14)
        XCTAssertEqual(ply.last,1)
    }
    func testPointFallbackAndAxis() throws {
        let m=try SurfaceModel(vertices:[Point(1,2,3)],triangles:[],up:.z)
        XCTAssertFalse(m.isMesh)
        XCTAssertTrue(String(decoding:m.obj(),as:UTF8.self).contains("v 1.0 3.0 -2.0\n"))
        XCTAssertTrue(String(decoding:m.obj(),as:UTF8.self).contains("p 1\n"))
    }
    func testInvalidVertices() {
        XCTAssertThrowsError(try SurfaceModel(vertices:[Point(.nan,0,0)],triangles:[]))
    }
}
