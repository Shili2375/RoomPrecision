import SwiftUI
import SceneKit
import UIKit
import simd
import RoomCore

enum ModelMode:String,CaseIterable,Identifiable {
    case surface="实体",wire="线框",points="点云"
    var id:String{rawValue}
}

struct ModelPanel:View {
    let model:SurfaceModel
    @State private var mode:ModelMode = .surface
    @State private var hideCeiling=true
    @State private var reset=0
    @State private var exported:[URL]=[]
    @State private var exporting=false
    @State private var error:String?
    @State private var full=false
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                VStack(alignment:.leading,spacing:4) {
                    Text("三维空间模型").font(.title2.bold())
                    Text(model.isMesh ? "\(model.vertices.count.formatted()) 顶点 · \(model.triangles.count.formatted()) 三角面":"\(model.vertices.count.formatted()) 实测点 · 无网格").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Spacer()
                Button {full=true} label:{Image(systemName:"arrow.up.left.and.arrow.down.right").font(.title3).padding(8)}.accessibilityLabel("全屏查看")
            }
            viewport(height:340)
            controls
            Text(model.note).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button { export() } label:{Label(exporting ? "正在导出…" : "导出实测模型",systemImage:"cube.transparent").frame(maxWidth:.infinity)}.buttonStyle(.borderedProminent).disabled(exporting)
                if !exported.isEmpty {ShareLink(items:exported){Label("分享",systemImage:"square.and.arrow.up")}.buttonStyle(.bordered)}
            }
            if let error{Text(error).font(.caption).foregroundStyle(.red)}
        }.padding(16).background(.regularMaterial,in:RoundedRectangle(cornerRadius:24))
        .onAppear{if !model.isMesh {mode = .points}}
        .fullScreenCover(isPresented:$full){
            VStack(spacing:10){
                HStack {Text("实测三维空间").font(.title2.bold());Spacer();Button("完成"){full=false}.buttonStyle(.borderedProminent)}
                ModelViewport(model:model,mode:mode,hideCeiling:hideCeiling).id("\(mode.rawValue)-\(hideCeiling)-\(reset)").frame(maxWidth:.infinity,maxHeight:.infinity).clipShape(RoundedRectangle(cornerRadius:20))
                controls
                Text("单指旋转 · 双指缩放 / 平移").font(.caption).foregroundStyle(.secondary)
            }.padding().background(Color(uiColor:.systemBackground))
        }
    }
    private func viewport(height:CGFloat)->some View{
        ModelViewport(model:model,mode:mode,hideCeiling:hideCeiling).id("\(mode.rawValue)-\(hideCeiling)-\(reset)").frame(height:height).clipShape(RoundedRectangle(cornerRadius:18))
            .overlay(alignment:.bottomLeading){Text("单指旋转 · 双指缩放 / 平移").font(.caption2).padding(8).background(.ultraThinMaterial,in:Capsule()).padding(10).allowsHitTesting(false)}
    }
    private var controls:some View {
        VStack(spacing:8){
            if model.isMesh {
                Picker("显示模式",selection:$mode){ForEach(ModelMode.allCases){Text($0.rawValue).tag($0)}}.pickerStyle(.segmented)
            }
            HStack {
                if model.isMesh && mode != .points {Toggle("隐藏天花板",isOn:$hideCeiling).font(.caption)}
                Spacer()
                Button {reset+=1} label:{Label("复位视角",systemImage:"arrow.counterclockwise")}.font(.caption).buttonStyle(.bordered)
            }
        }
    }
    private func export(){
        exporting=true;error=nil;exported=[]
        let m=model
        Task {
            do {
                exported=try await Task.detached(priority:.userInitiated){
                    let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
                    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                    let stem=m.isMesh ? "room-surface":"room-points",obj=dir.appendingPathComponent(stem+".obj"),ply=dir.appendingPathComponent(stem+".ply")
                    try m.obj().write(to:obj,options:.atomic);try m.ply().write(to:ply,options:.atomic)
                    return [obj,ply]
                }.value
            } catch {self.error=error.localizedDescription}
            exporting=false
        }
    }
}

