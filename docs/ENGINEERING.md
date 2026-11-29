# RoomPrecision Pro 0.5 工程说明

## 现场工作流

新建本机工程，授权相机后开始 LiDAR 扫描。采集页支持实时取点、连续静态采样和显式高清补拍。iOS 17 及支持的设备使用一套 ARSession 驱动 RoomPlan 和 ARKit。iOS 16 或缺少 RoomPlan 数据时，使用 ARKit 分类网格、矩形拟合及人工确认。扫描间隔、质量门槛和融合方式记录在采集子图中。设备无 LiDAR 时可打开工程及成果。

扫描完成后可切换原始网格、点云、俯视和语义对象。橙色标记表示在拟合范围内缺少支持点的单元。补扫使用原始 ARWorldMap 尝试恢复坐标，并通过点云重叠、变换量及残差门槛。独立子图保留已提交的深度、照片和检查点。在空工程中可人工指定恢复的子图作为主坐标。

在相机或模型上选点后可记录尺寸、角度、区域、对象和照片。手工读数记录量具、用途及公差。轴向校正使用已绑定端点、明确轴向和记录的不确定度。静态多帧显示有效样本、极差和拟合质量。绝对不确定度需要独立现场证据。

## 模块与数据流

| 模块 | 主要源码 | 数据及边界 |
| --- | --- | --- |
| 同会话采集 | iOS/FieldCapture.swift | ARKit 深度、平滑深度、置信度、内外参、RGB、RoomPlan、网格与检查点 |
| 本地工程 | Sources/RoomCore/FieldStore.swift | 一路串行写入。逐帧目录提交。写入预算、回放、原子项目版本 |
| 测量 | RoomCore/FieldGeometry.swift、CaptureQuality.swift、Precision.swift | 点面交、静态平面、距离角度、选用的加权融合和坐标核验 |
| 三维与标注 | iOS/FieldProjectView.swift、FieldEditors.swift、ModelPanel.swift | 原始/派生图层、语义对象、独立子图、锚点、参考面和照片 |
| 工程交付 | RoomCore/RPContainer.swift、FieldWorkflow.swift、Offline/rp_package.py | 流式容器、逐文件 SHA-256、历史工程迁移、摘要 |
| 外部几何 | Offline/refine.py、rp_tsdf.py、rp_model.py | 光学与几何对齐候选、Open3D TSDF、声明式 GLB 执行器 |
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

把 scope 明确的工程包、schema 和 AI_INSTRUCTIONS 提供给 GPT，获取绑定同一 manifestHash 的计划。建模器允许规则空间和尺寸包络。安装包络的长度、直径、方向、偏移、数量由 GLB 三角面独立复算。螺纹和头型以及复杂物体需要额外 CAD 工作。严格计划不执行任意命令或加载外部资源。返回 PASS、FAIL、UNKNOWN，CLI 退出码分别为 0、2、3。需要 N/A 的工程应单独记录明确依据。

外部处理可对同一采集子图分别运行 prior、visual、geometry、joint。只有后两种添加点到面约束。原始帧和派生结果保存在各自目录。Open3D 使用经置信筛选的深度生成实际 TSDF 表面，输出观测网格草稿及预估容量记录。

~~~sh
python Offline/refine.py RoomPrecision.rpscan output/refined --mode joint
python -m pip install -r Offline/requirements-reconstruction.txt
python Offline/rp_tsdf.py RoomPrecision.rpscan output/tsdf --refined output/refined --voxel-mm 12 --budget-mib 256
~~~

## iPhone 安装

云端产物为 iPhoneOS Release IPA，包 ID 为 com.roomprecision.survey。安装到 iPhone 需要与设备和包 ID 匹配的 Apple 签名及描述文件。可在有开发签名的 Mac 上运行 xcodegen generate，打开 RoomPrecision.xcodeproj，选择签名团队及 iPhone，然后运行 RoomPrecision scheme。公开工作流保留 Swift、Python、iPhoneOS 构建及 IPA 完整性检查。
