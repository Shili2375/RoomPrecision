import Foundation
import XCTest
@testable import RoomCore

final class SurveyReconstructionTests: XCTestCase {
    func testDuplicateAndTinyDisconnectedFacesAreRemoved() throws {
        let vertices = [
            Point(-0.4,-0.4,-1),Point(0.4,-0.4,-1),Point(0.4,0.4,-1),Point(-0.4,0.4,-1),
            Point(-0.3998,-0.4,-1),Point(0.401,0.4,-1),
            Point(2,0,-1),Point(2.015,0,-1),Point(2.015,0.02,-1)
        ]
        let input = try SurfaceModel(vertices:vertices,triangles:[
            SurfaceTriangle(0,1,2,classification:1),SurfaceTriangle(0,2,3,classification:1),
            SurfaceTriangle(1,5,4,classification:1),SurfaceTriangle(6,7,8,classification:0)
        ],note:"test")
        let output = try SurveyReconstruction().run(input,atlasResolution:0)
        XCTAssertEqual(input.triangles.count,4)
        XCTAssertEqual(output.surface.triangles.count,2)
        XCTAssertEqual(output.metrics.duplicateFaces,1)
        XCTAssertEqual(output.metrics.fragments,1)
        XCTAssertEqual(output.metrics.openEdges,4)
        XCTAssertEqual(output.metrics.repairFaces,0)
        XCTAssertNotNil(output.structure)
    }

    func testPhotographsFillAtlasAndLeaveOccludedFacesUntextured() throws {
        let points = [-1.0,-2.0].flatMap { z in
            [Point(-0.4,-0.4,z),Point(0.4,-0.4,z),Point(0.4,0.4,z),Point(-0.4,0.4,z)]
        }
        let surface = try SurfaceModel(vertices:points,triangles:[
            SurfaceTriangle(0,1,2),SurfaceTriangle(0,2,3),SurfaceTriangle(4,5,6),SurfaceTriangle(4,6,7)
        ],note:"test")
        let engine = try SurveyReconstruction()
        let red = Data((0..<4096).flatMap { _ in [UInt8(210),UInt8(55),UInt8(20),UInt8(255)] })
        for i in 0..<3 {
            var pose=RPContainer.identity
            pose[12]=Double(i)*0.04
            let frame=FieldFrame(submapId:RPContainer.newID(),timestamp:Double(i),cameraToWorld:pose,
                                 intrinsics:[46,46,32,32],width:64,height:64,depthWidth:64,depthHeight:64)
            try engine.add(frame:frame,cameraToWorld:pose,depth:Array(repeating:1,count:4096),
                           confidence:Data(repeating:2,count:4096),rgba:red,colorWidth:64,colorHeight:64)
        }
        let output=try engine.run(surface,atlasResolution:256)
        let photo=try XCTUnwrap(output.texture)
        XCTAssertEqual(photo.hasPhoto,Data([1,1,0,0]))
        XCTAssertEqual(photo.coordinates.count,24)
        XCTAssertGreaterThan(output.metrics.observedTexels,500)
        XCTAssertEqual(output.metrics.texturedAreaFraction,0.5,accuracy:0.02)
        XCTAssertTrue(stride(from:0,to:photo.rgba.count,by:4).contains { photo.rgba[$0]>195 && photo.rgba[$0+1]<70 })
        XCTAssertEqual(output.metrics.repairFaces,0)
    }
}
