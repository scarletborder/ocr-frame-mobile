#!/usr/bin/env bash
# 打一个「未签名 .ipa」，交给 Windows 侧 Sideloadly / AltStore 用 Apple ID 重签安装。
#
# 与 impl/ios/scripts/package-ipa.sh（SwiftUI 版）走完全相同的签名路线：
#   产物是未签名 ipa，签名与安装都在 Windows 用 Sideloadly 完成。
#
# 为什么不用 `flutter build ipa`：
#   `flutter build ipa` = xcodebuild archive + xcodebuild -exportArchive。
#   Flutter 在 exportArchive 阶段强制要求 Xcode target 选了 Development Team +
#   Provisioning Profile，即使传了 --no-codesign 也只跳过实际签名，不跳过这项校验，
#   于是报 "Building a deployable iOS app requires a selected Development Team"。
#   而 `flutter build ios --no-codesign` 只做 archive（不导出），不需要 Team。
#   这里就用它产出 Runner.app，再像 Swift 版一样手动组 Payload 打 zip 成 ipa。
#
# 用法（Mac 或 CI 的 macOS runner，需已 patch-ios-runner.rb 注入原生框架）：
#   bash scripts/package-ios-ipa.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

OUT="${ROOT}/build/ios"
IPA_DIR="${OUT}/ipa"
IPA_NAME="VLOCR-flutter-unsigned.ipa"
IPA="${IPA_DIR}/${IPA_NAME}"

echo "==> flutter build ios --release --no-codesign（只归档，不导出，不需要 Team）"
flutter build ios --release --no-codesign

# 找 Runner.app：flutter build ios 的产物可能在 iphoneos/，也可能只在 xcarchive 里。
APP=""
for candidate in \
  "${OUT}/iphoneos/Runner.app" \
  "${OUT}/archive/Runner.xcarchive/Products/Applications/Runner.app"; do
  if [ -d "${candidate}" ]; then
    APP="${candidate}"
    break
  fi
done
[ -n "${APP}" ] || { echo "!! 找不到 Runner.app（flutter build ios 未产出归档）" >&2; exit 1; }
echo "    Runner.app: ${APP}"

# 摊平 framework（去符号链接）：静态库型 OpenCV / 版本化布局的 framework 若不摊平，
# installd 在装机时会因符号链环报 Code=62。复用 Swift 版的摊平脚本，幂等。
FLATTEN="${ROOT}/../ios/scripts/flatten-frameworks.sh"
if [ -f "${FLATTEN}" ]; then
  echo "==> 摊平 .app 内 framework（去符号链接）"
  bash "${FLATTEN}" "${APP}"
fi

# 剔除缓存/历史签名，避免挡住 Sideloadly 重签。
find "${APP}" -name '_CodeSignature' -type d -prune -exec rm -rf {} + 2>/dev/null || true

echo "==> 组装 Payload"
rm -rf "${OUT}/Payload"
mkdir -p "${OUT}/Payload"
# ditto 保留符号链接与权限；framework 内部结构不能丢。
ditto "${APP}" "${OUT}/Payload/Runner.app"

# 兜底守卫：Payload 里若仍残留符号链接，装机必失败，提前拦住。
LINKED="$(find "${OUT}/Payload" -type l -print)"
if [ -n "${LINKED}" ]; then
  echo "!! Payload 里仍有符号链接，iOS 安装器会以 Code=62 失败：" >&2
  echo "${LINKED}" >&2
  exit 1
fi

echo "==> 校验主二进制架构"
lipo -archs "${OUT}/Payload/Runner.app/Runner"

echo "==> 打包 ipa（未签名）"
mkdir -p "${IPA_DIR}"
( cd "${OUT}" && ditto -c -k --sequesterRsrc --keepParent Payload "${IPA_NAME}" )

SIZE="$(du -h "${IPA}" | cut -f1)"
echo "==> 完成：${IPA}（${SIZE}，未签名）"
echo "    Windows 侧：Sideloadly 打开这个 ipa → 填 Apple ID → Start"
