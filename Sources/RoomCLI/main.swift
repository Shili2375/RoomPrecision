import Foundation
import RoomCore
let args=CommandLine.arguments
func run() throws {
    guard args.count>=3 else {throw RoomError.invalid("用法: roomprecision input.ply output_dir [y|z] [yaw_degrees|auto] [length_mm,width_mm,height_mm] [additional.ply ...]")}
    guard let up=UpAxis(rawValue:args.count>3 ? args[3]:"y") else {throw RoomError.invalid("重力轴必须是 y 或 z")}
    let yaw:Double? = args.count>4 ? Double(args[4]) : nil
    if args.count>4 && args[4] != "auto" && yaw == nil {throw RoomError.invalid("方向角无效")}
    let input=URL(fileURLWithPath:args[1]), out=URL(fileURLWithPath:args[2],isDirectory:true)
    let additional=args.count>6 ? Array(args.dropFirst(6)).map{URL(fileURLWithPath:$0)}:[]
    let survey=try PrecisionSurvey.combine(try ([input]+additional).map{try PLY.load(url:$0)},up:up,yawDegrees:yaw)
    let result=survey.combined
    try FileManager.default.createDirectory(at:out,withIntermediateDirectories:true)
    let encoder=JSONEncoder();encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
    try encoder.encode(result).write(to:out.appendingPathComponent("report.json"),options:.atomic)
    try result.csv().write(to:out.appendingPathComponent("dimensions.csv"),atomically:true,encoding:.utf8)
    try encoder.encode(survey).write(to:out.appendingPathComponent("repeat_survey.json"),options:.atomic)
    try result.dxf().write(to:out.appendingPathComponent("room-envelope.dxf"),atomically:true,encoding:.utf8)
    try result.obj().write(to:out.appendingPathComponent("room-envelope.obj"),atomically:true,encoding:.utf8)
    try result.svg().write(to:out.appendingPathComponent("floorplan.svg"),atomically:true,encoding:.utf8)
    if args.count>5 {let refs=args[5].split(separator:",",omittingEmptySubsequences:false).map{Double($0)};guard refs.count==3 else {throw RoomError.invalid("验证尺寸需要三个逗号分隔值，未知可留空")};try encoder.encode(result.validation(referenceMM:refs)).write(to:out.appendingPathComponent("validation_errors_mm.json"))}
    print(result.csv());for warning in result.warnings {print("警告：\(warning)")}
}
do {try run()} catch {fputs("错误：\(error.localizedDescription)\n",stderr);exit(1)}
