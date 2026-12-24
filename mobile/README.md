# MicroDuck Flutter App

当前手机 App 的主实现。界面、输入、原生 HTTP 和本地网格均由 Flutter / Dart 实现，不使用 WebView。本目录为 `hello-microduck` 仓库内统一的手机 App（iOS / Android）主源码目录；原独立仓库 `microduck-mobile` 已停用，后续改动均在本仓库维护与推送。

## 页面

- 控制：顶部状态 + 电量（`robot.health` 的 battery，固件按舵机总线电压换算）+ 3D 模型（跟随 `/stream` 推送的实时关节角，帧间平滑）+ 左下主控温度（`cpu_temp_c`）。动作条和「动作」面板读自机器人技能表（`/skills` → `robot.skills`），包括主控上导入的 `.onnx` 动作；面板里长按进入排序模式，顺序存在本机。中间按钮等同手柄 Start：卸力 → 站起（`robot.init`）→ 开始行走（`robot.enable`）→ 停止行走。行走 / 轮滑为两段式切换，切换前确认轮滑鞋。头部模式下可选摇杆幅度（小 / 中 / 大）。「卸力」每次弹窗确认。
- 标定：点「标定」→ 确认（会先卸力）→ 切到标定模式后才进入。3D 模型仰躺、头下垫书、侧视（头在左），可切换“实时 / 零位参考”；右腿 / 头部 / 左腿三个标签，点舵机或模型部件会高亮该舵机。「设为零位」按官方模型预填关节限位。「完成标定」确认后切回运动模式。
- 连接：扫描附近的 MicroDuck 并完成蓝牙配对后，点「进入机器人控制」。需要摇杆或标定时，可先设置 Wi-Fi 或手机热点，让手机和机器人在同一网络。直接输入局域网地址时，SSH 端口默认 `22`，可按机器人配置修改。
- 蓝牙模式主页：状态 / 电量（`robot.health`）、站起（`robot.init`）、启动 / 停用策略（`robot.enable`）、动作表与执行、重启舵机。固件规定不能走蓝牙的（摇杆、叫声、卸力、关机、行走 / 轮滑切换、标定）置灰并说明替代做法。
- 传感器：水平仪（IMU）、雷达（ToF 8×8）；摄像头小窗可放大查看 WebRTC 实时视频，每台机器的手机旋转角度单独记忆。

连接方式（直接兼容 kissqy/Microduck-kissqy 固件自带的通道，机器人上不需要部署任何东西）：

| 通道 | 固件服务 | 用途 |
|---|---|---|
| 蓝牙 | btd | 发现、配对、配网（含手机热点）、状态、站起 / 策略、动作 |
| WebRTC | mediad（ws://IP:8443，局域网不需外网） | 摇杆、3D 实时同步（robot.subscribe 20 Hz）、雷达、叫声、卸力、停止、关机、动作 |
| SSH（radxa@IP，同 kissqy 中控） | robotd unix socket + service.sh | 标定（busStatus / busCommand）、切换运动 / 标定模式（sudo）、行走 / 轮滑切换 |

蓝牙配对后若手机能连到机器人 IP，会自动再连 WebRTC，全部功能解锁；只有蓝牙时按固件规定置灰。SSH 密码只在第一次标定或切换时询问，只存在内存里。`gateway/` 是旧的自建网关，App 已不再使用。

演示数据有明确标识。

## R3 V360

- 通过局域网连上 V360 后，「控制」页提供自由探索、激光追踪和停止自主行为。启动追光前按原有流程启用行走并站稳；界面显示相机帧、光点和地面定位状态。固件报告抱起时，App 显示迈步暂停。
- 在已有「行走 / 轮滑」切换入口继续使用原确认流程，自主行为结束后可换轮滑。
- 打开任意传感器卡片，点传感器面板中的「M4」。通过带主机指纹校验的 SSH 读取 D1–D7 状态；补光写入使用固件的 `robot.flashlight`，读取到头部 IMU 帧时显示头部姿态和六轴数据。
- 雷达只把具有有效状态码且有目标的分区作为距离。旧固件省略目标数时仍可读取其状态码和距离。
- V360 以下固件继续使用原有连接和操控流程。手机视频画面可按 90° 旋转，主板像素标定由 Hello 摄像头页面保存。

## iPhone 日常使用：安装 Release

