import Foundation

/// The camera may deliver a usable picture before LiDAR or tracking is ready.
public struct CaptureStartup: Sendable {
    public enum Profile: String, Sendable {
        case meshDepth = "mesh_depth"
        case depth = "depth_only"
        case photographs = "photogrammetry"
        case video = "camera_preview"

        public var usesDepth: Bool { self == .meshDepth || self == .depth }
        public var recordsSurvey: Bool { self != .video }
    }

    public enum Failure: Equatable, Sendable {
        case noVideo, noDepth, noTracking, session
    }

    public enum Recovery: Equatable, Sendable {
        case restart(Profile, restoreMap: Bool)
        case showFailure
        case preserveSurvey
    }

    public let profile: Profile
    public let restoringMap: Bool
    public private(set) var video = false
    public private(set) var depth = false
    public private(set) var tracking = false
    public private(set) var surveyStarted = false

    public init(profile: Profile, restoringMap: Bool = false) {
        self.profile = profile
        self.restoringMap = restoringMap && profile.usesDepth
    }

    public mutating func observe(video: Bool, depth: Bool, tracking: Bool) {
        self.video = self.video || video
        if profile.recordsSurvey && video {
            self.depth = self.depth || profile.usesDepth && depth
            self.tracking = self.tracking || tracking
        }
    }

    public var canBeginSurvey: Bool { profile.recordsSurvey && video && tracking && (!profile.usesDepth || depth) }

    @discardableResult
    public mutating func beginSurvey() -> Bool {
        guard canBeginSurvey, !surveyStarted else { return false }
        surveyStarted = true
        return true
    }

    public func recover(from failure: Failure) -> Recovery {
        if surveyStarted { return .preserveSurvey }
        if restoringMap, failure != .noDepth { return .restart(profile, restoreMap: false) }
        switch profile {
        case .meshDepth: return .restart(.depth, restoreMap: false)
        case .depth, .photographs: return .restart(.video, restoreMap: false)
        case .video: return .showFailure
        }
    }
}

/// A late GPU completion must not mark a newer session's preview as visible.
public struct CapturePreview: Sendable {
    public private(set) var attempt = 0
    public private(set) var drawn = false
    public private(set) var usesSoftware = false

    public init() {}

    public mutating func restart() {
        attempt += 1
        drawn = false
        usesSoftware = false
    }

    @discardableResult
    public mutating func didDraw(at attempt: Int) -> Bool {
        guard attempt == self.attempt, !drawn else { return false }
        drawn = true
        return true
    }

    public mutating func fallBackToSoftware() -> Bool {
        guard !drawn, !usesSoftware else { return false }
        attempt += 1
        usesSoftware = true
        return true
    }
}

/// ARFrame's display transform maps normalized top-left camera coordinates to
/// normalized top-left screen coordinates. Core Image uses bottom-left origins.
public struct CameraDisplayMapping: Equatable, Sendable {
    public let a: Double
    public let b: Double
    public let c: Double
    public let d: Double
    public let tx: Double
    public let ty: Double

    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a; self.b = b; self.c = c; self.d = d; self.tx = tx; self.ty = ty
    }

    public func pixelTransform(imageWidth w: Double, imageHeight h: Double,
                               displayWidth x: Double, displayHeight y: Double) -> CameraDisplayMapping? {
        guard [w, h, x, y].allSatisfy({ $0.isFinite && $0 > 0 }),
              [a, b, c, d, tx, ty].allSatisfy(\.isFinite), abs(a*d-b*c) > 1e-12 else { return nil }
        return CameraDisplayMapping(a: x*a/w, b: -y*b/w, c: -x*c/h, d: y*d/h,
                                    tx: x*(c+tx), ty: y*(1-d-ty))
    }
}
