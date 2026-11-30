import Foundation

public struct FieldObject: Identifiable, Codable, Sendable {
    public var id: String { box.id.uuidString.lowercased() }
    public var box: TwinBox
    public var required: Bool
    public var confirmed: Bool

    public init(_ box: TwinBox, confirmed: Bool = false, required: Bool = false) {
        self.box = box
        self.confirmed = confirmed
        self.required = required
    }
}

public struct FieldFeature: Identifiable, Codable, Sendable {
    public var id = RPContainer.newID()
    public let objectId: String
    public let axis: TwinAxis
    public let side: String
    public var state: String

    public init(objectId: String, axis: TwinAxis, side: String, confirmed: Bool) {
        self.objectId = objectId
        self.axis = axis
        self.side = side
        self.state = confirmed ? "confirmed" : "candidate"
    }
}

public struct FieldAnchor: Identifiable, Codable, Sendable {
    public var id = RPContainer.newID()
    public var worldM: Point
    public var objectLocalM: Point?
    public var normal: Point?
    public var objectId: String?
    public var frameId: String?
    public var submapId: String?
    public var referenceFeatureIds: [String] = []
    public var geometryRevision: Int
    public var evidenceRefs: [String]
    public var state = "bound"
    public var source = "sensor_observed"
    public var staticSurvey: StaticSurvey.Result?

    public init(worldM: Point, normal: Point? = nil, submapId: String? = nil, geometryRevision: Int,
                evidenceRefs: [String] = []) {
        self.worldM = worldM
        self.normal = normal
        self.submapId = submapId
        self.geometryRevision = geometryRevision
        self.evidenceRefs = evidenceRefs
    }

    public mutating func bind(_ object: FieldObject?, features: [String] = []) {
        objectId = object?.id
        objectLocalM = object.map { worldM - $0.box.center }
        referenceFeatureIds = features
    }
}

public struct FieldMark: Identifiable, Codable, Sendable {
    public var id = RPContainer.newID()
    public var name: String
    public var anchorIds: [String]
    public var kind: FieldGeometry.Kind
    public var note: String
    public var attachmentPaths: [String]

    public init(name: String, anchorIds: [String], kind: FieldGeometry.Kind, note: String, attachmentPaths: [String] = []) {
        self.name = name
        self.anchorIds = anchorIds
        self.kind = kind
        self.note = note
        self.attachmentPaths = attachmentPaths
    }
}

public struct FieldMeasurement: Identifiable, Codable, Sendable {
    public struct Instrument: Codable, Sendable {
        public let type: String
        public let calibrationRef: String?

        public init(type: String, calibrationRef: String? = nil) {
            self.type = type
            self.calibrationRef = calibrationRef
        }
    }
    public enum Role: String, CaseIterable, Codable, Sendable { case observation, calibration, validation }
    public var id = RPContainer.newID()
    public var kind: FieldGeometry.Kind
    public var anchorIds: [String]
    public var referenceFeatureIds: [String]
    public var objectId: String?
    public var axis: TwinAxis?
    public var valueMM: Double?
    public var valueDeg: Double?
    public var valueMM2: Double?
    public var observedValue: Double?
    public var toleranceMM: Double?
    public var toleranceDeg: Double?
    public var uncertaintyMM: Double?
    public var source: String
    public var role: Role
    public var required: Bool
    public var instrument: Instrument?
    public var state = "recorded"
    public var target = "as_built"

