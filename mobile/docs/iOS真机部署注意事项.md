# iOS 真机部署注意事项

> 每次把 App 部署到 iPhone 前后都看一遍。

## 核心规则

**手机上日常使用的必须是 Release 包，不能是 Debug 包。**

Debug 包从桌面打开会黑屏，并显示：

```
In iOS 14+, debug mode Flutter apps can only be launched from Flutter tooling,
IDEs with Flutter plugins or from Xcode.
```

### 原因

- Debug 包靠 JIT（即时编译）运行 Dart 代码，这是热重载能用的前提。
- iOS 14 起，只有调试器连着时 App 才能开启 JIT。
- 所以 Debug 包只能从 `flutter run`、Xcode ▶ 或 IDE 启动，断开电脑后从桌面打不开。
- Release 包提前编译成机器码（AOT），不需要调试器，可以随时从桌面打开。

这跟开发者账号无关。付费账号签名的 Debug 包一样会出现这个提示。

## 哪些操作会把手机上的包换成 Debug

| 操作 | 装上去的版本 |
| --- | --- |
| `flutter run`（不加参数） | Debug ⚠️ |
| Xcode ▶ Run（Scheme 默认 Debug） | Debug ⚠️ |
| IDE 里点运行或调试 | Debug ⚠️ |
| `flutter run --release` | Release ✅ |
| `scripts/install-ios-release.sh` | Release ✅ |

**调试完一定要重新装 Release 包，再把手机交给别人或拿去日常使用。**

## 标准做法：装 Release 包

1. 用 USB 连上手机（或连同一个 Wi-Fi），解锁手机。
2. 查设备 UDID：

   ```bash
   xcrun devicectl list devices
   ```

   找 `physical` 且状态是 `connected` 的那一行。记下它的 UDID（下文用 `<设备UDID>` 表示）。

3. 在 `microduck-mobile/flutter_app` 目录运行：

   ```bash
   FLUTTER_BIN=<flutter SDK 路径>/bin/flutter bash scripts/install-ios-release.sh <设备UDID>
   ```

   整个过程大约 2–3 分钟。最后一行显示 `Release 已安装` 就是成功了。

4. **验收**：断开电脑，在手机上彻底退出 App，从桌面重新打开，确认能进入主界面。

### 脚本帮你做了什么

- 把源码复制到 `/private/tmp/microduck-mobile-release.*` 再构建。Documents 目录会被云同步，同步加上的 Finder 扩展属性会导致签名失败。
- 构建时固定用 `--release`。
- 检查 `App.framework/App` 存在、`kernel_blob.bin` 不存在，以此确认是 AOT 包。`kernel_blob.bin` 只有 Debug 包才有。
- 核对 Bundle ID 是 `com.heran.microduckApp`，并校验签名。
- 用 `devicectl` 覆盖安装，App 里的数据都会保留。
- 备份一份到 `build/releases/MicroDuck-iOS-Release.zip`。

## 其他常见坑

- **`flutter` 命令找不到**：Flutter 不在 PATH 里。用上面命令里的 `FLUTTER_BIN=...` 指定路径。`/private/tmp/microduck-flutter-3.50.0` 下的临时 SDK 可能被系统清理掉，优先用 `~/.local/share/flutter/sdk-3.50.0`。
- **签名失败，提示 `resource fork, Finder information...`**：直接在 Documents 目录里构建就会这样。改用脚本构建。
- **不要用 `flutter install` 装**：它会先卸载旧版本，App 里的数据会全部丢失。
- **签名过期**：付费开发者账号的描述文件通常一年有效。过期后 App 会闪退或提示"无法验证"，重新跑一遍安装脚本就行。
- **手机没出现在设备列表里**：先解锁手机，并在手机上点"信任此电脑"。第一次装还需要在手机上打开 **设置 → 隐私与安全性 → 开发者模式**。

## 可选：让调试版和日常版共存

如果经常调试，可以给 Debug 配置单独设一个 Bundle ID，比如 `com.heran.microduckApp.dev`。这样手机上会同时有两个 App，调试时不会覆盖日常版。代价是两个 App 的数据不共享，蓝牙、网络等权限也要各授权一次。目前尚未启用。
