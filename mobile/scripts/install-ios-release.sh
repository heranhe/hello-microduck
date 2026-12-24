#!/bin/bash
# 日常使用安装 AOT Release 包，避免 iOS 真机的 Debug 独立启动限制。
set -euo pipefail

if [[ $# -ne 1 || ( "$1" == -* && "$1" != "--build-only" ) ]]; then
  echo "用法: bash scripts/install-ios-release.sh <设备UDID|--build-only>" >&2
  exit 2
fi
target="$1"
project_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$project_dir"

flutter_bin="${FLUTTER_BIN:-}"
if [[ -z "$flutter_bin" ]]; then
  flutter_bin="$(command -v flutter || true)"
fi
if [[ -z "$flutter_bin" && -f ios/Flutter/Generated.xcconfig ]]; then
  sdk_root="$(sed -n 's/^FLUTTER_ROOT=//p' ios/Flutter/Generated.xcconfig | head -n 1)"
  if [[ -n "$sdk_root" ]]; then
    flutter_bin="$sdk_root/bin/flutter"
  fi
fi
if [[ ! -x "$flutter_bin" ]]; then
  echo "未找到 Flutter。请设置 FLUTTER_BIN=/path/to/flutter/bin/flutter。" >&2
  exit 1
fi

# 不复制扩展属性；将构建放在本机临时目录，避免云同步产生的 FinderInfo 阻碍签名。
staging_dir="$(mktemp -d /private/tmp/microduck-mobile-release.XXXXXX)"
rsync -rlt \
  --exclude='/build/' \
  --exclude='/.dart_tool/' \
  --exclude='/.git/' \
  --exclude='/ios/Flutter/ephemeral/' \
  --exclude='/ios/Flutter/Generated.xcconfig' \
  --exclude='/ios/Flutter/flutter_export_environment.sh' \
  --exclude='/ios/Runner.xcodeproj/xcuserdata/' \
  "$project_dir/" "$staging_dir/"
cd "$staging_dir"
echo "Release 构建目录: $staging_dir"
"$flutter_bin" build ios --release

app_path="$staging_dir/build/ios/iphoneos/Runner.app"
if [[ ! -f "$app_path/Frameworks/App.framework/App" ||
      -f "$app_path/Frameworks/App.framework/flutter_assets/kernel_blob.bin" ]]; then
  echo "未找到有效的 AOT 安装包，停止安装。" >&2
  exit 1
fi
bundle_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_path/Info.plist")"
if [[ "$bundle_id" != "com.heran.microduckApp" ]]; then
  echo "应用标识不符: $bundle_id，停止安装。" >&2
  exit 1
fi
codesign --verify --deep --strict "$app_path"
echo "Release 产物: $app_path"
# 保存压缩包到源码项目，避免系统清理临时目录后丢失安装产物。
archive_dir="$project_dir/build/releases"
mkdir -p "$archive_dir"
archive_path="$archive_dir/MicroDuck-iOS-Release.zip"
ditto --norsrc --noextattr -c -k --keepParent "$app_path" "$archive_path"
echo "Release 备份: $archive_path"
if [[ "$target" == "--build-only" ]]; then
  exit 0
fi

# flutter install 默认先卸载旧版；直接覆盖安装保留用户数据。
xcrun devicectl device install app --device "$target" "$app_path"
echo "Release 已安装。请从桌面打开 MicroDuck，退出后重新打开验收。"
