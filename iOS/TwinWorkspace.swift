import SwiftUI
import UniformTypeIdentifiers
import RoomCore

struct TwinWorkspace:View {
    @Environment(\.dismiss) private var dismiss
    let source:SurfaceModel
    let yaw:Double
    let archive:RGBDArchive?
    var restored:TwinDocument? = nil
    @State private var raw:SurfaceModel?
    @State private var corrected:SurfaceModel?
    @State private var correction:TwinCorrection?
    @State private var measurements:[MeasuredSegment]=[]
    @State private var boxes:[TwinBox]=[]
    @State private var picked:[Point]=[]
    @State private var axis:TwinAxis = .x
    @State private var role:ReferenceRole = .calibration
    @State private var name=""
    @State private var distance=""
    @State private var sigma="3"
    @State private var mode=0
    @State private var hideCeiling=true
    @State private var revision=0
    @State private var busy=false
    @State private var error:String?
    @State private var urls:[URL]=[]
    @State private var editing:TwinBox?
    @State private var editMeasurement:MeasuredSegment?
    @State private var aiImport=false
    @State private var roomA=""
    @State private var roomB=""
    @State private var roomH=""
    var body:some View {
        NavigationStack{
            ScrollView{
                VStack(alignment:.leading,spacing:16){
                    Text("精密数字孪生").font(.largeTitle.bold())
                    Text("实景网格 · 实测约束 · 可编辑结构 · AI 数据交付").font(.caption).foregroundStyle(.secondary)
                    if busy{ProgressView("正在处理模型…")}
                    if let error{Text(error).font(.callout).foregroundStyle(.red)}
                    if let raw{
                        Picker("模型",selection:$mode){Text("实测标注").tag(0);Text("校正网格").tag(1);Text("参数对象").tag(2)}.pickerStyle(.segmented)
                        if mode==0{
                            ModelViewport(model:raw,mode:raw.isMesh ? .surface:.points,hideCeiling:hideCeiling,onPick:select,markers:picked).id("raw-\(hideCeiling)").frame(height:360).clipShape(RoundedRectangle(cornerRadius:20))
                        }else if mode==1,let corrected{
                            ModelViewport(model:corrected,mode:corrected.isMesh ? .surface:.points,hideCeiling:hideCeiling).id("corrected-\(revision)-\(hideCeiling)").frame(height:360).clipShape(RoundedRectangle(cornerRadius:20))
                        }else if mode==2{
                            ModelViewport(model:corrected ?? raw,mode:raw.isMesh ? .surface:.points,hideCeiling:hideCeiling,boxes:boxes,showSurface:false).id("objects-\(revision)-\(hideCeiling)").frame(height:360).clipShape(RoundedRectangle(cornerRadius:20))
                        }else{Text("先录入实测尺寸并运行校正。").padding()}
                        Toggle("隐藏已识别的天花板",isOn:$hideCeiling).font(.caption)
                        if mode==0{measureForm}
                        resultPanel
                        objectPanel
                        exportPanel
                    }
                }.padding()
            }.navigationTitle("数字孪生").navigationBarTitleDisplayMode(.inline)
            .toolbar{ToolbarItem(placement:.cancellationAction){Button("返回"){dismiss()}}}
            .task{if raw==nil{await prepare()}}
            .fileImporter(isPresented:$aiImport,allowedContentTypes:[.json]){selection in
                switch selection{case .success(let url):importAI(url);case .failure(let e):error=e.localizedDescription}
            }
            .sheet(item:$editing){box in TwinBoxEditor(box:box){new in
                if let i=boxes.firstIndex(where:{$0.id==new.id}){boxes[i]=new}else{boxes.append(new)}
                invalidateExport();revision+=1;editing=nil
            }}
            .sheet(item:$editMeasurement){s in SegmentEditor(segment:s){new in
                if let i=measurements.firstIndex(where:{$0.id==new.id}){measurements[i]=new}
                invalidateCorrection();editMeasurement=nil
            }}
        }
    }
    private var measureForm:some View{
        GroupBox("实测尺寸标注"){
            VStack(alignment:.leading,spacing:10){
                Text("旋转模型后轻点两个真实端点。选择激光测距方向（轴向距离，不是任意斜线距离）。橙色为起点，绿色为终点。点位准确性需人工确认。").font(.caption)
                HStack{Text("已选 \(picked.count)/2 点").monospacedDigit();Spacer();Button("清除"){picked=[]}.disabled(busy)}
                if picked.count==2{
                    Picker("测距方向",selection:$axis){ForEach(TwinAxis.allCases,id:\.self){Text($0.title).tag($0)}}.pickerStyle(.segmented)
                    Text("原始轴向距离 \(abs(axis.value(picked[1])-axis.value(picked[0]))*1000,specifier:"%.1f") mm").font(.caption.monospacedDigit())
                    TextField("名称（例如床宽）",text:$name).textFieldStyle(.roundedBorder)
                    HStack{TextField("实测 mm",text:$distance).keyboardType(.decimalPad);TextField("估计不确定度 mm",text:$sigma).keyboardType(.decimalPad)}.textFieldStyle(.roundedBorder)
                    Picker("用途",selection:$role){ForEach(ReferenceRole.allCases,id:\.self){Text($0.title).tag($0)}}.pickerStyle(.segmented)
                    Button("保存实测约束"){addMeasurement()}.buttonStyle(.borderedProminent).disabled(busy || measurements.count>=64)
                    Button("用两点创建独立对象包络"){
                        let a=correction?.consistent == true ? correction!.apply(picked[0]):picked[0],b=correction?.consistent == true ? correction!.apply(picked[1]):picked[1]
                        editing=TwinBox.between(a,b)
                    }.buttonStyle(.bordered).disabled(busy || boxes.count>=250)
                }
                DisclosureGroup("直接填写房间长宽高（无需选点）"){
                    VStack(alignment:.leading,spacing:8){
                        Text("基于当前对齐网格拟合六面，仅适用于完整矩形房间。单位 mm；不确定度使用上方设置或默认 3 mm。").font(.caption)
                        TextField("方向 A / X",text:$roomA).keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                        TextField("方向 B / Z",text:$roomB).keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                        TextField("层高 / Y",text:$roomH).keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                        Button("添加房间实测约束"){addRoom()}.buttonStyle(.bordered).disabled(busy)
                    }.padding(.top,8)
                }
                Text("不确定度应包括测距仪误差和模型选点误差。建议先录入墙面主尺寸，再录入局部尺寸，最后单独验证。").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
    private var resultPanel:some View{
        GroupBox("约束求解与误差报告"){
            VStack(alignment:.leading,spacing:10){
                if measurements.isEmpty{Text("暂无实测约束。").font(.caption).foregroundStyle(.secondary)}
                ForEach(measurements){s in
                    VStack(alignment:.leading,spacing:3){
                        HStack{
                            Text(s.name).font(.subheadline.bold());Spacer()
                            Button{editMeasurement=s}label:{Image(systemName:"pencil")}.buttonStyle(.borderless).disabled(busy)
                            Button(role:.destructive){measurements.removeAll{$0.id==s.id};invalidateCorrection()}label:{Image(systemName:"trash")}.buttonStyle(.borderless).disabled(busy)
                        }
                        Text("\(s.axis.title) · \(s.role.title) · 原始 \(s.rawMM,specifier:"%.1f") / 实测 \(s.referenceMM,specifier:"%.1f") mm").font(.caption)
                        if let c=correction?.checks.first(where:{$0.id==s.id}){
                            Text("校正后 \(c.correctedMM,specifier:"%.1f") mm · 偏差 \(c.residualMM,specifier:"%+.1f") mm").font(.caption.monospacedDigit()).foregroundStyle(c.inconsistent ? Color.red:Color.secondary)
                        }
                    }.padding(.vertical,4)
                }
                Button{solve()}label:{Label("求解实测约束并重建",systemImage:"ruler").frame(maxWidth:.infinity)}.buttonStyle(.borderedProminent).disabled(busy || measurements.isEmpty)
                if let correction{
                    Text(correction.consistent ? "校正约束一致（不等于真实精度已验证）":"校正约束冲突，禁止输出校正模型").font(.callout.bold()).foregroundStyle(correction.consistent ? Color.primary:Color.red)
                    ForEach(correction.warnings,id:\.self){Text($0).font(.caption).foregroundStyle(.secondary)}
                }
            }
        }
    }
    private var objectPanel:some View{
        GroupBox("独立参数对象"){
            VStack(alignment:.leading,spacing:10){
                Text("语义分类来自 ARKit。桌、座椅、门窗候选为估计包络，不是自动识别到的完整精细家具。每个对象可独立修改尺寸与位置。").font(.caption).foregroundStyle(.secondary)
                HStack{
                    Button("识别语义对象"){propose()}.buttonStyle(.bordered).disabled(busy || boxes.count>=250)
                    Button("拟合六面结构"){shell()}.buttonStyle(.bordered).disabled(busy || boxes.count>244)
                }
                Button("导入 AI 建模建议 JSON"){aiImport=true}.buttonStyle(.bordered).disabled(busy || boxes.count>=250)
                Button("手动添加对象"){editing=TwinBox(name:"新建对象",center:Point(0,0,0),size:Point(0.5,0.5,0.5))}.buttonStyle(.bordered).disabled(boxes.count>=250)
                if !boxes.isEmpty{Button("查看参数模型"){mode=2}.buttonStyle(.bordered)}
                ForEach(boxes){b in
                    HStack{
                        VStack(alignment:.leading,spacing:3){
                            Text(b.name).font(.subheadline.bold())
                            Text("\(Int((b.size.x*1000).rounded())) × \(Int((b.size.y*1000).rounded())) × \(Int((b.size.z*1000).rounded())) mm").font(.caption.monospacedDigit())
                            Text(b.measured ? "用户确认尺寸":"估计对象").font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button{editing=b}label:{Image(systemName:"slider.horizontal.3")}.buttonStyle(.borderless).disabled(busy)
                        Button(role:.destructive){boxes.removeAll{$0.id==b.id};revision+=1;invalidateExport()}label:{Image(systemName:"trash")}.buttonStyle(.borderless)
                    }.padding(.vertical,3)
                }
            }
        }
    }
    private var exportPanel:some View{
        GroupBox("保存与 AI 建模交付"){
            VStack(alignment:.leading,spacing:10){
                Text("输出可重开的工程、原始扫描、校正网格、独立 GLB 参数对象、实测约束与误差报告。启用了 RGB-D 采集时同时附照片、深度、内参与位姿。数据仅本地保存。").font(.caption)
                Button{export()}label:{Label("生成完整建模资料",systemImage:"square.and.arrow.down").frame(maxWidth:.infinity)}.buttonStyle(.borderedProminent).disabled(busy)
                if !urls.isEmpty{ShareLink(items:urls){Label("分享 / 保存文件",systemImage:"square.and.arrow.up")}.buttonStyle(.bordered)}
                Text("工程保存于本机 Documents，也可从首页“打开孪生工程”重新编辑。GLB 采用米制 Y-up。独立验证与估计区域保留来源标记。").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
    private func select(_ p:Point){guard !busy else{return};if picked.count>=2{picked=[]};picked.append(p);if picked.count==2{let a=picked[0],b=picked[1];axis=TwinAxis.allCases.max{abs($0.value(b)-$0.value(a))<abs($1.value(b)-$1.value(a))} ?? .x}}
    private func invalidateExport(){urls=[]}
    private func invalidateCorrection(){correction=nil;corrected=nil;revision+=1;invalidateExport();if mode==1{mode=0}}
    private func addMeasurement(){
        guard picked.count==2,let d=Double(distance),let s=Double(sigma)else{error="请输入有效毫米数值";return}
        let m=MeasuredSegment(name:name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ? "测量 \(measurements.count+1)":name,a:picked[0],b:picked[1],axis:axis,referenceMM:d,sigmaMM:s,role:role)
        do{_=try TwinSolver.solve([m]);measurements.append(m);picked=[];name="";distance="";error=nil;invalidateCorrection()}catch{self.error=error.localizedDescription}
    }
    @MainActor private func prepare()async{
        busy=true
        do{
            let m=source,angle=yaw
            raw=try await Task.detached(priority:.userInitiated){try TwinSolver.aligned(m,yawDegrees:angle)}.value
            if let restored{measurements=restored.measurements;boxes=restored.boxes}
        }catch{self.error=error.localizedDescription}
        busy=false
    }
    private func solve(){
        guard let raw else{return}
        busy=true;error=nil;invalidateCorrection()
        let ms=measurements
        Task{
            do{
                let pair=try await Task.detached(priority:.userInitiated){let c=try TwinSolver.solve(ms);let m=c.consistent && ms.contains{$0.role == .calibration} ? try c.corrected(raw):nil;return(c,m)}.value
                correction=pair.0;corrected=pair.1;revision+=1;if corrected != nil{mode=1}
                if !boxes.isEmpty{error="参数对象为独立编辑结果，重新校正不会自动改变其已确认尺寸和位置，请复核对象。"}
            }catch{self.error=error.localizedDescription}
            busy=false
        }
    }
    private func addRoom(){
        guard let raw else{return}
        let values=[roomA,roomB,roomH]
        guard values.allSatisfy({$0.isEmpty || Double($0) != nil}),let uncertainty=Double(sigma)else{error="请填写有效毫米数值";return}
        busy=true;error=nil
        Task{
            do{
                let added=try await Task.detached(priority:.userInitiated){
                    let points=raw.vertices,step=max(1,(points.count-1)/120000+1)
                    let sample=Swift.stride(from:0,to:points.count,by:step).map{points[$0]}
                    return try TwinObjects.roomMeasurements(RoomFit.fit(sample,up:.y,yawDegrees:0),valuesMM:values.map{Double($0)},sigmaMM:uncertainty)
                }.value
                let names=Set(added.map(\.name))
                let merged=measurements.filter{!names.contains($0.name)}+added
                guard merged.count<=64 else{throw RoomError.invalid("约束数量超限")}
                measurements=merged;invalidateCorrection()
            }catch{self.error=error.localizedDescription}
            busy=false
        }
    }
    private func importAI(_ url:URL){
        busy=true;error=nil
        Task{
            do{
                let items=try await Task.detached(priority:.userInitiated){
                    let granted=url.startAccessingSecurityScopedResource();defer{if granted{url.stopAccessingSecurityScopedResource()}}
                    guard (try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0)<2_000_000 else{throw RoomError.invalid("AI JSON 文件过大")}
                    return try JSONDecoder().decode(TwinProposalDocument.self,from:Data(contentsOf:url)).validated()
                }.value
                guard boxes.count+items.count<=250 else{throw RoomError.invalid("对象总数超限")}
                boxes.append(contentsOf:items);mode=2;revision+=1;invalidateExport()
            }catch{self.error=error.localizedDescription}
            busy=false
        }
    }
    private func propose(){
        guard let raw else{return};busy=true;error=nil
        let m=corrected ?? raw
        Task{
            let found=await Task.detached(priority:.userInitiated){TwinObjects.propose(m)}.value
            if found.isEmpty{error="未识别到足够语义网格；可以手动添加对象。"}
            else{boxes.append(contentsOf:found.prefix(250-boxes.count));mode=2;revision+=1;invalidateExport()}
            busy=false
        }
    }
    private func shell(){
        guard let raw else{return};busy=true;error=nil;let c=correction
        Task{
            do{
                let result=try await Task.detached(priority:.userInitiated){
                    let points=raw.vertices,step=max(1,(points.count-1)/120000+1)
                    let sample=Swift.stride(from:0,to:points.count,by:step).map{points[$0]}
                    let fit=try RoomFit.fit(sample,up:.y,yawDegrees:0)
                    let identity=try TwinSolver.solve([])
                    return try TwinObjects.shell(fit,correction:c?.consistent == true ? c!:identity)
                }.value
                boxes.removeAll{$0.provenance.hasPrefix("矩形结构拟合")}
                boxes.append(contentsOf:result.prefix(250-boxes.count));mode=2;revision+=1;invalidateExport()
            }catch{self.error=error.localizedDescription}
            busy=false
        }
    }
    private func export(){
        guard let raw else{return};busy=true;error=nil;urls=[]
        let ms=measurements,objects=boxes,rgbd=archive,storedRGBD=restored?.rgbdJSON,sourceYaw=restored?.sourceYawDegrees ?? yaw
        Task{
            do{
                urls=try await Task.detached(priority:.userInitiated){
                    let c=try TwinSolver.solve(ms)
                    let corrected = !ms.isEmpty && c.consistent && ms.contains{$0.role == .calibration} ? try c.corrected(raw):nil
                    let dir=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("RoomPrecision-"+UUID().uuidString,isDirectory:true)
                    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                    let enc=JSONEncoder();enc.outputFormatting=[.prettyPrinted,.sortedKeys]
                    let rgbdData=try rgbd.map{try enc.encode($0)} ?? storedRGBD
                    let doc=TwinDocument(model:raw,measurements:ms,boxes:objects,sourceYawDegrees:sourceYaw,rgbdJSON:rgbdData)
                    let project=PropertyListEncoder();project.outputFormat = .binary
                    var result:[URL]=[]
                    func write(_ filename:String,_ data:Data)throws{
                        let p=dir.appendingPathComponent(filename);try data.write(to:p,options:.atomic);result.append(p)
                    }
                    try write("room.rptwin",project.encode(doc))
                    try write("raw-aligned.ply",raw.ply())
                    try write("raw-aligned.glb",TwinGLB.encode(surface:raw,boxes:[]))
                    try write("measurements.json",enc.encode(ms));try write("correction-report.json",enc.encode(c));try write("editable-objects.json",enc.encode(objects))
                    if let corrected{try write("corrected-surface.glb",TwinGLB.encode(surface:corrected,boxes:[]));try write("corrected-surface.ply",corrected.ply())}
                    if !objects.isEmpty{try write("editable-objects.glb",TwinGLB.encode(surface:nil,boxes:objects))}
                    try write("alignment.json",enc.encode(["yawDegrees":sourceYaw]))
                    let template=TwinProposalDocument(objects:[])
                    try write("ai-proposal-template.json",enc.encode(template))
                    if let rgbdData{try write("rgbd-keyframes.json",rgbdData)}
                    let note="""
                    RoomPrecision AI 建模交付。单位：米，Y-up，X/Z 为房间水平轴。JSON 距离字段为毫米。
                    raw-aligned.ply/GLB 为原始扫描，已旋转到房间轴；corrected-surface 为实测约束校正网格（若有效）。
                    measurements.json 含校正/独立验证标签；不得用独立验证数据反向拟合后仍称独立验证。
                    editable-objects.json/GLB 含独立对象包络、中心、尺寸和来源；未知尺寸不得伪称实测。
                    RGB-D 相机位姿为原始 ARKit 坐标；不能直接对齐已旋转或变形的网格，需按 alignment.json 的 yawDegrees 逆旋转原始网格；校正网格应先在原始网格上采样颜色再按相同顶点索引迁移。
                    AI 任务：依据原始网格、实测约束和照片识别结构与家具；保留独立对象，按真实尺寸建模。
                    不得虚构遮挡面精度；保留未测区域和矛盾数据说明，输出可编辑模型及独立误差验证报告。
                    可返回 JSON { "version": 1, "objects": [ { "name": "桌", "classification": 4, "centerMM": [1000, 375, 500], "sizeMM": [1200, 750, 600] } ] }。此示例数字不是本房间实测值。分类 0其他/1墙/2地板/3天花板/4桌/5座椅/6窗/7门。所有建议导入后均标记为估计。
                    """
                    try write("AI-handoff.txt",Data(note.utf8));return result
                }.value
                if !ms.isEmpty && urls.allSatisfy({$0.lastPathComponent != "corrected-surface.glb"}){error="未生成校正网格：没有有效校正约束或约束冲突；原始数据和报告已保存。"}
            }catch{self.error=error.localizedDescription}
            busy=false
        }
    }
}

private struct TwinBoxEditor:View{
    @Environment(\.dismiss) private var dismiss
    @State var box:TwinBox
    var save:(TwinBox)->Void
    @State private var error:String?
    var body:some View{
        NavigationStack{
            Form{
                Section("对象"){
                    TextField("名称",text:$box.name)
                    Picker("分类",selection:$box.classification){ForEach(0..<8){i in Text(TwinObjects.label(UInt8(i))).tag(UInt8(i))}}
                    Toggle("已人工确认尺寸",isOn:$box.measured)
                }
                Section("尺寸（mm）"){
                    field("宽 / X",value:$box.size.x);field("高 / Y",value:$box.size.y);field("深 / Z",value:$box.size.z)
                }
                Section("中心坐标（mm）"){field("X",value:$box.center.x);field("Y",value:$box.center.y);field("Z",value:$box.center.z)}
                Section("来源"){Text(box.provenance).font(.caption)}
                if let error{Text(error).foregroundStyle(.red)}
            }.navigationTitle("编辑对象").toolbar{
                ToolbarItem(placement:.cancellationAction){Button("取消"){dismiss()}}
                ToolbarItem(placement:.confirmationAction){Button("保存"){do{try box.validate();save(box);dismiss()}catch{self.error=error.localizedDescription}}}
            }
        }
    }
    private func field(_ name:String,value:Binding<Double>)->some View{
        TextField(name,value:Binding(get:{value.wrappedValue*1000},set:{value.wrappedValue=$0/1000}),format:.number.precision(.fractionLength(0...2))).keyboardType(.numbersAndPunctuation)
    }
}
private struct SegmentEditor:View{
    @Environment(\.dismiss) private var dismiss
    @State var segment:MeasuredSegment
    var save:(MeasuredSegment)->Void
    @State private var error:String?
    var body:some View{
        NavigationStack{
            Form{
                TextField("名称",text:$segment.name)
                Picker("轴向",selection:$segment.axis){ForEach(TwinAxis.allCases,id:\.self){Text($0.title).tag($0)}}
                Picker("用途",selection:$segment.role){ForEach(ReferenceRole.allCases,id:\.self){Text($0.title).tag($0)}}
                TextField("真实距离 mm",value:$segment.referenceMM,format:.number).keyboardType(.decimalPad)
                TextField("不确定度 mm",value:$segment.sigmaMM,format:.number).keyboardType(.decimalPad)
                if let error{Text(error).foregroundStyle(.red)}
            }.navigationTitle("编辑测量").toolbar{
                ToolbarItem(placement:.cancellationAction){Button("取消"){dismiss()}}
                ToolbarItem(placement:.confirmationAction){Button("保存"){do{_=try TwinSolver.solve([segment]);save(segment);dismiss()}catch{self.error=error.localizedDescription}}}
            }
        }
    }
}
