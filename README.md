# 量尺扫描 LidarMeasure

iOS LiDAR 扫描建模辅助 App：给 3D 打印建模提供实测数据（首个对象 Intel U.2 硬盘笼外壳，后续咖啡色值仪外壳、NAS 机箱等）。
SwiftUI + ARKit，iOS 17+，仅 iPhone 竖屏。Bundle ID：`com.somno7852.lidarmeasure`。

## 功能

- **LiDAR 网格扫描**：ARKit 世界追踪 + sceneDepth + mesh reconstruction（带分类），实时线框叠加显示已扫覆盖；开始/暂停/继续/清空；顶部实时显示点数、面数、平面数、照片数。
- **平面检测**：水平面绿色、垂直面橙色半透明显示（顶部网格图标可开关），辅助判断桌面/墙面基准。
- **两点测距**：点「两点测距」后在已扫网格上点选两点，显示直线距离（mm，1 位小数），可命名保存多组。
- **包围盒尺寸**：暂停后自动计算整体轴对齐包围盒长宽高（mm）；「数据」页可用各轴比例滑杆手动选区域再算区域包围盒（避开桌面等环境面）。
- **照片组采集**：扫描中一键拍当前视角照片，随导出打包，供 Object Capture 或人工核对。
- **标定校验**：「数据」页点选一条测量，输入卡尺实测长度，显示误差百分比并记录。
- **会话本地保存**：保存/列表/载入/删除（Documents/Sessions）。
- **导出 ZIP**（系统分享菜单）：`mesh.stl`（二进制，毫米）、`mesh.obj`（毫米）、`mesh.ply`（二进制，毫米）、`measurements.json`（测量、包围盒、标定、时间、设备型号）、`photos/*.jpg`。

> 精度提醒：iPhone LiDAR 网格约 ±10mm。关键配合尺寸（螺丝孔位、卡扣）必须卡尺实测，用标定校验功能记录误差；扫描数据主要用于整体外形、包络和连接器位置核对。

## 编译（GitHub Actions，未签名 IPA）

和 eroast 相同模式：推到 GitHub 后 Actions 在 macos runner 上用 XcodeGen 生成工程、xcodebuild 编译未签名 App、打包 `.ipa` 并作为 artifact 上传。

```bash
cd ~/workspace/lidar-scan-app
git init
git add .
git commit -m "LidarMeasure v1.0"
# 在 GitHub 新建空仓库 lidar-scan-app 后：
git remote add origin git@github.com:somno7852/lidar-scan-app.git
git branch -M main
git push -u origin main
```

推送后到仓库 **Actions** 页看 `Build unsigned IPA` 运行，完成后在运行详情底部 **Artifacts** 下载 `LidarMeasure-unsigned-ipa`，解压得到 `LidarMeasure-unsigned.ipa`。也可手动触发：Actions 页选该 workflow → Run workflow。

本地有 Mac 时也可：`brew install xcodegen && xcodegen generate && open LidarMeasure.xcodeproj`。

## Sideloadly 自签安装

1. Mac/Windows 安装 Sideloadly，iPhone 用数据线连接并信任电脑。
2. 把 `LidarMeasure-unsigned.ipa` 拖进 Sideloadly，填 Apple ID，点 Start。
3. iPhone 上：设置 → 通用 → VPN 与设备管理 → 信任开发者证书。
4. 免费 Apple ID 签名有效期 7 天，过期重新自签即可（App 内会话数据在重装/覆盖安装时一般保留，重要数据及时导出 ZIP）。

## 扫描操作指南

1. 物体放桌面、光线均匀；打开 App 改会话名（如「U2笼子」），点「开始扫描」。
2. 手机距物体 0.3–1.5 米，缓慢绕行，青色线框覆盖各面；背板连接器面多停留几秒；顶部点数/面数持续增长即正常。
3. 关键视角点「拍照」留档（正/背/顶/底/左右各一张）。
4. 点「暂停」，看顶部包围盒；点「两点测距」量宽/高/深等关键边，逐个命名保存。
5. 卡尺量同一条边，在「数据」页做标定校验，记误差。
6. 「保存会话」留本地；「导出 ZIP」通过分享菜单发给 Pax（文件/微信/AirDrop 均可），附卡尺关键尺寸一起发。

## 工程结构

```
project.yml                     XcodeGen 工程定义
.github/workflows/build-ipa.yml Actions 编译未签名 IPA
LidarMeasure/
  LidarMeasureApp.swift         App 入口
  ContentView.swift             主界面 + 数据页 + 会话列表
  ARViewContainer.swift         ARSCNView 桥接 + 分享菜单
  ScanViewModel.swift           AR 会话/网格收集/测距/包围盒/拍照
  Models.swift                  数据模型
  Exporters.swift               STL/OBJ/PLY/JSON 导出 + ZIP 打包
  SessionManager.swift          本地会话存储与导出包生成
  Info.plist                    相机权限等
```