    public init(kind: FieldGeometry.Kind, anchorIds: [String], referenceFeatureIds: [String] = [],
                observedValue: Double? = nil, manualValue: Double? = nil, tolerance: Double? = nil,
                uncertaintyMM: Double? = nil, role: Role = .observation, required: Bool = false,
                instrument: Instrument? = nil, objectId: String? = nil, axis: TwinAxis? = nil) {
        self.kind = kind
        self.anchorIds = anchorIds
        self.referenceFeatureIds = referenceFeatureIds
        self.observedValue = observedValue
        self.uncertaintyMM = uncertaintyMM
        self.role = role
        self.required = required
        self.instrument = instrument
        self.objectId = objectId
        self.axis = axis
        source = manualValue == nil ? "algorithm_fitted" : "manual_measured"
        let value = manualValue ?? observedValue
        switch kind {
        case .angle: valueDeg = value; toleranceDeg = tolerance
        case .area: valueMM2 = value
        default: valueMM = value; toleranceMM = tolerance
        }
    }
}

public struct FieldDesign: Identifiable, Codable, Sendable {
    public enum Operation: String, CaseIterable, Codable, Sendable {
        case addFastener = "add_fastener", add, remove, move, replace, drill
    }

    public struct Offset: Codable, Sendable {
        public let referenceFeatureId: String
        public let valueMM: Double

        public init(referenceFeatureId: String, valueMM: Double) {
            self.referenceFeatureId = referenceFeatureId
            self.valueMM = valueMM
        }
    }

    public struct Parameters: Codable, Sendable {
        public var designation: String?
        public var geometryScope: String?
        public var lengthMM: Double?
        public var axisLocal: [Double]?
        public var baseFeatureId: String?
        public var angleToleranceDeg: Double?
        public var threadPitchMM: Double?
        public var headStyle: String?
        public var material: String?
        public var holeType: String?
        public var targetWorldM: [Double]?

        public init(designation: String? = nil, geometryScope: String? = nil, lengthMM: Double? = nil,
                    axisLocal: [Double]? = nil, baseFeatureId: String? = nil, angleToleranceDeg: Double? = nil,
                    threadPitchMM: Double? = nil, headStyle: String? = nil, material: String? = nil,
                    holeType: String? = nil, targetWorldM: [Double]? = nil) {
            self.designation = designation
            self.geometryScope = geometryScope
            self.lengthMM = lengthMM
            self.axisLocal = axisLocal
            self.baseFeatureId = baseFeatureId
            self.angleToleranceDeg = angleToleranceDeg
            self.threadPitchMM = threadPitchMM
            self.headStyle = headStyle
            self.material = material
            self.holeType = holeType
            self.targetWorldM = targetWorldM
        }
    }

    public var id = RPContainer.newID()
    public let operation: Operation
    public let objectId: String?
    public let anchorId: String?
    public let quantity: Int?
    public let parameters: Parameters
    public let offsets: [Offset]
    public let toleranceMM: Double?
    public let originalNote: String
    public var evidenceRefs: [String]
    public let required: Bool
    public var state: String

    public init(operation: Operation, objectId: String?, anchorId: String?, quantity: Int?,
                parameters: Parameters, offsets: [Offset], toleranceMM: Double?, originalNote: String,
                evidenceRefs: [String] = [], required: Bool = true, confirmed: Bool = false) {
        self.operation = operation
        self.objectId = objectId
        self.anchorId = anchorId
        self.quantity = quantity
        self.parameters = parameters
        self.offsets = offsets
        self.toleranceMM = toleranceMM
        self.originalNote = originalNote
        self.evidenceRefs = evidenceRefs
        self.required = required
        state = confirmed ? "recorded" : "needs_confirmation"
    }
}

public struct FieldReview: Codable, Sendable {
    public var checks: [String: Bool] = [:]
    public var reviewer = ""
    public var reviewedAt: String?

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.checks) { checks = try values.decode([String: Bool].self, forKey: .checks) }
        if values.contains(.reviewer) { reviewer = try values.decode(String.self, forKey: .reviewer) }
        reviewedAt = try values.decodeIfPresent(String.self, forKey: .reviewedAt)
    }
}

