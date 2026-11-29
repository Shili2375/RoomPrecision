import XCTest
import Foundation
@testable import RoomCore

final class TwinTests:XCTestCase{
    private func segment(_ a:Double,_ b:Double,_ mm:Double,role:ReferenceRole = .calibration)->MeasuredSegment{
        MeasuredSegment(name:"test",a:Point(a,0,0),b:Point(b,0,0),axis:.x,referenceMM:mm,sigmaMM:1,role:role)
    }
    func testLocalWarpAndIndependentValidation()throws{
        let a=segment(0,1,1010),b=segment(1,2,980),v=segment(0,2,2015,role:.validation)
        let fit=try TwinSolver.solve([a,b,v]);let alone=try TwinSolver.solve([a,b])
        XCTAssertTrue(fit.consistent);XCTAssertEqual(fit.x.apply(1),1.01,accuracy:0.0001)
        XCTAssertEqual(fit.x.apply(2),1.99,accuracy:0.0001)
        XCTAssertEqual(fit.x.apply(1.5),alone.x.apply(1.5),accuracy:0.0000001)
        XCTAssertEqual(fit.y.apply(3),3);XCTAssertEqual(fit.checks[2].residualMM,-25,accuracy:0.3)
    }
    func testConflictingConstraints()throws{
        let c=try TwinSolver.solve([segment(0,2,2000),segment(0,2,2100)])
        XCTAssertFalse(c.consistent)
        let raw=try SurfaceModel(vertices:[Point(0,0,0),Point(1,0,0),Point(0,1,0)],triangles:[SurfaceTriangle(0,1,2)])
        XCTAssertThrowsError(try c.corrected(raw))
    }
    func testUnsafeScale(){
        XCTAssertThrowsError(try TwinSolver.solve([segment(0,1,2000)]))
    }
    func testAlignedAndMeshPreserved()throws{
        let raw=try SurfaceModel(vertices:[Point(1,0,0),Point(0,1,0),Point(0,0,0)],triangles:[SurfaceTriangle(0,1,2,classification:4)])
        let a=try TwinSolver.aligned(raw,yawDegrees:90)
        XCTAssertEqual(a.vertices[0].z,-1,accuracy:1e-7)
        let m=try TwinSolver.solve([segment(0,1,1010)]).corrected(a)
        XCTAssertEqual(m.triangles[0].classification,4);XCTAssertEqual(m.vertices.count,3)
    }
    func testGLBAndProjectRoundTrip()throws{
        let raw=try SurfaceModel(vertices:[Point(0,0,0),Point(1,0,0),Point(0,1,0)],triangles:[SurfaceTriangle(0,1,2)])
        let box=TwinBox(name:"desk",center:Point(1,2,3),size:Point(1.2,0.75,0.6),measured:true)
        let data=try TwinGLB.encode(surface:raw,boxes:[box])
        func u32(_ offset:Int)->Int{data[offset..<offset+4].enumerated().reduce(0){$0 | (Int($1.element)<<($1.offset*8))}}
        XCTAssertEqual(u32(0),0x46546c67);XCTAssertEqual(u32(4),2);XCTAssertEqual(u32(8),data.count)
        let json=try XCTUnwrap(JSONSerialization.jsonObject(with:data[20..<20+u32(12)]) as? [String:Any])
        let nodes=try XCTUnwrap(json["nodes"] as? [[String:Any]])
        XCTAssertEqual(nodes.count,2);XCTAssertEqual(nodes[1]["name"] as? String,"desk")
        let doc=TwinDocument(model:raw,measurements:[segment(0,1,1005)],boxes:[box],sourceYawDegrees:17)
        let enc=PropertyListEncoder();enc.outputFormat = .binary
        let d=try PropertyListDecoder().decode(TwinDocument.self,from:enc.encode(doc))
        XCTAssertEqual(d.boxes[0].id,box.id);XCTAssertEqual(d.measurements[0].id,doc.measurements[0].id);XCTAssertEqual(d.sourceYawDegrees,17)
        XCTAssertEqual(try d.model().triangles.count,1)
    }
    func testSemanticObject(){
        // Separate clusters are not merged merely because they share a semantic class.
        var points:[Point]=[],faces:[SurfaceTriangle]=[]
        for offset in [0.0,2.0]{
            for i in 0..<20{
                let k=UInt32(points.count),x=offset+Double(i%5)*0.04,z=Double(i/5)*0.04
                points.append(contentsOf:[Point(x,0.7,z),Point(x+0.06,0.7,z),Point(x,0.7,z+0.06)])
                faces.append(SurfaceTriangle(k,k+1,k+2,classification:4))
            }
        }
        let m=try! SurfaceModel(vertices:points,triangles:faces)
        let b=TwinObjects.propose(m);XCTAssertEqual(b.count,2);XCTAssertTrue(b.allSatisfy{!$0.measured})
    }
    func testAIProposalValidation()throws{
        let p=TwinProposalDocument(objects:[TwinProposal(name:"desk",classification:4,centerMM:[200,400,300],sizeMM:[1000,750,600])])
        let b=try p.validated();XCTAssertEqual(b[0].size.x,1);XCTAssertFalse(b[0].measured)
        let bad=TwinProposalDocument(objects:[TwinProposal(name:"bad",classification:4,centerMM:[0,0,0],sizeMM:[-1,10,10])])
        XCTAssertThrowsError(try bad.validated())
    }
}