> 部署前必读：[docs/iOS真机部署注意事项.md](docs/iOS真机部署注意事项.md)

若从桌面打开显示 “In iOS 14+, debug mode Flutter apps can only be launched…” ，
说明手机安装的是 Debug 包。日常使用需重新构建并覆盖安装 Release 包：

```bash
xcrun devicectl list devices
bash scripts/install-ios-release.sh <设备UDID>
```

暂时不连接手机时，可先生成已签名的 Release 产物：

```bash
bash scripts/install-ios-release.sh --build-only
# 根据脚本输出的实际路径，稍后覆盖安装：
xcrun devicectl device install app --device <设备UDID> <Release产物路径>
```

脚本始终使用 `--release`，检查 AOT 产物、应用标识和签名。构建在
`/private/tmp/microduck-mobile-release.*` 进行，避免 Documents 云同步目录
附加 Finder 元数据导致签名失败；源码仍以当前项目为准。
脚本还会保存 `build/releases/MicroDuck-iOS-Release.zip`。临时产物被清理后，
可将压缩包解压到 `/private/tmp`，再用 `devicectl` 安装其中的 `Runner.app`。
Flutter 不在 PATH 时，可设置 `FLUTTER_BIN=/path/to/flutter/bin/flutter`；
脚本也会尝试复用 `ios/Flutter/Generated.xcconfig` 中的 SDK 路径。

覆盖安装保留同一应用的数据。开发签名的有效期取决于描述文件，Release 不延长签名有效期。
安装后退出 App，再从桌面打开；断开 Mac 后重试，确认正常进入主界面。

## 开发

```bash
flutter pub get
flutter test
flutter run
```

`flutter run` 默认会重新安装 Debug 包。调试结束后，重新执行上述 Release 安装脚本恢复日常版本。

最初开发使用 Flutter stable 3.47.9；当前生成配置使用 3.50.0。
2026-11-21 恢复的 SDK 位于 `/private/tmp/microduck-flutter-3.50.0`，使用方式：

```bash
FLUTTER_BIN=/private/tmp/microduck-flutter-3.50.0/bin/flutter bash scripts/install-ios-release.sh --build-only
```

这是临时 SDK，可能被系统清理；长期使用建议将 Flutter 安装到自己的开发工具目录。

iOS 工程：`ios/Runner.xcworkspace`。Android 工程：`android/`。Bundle ID 为 `com.heran.microduckApp`，与迁移前版本及官方协议版不同。

本机 Documents 目录为构建产物附加扩展属性，会导致 Flutter.framework 模拟器签名失败；本次将相同源码同步到 `/private/tmp/microduck-flutter-analysis` 构建，产物位于该目录 `build/ios/iphonesimulator/Runner.app`。中文路径还触发当前 Dart LSP 的初始化解析问题，静态分析也在该临时副本执行。临时副本不是源码主目录。

## 本地模型

`tool/convert_model.py` 把 `tool/microduck.glb` + `tool/web_kinematics.json` 导出为：

- `assets/robot.mesh`：零位姿态的三角形（二次误差减面，绕序统一为法向朝外）；颜色字段高 8 位记录所属部件和“该舵机外壳驱动哪个关节”。
- `assets/robot_joints.json`：每个部件的父子关系、关节支点与转轴，以及展示用站姿。

App 运行时做正运动学摆姿，用纯 Dart 的深度缓冲光栅化渲染（逐像素比较远近，不再有画家算法的穿模），点选也按像素精确命中。再生成：

```bash
uv run --python 3.12 --with trimesh --with numpy --with networkx --with scipy --with fast-simplification python tool/convert_model.py
```

## 验证范围

- 已验证 360×640、375×667、390×844 三种逻辑屏幕尺寸，完整方向按钮首屏可见。
- 单元测试覆盖松手/过期反馈、原生 HTTP 认证与会话序号、分组舵机与切换清空目标。
- iOS 模拟器已成功编译运行。Android 尚无 SDK/Java，未生成 APK；真实机器人和两端真机尚未验收。
- iOS 仅允许必要局域网访问。Android release 保留系统 HTTPS 默认策略；现有 HTTP 网关正式发布前需配置可信 TLS，或明确限定机器人域名的网络安全规则。
- Flutter 首版尚未恢复旧页面的 IMU 历史曲线、原始 JSON 查看功能；实时数值、ToF、标定、运动控制已迁移。
