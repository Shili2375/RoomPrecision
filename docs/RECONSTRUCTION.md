# 三维重建与验收

在工程中结束 LiDAR 扫描后，应用先提交原始网格、点云、逐帧相机姿态及采集记录，再用同一工程坐标启动重建。已有工程可打开“三维查看器”，在右上角菜单选择“重新处理本机扫描”。包含可用原始照片和深度的已有项目可以直接处理。

| 图层 | 实际载入的产物 |
| --- | --- |
| 实景 | 重建几何和同帧照片烘焙所得的 UV 图集。灰色表面表示缺少照片支持。 |
| 优化 | 经连接性检查、重复面清理、绕序调整和多帧深度微调的独立网格。有真实深度支持的局部边界可修复。 |
| 结构 | 保持观察边界的独立墙地平面、已识别的门窗与项目参数对象。自动包络作为待确认实例显示。 |
| 原始 | 保存的 ARKit 扫描，含可选分类诊断。 |
| 点云、校正 | 原有深度点云与外部量具约束预览。 |

模型工作台支持保持视角切换图层、旋转、缩放、平移、俯视、裁剪、测量及缺口检查。橙点包括开放边界和由结构拟合提示的缺少观测区。缺口需要补扫复核。实景范围按实际拍照、遮挡和图集支持度显示。

## 处理细节

- 只关联同一帧的照片、相机参数、深度与置信图。注册过的补扫通过子图刚体变换进入主坐标。曝光通过共同可见的观测区域估计，并对过大的增益设限。
- 网格清理筛去重复、退化和小孤立面。只有多帧测到其后方且无支持观测时，才将表面判为几何冲突。对强观测支持的稳定表面，局部法线方向修正限在 9 mm 内。此限制约束模型变动，真实测量误差需独立量具核对。
- 小边界先检查闭合、凸性与共面，再用多个视角的连续深度核对候选内部。大的缺口、遮挡后方、未知区域和未通过的补片保留开放。结构图层对有支持的局部墙地提取平面，沿观测边界保留拓扑。
- xatlas 为观测网格展开 UV。每个纹理样本按深度一致性、入射方向、距离和图像边界选择照片。在面边缘合用相邻面的视角，并在同一 UV 岛的边缘扩张纹理滤波区。真实颜色使用恒定照明材质显示。没有可用照片时仍可查看优化几何。[xatlas](https://github.com/jpcy/xatlas/tree/f700c7790aaa030e794b52ba7791a05c085faf0c)

## 外部 TSDF、回传与隐私

重建只在本机或用户自行运行的工作站进行。若要执行全局位姿图细化及 TSDF 体融合，在工程交付时选择包含照片，运行以下命令。

```sh
python -m pip install -r Offline/requirements-reconstruction.txt
python Offline/rebuild_surface.py RoomPrecision.rpscan RoomPrecision.rprecon
```

macOS/Linux 使用本地 `c++` 编译同一原生内核。Windows 指定用仓库的 C++ 代码构建的 DLL。示例使用 Zig C++。

```powershell
$native = "Sources/RoomReconstructionNative"
zig c++ -std=c++17 -O3 -DNDEBUG -DRPR_BUILD_DLL -DXA_MULTITHREADED=0 -shared -I "$native/include" "$native/Reconstruction.cpp" "$native/Geometry.cpp" "$native/Texture.cpp" "$native/vendor/xatlas.cpp" -o roomreconstruction.dll
python Offline/rebuild_surface.py RoomPrecision.rpscan RoomPrecision.rprecon --library roomreconstruction.dll
```

在同一工程的三维菜单选择“导入外部重建”，或在工程交付区导入模型文件。回传检查项目、扫描版本、坐标、原始工程包指纹与每个资产哈希。默认 TSDF 从选定主子图的原始高置信深度重建，并将 RGB 图集烘焙在该表面上。使用 `--surface survey --poses prior` 可在工作站复现手机上的观测网格处理。独立子图应先配准。

.rprecon 使用工程容器 v1，成果状态为 UNKNOWN，载荷包含优化 PLY、结构 PLY、RGBA PNG、六个 Float32 UV/三角面、照片覆盖掩码及追踪报告。GPT 的 .rpresult 几何验收仍使用独立流程。项目的重建缓存保存在本机，不随默认 .rpscan 导出照片或纹理。

外部 TSDF 回传包同时保存融合原面 `reconstruction/tsdf-master.ply` 和资源、偏差报告 `reconstruction/tsdf-report.json`。手机查看 `surface.ply`。超过 450,000 面时，先检查二次误差简化候选；双向采样最大距离超出 12 mm 时，再尝试沿已有网格边进行受限收缩，保留开放边界并检查相邻三角面方向。第二个候选须通过同样的面数和双向偏差检查。纹理内核保留通过检查的 TSDF 顶点、索引和顺序，保存端再次核对。现场扫描网格仍运行去重、多帧清理、局部修补和深度微调。未达到指定体素预算、预览偏差或照片图集要求时，工作站保留此前成功的回传包并返回失败原因。

本机 active.json 记录发布代次、来源摘要及逐资产 SHA-256。重开时校验原始几何、选定帧数据、注册变换、校准及派生文件。切换工程或请求停止后，正在进行的同步原生步骤可运行至返回，过时任务无法发布。检查点之前采用字符串索引的实验缓存需要重新处理或重新导入；原始工程与 v1 回传包仍可使用。

## 核验

真实数据验证使用 Apple 公开的 ARKitScenes 样本，分别渲染原始、优化、实景和结构图层。同一机位上的变化和遮挡效果可用于检查算法。iPhone 的渲染、处理耗时、姿态与照片朝向，以及用户原场景的空洞、家具轮廓与颜色仍须在真机验收。原始数据、图集和房间截图不纳入公开仓库。[Apple ARKitScenes](https://github.com/apple/ARKitScenes)
