# RoomPrecision Pro 0.5.4 工程说明

## 现场工作流

打开工程的“开始采集”，按需选择空间、近物或摄影测量照片。相机画面在写入工程前启动，采集前依次检查相机帧、追踪和所选传感器。相机已送帧而预览迟迟未绘制时，应用会保留同一 ARSession 并自动切换到软件预览。出现黑屏可使用“重试相机”或分享相机诊断。诊断包含应用与系统版本、权限、当前配置、是否切换软件预览和就绪状态。照片模式要求支持 AR 世界追踪，可在无 LiDAR 的设备记录 JPEG、内参和相机位姿。近物模式只让两米内高置信观测进入现场点云，并保留完整原始深度。

采集页支持实时取点、连续静态采样及显式高清补拍。iOS 17 及支持的设备可以在就绪的同一 ARSession 上选择启用 RoomPlan。iOS 16 或缺少 RoomPlan 数据时，使用 ARKit 分类网格、矩形拟合及人工确认。俯视格显示实际观测过的深度单元，整体未知区域留待检查。采集子图记录配置、采样间隔及融合方式。

扫描完成后可切换原始网格、点云、俯视和语义对象。橙色标记表示在拟合范围内缺少支持点的单元。通过“全屏检查与裁剪”可读坐标、三轴截取、调整水平朝向并分享派生 PLY / GLB。剖切从原始几何派生，保留真实切线和开放边界，导出文件包含当前几何。补扫使用原始 ARWorldMap 尝试恢复坐标，并通过点云重叠、变换量及残差门槛。独立子图保留已提交的深度、照片和检查点。在空工程中可人工指定恢复的子图作为主坐标。

在相机或模型上选点后可记录直线、水平和垂直尺寸、多点路径、角度、平面多边形区域、对象和照片。手工读数记录量具、用途及公差。轴向校正使用已绑定端点、明确轴向和记录的不确定度。静态多帧显示有效样本、极差和拟合质量。绝对不确定度需要独立现场证据。

## 模块与数据流

| 模块 | 主要源码 | 数据及边界 |
| --- | --- | --- |
| 同会话采集 | iOS/FieldCapture.swift | ARKit 深度、平滑深度、置信度、内外参、RGB、RoomPlan、网格与检查点 |
| 本地工程 | Sources/RoomCore/FieldStore.swift | 一路串行写入。逐帧目录提交。写入预算、回放、原子项目版本 |
| 测量 | RoomCore/FieldGeometry.swift、CaptureQuality.swift、Precision.swift | 点面交、静态平面、距离角度、选用的加权融合和坐标核验 |
| 三维与标注 | iOS/FieldProjectView.swift、FieldEditors.swift、ModelPanel.swift | 原始/派生图层、语义对象、独立子图、锚点、参考面和照片 |
| 工程交付 | RoomCore/RPContainer.swift、FieldWorkflow.swift、Offline/rp_package.py | 流式容器、逐文件 SHA-256、历史工程迁移、摘要 |
| 外部几何 | Offline/refine.py、rp_tsdf.py、photo_reconstruct.py、rp_model.py | 光学与几何对齐候选、Open3D TSDF、COLMAP 照片草稿、声明式 GLB 执行器 |
| 几何验收 | Offline/rp_geometry.py、rp_verify.py、iOS/FieldResult.swift | 读取真实 GLB 三角面、物体变换和绑定。核对成果与本机导出哈希 |

## 容器与坐标

.rpscan 和 .rpresult 使用同一未压缩 v1 容器。文件头是 8 字节 ASCII 魔数 RPSCAN1 加换行，再接 UInt64 小端清单长度、UTF-8 清单和清单顺序的连续文件内容。文件边界由各条目字节数决定。清单最多 8 MiB，文件最多 50,000 项，单项最多 8 GiB，载荷总计最多 32 GiB。清单自身的 SHA-256 按内嵌原始字节计算。每个载荷都有路径、字节数、哈希、媒体类型及角色。不存在的证据写入 missing 清单。路径仅用便携 ASCII 组件，拒绝穿越、保留设备名、重复路径及目录/文件冲突。

几何为右手米制 Y-up。X/Z 为水平轴，量具距离用毫米，角度用度。4×4 变换按列主序保存。相机为 ARKit +Y 向上、−Z 向前，图像像素原点在左上。坐标变换未知时保存空值。导出至手机重开的工程保留 field/project.json。旧 .rptwin 的历史约束保留为待确认。第三方项目保存厂商、来源版本、原包哈希、转换配置哈希、显式坐标来源和验证状态。

