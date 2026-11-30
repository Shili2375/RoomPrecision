# Polycam 7.0.10 技术对标证据

参考包为用户提供的 arm64 iOS 应用，构建号 658，应用清单要求 iOS 18。分析在 Windows 对本地包只读执行。LIEF 1.0.0 解析 Mach-O 加载命令、段、函数起点、导入及 Objective-C 元数据。Capstone 5.0.7 解码 ARM64 指令，将 `ADRP`、载入 `x1` 和选择器重定位解析到 Objective-C 分发跳板，再追踪调用方 `BL` 及其所在函数。对所选公开 API 得到 431 个直接调用点。原始包、指令和本地取证结果保存在仓库外。

A 表示可直接核查的行为或调用。A-文档与 A-二进制分别标出事实来源。B 表示分析推断。C 表示当前未知。统计基于 246,418 个编译器记录的函数起点及 10,527 个可解析的选择器跳板。直接调用计数只覆盖所选接口，间接分发、内联和远程执行会影响覆盖。

| 流程 | A 可核查证据 | B 推断与 C 未知 | 对 RoomPrecision 的实际影响 |
| --- | --- | --- | --- |
| 模块与运行时 | 二进制有 Swift 元数据、Objective-C 分发跳板及 C++ Open3D 符号。主程序导入 ARKit、RoomPlan、AVFoundation、CoreMotion、Metal、Vision 和 Core ML。应用还包含 Hermes 相关组件。 | C。无法仅由编译产物把所有页面或业务层归属到具体语言，也无法恢复原始模块边界。 | 采集、现场工程和外部重建保持独立，使用可以在测试中验证的数据协议连接。 |
| 会话与空间定位 | 二进制。同一函数内直接出现设置会话委托、初始世界地图、场景重建、帧语义及启动会话的调用。全包检得 11 处启动、4 处初始世界地图、4 处帧语义和 5 处场景重建直接调用。文档描述 LiDAR Space 一次采集产生多种几何视图。 | B。存在能以世界地图初始化的深度或网格会话路径。C。各模式启动参数、RoomPlan 与辅助相机的并发关系、失败规则和闭环策略。 | 先让预览和传感器各自就绪，采集阶段使用同一主会话。补扫可载入世界地图，须通过几何门槛才合并。 |
| RGB-D 帧输入 | 二进制。同一函数直接读时间戳、RGB、场景深度、平滑深度、深度图和置信图。另外的函数读相机内参、位姿及图像分辨率。确认有 AVFoundation 委托和启动调用。文档列出原始照片、逐帧相机参数、陀螺或清晰度指标。 | B。存在按相机会话帧关联的 RGB-D 流和辅助相机路径。C。缓存、时钟偏差、选片阈值、相机切换条件和真实同步误差。 | 手动补拍和常规关键帧保留实际来源、时间戳和各自内参。照片模式用位移、视角、运动和曝光控制选帧，并记录同帧位姿。 |
| 深度到表面 | 二进制。有已定义的 Open3D 体积积分和表面提取符号。所筛查的直接调用图没有把这些符号绑定到某个已知模式。文档描述几何细节与简化档位。 | B。Open3D TSDF 能力编入应用。C。运行时选择、置信权重、消隐修补、纹理图集、内存预算及 CPU/GPU 算法分工。 | 使用公开 Open3D API 实现可独立运行的 TSDF，配合明确的体素预算、置信筛选及原始数据。手机保留实时采样反馈，外部生成可核查草稿。 |
| GPU 与渲染 | 二进制。确认调用 Metal 命令队列、计算编码器、线程组调度，另有渲染编码、片元纹理绑定及画面提交调用。应用含 3 个编译 Metal 库。 | B。存在计算和渲染两类 GPU 路径。C。无法从这些调用将特定内核归入深度融合、网格计算或纹理映射。 | 预览在独立渲染视图显示实际 ARFrame，并对正忙的渲染通道限流。扫描写盘与外部计算独立。 |
| 结构与对象 | 文档说明 LiDAR 空间可生成结构模型和二维户型图。二进制含 RoomPlan、Vision 和 Core ML 导入，包内识别到 6 个已编译模型目录。 | C。无法确认各模型用途、类别准确率、触发时机及与 RoomPlan 的分工。 | 同会话 RoomPlan 可选，ARKit 分类提供候选。现场确认后保存对象 ID 和参考面。 |
| 三维交互与量测 | 文档公开视图、裁剪、测距、路径、面积和自动尺寸的产品入口。二进制确认存在射线查询及求交相关调用。 | B。部分交互使用几何或空间射线。C。各测量工具的缓存、吸附与误差模型。厂商精度描述有待同条件复测。 | 独立编写剖面裁剪、坐标检查、正视和俯视工具，实际计算距离、面积与角度，保留来源和量具读数。 |
| 原始数据、云端和产品内效果 | 文档说明受模式与订阅影响的格式及开发者原始导出。公开照片流程包括照片预审、传统摄影测量和 Gaussian Splats。 | C。真实 RAW ZIP 未到手。深度比例、朝向和时钟须从真实样例验证。远端算法、环境配置与效果均待测。 | 只接收显式转换配置。照片以本地 COLMAP 生成稀疏草稿，保留原始单位或报告与 ARKit 轨迹的对齐，真实绝对误差保持未知。 |

相关公开资料见 [Polycam LiDAR Space](https://learn.poly.cam/hc/en-us/articles/36655587097620-How-to-Use-Space-Mode-with-LiDAR-enabled-devices)、[Polycam Object Mode](https://learn.poly.cam/hc/en-us/articles/27425185907348-How-to-Use-Object-Mode)、[原始数据导出](https://learn.poly.cam/hc/en-us/articles/38276871185044-How-to-Extract-Raw-Data-and-What-Is-Included)、[Apple RoomPlan 自定义 ARSession](https://developer.apple.com/videos/play/wwdc2023/10192/)、[Open3D RGB-D Integration](https://www.open3d.org/docs/latest/tutorial/pipelines/rgbd_integration.html) 和 [COLMAP Python 接口](https://github.com/colmap/colmap/blob/main/python/README.md)。

[功能对照矩阵](product_matrix.md) 记录入口、实现状态、验收和待办。算法参数与产品效果以 [配对真机试验](precision_experiments.md) 核验。