struct ModelViewport:UIViewRepresentable {
    let model:SurfaceModel
    let mode:ModelMode
    let hideCeiling:Bool
    var onPick:((Point)->Void)? = nil
    var markers:[Point] = []
    var boxes:[TwinBox] = []
    var showSurface=true
    var topDown = false
    var markerLines: [[Point]] = []
    var gapPoints: [Point] = []
    var onSurfacePick: ((Point, Point?) -> Void)? = nil
    var photoColors: [SIMD4<Float>]? = nil
    func makeCoordinator()->Coordinator {Coordinator(self)}
    func makeUIView(context:Context)->SCNView {
        let view=SCNView(frame:.zero)
        view.backgroundColor=UIColor(red:0.055,green:0.075,blue:0.10,alpha:1)
        view.antialiasingMode = .multisampling4X
        view.allowsCameraControl=true;view.autoenablesDefaultLighting=false
        let scene=SCNScene()
        let points=model.vertices.map{p -> SCNVector3 in let q=model.yUp(p);return SCNVector3(Float(q.x),Float(q.y),Float(q.z))}
        guard let first=points.first else{return view}
        var lo=first,hi=first
        for p in points {lo=SCNVector3(min(lo.x,p.x),min(lo.y,p.y),min(lo.z,p.z));hi=SCNVector3(max(hi.x,p.x),max(hi.y,p.y),max(hi.z,p.z))}
        let center=SCNVector3((lo.x+hi.x)/2,(lo.y+hi.y)/2,(lo.z+hi.z)/2)
        let size=max(0.2,max(hi.x-lo.x,max(hi.y-lo.y,hi.z-lo.z)))
        let verts=SCNGeometrySource(vertices:points)
        var sources=[verts]
        let hasPhoto = mode == .surface && photoColors?.count == points.count
        if hasPhoto, let photoColors {
            let bytes = photoColors.withUnsafeBufferPointer { Data(buffer: $0) }
            sources.append(SCNGeometrySource(data: bytes, semantic: .color, vectorCount: points.count, usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: MemoryLayout<SIMD4<Float>>.stride))
        }
        var elements:[SCNGeometryElement]=[],materials:[SCNMaterial]=[]
        if model.isMesh && mode != .points {
            var groups:[UInt8:[UInt32]]=[:]
            var normals=Array(repeating:SIMD3<Float>(0,0,0),count:points.count)
            func pos(_ i:UInt32)->SIMD3<Float>{let p=points[Int(i)];return SIMD3<Float>(p.x,p.y,p.z)}
            for f in model.triangles {
                if hideCeiling && f.classification==3 {continue}
                groups[f.classification,default:[]].append(contentsOf:[f.a,f.b,f.c])
                let n=simd_cross(pos(f.b)-pos(f.a),pos(f.c)-pos(f.a));normals[Int(f.a)]+=n;normals[Int(f.b)]+=n;normals[Int(f.c)]+=n
            }
            sources.append(SCNGeometrySource(normals:normals.map{n in let v=simd_length_squared(n)>0.0000000001 ? simd_normalize(n):SIMD3<Float>(0,1,0);return SCNVector3(v.x,v.y,v.z)}))
            for code in groups.keys.sorted() {
                guard let indices=groups[code],!indices.isEmpty else{continue}
                let data=indices.withUnsafeBufferPointer{Data(buffer:$0)}
                elements.append(SCNGeometryElement(data:data,primitiveType:.triangles,primitiveCount:indices.count/3,bytesPerIndex:4))
                let m=SCNMaterial();m.diffuse.contents=hasPhoto ? UIColor.white : color(code);m.lightingModel = hasPhoto ? .constant : .blinn;m.isDoubleSided=true
                if mode == .wire {m.fillMode = .lines;m.lightingModel = .constant}
                materials.append(m)
            }
        } else {
            let step=max(1,(points.count-1)/180_000+1)
            let ids=Swift.stride(from:0,to:points.count,by:step).map{UInt32($0)}
            let element=SCNGeometryElement(data:ids.withUnsafeBufferPointer{Data(buffer:$0)},primitiveType:.point,primitiveCount:ids.count,bytesPerIndex:4)
            element.pointSize=0.012;element.minimumPointScreenSpaceRadius=1;element.maximumPointScreenSpaceRadius=3
            elements=[element]
            let m=SCNMaterial();m.diffuse.contents=UIColor(red:0.35,green:0.84,blue:0.94,alpha:1);m.lightingModel = .constant;materials=[m]
        }
        let geometry=SCNGeometry(sources:sources,elements:elements);geometry.materials=materials
        let mesh=SCNNode(geometry:geometry);mesh.categoryBitMask=1;mesh.isHidden = !showSurface;scene.rootNode.addChildNode(mesh)
        for b in boxes where !hideCeiling || b.classification != 3 {
            let g=SCNBox(width:CGFloat(b.size.x),height:CGFloat(b.size.y),length:CGFloat(b.size.z),chamferRadius:0)
            let m=SCNMaterial();m.diffuse.contents=color(b.classification);m.transparency=showSurface ? 0.45:1;m.isDoubleSided=true;g.materials=[m]
            let n=SCNNode(geometry:g);n.position=SCNVector3(Float(b.center.x),Float(b.center.y),Float(b.center.z));n.categoryBitMask=2;scene.rootNode.addChildNode(n)
        }
        let camera=SCNNode();camera.camera=SCNCamera();camera.camera?.zNear=0.01;camera.camera?.zFar=Double(size)*20
        if topDown {
            camera.camera?.usesOrthographicProjection = true
            camera.camera?.orthographicScale = Double(size)*1.3
            camera.position = SCNVector3(center.x, center.y+size*2, center.z+size*0.0001)
        } else {
            camera.position=SCNVector3(center.x+size*0.95,center.y+size*0.85,center.z+size*1.25)
        }
        camera.look(at:center);scene.rootNode.addChildNode(camera)
        let ambient=SCNNode();ambient.light=SCNLight();ambient.light?.type = .ambient;ambient.light?.intensity=650;scene.rootNode.addChildNode(ambient)
        let light=SCNNode();light.light=SCNLight();light.light?.type = .directional;light.light?.intensity=950;light.eulerAngles=SCNVector3(-0.8,0.6,0);scene.rootNode.addChildNode(light)
        view.scene=scene;view.pointOfView=camera;view.defaultCameraController.target=center
        if onPick != nil || onSurfacePick != nil {
            let tap=UITapGestureRecognizer(target:context.coordinator,action:#selector(Coordinator.pick(_:)))
            view.addGestureRecognizer(tap)
        }
        context.coordinator.updateMarkers(view,markers:markers)
        context.coordinator.updateLines(view, lines: markerLines)
        context.coordinator.updateGaps(view, gaps: gapPoints)
        return view
    }
    func updateUIView(_ uiView:SCNView,context:Context){
        context.coordinator.parent=self
        context.coordinator.updateMarkers(uiView,markers:markers)
        context.coordinator.updateLines(uiView, lines: markerLines)
        context.coordinator.updateGaps(uiView, gaps: gapPoints)
    }
    final class Coordinator:NSObject {
        var parent:ModelViewport
        var markerNodes:[SCNNode]=[]
        var lastMarkers:[Point]=[]
        var lineNodes: [SCNNode] = []
        var lastLineCoordinates: [[[Double]]] = []
        var lastGapCoordinates: [[Double]] = []
        var gapNode: SCNNode?
        init(_ parent:ModelViewport){self.parent=parent}
        @objc func pick(_ g:UITapGestureRecognizer){
            guard let view=g.view as? SCNView else{return}
            func pick(_ point: Point, normal: Point?) {
                parent.onPick?(point)
                parent.onSurfacePick?(point, normal)
            }
            let p=g.location(in:view)
            if parent.model.isMesh && parent.mode != .points {
                guard let hit=view.hitTest(p,options:[.categoryBitMask:1,.backFaceCulling:false]).first else{return}
                let q=hit.worldCoordinates,n=hit.worldNormal
                pick(Point(Double(q.x),Double(q.y),Double(q.z)),normal:Point(Double(n.x),Double(n.y),Double(n.z)).unit)
                return
            }
            let points=parent.model.vertices,step=max(1,(points.count-1)/30000+1)
            var best:Point?,distance:CGFloat=20,depth:Float=1
            for i in Swift.stride(from:0,to:points.count,by:step){let q=parent.model.yUp(points[i]),v=view.projectPoint(SCNVector3(Float(q.x),Float(q.y),Float(q.z)));guard v.z>=0,v.z<=1 else{continue};let d=hypot(CGFloat(v.x)-p.x,CGFloat(v.y)-p.y);if d<distance-0.5 || (abs(d-distance)<=0.5 && v.z<depth){best=q;distance=d;depth=v.z}}
            if let best { pick(best, normal: nil) }
        }
        func updateLines(_ view: SCNView, lines: [[Point]]) {
            let coordinates = lines.map { $0.map(\.components) }
            guard coordinates != lastLineCoordinates else { return }
            lastLineCoordinates = coordinates
            lineNodes.forEach { $0.removeFromParentNode() }
            lineNodes = []
            guard let root = view.scene?.rootNode else { return }
            for line in lines where line.count >= 2 {
                let points = line.map { SCNVector3(Float($0.x), Float($0.y), Float($0.z)) }
                let ids = (1..<line.count).flatMap { [UInt32($0-1), UInt32($0)] }
                let element = SCNGeometryElement(data: ids.withUnsafeBufferPointer { Data(buffer: $0) },
                                                 primitiveType: .line, primitiveCount: line.count-1, bytesPerIndex: 4)
                let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: points)], elements: [element])
                let material = SCNMaterial()
                material.diffuse.contents = UIColor.systemYellow
                material.lightingModel = .constant
                geometry.materials = [material]
                let node = SCNNode(geometry: geometry)
                node.categoryBitMask = 2
                root.addChildNode(node)
                lineNodes.append(node)
            }
        }
        func updateGaps(_ view: SCNView, gaps: [Point]) {
            let coordinates = gaps.map(\.components)
            guard coordinates != lastGapCoordinates else { return }
            lastGapCoordinates = coordinates
            gapNode?.removeFromParentNode()
            gapNode = nil
            guard !gaps.isEmpty, let root = view.scene?.rootNode else { return }
            let points = gaps.map { SCNVector3(Float($0.x), Float($0.y), Float($0.z)) }
            let ids = gaps.indices.map { UInt32($0) }
            let element = SCNGeometryElement(data: ids.withUnsafeBufferPointer { Data(buffer: $0) },
                                             primitiveType: .point, primitiveCount: gaps.count, bytesPerIndex: 4)
            element.minimumPointScreenSpaceRadius = 3
            element.maximumPointScreenSpaceRadius = 6
            element.pointSize = 0.025
            let model = SCNGeometry(sources: [SCNGeometrySource(vertices: points)], elements: [element])
            let material = SCNMaterial()
            material.diffuse.contents = UIColor.systemOrange
            material.lightingModel = .constant
            model.materials = [material]
            let node = SCNNode(geometry: model)
            node.categoryBitMask = 2
            root.addChildNode(node)
            gapNode = node
        }
        func updateMarkers(_ view:SCNView,markers:[Point]){
            if markers.count==lastMarkers.count && zip(markers,lastMarkers).allSatisfy({$0.0.x==$0.1.x && $0.0.y==$0.1.y && $0.0.z==$0.1.z}){return}
            lastMarkers=markers;markerNodes.forEach{$0.removeFromParentNode()};markerNodes=[]
            guard let root=view.scene?.rootNode else{return}
            for (i,p) in markers.enumerated(){let sphere=SCNSphere(radius:0.025);let m=SCNMaterial();m.diffuse.contents=i==0 ? UIColor.systemOrange:UIColor.systemGreen;m.lightingModel = .constant;sphere.materials=[m];let node=SCNNode(geometry:sphere);node.position=SCNVector3(Float(p.x),Float(p.y),Float(p.z));node.categoryBitMask=2;root.addChildNode(node);markerNodes.append(node)}
        }
    }
    private func color(_ c:UInt8)->UIColor {
        // ARMeshClassification raw values: none, wall, floor, ceiling, table, seat, window, door.
        switch c {
        case 1:return UIColor(red:0.73,green:0.81,blue:0.85,alpha:1)
        case 2:return UIColor(red:0.33,green:0.48,blue:0.52,alpha:1)
        case 3:return UIColor(red:0.73,green:0.76,blue:0.78,alpha:1)
        case 4:return UIColor(red:0.76,green:0.61,blue:0.42,alpha:1)
        case 5:return UIColor(red:0.45,green:0.65,blue:0.72,alpha:1)
        case 6:return UIColor(red:0.34,green:0.72,blue:0.91,alpha:1)
        case 7:return UIColor(red:0.66,green:0.56,blue:0.44,alpha:1)
        default:return UIColor(red:0.55,green:0.62,blue:0.67,alpha:1)
        }
    }
}
