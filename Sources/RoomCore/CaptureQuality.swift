import Foundation

public enum CaptureQuality {
    public struct Motion: Codable, Sendable {
        public let speedMPS: Double
        public let angularDegreesPerSecond: Double

        public init(speedMPS: Double, angularDegreesPerSecond: Double) {
            self.speedMPS = speedMPS
            self.angularDegreesPerSecond = angularDegreesPerSecond
        }
    }

    public struct Image: Codable, Sendable {
        public let usableLumaFraction: Double
        public let meanNeighborDifference: Double

        public init(samples: [UInt8], neighborDifferences: [Int]) {
            usableLumaFraction = Double(samples.filter { (18...242).contains($0) }.count) / Double(max(1, samples.count))
            meanNeighborDifference = Double(neighborDifferences.reduce(0, +)) / Double(max(1, neighborDifferences.count))
        }
    }

    public static func photoDecision(enabled: Bool, thermalPaused: Bool, motion: Motion?, image: Image?) -> String {
        if !enabled { return "disabled" }
        if thermalPaused { return "thermal" }
        if let image, image.usableLumaFraction < 0.5 { return "exposure" }
        if let image, let motion, image.meanNeighborDifference < 2 &&
            (motion.angularDegreesPerSecond > 25 || motion.speedMPS > 0.35) { return "motion_or_low_texture" }
        return "eligible"
    }

    /// Relative weight for a high-confidence depth pixel. The output is a
    /// fusion weight, with no interpretation as measurement uncertainty.
    public static func fusionWeight(depthM: Double, incidenceCosine: Double, motion: Motion?) -> Double? {
        guard (0.25...4).contains(depthM), (0.22...1.000001).contains(incidenceCosine) else { return nil }
        if let motion, motion.speedMPS > 1.1 || motion.angularDegreesPerSecond > 115 { return nil }
        let velocity = motion.map { $0.speedMPS + $0.angularDegreesPerSecond/150 } ?? 0
        return min(1, max(0.01, incidenceCosine*incidenceCosine / (max(1, depthM*depthM)*(1+velocity))))
    }
}
