import Foundation
import XCTest
@testable import RoomCore

final class RGBDColorFusionTests: XCTestCase {
    func testOcclusionAndCameraConvention() {
        var f = RGBDColorFusion(vertices: [Point(0,0,-1),Point(0,0,-2),Point(0,0,1),Point(0,0.4,-1)])
        let image: [UInt8] = [255,0,0,255,255,0,0,255,0,0,255,255,0,0,255,255]
        var depth = Data()
        for _ in 0..<4 {
            var bits = Float(1).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { depth.append(contentsOf: $0) }
        }
        XCTAssertEqual(f.add(cameraToSubmap: RPContainer.identity, worldFromSubmap: RPContainer.identity,
                             intrinsics: [1,1,1,1], imageWidth: 2, imageHeight: 2, rgba: image,
                             depthWidth: 2, depthHeight: 2, depthLE: depth, confidence: Data([2,2,2,2]),
                             originalWidth: 2, originalHeight: 2), 2)
        let result = f.result()
        XCTAssertEqual(result.coverage,0.5,accuracy: 0.0001)
        XCTAssertEqual(result.colors[0].z,1,accuracy: 0.0001)
        XCTAssertEqual(result.colors[1].x,0.32,accuracy: 0.0001)
        XCTAssertEqual(result.colors[3].x,1,accuracy: 0.0001)
    }

    func testRegisteredSubmapTranslationAndConfidence() {
        var f = RGBDColorFusion(vertices: [Point(3,0,-1)])
        var transform = RPContainer.identity
        transform[12] = 3
        var bits = Float(1).bitPattern.littleEndian
        let depth = withUnsafeBytes(of: &bits) { Data($0) }
        for conf: UInt8 in [1,2] {
            let count = f.add(cameraToSubmap: RPContainer.identity, worldFromSubmap: transform,
                              intrinsics: [1,1,0,0], imageWidth: 1, imageHeight: 1, rgba: [0,255,0,255],
                              depthWidth: 1, depthHeight: 1, depthLE: depth, confidence: Data([conf]),
                              originalWidth: 1, originalHeight: 1)
            XCTAssertEqual(count, conf == 2 ? 1 : 0)
        }
        XCTAssertEqual(f.result().colors[0].y,1,accuracy: 0.0001)
    }
}