public struct FieldProject: Identifiable, Codable, Sendable {
    public var schemaVersion = 1
    public var id: String
    public var name: String
    public var createdAt: String
    public var device: String
    public var os: String
    public var revision = 0
    public var geometryRevision = 0
    public var worldFromCapture: [Double]?
    public var externalSource: RPPackageManifest.ExternalSource?
    public var mainSubmap: String?
    public var geometryPath: String?
    public var cloudPath: String?
    public var objects: [FieldObject] = []
    public var features: [FieldFeature] = []
    public var anchors: [FieldAnchor] = []
    public var marks: [FieldMark] = []
    public var measurements: [FieldMeasurement] = []
    public var designs: [FieldDesign] = []
    public var review = FieldReview()

    public init(name: String, device: String, os: String, id: String = RPContainer.newID()) {
        self.id = id
        self.name = name
        self.device = device
        self.os = os
        createdAt = Self.now()
    }

    public static func now() -> String { ISO8601DateFormatter().string(from: Date()) }

    public mutating func setObject(_ object: FieldObject) throws {
        try object.box.validate()
        if let i = objects.firstIndex(where: { $0.id == object.id }) {
            let prior = objects[i]
            if (prior.box.center-object.box.center).norm > 1e-7 || (prior.box.size-object.box.size).norm > 1e-7 {
                for a in anchors.indices where anchors[a].objectId == object.id { anchors[a].state = "needs_rebind" }
            }
            objects[i] = object
            for i in features.indices where features[i].objectId == object.id {
                features[i].state = object.confirmed ? "confirmed" : "candidate"
            }
        } else {
            objects.append(object)
            features += TwinAxis.allCases.flatMap { axis in
                ["min", "max"].map { FieldFeature(objectId: object.id, axis: axis, side: $0, confirmed: object.confirmed) }
            }
        }
    }

    public mutating func deleteObject(_ id: String) {
        objects.removeAll { $0.id == id }
        for i in features.indices where features[i].objectId == id { features[i].state = "retired" }
        for i in anchors.indices where anchors[i].objectId == id { anchors[i].state = "needs_rebind" }
    }

    public mutating func rebindAnchor(_ id: String, to point: Point, normal: Point?, object: FieldObject?) throws {
        guard let i = anchors.firstIndex(where: { $0.id == id }), point.finite else { throw RoomError.invalid("锚点或坐标无效") }
        anchors[i].worldM = point
        anchors[i].normal = normal
        if anchors[i].submapId != mainSubmap { anchors[i].frameId = nil }
        anchors[i].submapId = mainSubmap
        anchors[i].geometryRevision = geometryRevision
        anchors[i].state = "bound"
        anchors[i].bind(object)
    }

