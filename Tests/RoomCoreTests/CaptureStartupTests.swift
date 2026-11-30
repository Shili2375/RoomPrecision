import XCTest
@testable import RoomCore

final class CaptureStartupTests: XCTestCase {
    func testVideoCanRunWithoutSurveyData() {
        var state = CaptureStartup(profile: .meshDepth)
        state.observe(video: true, depth: false, tracking: true)
        XCTAssertTrue(state.video)
        XCTAssertFalse(state.canBeginSurvey)
        XCTAssertFalse(state.beginSurvey())
        XCTAssertEqual(state.recover(from: .noDepth), .restart(.depth, restoreMap: false))
        XCTAssertEqual(CaptureStartup(profile: .depth).recover(from: .noVideo), .restart(.video, restoreMap: false))
        var preview = CaptureStartup(profile: .video)
        preview.observe(video: true, depth: true, tracking: true)
        XCTAssertFalse(preview.depth)
        XCTAssertFalse(preview.beginSurvey())
        XCTAssertEqual(preview.recover(from: .session), .showFailure)
    }

    func testRestoreMapFallbackBeforeAnySurvey() {
        let state = CaptureStartup(profile: .meshDepth, restoringMap: true)
        XCTAssertEqual(state.recover(from: .noTracking), .restart(.meshDepth, restoreMap: false))
        XCTAssertEqual(state.recover(from: .noDepth), .restart(.depth, restoreMap: false))
    }

    func testStartupNeverRestartsOnceSurveyBegins() {
        var state = CaptureStartup(profile: .meshDepth, restoringMap: true)
        state.observe(video: true, depth: true, tracking: false)
        XCTAssertFalse(state.beginSurvey())
        state.observe(video: true, depth: true, tracking: true)
        XCTAssertTrue(state.beginSurvey())
        XCTAssertFalse(state.beginSurvey())
        for error: CaptureStartup.Failure in [.noVideo, .noDepth, .noTracking, .session] {
            XCTAssertEqual(state.recover(from: error), .preserveSurvey)
        }
    }

    func testImageProjectionUsesSameCropAndOrientationAsTap() throws {
        let identity = CameraDisplayMapping(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)
        XCTAssertEqual(identity.pixelTransform(imageWidth: 1920, imageHeight: 1080, displayWidth: 960, displayHeight: 540),
                       CameraDisplayMapping(a: 0.5, b: 0, c: 0, d: 0.5, tx: 0, ty: 0))
        let rotate = CameraDisplayMapping(a: 0, b: 1, c: -1, d: 0, tx: 1, ty: 0)
        let result = try XCTUnwrap(rotate.pixelTransform(imageWidth: 800, imageHeight: 400, displayWidth: 400, displayHeight: 800))
        XCTAssertEqual(result, CameraDisplayMapping(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 800))
        let crop = CameraDisplayMapping(a: 2, b: 0, c: 0, d: 1, tx: -0.5, ty: 0)
        XCTAssertEqual(crop.pixelTransform(imageWidth: 1920, imageHeight: 1080, displayWidth: 960, displayHeight: 540),
                       CameraDisplayMapping(a: 1, b: 0, c: 0, d: 0.5, tx: -480, ty: 0))
        XCTAssertNil(crop.pixelTransform(imageWidth: 0, imageHeight: 1080, displayWidth: 960, displayHeight: 540))
    }
}
