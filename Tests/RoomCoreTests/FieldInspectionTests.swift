import XCTest
@testable import RoomCore

final class FieldInspectionTests: XCTestCase {
    func testHorizontalVerticalAndContinuedDistance() throws {
        let a = Point(0, 0, 0), b = Point(0.3, 0.2, 0.4), c = Point(0.3, 0.2, 0.7)
        XCTAssertEqual(try FieldGeometry.measure(.horizontalDistance, points: [a, b]), 500, accuracy: 1e-8)
        XCTAssertEqual(try FieldGeometry.measure(.verticalDistance, points: [a, b]), 200, accuracy: 1e-8)
        XCTAssertEqual(try FieldGeometry.measure(.polylineDistance, points: [a, b, c]), sqrt(0.29)*1000+300, accuracy: 1e-8)
        XCTAssertThrowsError(try FieldGeometry.measure(.polylineDistance, points: [a, a, b]))
    }

    func testConcavePolygonAreaAndRejectionOfCrossedOrNonPlanarOutline() throws {
        let origin = Point(0, 0, 0)
        let outline = [origin, Point(2, 0, 0), Point(2, 0, 1), Point(1, 0, 1), Point(1, 0, 2), Point(0, 0, 2)]
        XCTAssertEqual(try FieldGeometry.measure(.area, points: outline), 3_000_000, accuracy: 1e-8)
        XCTAssertEqual(try FieldGeometry.measure(.area, points: Array(outline.reversed())), 3_000_000, accuracy: 1e-8)
        XCTAssertThrowsError(try FieldGeometry.measure(.area, points: [origin, outline[2], outline[1], outline[5]]))
        var warped = outline
        warped[3].y = 0.2
        XCTAssertThrowsError(try FieldGeometry.measure(.area, points: warped))
    }

    func testSectionClipsCrossingFacesAndPreservesLabels() throws {
        let vertices = [Point(0, 0, 0), Point(4, 0, 0), Point(4, 2, 0), Point(0, 2, 0)]
        let model = try SurfaceModel(vertices: vertices, triangles: [.init(0, 1, 2, classification: 1), .init(0, 2, 3, classification: 1)])
        let trimmed = try SurfaceInspection.clip(model, along: .x, lowerM: 1, upperM: 3)
        XCTAssertGreaterThan(trimmed.triangles.count, 0)
        XCTAssertEqual(SurfaceInspection.range(of: trimmed, along: .x), 1...3)
        XCTAssertTrue(trimmed.triangles.allSatisfy { $0.classification == 1 })
        let surfaceArea = trimmed.triangles.reduce(0.0) { sum, f in
            let a = trimmed.vertices[Int(f.a)], b = trimmed.vertices[Int(f.b)], c = trimmed.vertices[Int(f.c)]
            return sum + (b-a).cross(c-a).norm/2
        }
        XCTAssertEqual(surfaceArea, 4, accuracy: 1e-10)
        XCTAssertEqual(model.triangles.count, 2)
        XCTAssertThrowsError(try SurfaceInspection.clip(model, along: .x, lowerM: 5, upperM: 10))
    }

    func testSectionUsesPhysicalYOnImportedZUpPoints() throws {
        let model = try SurfaceModel(vertices: [Point(1, 3, 2), Point(4, 5, 8)], triangles: [], up: .z)
        let selected = try SurfaceInspection.clip(model, along: .y, lowerM: 0, upperM: 3)
        XCTAssertEqual(selected.up, .y)
        XCTAssertEqual(selected.vertices.count, 1)
        XCTAssertEqual(selected.vertices[0].y, 2)
        XCTAssertEqual(selected.vertices[0].z, -3)
    }

    func testStaticPlaneRecoversDominantSurfaceWithOcclusionNoise() throws {
        let surface = (0..<10).flatMap { x in (0..<10).map { y in Point(Double(x)*0.01, Double(y)*0.01, 1) } }
        let occlusion = (0..<25).map { i in Point(Double(i%5)*0.02, Double(i/5)*0.02, 1.18+Double(i%2)*0.04) }
        let plane = try FieldGeometry.fitPlane(surface+occlusion)
        XCTAssertGreaterThanOrEqual(plane.sampleCount, 95)
        XCTAssertEqual(plane.origin.z, 1, accuracy: 0.002)
        XCTAssertGreaterThan(abs(plane.normal.z), 0.998)
    }
}