| 路径 | 内容 |
| --- | --- |
| capture/frames.jsonl | 子图 ID、帧 ID、AR 时间、内外参、分辨率、采样质量及实际文件路径 |
| capture/submaps/ID/frames | 单次提交的 JPEG、深度 Float32 LE、置信度 UInt8、可用的独立平滑深度及元数据 |
| capture/submaps/ID/mesh_chunks | 不覆写的检查点，保存实测分类三角面、融合点云或同会话结构 |
| geometry | 派生预览与结构拟合。原始帧仍是验证和重建依据 |
| measurements | 原始估计、独立量具读数、用途、参考面及公差 |
| annotations | 空间锚点、设计指令及明确选出的附件 |
| objects | 稳定对象 ID、候选/确认状态和六个独立世界轴参考面 |
| quality | 拟合支持度、疑似缺口及现场人工检查 |
| model / review | 成果包中的 as-built、designed、绑定、计划、未知项和独立验收 |

完整工程导出默认排除 JPEG 与附件。摘要排除原始几何、帧、附件和自由文本注释，保留建模所需的坐标与数值。按手机端生成的包 SHA 保存成果对应关系。此前导出的不同快照具有独立清单哈希。

## 离线验证与重建

在仓库根目录运行以下命令。合成检查覆盖 4200 × 3400 × 2700 mm 房间、1200 × 600 mm 桌面、750 mm 台高与两个参考边的 20/30 mm 紧固件偏移。

~~~sh
python -m pip install -r Offline/requirements.txt
python Offline/synthetic_project.py output/synthetic
python Offline/room_project.py check output/synthetic/synthetic.rpscan
python Offline/room_project.py model output/synthetic/synthetic.rpscan output/synthetic/model_plan.json output/synthetic/result.rpresult
python Offline/room_project.py verify output/synthetic/synthetic.rpscan output/synthetic/result.rpresult
python -m unittest discover -v -s Offline -p 'test_*.py'
~~~

将验收范围明确的工程包、schema 和 AI_INSTRUCTIONS 提供给 GPT，获取绑定同一 manifestHash 的计划。建模器支持规则空间、尺寸包络、已确认对象的平移或移除。安装包络的长度、直径、方向、偏移、数量由 GLB 三角面独立复算。螺纹、头型及复杂物体需要额外 CAD 适配。返回 PASS、FAIL、UNKNOWN，CLI 退出码分别为 0、2、3。需要 N/A 的工程应单独记录明确依据。

外部处理可对同一采集子图分别运行 prior、visual、geometry、joint。只有后两种添加点到面约束。原始帧和派生结果保存在各自目录。Open3D 使用经置信筛选的深度生成实际 TSDF 表面，输出观测网格草稿及预估容量记录。

~~~sh
python Offline/refine.py RoomPrecision.rpscan output/refined --mode joint
python -m pip install -r Offline/requirements-reconstruction.txt
python Offline/rp_tsdf.py RoomPrecision.rpscan output/tsdf --refined output/refined --voxel-mm 12 --budget-mib 256
~~~

要比较新旧视觉约束，可在新输出目录重新运行 `refine.py --mode joint --subpixel`。该模式从 ORB 对应开始做亚像素光流细化，要求往返轨迹一致，且 3D 反投影周围有连续有效的深度。报告记录视觉边数量和模式。亚像素选项保持显式启用，供同一工程做消融。[OpenCV 光流接口](https://docs.opencv.org/4.x/dc/d6b/group__video__track.html)

可向 TSDF 命令加入 `--preview-triangles 12000 --preview-max-mm 12` 生成独立预览网格。在新的输出目录中保留 `observed-tsdf.glb`，当候选满足面数和双向采样偏差限额时额外写 `tsdf-preview.glb`。报告分别提供两方向的 P95 和最大采样距离。这些值反映几何简化变动，真实绝对测量精度仍需量具核对。[Open3D 网格简化](https://www.open3d.org/docs/0.19.0/tutorial/geometry/mesh.html)

对于照片工程，导出时明确勾选照片。每次离线运行使用新建输出目录，并从单一子图提取完整校验过的图像与相机参数。

~~~sh
python -m pip install -r Offline/requirements-photogrammetry.txt
python Offline/photo_reconstruct.py RoomPrecision.rpscan output/photo
~~~

COLMAP 用有重叠的照片估算相机及稀疏彩色点。输出包含 `photo-sparse.ply` 和 `photo-report.json`。报告记录注册张数、点数、单位与对齐状态。只有相机中心达到覆盖及残差门槛时，才用保存的 ARKit 轨迹将草稿对齐到该子图的坐标和尺度。未通过时保留 COLMAP 模型单位。两种结果的绝对精度都由独立量具核验。可加 `--prepare-only` 只提取素材。

## iPhone 安装

云端产物为 iPhoneOS Release IPA，包 ID 为 com.roomprecision.survey。安装到 iPhone 需要与设备和包 ID 匹配的 Apple 签名及描述文件。可在有开发签名的 Mac 上运行 xcodegen generate，打开 RoomPrecision.xcodeproj，选择签名团队及 iPhone，然后运行 RoomPrecision scheme。公开工作流保留 Swift、Python、iPhoneOS 构建及 IPA 完整性检查。
