import Foundation
import CoreGraphics
import ImageIO
import RoomCore

/// A bounded, local RGB-D preview from the same recorded camera pose and depth.
struct FieldPhotoPreview: Sendable {
    let modelID: UUID
    let colors: [SIMD4<Float>]
    let coverage: Double
    let frames: Int

    static func build(mesh: SurfaceModel, projectID: String, store: FieldStore) throws -> FieldPhotoPreview {
        var fusion = RGBDColorFusion(vertices: mesh.vertices.map { mesh.yUp($0) })
        var records: [(FieldFrame, [Double])] = []
        for map in try store.submaps(projectID) {
            try Task.checkCancellation()
            guard let transform = map.worldFromSubmap, map.state == "primary" || map.state == "registered" else { continue }
            let base = try store.projectURL(projectID, "capture/submaps/\(map.id)")
            for dir in try FieldJournal.records(in: base, section: "frames") {
                guard let frame = try? FieldStore.readJSON(FieldFrame.self, from: dir.appendingPathComponent("frame.json")),
                      frame.submapId == map.id, frame.imageKind == "rgbd_sensor",
                      frame.photo != nil, frame.depth != nil, frame.confidence != nil else { continue }
                records.append((frame,transform))
            }
        }
        let limit = min(48, records.count)
        for i in 0..<limit {
            try Task.checkCancellation()
            let index = limit == 1 ? 0 : i*(records.count-1)/(limit-1)
            let (f, transform) = records[index]
            guard let photo = f.photo, let depth = f.depth, let confidence = f.confidence,
                  let dw = f.depthWidth, let dh = f.depthHeight,
                  (1...1024).contains(dw), (1...1024).contains(dh) else { continue }
            let prefix = "capture/submaps/\(f.submapId)/frames/"
            guard [photo,depth,confidence].allSatisfy({ $0.hasPrefix(prefix) }),
                  let imageURL = try? store.projectURL(projectID,photo),
                  let depthURL = try? store.projectURL(projectID,depth),
                  let confURL = try? store.projectURL(projectID,confidence),
                  let image = rgba(imageURL, originalWidth: f.width, originalHeight: f.height),
                  let d = read(depthURL, exact: dw*dh*4),
                  let c = read(confURL, exact: dw*dh) else { continue }
            fusion.add(cameraToSubmap: f.cameraToWorld, worldFromSubmap: transform,
                       intrinsics: f.intrinsics, imageWidth: image.width, imageHeight: image.height,
                       rgba: image.bytes, depthWidth: dw, depthHeight: dh, depthLE: d,
                       confidence: c, originalWidth: f.width, originalHeight: f.height)
        }
        let result = fusion.result()
        return FieldPhotoPreview(modelID: mesh.id, colors: result.colors, coverage: result.coverage, frames: fusion.contributingFrames)
    }

    private static func read(_ url: URL, exact: Int) -> Data? {
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == exact else { return nil }
        return try? Data(contentsOf: url, options: .mappedIfSafe)
    }

    private static func rgba(_ url: URL, originalWidth: Int, originalHeight: Int) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...24*1024*1024).contains(size),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString: Any],
              props[kCGImagePropertyPixelWidth] as? Int == originalWidth,
              props[kCGImagePropertyPixelHeight] as? Int == originalHeight,
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: false,
                kCGImageSourceThumbnailMaxPixelSize: 960
              ] as CFDictionary) else { return nil }
        let w = image.width, h = image.height
        guard w > 0, h > 0, w <= 960, h <= 960 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w*h*4)
        let ok = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w*4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0,y: 0,width: CGFloat(w),height: CGFloat(h)))
            return true
        }
        return ok ? (bytes,w,h) : nil
    }
}
