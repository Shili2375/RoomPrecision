# 0.6.0 真机试测版

本版构建号为 11，支持 iOS 16 及以上。现场深度扫描需要带 LiDAR 的受支持 iPhone 或 iPad。自动构建产物使用包标识 `com.roomprecision.survey`。CI 关闭代码签名，安装需要 Apple 开发签名。

## 安装

1. 在有 Xcode 的 Mac 上检出本次集成 PR 的提交。在工程目录安装 XcodeGen 并运行 `xcodegen generate`。
2. 打开生成的 `RoomPrecision.xcodeproj`，在 RoomPrecision 应用 target 的 Signing & Capabilities 选择自己的开发团队。若团队已占用包标识，改用该团队可签名的唯一标识。
3. 连接并信任设备，按设备提示启用开发者模式。在 Xcode 选择 RoomPrecision scheme 和已连接设备，运行。打开应用，授权相机，核对版本和构建号。另一种分发方式是在同一签名环境 Archive，按已有开发者账户可用的分发方式导出签名包。

## 从采集到成果

1. 新建现场工程，开启含照片的 LiDAR 采集。在同一房间绕家具、门框和遮挡处缓慢移动，保存扫描。先确认原始层可用，再观察重处理状态。记录无照片或缺结构时的提示。
2. 打开三维查看器。实景使用优化表面和逐面 UV、照片掩码、图集；优化显示同一表面的裸几何；结构显示拟合结构网格或标明来源的对象；原始读取采集网格或原始点云。固定机位依次切换四层，再旋转、缩放、剖切。选择可见面上的两个点，保存尺寸与来源，退出重开并核对。独立未配准子图和仅含候选对象的视图有选点限制。
3. 导出含照片的完整 `.rpscan`。工作站依照 [重建说明](RECONSTRUCTION.md) 生成 `.rprecon`，在同一工程导入、重开并核对成果 ID。已有样本先打开配对的 `.rpscan`，再导入成果。裁切 PLY/GLB 输出用于几何交换，照片回传使用 `.rprecon`。
4. 做工程建模时登记对象、参考面、量具、公差与独立复核尺寸。导出工程或脱敏摘要，按包内 AI_INSTRUCTIONS 和 schema 在外部 GPT 会话生成绑定工程、版本与清单指纹的 `model_plan.json`。用 `room_project.py model` 生成 `.rpresult`，再运行 `room_project.py verify` 从实际 GLB 重新求值。回到工程导入并分别查看现状、设计和验收行。支持的规则形体、螺钉安装包络及其限制见[工程说明](ENGINEERING.md)。

## 真机记录

| 操作 | 记录内容 |
| --- | --- |
| 启动、前后台和补扫 | 机型、iOS、权限、黑屏、首次相机图像、追踪恢复、补扫坐标与保存状态 |
| 固定机位切四层 | 原始照片及四张截图、图层、相机、裁剪范围、图集方向、接缝、遮挡、孔洞、家具细节 |
| 观察与测量 | 旋转缩放前后选点、剖切后的可见点、标注重开、独立量具、校正用与留作验收的尺寸、单位及不确定度 |
| 长扫描与取消 | 从结束采集到首个可用模型的时间、峰值内存、CPU、GPU、热状态、存储余量、取消至可继续操作的时间 |
| 异常与回传 | 旧工程、缺照片、错误指纹、成品文件损坏、处理时退出及重开；记录提示和上一个已保存代次 |

将录屏、Instruments 的 Time Profiler、Allocations 和 Metal 采样随设备及提交编号保存。绝对尺寸误差和跨应用工时比较使用同场景独立量具和重复扫描。[试验口径](research/precision_experiments.md)

## 在 Mac 复现跨语言测试

CI 在 Linux 生成合成工程和经独立程序验收的设计包，再由 iOS 模拟器直接导入和重开。手动运行这项测试前，安装 `Offline/requirements.txt`，执行以下命令后生成 Xcode 工程。

```sh
python3 Offline/synthetic_project.py output/engineering
python3 Offline/room_project.py model output/engineering/synthetic.rpscan output/engineering/model_plan.json output/engineering/design.rpresult
python3 Offline/room_project.py verify output/engineering/synthetic.rpscan output/engineering/design.rpresult
mkdir -p Tests/EngineeringFixture
cp output/engineering/synthetic.rpscan output/engineering/design.rpresult Tests/EngineeringFixture/
xcodegen generate
```
