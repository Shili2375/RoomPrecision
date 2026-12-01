# RoomPrecision Pro 0.6.0

现场 LiDAR 与摄影测量采集、项目恢复、手机三维核验、空间标注及离线独立验收工作台。工程入口支持 .rpscan 和 .rpresult，也可打开 PLY、.rptwin、CAD 报告及数字孪生工具。手机支持真三角面裁剪和模型导出，照片可通过本地 COLMAP 重建稀疏彩色点云。

- [现场操作、工程格式和安装](docs/ENGINEERING.md)
- [0.6.0 构建 11 安装、操作与真机验收清单](docs/DEVICE-TEST-0.6.0.md)
- [三维重建、照片纹理与真实数据验收](docs/RECONSTRUCTION.md)
- [验收矩阵、已知范围与开发清单](docs/ACCEPTANCE.md)
- [Polycam 对标证据](docs/research/polycam_findings.md)
- [产品功能对照矩阵](docs/research/product_matrix.md)
- [真机精度、消融和现场工时试验](docs/research/precision_experiments.md)
- [最新 macOS、Python 与 IPA 构建](https://github.com/Shili2375/RoomPrecision/actions/workflows/validate.yml)

以下保留 v0.4 基线与旧版工具说明。

# RoomPrecision 0.4 — 房间精密测绘研发版

独立 Swift / SwiftUI / ARKit 工程，兼容 RTAB-Map 的米制 PLY 文件，并附 Python RGB-D 离线视觉位姿优化器。**不是 RTAB-Map fork，也未宣称真机达到毫米级精度。** 目标是近似矩形房间的结构长宽高；不包括任意户型、门窗、家具的高精度表面重建。

## 已实现
- iOS 16+ 原生 LiDAR：高置信度、0.25–4 m、深度边缘剔除、重力对齐、相机内参和位姿反投影、12 mm 体素均值融合（非 TSDF）。每轮上限 350,000 个体素。
- 同一 ARKit 会话最多 8 轮重复扫描；每轮完成后保存点云并继续扫描。PLY 支持多选 1–8 份近似同坐标系点云，不支持任意独立坐标系全局配准。
- 重力约束 ICP：最近邻、85% 截尾、水平旋转和平移估计，检查重叠率、RMSE 和变换范围，不可靠扫描拒绝合并。大面积均匀平面/重复图案仍可能误配。
- 多轮位姿图：首轮锚定，加入首轮及相邻轮 ICP 约束，稳健加权迭代优化；图残差为平移一致性，不是绝对误差。此模块校正轮间刚体偏移，不修正单轮内部的非刚性漂移。
- 双点深度标定：在反投影前应用线性尺度和偏移修正，界面显示中心区域的原始深度。需要独立测距基准和正确的传感器光轴参考距离；未经实测标定效果未知。标定参数随报告导出，未对已融合 PLY 追溯校正。
- 方向细化、结构边界稳健拟合、六面覆盖和残差检查；独立尺寸验证、重复性极差、轮间配准质量报告。
- 可选 RGB-D 关键帧记录：JPEG（最长边约 960 px）、原始深度、置信度、内参、相机位姿，最多 90 帧（约每秒一帧，容量满后停止记录但不停止扫描）。照片可能含隐私，仅保存在本地导出文件，不自动上传。
- Python 离线视觉辅助：ORB 双向特征匹配、深度反投影、PnP RANSAC、近邻及非相邻闭环候选、带 ARKit 位姿先验的稀疏 6DoF 鲁棒最小二乘、点云重建。视觉约束缺失或优化失败时保留原位姿并报告。不是纯 RGB SfM、联合束调整或完整 SLAM 替代方案。
- JSON / CSV / SVG / DXF / OBJ 报告。DXF 毫米制结构线框，OBJ 米制 Z-up 矩形包络，不是原始表面模型。RGB-D JSON 可供离线处理。RTAB-Map 导出 PLY（ASCII 或二进制大小端）可导入。

## 构建（后续安装阶段）
Mac / Xcode：在本目录执行 `brew install xcodegen`（如果未安装），然后 `xcodegen generate` 和 `open RoomPrecision.xcodeproj`。选择签名 Team、连接 LiDAR 真机并 Run。GitHub Actions 包含 Swift、Python 和不签名的 iOS 构建检查配置，尚未在远程执行。当前 Linux 已执行 Swift 核心测试与 iOS 源码语法解析，没有 Apple SDK，未进行 iOS 类型检查、签名、IPA 或实机性能测试。

## 建议扫描流程
1. 清理遮挡，覆盖四面墙、地板和天花板，缓慢沿房间移动，回到起点。保持同一 ARKit 会话，建议 2–3 轮。每轮必须覆盖完整房间。系统追踪中断请重新扫描。
2. 需要标定时先关闭标定，静态垂直面测量两处距离（例如 1000、3000 mm）；记录中心区域原始深度的多次稳定读数中位数，参考距离应从光学测量基准起算；填写四个毫米值，启用标定后重新扫描。标定对室内不同材质和角度并非通用。不要将同一参考值用于独立验证。
3. 关注拒绝提示、六面覆盖率、重复极差和残差；这些指标只能判断一致性。低覆盖、家具遮挡、非正交房间、缺失墙面、系统性深度误差、漂移均可能产生错误结果。
4. 实地验证：用独立经过校验的测距仪测量 A/B/高、在多个位置重复测量。将独立参考值录入软件，不参与拟合。A/B 可能与习惯长宽相反，需按实际方向核对。验证数据、设备型号、系统版本、材质、距离、扫描轮数应一并记录。验收建议：至少 3 个房间，每房间 3 次独立扫描，记录绝对误差中位数/P95/最大值，不用平面残差代替误差。

## CLI（Linux/macOS，Swift 5.9+）
```sh
swift test
swift run -c release roomprecision Examples/synthetic-room.ply output y auto 4200,3400,2700
# 同坐标系重复点云：可追加最多七份 PLY，未知参考值填 ,, 
swift run -c release roomprecision first.ply output y auto ',,' second.ply third.ply
```

## RGB-D 离线极限模式（电脑端）
在手机扫描设置打开“记录 RGB-D 关键帧”，采集完成后导出报告，把 `rgbd-keyframes.json` 复制到电脑。在工程目录：
```sh
python -m venv .venv
# macOS/Linux: source .venv/bin/activate
# Windows PowerShell: .venv\Scripts\Activate.ps1
pip install -r Offline/requirements.txt
python Offline/refine.py rgbd-keyframes.json visual-output
# 可在 macOS/Linux 用 Swift CLI，或将 prior/refined.ply 分别导回手机做尺寸拟合
swift run -c release roomprecision visual-output/prior.ply visual-before y auto
swift run -c release roomprecision visual-output/refined.ply visual-after y auto
```
`visual-report.json` 报告视觉边数、非相邻边数、求解状态和加权残差。无视觉边时 `prior.ply` 与 `refined.ply` 等效；优化状态为 true 也不证明真实精度改善。对缺纹理墙、重复纹理、玻璃等环境可能失效。当前仅验证合成 RGB-D 数据，未验证 Apple 相机图像方向和深度对齐的真机表现。

## 验证和未完成项
详见 `TEST_RESULTS.txt`、`OFFLINE_TEST_RESULTS.txt` 和 `CLI_TEST_RESULTS.txt`。合成数据不是实测。仍待真机 SDK 编译及调试、真实房间标定和误差验收、相机 RGB-D 配准实测、内存/速度测试。尚未实现任意户型、门窗识别、TSDF 表面重建、纯 RGB 摄影测量联合束调整或 RTAB-Map 上游集成。当前为可验证的研发源码，而非生产级测绘仪或已发布应用。

云端仓库包含编译所需的源码与测试；原始分发包中的合成 PLY 示例和本地测试日志未随此次提交上传。请以 GitHub Actions 的本次测试与构建结果为准。

## v0.3 实测三维模型
- 原生 ARKit scene reconstruction（支持时启用 meshWithClassification），完成扫描前复制世界坐标下的 ARMeshAnchor 三角面。
- 结果页自动显示真实网格，支持旋转、缩放、全屏、线框、点云及隐藏已分类的天花板。无网格时显示实际点云；结构拟合失败不影响模型展示。
- 独立导出实测 OBJ 和二进制 PLY（Y-up，米），区别于旧版矩形结构包络。语义颜色仅用于预览，非真实纹理贴图。系统网格未应用自定义标定或轮间优化；容量上限 60 万顶点、100 万面，超限提示。
- 仍须实机验证模型完整性与性能。v0.2 云端编译已通过，v0.3 构建状态以 Actions 为准。

## v0.4 数字孪生工作台
1. 扫描并记录 RGB-D 关键帧（默认启用，可关闭；最多 90 帧，照片最长边 1600 像素）。扫描结束进入数字孪生工作台。
2. 在实测标注模式选择两端点、轴向投影距离、独立校正/验证角色及不确定度（含选点误差）。或录入 A/B/高，由完整矩形扫描六面拟合产生约束。分段轴向位移最小二乘带应变正则、限制局部斜率和最大位移；冲突约束禁止校正模型输出。未约束轴不修改。独立验证点不参与拟合。
3. 原始/校正/参数对象三种查看。ARKit 语义网格连通区域生成桌、椅、窗、门的候选包络；人工添加并分别编辑对象尺寸与中心坐标。矩形六面模型仅在覆盖充分时生成；20 mm 是展示厚度，不是测量值；不自动切门窗、任意曲面或旋转对象。重新校正后需核对独立对象。
4. 导出完整目录至本机 Documents，包含可重开的 .rptwin 工程、原始和校正 PLY/GLB、独立对象 GLB、实测 JSON、校正报告、坐标对齐参数、AI 提示说明、可选 RGB-D 数据。分享须用户主动执行。工程含室内照片，分享注意隐私。
5. 外部 AI 可以依据导出材料返回 version=1 的 JSON 对象建议（centerMM/sizeMM 三个数值，分类 0–7），在工作台导入、核对、编辑。不会把 AI 建议自动当作实测。没有接入付费大模型或自动远程上传。
6. 电脑端照片颜色融合：
```sh
pip install -r Offline/requirements.txt
python Offline/colorize.py path/to/exported-folder colored-output
```
按原始相机位姿、逆房间方向变换、深度可见性与置信度过滤、多视角线性颜色加权融合生成 colored-raw.glb/ply；若校正网格拓扑一致则生成 colored-corrected.glb/ply。未观测顶点中性灰，PLY 记录观测次数，报告覆盖率。此为逐顶点照片颜色，不是高清 UV 纹理或摄影测量细节重建。请在真实设备验证照片/深度方向对齐、内存和精度。

v0.4 自动化新增 Swift 校正、约束冲突、GLB、工程往返、语义对象、AI 数据验证测试和 Python 遮挡、颜色、旋转及 GLB 测试。远程 CI 状态以 Actions 为准。
