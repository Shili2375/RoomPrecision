import SwiftUI
import UniformTypeIdentifiers
import RoomCore

@main struct RoomPrecisionApp: App {
    var body: some Scene { WindowGroup { SurveyView() } }
}
private struct TwinLaunch:Identifiable {let id=UUID();let source:SurfaceModel;let yaw:Double;let archive:RGBDArchive?;var restored:TwinDocument?=nil}
struct SurveyView: View {
    @State private var importing=false
    @State private var projectImport=false
    @State private var twinLaunch:TwinLaunch?
    @State private var scanning=false
    @State private var working=false
    @State private var up:UpAxis = .y
    @State private var autoYaw=true
    @State private var yaw="0"
    @State private var result:RoomResult?
    @State private var surface:SurfaceModel?
    @State private var repeated:RepeatSurvey?
    @State private var calibrationEnabled=false
    @AppStorage("calMeasuredNear") private var measuredNear=""
    @AppStorage("calReferenceNear") private var referenceNear=""
    @AppStorage("calMeasuredFar") private var measuredFar=""
    @AppStorage("calReferenceFar") private var referenceFar=""
    @State private var activeCalibration:DepthCalibration?
    @State private var resultCalibration:DepthCalibration?
    @State private var recordRGBD=true
    @State private var rgbdArchive:RGBDArchive?
    @State private var failure:String?
    @State private var refs=["","",""]
    @State private var files:[URL]=[]
    @State private var source="未选择文件"
    private let names=["方向 A","方向 B","层高"]
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment:.leading,spacing:20) {
                    Text("RoomPrecision / 04").font(.caption.monospaced()).foregroundStyle(.secondary)
                    Text("房间精密测绘").font(.largeTitle.bold())
                    Text("扫描真实空间，自动生成三维表面模型与结构尺寸。支持交互查看和导出。")
                        .foregroundStyle(.secondary)
                    if let surface {
                        Button {
                            let direction=result?.yawDegrees ?? 0
                            let angle=surface.up == .y ? direction : -direction
                            twinLaunch=TwinLaunch(source:surface,yaw:angle,archive:rgbdArchive)
                        } label: { Label("进入精密数字孪生工作台",systemImage:"cube.transparent").frame(maxWidth:.infinity).padding(12) }.buttonStyle(.borderedProminent).disabled(working)
                        ModelPanel(model:surface).id(surface.id)
                    }
                    Button {projectImport=true} label:{Label("打开孪生工程 (.rptwin)",systemImage:"folder").frame(maxWidth:.infinity)}.buttonStyle(.bordered).disabled(working)
                    if working {ProgressView("正在分析结构尺寸…")}
                    GroupBox("扫描设置") {
                        VStack(alignment:.leading,spacing:12) {
                            Picker("重力轴",selection:$up) { Text("Y 轴").tag(UpAxis.y); Text("Z 轴").tag(UpAxis.z) }.pickerStyle(.segmented)
                            Toggle("自动估计墙面方向",isOn:$autoYaw)
                            Toggle("记录 RGB-D 关键帧（电脑离线优化）",isOn:$recordRGBD)
                            if recordRGBD {Text("保存最多 90 帧房间照片、深度和位姿；仅本地保存，分享时注意隐私。") .font(.caption).foregroundStyle(.secondary)}
                            if !autoYaw { TextField("墙面方向（度）",text:$yaw).keyboardType(.numbersAndPunctuation).textFieldStyle(.roundedBorder) }
                            Text("坐标单位必须为米。Y / Z 轴依导出软件坐标系选择。") .font(.caption).foregroundStyle(.secondary)
                        }
                    }.disabled(working)
                    GroupBox("设备深度标定（可选）") {
                        VStack(alignment:.leading,spacing:8) {
                            Toggle("使用双点标定",isOn:$calibrationEnabled)
                            if calibrationEnabled {
                                Text("单位 mm。先关闭标定扫描平整目标，记录中心原始深度；使用独立参考测距，至少相隔 500 mm。标定数据不可作为验证数据。") .font(.caption)
                                TextField("近端原始深度",text:$measuredNear).keyboardType(.decimalPad)
                                TextField("近端参考距离",text:$referenceNear).keyboardType(.decimalPad)
                                TextField("远端原始深度",text:$measuredFar).keyboardType(.decimalPad)
                                TextField("远端参考距离",text:$referenceFar).keyboardType(.decimalPad)
                            }
                        }.textFieldStyle(.roundedBorder)
                    }.disabled(working)
                    Button { startScan() } label: { Label("直接 LiDAR 扫描",systemImage:"camera.viewfinder").frame(maxWidth:.infinity).padding(8) }.buttonStyle(.borderedProminent).disabled(working)
                    Button { importing=true } label: { Label("导入 1–8 份 PLY 并优化",systemImage:"square.and.arrow.down").frame(maxWidth:.infinity).padding(8) }.buttonStyle(.borderedProminent).disabled(working)
                    Text(source).font(.caption).foregroundStyle(.secondary)

                    if let failure { Text(failure).foregroundStyle(.red) }
                    if let r=result {
                        if let repeatResult=repeated {
                            GroupBox("重复扫描质量") {
                                VStack(alignment:.leading,spacing:6) {
                                    Text("接受 \(repeatResult.scans.count) 轮；配准 \(repeatResult.alignments.count) 轮；图约束 \(repeatResult.graphEdges) 条")
                                    if let rms=repeatResult.graphClosureRMSMM {Text("轮间图约束平移残差 \(rms,specifier:"%.2f") mm")}
                                    if repeatResult.scans.count>1 {Text("A/B/高重复极差："+repeatResult.spreadMM.map{String(format:"%.1f mm",$0)}.joined(separator:" / "))}
                                    ForEach(Array(repeatResult.alignments.enumerated()),id:\.offset) {p in Text("配准 \(p.offset+1) · 重叠 \(p.element.overlap*100,specifier:"%.0f")% · 初始 ICP RMSE \(p.element.rmseMM,specifier:"%.1f") mm")}
                                    ForEach(repeatResult.rejected,id:\.self) {Text($0).foregroundStyle(.orange)}
                                    Text("重复性与配准残差不是绝对精度。").foregroundStyle(.secondary)
                                }.font(.caption)
                            }
                        }
                        GroupBox("结构尺寸估计（非认证精度）") {
                            VStack(alignment:.leading,spacing:12) {
                                GeometryReader { g in
                                    let scale=max(0,min((g.size.width-32)/r.dimensionsMM[0],(g.size.height-32)/r.dimensionsMM[1]))
                                    Rectangle().fill(Color.teal.opacity(0.12)).overlay(Rectangle().stroke(Color.teal,lineWidth:2)).frame(width:r.dimensionsMM[0]*scale,height:r.dimensionsMM[1]*scale).frame(maxWidth:.infinity,maxHeight:.infinity)
                                }.frame(height:200)
                                ForEach(0..<3,id:\.self) { i in
                                    HStack { Text(names[i]); Spacer(); Text(String(format:"%.0f mm",r.dimensionsMM[i])).font(.title2.monospacedDigit().weight(.semibold)) }
                                }
                                Text("样本点：\(r.pointCount) · 方向：\(r.yawDegrees, specifier:"%.2f")°").font(.caption)
                            }
                        }
                        GroupBox("边界质量") {
                            VStack(alignment:.leading,spacing:8) {
                                ForEach(Array(r.faces.enumerated()),id:\.offset) { pair in
                                    let f=pair.element
                                    Text("面 \(pair.offset+1) · P95 \(f.p95ResidualMM,specifier:"%.1f") mm · 覆盖 \(f.coverage*100,specifier:"%.0f")%") .font(.caption.monospacedDigit())
                                }
                                ForEach(r.warnings,id:\.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        GroupBox("独立实测验证（可选）") {
                            VStack(alignment:.leading,spacing:8) {
                                Text("录入卷尺或激光测距仪的实测值，按 A/B/高对应。只计算偏差，不修改扫描结果。") .font(.caption)
                                ForEach(0..<3,id:\.self) { i in
                                    HStack { Text(names[i]); TextField("mm",text:$refs[i]).keyboardType(.decimalPad).textFieldStyle(.roundedBorder); if let e=r.validation(referenceMM:refs.map{Double($0)})[i] { Text(String(format:"%+.1f mm",e)).monospacedDigit().font(.caption) } }
                                }
                            }
                        }
                        Button("生成报告 / DXF / OBJ") { do { files=try export(r) } catch {failure=error.localizedDescription} }.buttonStyle(.bordered)
                        if !files.isEmpty { ShareLink(items:files) { Label("分享或存储报告",systemImage:"square.and.arrow.up") } }
                    }
                }.padding(20)
            }.navigationTitle("精密测绘").navigationBarTitleDisplayMode(.inline)
        }.sheet(item:$twinLaunch){launch in TwinWorkspace(source:launch.source,yaw:launch.yaw,archive:launch.archive,restored:launch.restored)}
        .fileImporter(isPresented:$projectImport,allowedContentTypes:[.item]){selection in
            switch selection{case .success(let url):openTwin(url);case .failure(let e):failure=e.localizedDescription}
        }
        .sheet(isPresented:$scanning) { LiveScanView(calibration:activeCalibration,recordRGBD:recordRGBD) { clouds,status,archive,mesh in processLive(clouds,status:status,archive:archive,mesh:mesh) } }.fileImporter(isPresented:$importing,allowedContentTypes:[.item],allowsMultipleSelection:true) { selection in
            switch selection {case .success(let urls): process(urls);case .failure(let error):failure=error.localizedDescription}
        }
    }
    private func openTwin(_ url:URL){
        working=true;failure=nil
        Task {
            do {
                let pair=try await Task.detached(priority:.userInitiated){
                    let access=url.startAccessingSecurityScopedResource();defer{if access{url.stopAccessingSecurityScopedResource()}}
                    let size=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
                    guard size>0,size<500_000_000 else{throw RoomError.invalid("工程文件太大或不可读")}
                    let d=try PropertyListDecoder().decode(TwinDocument.self,from:Data(contentsOf:url,options:.mappedIfSafe))
                    return (d,try d.model())
                }.value
                twinLaunch=TwinLaunch(source:pair.1,yaw:0,archive:nil,restored:pair.0)
            }catch{failure=error.localizedDescription}
            working=false
        }
    }
    private func startScan() {
        do {
            activeCalibration=nil
            if calibrationEnabled {
                guard let a=Double(measuredNear),let b=Double(referenceNear),let c=Double(measuredFar),let d=Double(referenceFar) else {throw RoomError.invalid("请填写四个标定数值")}
                activeCalibration=try DepthCalibration(measuredNearM:a/1000,referenceNearM:b/1000,measuredFarM:c/1000,referenceFarM:d/1000)
            }
            scanning=true
        } catch {failure=error.localizedDescription}
    }
    private func processLive(_ clouds:[[Point]],status:String,archive:RGBDArchive?,mesh:SurfaceModel?) {
        surface=mesh ?? clouds.first.flatMap {try? SurfaceModel(vertices:$0,triangles:[],note:"系统未返回表面网格；显示第一轮真实采集点云，不虚构表面。")}
        working=true;result=nil;repeated=nil;files=[];failure=nil;refs=["","",""];source="原生 LiDAR · \(status)";resultCalibration=activeCalibration;rgbdArchive=archive
        Task {
            do { let r=try await Task.detached(priority:.userInitiated) {try PrecisionSurvey.combine(clouds,up:.y)}.value;repeated=r;result=r.combined }
            catch {failure=error.localizedDescription}
            working=false
        }
    }
    private func process(_ urls:[URL]) {
        let selectedUp=up, selectedYaw=autoYaw ? nil : Double(yaw)
        if !autoYaw && selectedYaw==nil {failure="请输入有效的方向角度";return}
        surface=nil;working=true;result=nil;repeated=nil;files=[];failure=nil;refs=["","",""];source=urls.map(\.lastPathComponent).joined(separator:", ");resultCalibration=nil;rgbdArchive=nil
        Task {
            do {
                let clouds=try await Task.detached(priority:.userInitiated) {
                    guard (1...8).contains(urls.count) else {throw RoomError.invalid("请选择 1–8 份同坐标系点云")}
                    return try urls.map {url in let granted=url.startAccessingSecurityScopedResource();defer {if granted {url.stopAccessingSecurityScopedResource()}};return try PLY.load(url:url)}
                }.value
                surface=clouds.first.flatMap {try? SurfaceModel(vertices:$0,triangles:[],up:selectedUp,note:"导入点云预览（第一份 PLY）；不凭空补齐未测表面。")}
                let r=try await Task.detached(priority:.userInitiated) {try PrecisionSurvey.combine(clouds,up:selectedUp,yawDegrees:selectedYaw)}.value;repeated=r;result=r.combined
            } catch {failure=error.localizedDescription}
            working=false
        }
    }
    private func export(_ r:RoomResult)throws->[URL] {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        var entries:[(String,Data)]=[("report.json",try encoder.encode(r)),("dimensions.csv",Data(r.csv().utf8)),("floorplan.svg",Data(r.svg().utf8)),("room-envelope.dxf",Data(r.dxf().utf8)),("room-envelope.obj",Data(r.obj().utf8)),("validation_errors_mm.json",try encoder.encode(r.validation(referenceMM:refs.map{Double($0)})))]
        if let repeated {entries.append(("repeat_survey.json",try encoder.encode(repeated)))}
        if let rgbdArchive {entries.append(("rgbd-keyframes.json",try encoder.encode(rgbdArchive)))}
        if let resultCalibration {entries.append(("depth_calibration.json",try encoder.encode(resultCalibration)))}
        return try entries.map { name,data in let url=dir.appendingPathComponent(name);try data.write(to:url,options:.atomic);return url }
    }
}