    public func validate() throws {
        func unique(_ ids: [String]) -> Bool { Set(ids).count == ids.count && ids.allSatisfy(RPContainer.isID) }
        let projectFiles = [geometryPath, cloudPath].compactMap { $0 }
        guard schemaVersion == 1, RPContainer.isID(id), revision >= 0, revision < Int(Int32.max),
              (0...revision).contains(geometryRevision), (1...120).contains(name.count),
              mainSubmap.map(RPContainer.isID) ?? true, worldFromCapture.map(RPContainer.rigid) ?? true,
              projectFiles.allSatisfy({ RPContainer.pathIsSafe($0) && $0.hasPrefix("geometry/") }),
              objects.count <= 250, features.count <= 1500, anchors.count <= 4096, marks.count <= 1024,
              measurements.count <= 512, designs.count <= 250,
              [objects.map(\.id), features.map(\.id), anchors.map(\.id), marks.map(\.id), measurements.map(\.id), designs.map(\.id)]
                .allSatisfy(unique) else { throw RoomError.invalid("工程版本、路径、身份或容量无效") }
        for object in objects { try object.box.validate() }
        let anchorIds = Set(anchors.map(\.id))
        let featureIds = Set(features.map(\.id))
        let objectIds = Set(objects.map(\.id))
        guard features.allSatisfy({ ["min", "max"].contains($0.side) &&
            (objectIds.contains($0.objectId) || $0.state == "retired") && ["retired", "confirmed", "candidate"].contains($0.state) }),
              anchors.allSatisfy({ a in
                a.worldM.finite && (a.normal?.unit != nil || a.normal == nil) && (a.objectLocalM?.finite ?? true) &&
                    (0...geometryRevision).contains(a.geometryRevision) &&
                    (a.frameId.map(RPContainer.isID) ?? true) && (a.submapId.map(RPContainer.isID) ?? true) &&
                    ["bound", "needs_rebind", "unregistered"].contains(a.state) &&
                    Set(a.referenceFeatureIds).isSubset(of: featureIds) && a.evidenceRefs.allSatisfy(RPContainer.pathIsSafe)
              }),
              marks.allSatisfy({ (1...120).contains($0.name.count) && $0.note.count <= 8192 &&
                  $0.kind.accepts($0.anchorIds.count) && Set($0.anchorIds).isSubset(of: anchorIds) &&
                  $0.attachmentPaths.count <= 8 && $0.attachmentPaths.allSatisfy({
                      RPContainer.pathIsSafe($0) && $0.hasPrefix("annotations/attachments/")
                  }) }) else { throw RoomError.invalid("空间锚点、附件或参考面无效") }
        for m in measurements {
            let values = [m.valueMM, m.valueMM2, m.valueDeg, m.toleranceMM, m.toleranceDeg, m.uncertaintyMM, m.observedValue]
            guard values.compactMap({ $0 }).allSatisfy({ $0.isFinite && abs($0) < 100_000_000 }),
                  [m.toleranceMM, m.toleranceDeg, m.uncertaintyMM].compactMap({ $0 }).allSatisfy({ $0 > 0 }),
                  m.valueMM.map({ m.kind == .featurePosition || $0 >= 0 }) ?? true,
                  m.valueDeg.map({ (0...180).contains($0) }) ?? true,
                  m.valueMM2.map({ $0 > 0 }) ?? true,
                  Set(m.anchorIds).isSubset(of: anchorIds), Set(m.referenceFeatureIds).isSubset(of: featureIds),
                  m.role == .observation || m.source == "manual_measured" && m.instrument?.type.isEmpty == false else {
                throw RoomError.invalid("测量单位、参考、量具或容差无效")
            }
        }
        for d in designs {
            guard d.originalNote.count <= 8192, d.anchorId.map(anchorIds.contains) ?? true,
                  d.objectId.map(RPContainer.isID) ?? true, d.quantity.map({ (1...1000).contains($0) }) ?? true,
                  [d.toleranceMM, d.parameters.lengthMM, d.parameters.angleToleranceDeg, d.parameters.threadPitchMM].compactMap({ $0 })
                    .allSatisfy({ $0.isFinite && $0 > 0 && $0 <= 100_000 }),
                  d.parameters.axisLocal.map({ $0.count == 3 && $0.allSatisfy({ $0.isFinite && abs($0) <= 1 }) }) ?? true,
                  d.parameters.targetWorldM.map({ $0.count == 3 && $0.allSatisfy({ $0.isFinite && abs($0) < 10_000 }) }) ?? true,
                  [d.parameters.headStyle, d.parameters.material, d.parameters.holeType].compactMap({ $0 })
                    .allSatisfy({ $0.count <= 160 }),
                  d.parameters.baseFeatureId.map(featureIds.contains) ?? true,
                  d.offsets.count <= 16,
                  d.offsets.allSatisfy({ featureIds.contains($0.referenceFeatureId) && $0.valueMM.isFinite && $0.valueMM > 0 }),
                  d.evidenceRefs.allSatisfy(RPContainer.pathIsSafe),
                  ["recorded", "needs_confirmation"].contains(d.state) else {
                throw RoomError.invalid("设计指令的锚点、参数或公差无效")
            }
        }
    }
}
