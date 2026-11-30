import RoomCore
import SceneKit
import SwiftUI
import UIKit
import XCTest

final class ViewportTests: XCTestCase {
    @MainActor
    func testFourLayersKeepCameraProjectionAndSection() async throws {
        // The synthetic meshes have distinct face counts. Only the photo layer
        // has per-corner UVs, with one photo-supported face and one uncovered face.
        let corners = [Point(-1,-1,0), Point(1,-1,0), Point(1,1,0), Point(-1,1,0)]
        let panel = [SurfaceTriangle(0,1,2), SurfaceTriangle(0,2,3)]
        let optimized = try SurfaceModel(vertices: corners, triangles: panel)
        let structure = try SurfaceModel(vertices: Array(corners.prefix(3)), triangles: [SurfaceTriangle(0,1,2,classification:1)])
        let raw = try SurfaceModel(vertices: corners + [Point(-1.25,0,0)], triangles: panel + [SurfaceTriangle(0,3,4)])
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let uv: [Float] = [0,1, 1,1, 1,0, 0,1, 1,0, 0,0]
        let photo = FieldReconstruction.Photo(coordinates: uv, hasPhoto: Data([1,0]), image: try XCTUnwrap(image.cgImage))
        let section = ModelViewport.Section(axis: .x, range: -0.75...0.75)
        func viewport(_ model: SurfaceModel, _ appearance: ModelAppearance) -> ModelViewport {
            ModelViewport(model: model, mode: .surface, hideCeiling: false, appearance: appearance,
                          framingModel: raw, section: section)
        }

        let host = UIHostingController(rootView: viewport(optimized, .photo(photo)))
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: UIScreen.main.bounds)
        }
        let previousKey = window.windowScene?.windows.first(where: { $0.isKeyWindow })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKey?.makeKey()
        }

        let (view, textured) = try await visibleGeometry(in: host, replacing: nil)
        let scene = try XCTUnwrap(view.scene)
        let camera = try XCTUnwrap(view.pointOfView)
        let lens = try XCTUnwrap(camera.camera)
        view.defaultCameraController.target = SCNVector3(0.1, 0.1, 0)
        camera.position = SCNVector3(0.1, 0.1, 3.6)
        camera.look(at: view.defaultCameraController.target)
        lens.fieldOfView = 49
        lens.zNear = 0.08
        lens.zFar = 21
        let transform = camera.worldTransform
        let projection = lens.projectionTransform
        let target = view.defaultCameraController.target

        XCTAssertEqual(textured.elements.map(\.primitiveCount), [1,1])
        XCTAssertEqual(textured.materials.count, 2)
        let photoMaterial = try XCTUnwrap(textured.firstMaterial)
        let boundImage = try XCTUnwrap(photoMaterial.diffuse.contents as? UIImage)
        XCTAssertTrue(boundImage.cgImage === photo.image)
        XCTAssertEqual(photoMaterial.lightingModel, .constant)
        let uncoveredMaterial = try XCTUnwrap(textured.materials.last)
        XCTAssertTrue(uncoveredMaterial.diffuse.contents is UIColor)
        let coords = try XCTUnwrap(textured.sources(for: .texcoord).first)
        XCTAssertEqual(coords.vectorCount, 6)
        XCTAssertEqual(coords.componentsPerVector, 2)
        // Read the buffer SceneKit actually received, including its interleaved stride.
        for corner in 0..<coords.vectorCount {
            let offset = coords.dataOffset + corner * coords.dataStride
            let pair = coords.data.withUnsafeBytes { bytes in
                (bytes.loadUnaligned(fromByteOffset: offset, as: Float.self),
                 bytes.loadUnaligned(fromByteOffset: offset + 4, as: Float.self))
            }
            XCTAssertEqual(pair.0, uv[corner * 2])
            XCTAssertEqual(pair.1, 1 - uv[corner * 2 + 1])
        }
        try checkSection(textured)
        try attachRenderedLayer(view, name: "Realistic")

        var previous = textured
        let layers: [(String, SurfaceModel, ModelAppearance)] = [
            ("Optimized", optimized, .neutral), ("Structural", structure, .diagnostic), ("Raw", raw, .neutral)
        ]
        for (name, model, appearance) in layers {
            host.rootView = viewport(model, appearance)
            let (currentView, geometry) = try await visibleGeometry(in: host, replacing: previous)
            XCTAssertTrue(currentView === view)
            XCTAssertTrue(view.scene === scene)
            XCTAssertTrue(view.pointOfView === camera)
            XCTAssertTrue(camera.camera === lens)
            XCTAssertTrue(SCNMatrix4EqualToMatrix4(camera.worldTransform, transform))
            XCTAssertTrue(SCNMatrix4EqualToMatrix4(lens.projectionTransform, projection))
            XCTAssertEqual(lens.zNear, 0.08, accuracy: 1e-6)
            XCTAssertEqual(lens.zFar, 21, accuracy: 1e-6)
            XCTAssertEqual(view.defaultCameraController.target.x, target.x, accuracy: 1e-6)
            XCTAssertEqual(view.defaultCameraController.target.y, target.y, accuracy: 1e-6)
            XCTAssertEqual(view.defaultCameraController.target.z, target.z, accuracy: 1e-6)
            XCTAssertEqual(geometry.sources(for: .vertex).first?.vectorCount, model.vertices.count)
            XCTAssertEqual(geometry.elements.reduce(0) { $0 + $1.primitiveCount }, model.triangles.count)
            XCTAssertTrue(geometry.sources(for: .texcoord).isEmpty)
            XCTAssertTrue(geometry.firstMaterial?.diffuse.contents is UIColor)
            try checkSection(geometry)
            try attachRenderedLayer(view, name: name)
            previous = geometry
        }
    }

    @MainActor
    private func visibleGeometry(in host: UIViewController, replacing previous: SCNGeometry?) async throws -> (SCNView, SCNGeometry) {
        func findView(_ parent: UIView) -> SCNView? {
            if let found = parent as? SCNView { return found }
            for child in parent.subviews {
                if let found = findView(child) { return found }
            }
            return nil
        }
        for _ in 0..<150 {
            host.view.layoutIfNeeded()
            if let view = findView(host.view), view.window != nil, !view.bounds.isEmpty,
               let mesh = view.scene?.rootNode.childNodes(passingTest: { node, _ in
                   node.categoryBitMask == 1 && node.geometry != nil
               }).first?.geometry, mesh !== previous {
                return (view, mesh)
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "ViewportTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "No updated visible SceneKit mesh"])
    }

    @MainActor
    private func checkSection(_ geometry: SCNGeometry) throws {
        for material in geometry.materials {
            XCTAssertNotNil(material.shaderModifiers?[.fragment])
            XCTAssertEqual((material.value(forKey: "sectionAxis") as? NSNumber)?.intValue, 0)
            XCTAssertEqual((material.value(forKey: "sectionLower") as? NSNumber)?.doubleValue, -0.75)
            XCTAssertEqual((material.value(forKey: "sectionUpper") as? NSNumber)?.doubleValue, 0.75)
        }
    }

    @MainActor
    private func attachRenderedLayer(_ view: SCNView, name: String) throws {
        let image = view.snapshot()
        let cgImage = try XCTUnwrap(image.cgImage)
        // A solid clear-color snapshot cannot establish that a drawable surface appeared.
        let side = 24
        var gray = [UInt8](repeating: 0, count: side * side)
        try gray.withUnsafeMutableBytes { buffer in
            let ctx = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                              bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)))
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name + " synthetic viewport"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(Int(gray.max() ?? 0) - Int(gray.min() ?? 0), 12, "\(name) snapshot has no distinguishable surface")
    }
}
