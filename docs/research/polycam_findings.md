# Polycam 7.0.10 对标证据

本次参考包是用户提供的 Polycam 7.0.10，构建号 658。Windows 端使用 Python 只读检查 ZIP 目录、Info.plist、Mach-O 加载命令、符号表及编译资源元数据。主程序是 arm64，Info.plist 的最低系统版本为 iOS 18。参考包与取证摘要保存在仓库外。

A 代表公开文档或直接可核查的静态观察。B 代表由多项线索支持的推断。C 代表有待运行或现场测量的假设。

| 主题 | 证据和解释 | RoomPrecision 独立实现与状态 |
| --- | --- | --- |
| 一次走动的采集架构 | A。主程序链接 ARKit、RoomPlan、AVFoundation、CoreMotion。方法表有场景深度、平滑深度、置信图和会话帧接口。公开 Space Mode 说明一趟采集生成多种预览。B。至少有多源相机流水线，具体跨模式配置未知。 | FieldCapture.swift 运行同一 ARSession。分开记录深度、平滑深度、置信度及相机参数。A02–A04 的 SDK 编译已验证，设备采集组合待测。 |
| 关键帧和测量质量 | A。原始数据文档列出图像清晰度、角速度、光轴中心深度等元数据。静态方法表出现对应的帧质量接口。B。图像质量参与某些选帧流程，触发阈值未知。 | CaptureQuality.swift 以运动和稀疏亮度样本决定常规拍照是否适宜。深度录制保持独立。FieldGeometry.swift 提供静态多帧平面拟合。F05 具备消融开关及相应的合成测试。 |
| 定位、吸附与回路 | A。加载命令及符号确认 ARKit 提供的世界地图、网格、射线与追踪接口存在。静态元数据有重定位、平面/角点吸附及空间配准线索。C。运行时何时触发闭环、使用哪种位姿图及各模式误差均待测。 | FieldWorkflow.swift 用重定位和保守几何门槛补扫。refine.py 复用视觉约束并增加有秩检查的点到面候选。合成回归覆盖多面通过、单平面拒绝。A06、A07、F05。 |
| 三维重建和内存 | A。主程序有已定义的 Open3D TSDF 提取符号，并链接 Metal、MetalKit 和 MetalPerformanceShaders。存在已编译 GPU 资源和网格简化的静态线索。公开模式说明体素尺寸与简化对速度的取舍。B。TSDF 和加速构建至少存在于某些路径，具体模式与设备的运行分支未知。 | rp_tsdf.py 使用公开 Open3D v0.19 API 处理验证过的 RoomPrecision 帧。写入前估算体素块预算。保留原始观测，输出带 UNKNOWN 精度状态的观测表面。A03、A05、F05。 |
| 结构与对象 | A。主程序链接 CoreML、Vision、RoomPlan，包中有多个编译模型目录。公开场景模式支持建筑结构与现场平面图。C。模型权重、类别精度及运行管线的分工未知。 | FieldScene.swift 接通 Apple RoomPlan 和 ARKit 分类候选。对象确认、稳定 ID 和参考面保存在现场工程。A05、A09、A11。 |
| 精度与原始导入 | A。官方文档说明逐帧相机参数、深度图、置信图和网格对齐数据。文档示例不足以确定深度比例、位姿变换方向和时间单位。C。真实用户导出能否一键转换有待样本和独立基准核对。 | reference_import.py 先检安全性，再接受显式转码配置，保留原包 SHA-256。合成通过，生产兼容性 UNKNOWN。benchmark.py 分开计算纯手机和量具约束结果。F02–F05。 |

功能基准采用一次主扫描、清晰质量反馈、模型直接交互和定量工时测量。现阶段优先测量深度权重的消融收益，以及真实补扫是否减少返工。测量是否达到厘米或毫米级、是否优于 Polycam，以及实际现场耗时，均需要同条件的真机试验。

公开来源见 [Polycam LiDAR Space Mode](https://learn.poly.cam/hc/en-us/articles/36655587097620-How-to-Use-Space-Mode-with-LiDAR-enabled-devices)、[Polycam Raw Data Export](https://learn.poly.cam/hc/en-us/articles/38276871185044-How-to-Extract-Raw-Data-and-What-Is-Included)、[Apple RoomPlan 同会话说明](https://developer.apple.com/videos/play/wwdc2023/10192/) 和 [Open3D RGB-D Integration](https://www.open3d.org/docs/latest/tutorial/pipelines/rgbd_integration.html)。
