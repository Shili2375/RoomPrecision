import XCTest
import Foundation
@testable import RoomCore
final class RoomCoreTests:XCTestCase {
    func room(angle:Double=17, bias:Double=0, up:UpAxis = .y)->[Point] {
        let t=angle*Double.pi/180,c=cos(t),s=sin(t);var points:[Point]=[]
        for face in 0..<6 {for i in 0..<35 {for j in 0..<35 {let u=Double(i)/34,v=Double(j)/34,n=sin(Double(i*37+j*11+face*5))*0.012;var a=4.2*u,b=3.4*v,h=2.7*v
            switch face {case 0:a=n;b=3.4*u;case 1:a=4.2+bias+n;b=3.4*u;case 2:b=n;case 3:b=3.4+n;case 4:h=n;default:h=2.7+n}; let x=c*a-s*b,y=s*a+c*b; points.append(up == .y ? Point(x,h,y):Point(x,y,h))
        }}}
        for i in 0..<300 {let a=1.0+Double(i%10)*0.04,b=1.2+Double(i%12)*0.04,h=0.8;let x=c*a-s*b,y=s*a+c*b;points.append(up == .y ? Point(x,h,y):Point(x,y,h))}
        return points
    }
    func testAutoYawAndDimensions() throws {let r=try RoomFit.fit(room());print("synthetic auto: \(r.dimensionsMM), yaw \(r.yawDegrees)"); XCTAssertEqual(r.yawDegrees,17,accuracy:0.75);for (a,b) in zip(r.dimensionsMM,[4200.0,3400.0,2700.0]){XCTAssertEqual(a,b,accuracy:15)}}
    func testZUpAndIndependentValidation() throws {let r=try RoomFit.fit(room(angle:0,bias:0.025,up:.z),up:.z,yawDegrees:0);let e=r.validation(referenceMM:[4200,3400,nil]);XCTAssertEqual(e[0]!,25,accuracy:8);XCTAssertNil(e[2]);XCTAssertTrue(r.svg().contains("not certified"))}
    func testASCII() throws {let pts=room();let header="ply\nformat ascii 1.0\nelement vertex \(pts.count)\nproperty float x\nproperty float y\nproperty float z\nend_header\n";let d=Data((header+pts.map{"\($0.x) \($0.y) \($0.z)\n"}.joined()).utf8);let p=try PLY.decode(d);XCTAssertEqual(p.count,pts.count);XCTAssertThrowsError(try PLY.decode(Data(d.prefix(100))))}
    func testBinaryAndExtraProperties() throws {let pts=room();var d=Data("ply\nformat binary_little_endian 1.0\nelement vertex \(pts.count)\nproperty uchar red\nproperty float z\nproperty float x\nproperty float y\nend_header\n".utf8);for p in pts {d.append(255);for a in [p.z,p.x,p.y] {var b=Float(a).bitPattern.littleEndian;withUnsafeBytes(of:&b){d.append(contentsOf:$0)}}};let p=try PLY.decode(d);XCTAssertEqual(p.count,pts.count);XCTAssertEqual(p[100].x,pts[100].x,accuracy:0.00001);XCTAssertThrowsError(try PLY.decode(Data(d.dropLast(100))))}
    func testVoxelFusion() {var f=DepthFusion(voxelM:0.1,capacity:2);f.add(Point(0.01,0,0));f.add(Point(0.03,0,0));f.add(Point(-0.01,0,0));f.add(Point(0.2,0,0));f.add(Point(.nan,0,0));XCTAssertEqual(f.count,2);XCTAssertEqual(f.rejectedAtCapacity,1);XCTAssertEqual(f.points().map(\.x).max()!,0.02,accuracy:0.000001)}
    func testInvalid() throws {XCTAssertThrowsError(try RoomFit.fit(Array(repeating:Point(0,0,0),count:600)));XCTAssertThrowsError(try PLY.decode(Data("bad".utf8)))}
}

extension RoomCoreTests {
    func testCalibration() throws {
        let c=try DepthCalibration(measuredNearM:1.01,referenceNearM:1,measuredFarM:3.03,referenceFarM:3)
        XCTAssertEqual(c.corrected(2.02),2,accuracy:0.000001)
        XCTAssertThrowsError(try DepthCalibration(measuredNearM:1,referenceNearM:1,measuredFarM:1.1,referenceFarM:1.1))
    }
    func testRegistration() throws {
        let fixed=room(angle:0), warp=Alignment(yawDegrees:0.35,translation:Point(0.022,-0.018,0.015),overlap:1,rmseMM:0,iterations:0)
        let moving=fixed.map{warp.apply($0,up:.y)}
        let r=try ScanRegistration.align(moving:moving,to:fixed)
        print("ICP: \(r)")
        XCTAssertEqual(r.yawDegrees,-0.35,accuracy:0.12)
        XCTAssertEqual(r.translation.y,0.018,accuracy:0.004)
        XCTAssertGreaterThan(r.overlap,0.95);XCTAssertLessThan(r.rmseMM,8)
    }
    func testRejectNonOverlap() throws {
        let fixed=room(angle:0), moving=fixed.map{Point($0.x+10,$0.y,$0.z)}
        XCTAssertThrowsError(try ScanRegistration.align(moving:moving,to:fixed))
    }
    func testRepeatedSurvey() throws {
        let a=room(angle:0), b=a.map{Point($0.x+0.015,$0.y-0.01,$0.z+0.012)}, bad=a.map{Point($0.x+10,$0.y,$0.z)}
        let r=try PrecisionSurvey.combine([a,b,bad],yawDegrees:0)
        XCTAssertEqual(r.scans.count,2);XCTAssertEqual(r.rejected.count,1)
        XCTAssertEqual(r.alignments.count,1)
        for (actual,expected) in zip(r.combined.dimensionsMM,[4200.0,3400,2700]) {XCTAssertEqual(actual,expected,accuracy:5)}
    }
}

extension RoomCoreTests {
    func testPoseGraphReducesClosureError() throws {
        func p(_ x:Double)->Alignment {Alignment(yawDegrees:0,translation:Point(x,0,0),overlap:1,rmseMM:5,iterations:1)}
        let edges=[PoseEdge(i:0,j:1,relative:p(0.02)),PoseEdge(i:0,j:2,relative:p(0.05)),PoseEdge(i:1,j:2,relative:p(0.02))]
        let r=ScanGraph.optimize(initial:[p(0.02),p(0.05)],edges:edges,up:.y)
        XCTAssertLessThan(r.rmsMM!,4);XCTAssertEqual(r.poses[1].translation.x,0.046667,accuracy:0.0001)
    }
    func testCAD() throws {
        let r=try RoomFit.fit(room(angle:0),yawDegrees:0)
        XCTAssertTrue(r.dxf().contains("$INSUNITS\n70\n4"))
        XCTAssertEqual(r.dxf().components(separatedBy:"\nLINE\n").count-1,12)
        XCTAssertEqual(r.obj().split(separator:"\n").filter{$0.hasPrefix("v ")}.count,8)
        XCTAssertEqual(r.obj().split(separator:"\n").filter{$0.hasPrefix("f ")}.count,6)
    }
}
