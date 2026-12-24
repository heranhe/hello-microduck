# 仓库维护约定

- **统一仓库维护**：手机 App（iOS / Android，Flutter 实现）统一维护和推送在当前 `hello-microduck` 仓库的 `mobile/` 目录，不再使用旧的独立 `heranhe/microduck-mobile` 仓库。
- **签名与隐私红线**：本机 iOS 签名文件 `mobile/ios/Flutter/Signing.xcconfig` 已通过 `mobile/.gitignore` 忽略。严禁将个人 Apple Team ID、设备 UDID、私钥、密码、Token 或本机绝对路径提交进仓库。
- **构建与校验要求**：修改 `README.md` 或 `scripts/package_local.py` 打包清单中的文件后，推送前必须运行 `python3 build.py` 并通过 `python3 scripts/package_local.py --check`，确保 `site/downloads/` 与源码一致（CI `.github/workflows/console.yml` 会强制校验）。
