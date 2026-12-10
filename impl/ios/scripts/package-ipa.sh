#!/usr/bin/env bash
# 打一个「未签名 .ipa」，交给 Windows 侧 Sideloadly / AltStore 用 Apple ID 重签安装。
#
# 为什么不需要证书：Sideloadly 会遍历 .app 内所有 Mach-O（含 Frameworks/*.framework）
# 用你的证书重签，所以这里必须产出完全未签名的产物。
#
# 用法（Mac 或 CI 的 macOS runner）：
#   bash scripts/package-ipa.sh                 # Release，输出 build/VLOCR-unsigned.ipa
#   CONFIGURATION=Debug bash scripts/package-ipa.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

CONFIGURATION="${CONFIGURATION:-Release}"
OUT="${OUT:-build}"
# DerivedData 固定落在仓库内（impl/ios/DerivedData，已 gitignore）：
#   · 路径稳定：不再由 Xcode 推导成 ~/Library/.../VLOCR-<hash>，CI 才能按固定路径缓存、复用增量
#   · 只影响「编译中间产物放哪」，不改变编译参数与产物内容
# 需要彻底重编时：DERIVED_DATA="$(mktemp -d)" bash scripts/package-ipa.sh
DERIVED_DATA="${DERIVED_DATA:-${ROOT}/DerivedData}"
ARCHIVE="${OUT}/VLOCR.xcarchive"
IPA="${OUT}/VLOCR-unsigned.ipa"

[ -d VLOCR.xcodeproj ] || { echo "缺少 VLOCR.xcodeproj：先跑 bash scripts/bootstrap.sh" >&2; exit 1; }

echo "==> 安全区静态守卫（全屏页不得手算 safeAreaInsets）"
bash "${ROOT}/scripts/check-safe-area.sh"

rm -rf "${ARCHIVE}" "${OUT}/Payload" "${IPA}"
mkdir -p "${OUT}"

echo "==> xcodebuild archive（未签名，${CONFIGURATION}）"
set -o pipefail
xcodebuild archive \
  -project VLOCR.xcodeproj \
  -scheme VLOCR \
  -configuration "${CONFIGURATION}" \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -archivePath "${ARCHIVE}" \
  -derivedDataPath "${DERIVED_DATA}" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  ONLY_ACTIVE_ARCH=NO \
  2>&1 | tee "${OUT}/xcodebuild.log" | tail -60

APP="${ARCHIVE}/Products/Applications/VLOCR.app"
[ -d "${APP}" ] || { echo "!! archive 里没有 VLOCR.app" >&2; exit 1; }

echo "==> 组装 Payload"
mkdir -p "${OUT}/Payload"
# ditto 保留符号链接与权限（framework 内部结构不能丢）
ditto "${APP}" "${OUT}/Payload/VLOCR.app"

# 官方 opencv2.framework 这类「版本化布局」在 .app 里是一串符号链接
# （opencv2 -> Versions/Current/opencv2，Versions/Current -> A）。installd 装机 stage 时
# 会把它解析成环，报 Code=62 "Too many levels of symbolic links"，整个 App 装不上。
# 打包前统一摊平（幂等；也覆盖手放进 Frameworks/ 或来自缓存的旧框架）。
echo "==> 摊平 framework 布局（去符号链接）"
bash "${ROOT}/scripts/flatten-frameworks.sh" "${OUT}/Payload"

echo "==> 校验产物"
# 摊平后仍有符号链接 = 装机必失败，提前拦住（Sideloadly 重签同样会踩）
LINKED="$(find "${OUT}/Payload" -type l -print)"
if [ -n "${LINKED}" ]; then
  echo "!! Payload 里仍有符号链接，iOS 安装器会以 Code=62 \"Too many levels of symbolic links\" 失败：" >&2
  echo "${LINKED}" >&2
  exit 1
fi

lipo -archs "${OUT}/Payload/VLOCR.app/VLOCR"
if [ -d "${OUT}/Payload/VLOCR.app/Frameworks" ]; then
  ls "${OUT}/Payload/VLOCR.app/Frameworks"

  # 动态框架若没被 embed，装到手机上会 dyld 崩溃，这里提前拦住
  if [ ! -d "${OUT}/Payload/VLOCR.app/Frameworks/llama.framework" ] && \
     [ -d "${ROOT}/Frameworks/llama.xcframework" ]; then
    echo "!! 工程引用了 llama.xcframework，但 .app 里没有 llama.framework（Embed 未生效）" >&2
    exit 1
  fi

  # 动态库型 xcframework（ONNX Runtime 的 GitHub 镜像就是这种）install_name 常带版本号
  # （@rpath/libonnxruntime.1.22.0.dylib），而嵌入的文件名可能是 libonnxruntime.dylib。
  # 名字对不上会在设备上 dyld 报 "Library not loaded"，这里按 install_name 补齐副本。
  FRAMEWORKS_DIR="${OUT}/Payload/VLOCR.app/Frameworks"

  # 摊平后的框架必须是平铺布局：Info.plist 在根下。缺它说明摊平异常（或框架本身残缺），
  # 到手机上会是签名/加载失败，这里提前拦住。
  for fw in "${FRAMEWORKS_DIR}"/*.framework; do
    [ -d "${fw}" ] || continue
    [ -f "${fw}/Info.plist" ] || {
      echo "!! $(basename "${fw}") 缺 Info.plist（摊平异常），装机/签名会失败" >&2
      exit 1
    }
  done

  for dylib in "${FRAMEWORKS_DIR}"/*.dylib; do
    [ -e "${dylib}" ] || continue
    install_name="$(otool -D "${dylib}" 2>/dev/null | tail -1)"
    [ -n "${install_name}" ] || continue
    case "${install_name}" in
      @rpath/*|@loader_path/*|@executable_path/*) ;;
      *) continue ;;
    esac
    wanted="$(basename "${install_name}")"
    if [ ! -e "${FRAMEWORKS_DIR}/${wanted}" ]; then
      echo "    补齐 ${wanted}（install_name 指向它，但嵌入的文件名是 $(basename "${dylib}")）"
      cp "${dylib}" "${FRAMEWORKS_DIR}/${wanted}"
    fi
  done
fi

echo "==> 打包 ipa"
( cd "${OUT}" && ditto -c -k --sequesterRsrc --keepParent Payload VLOCR-unsigned.ipa )

SIZE="$(du -h "${IPA}" | cut -f1)"
echo "==> 完成：${IPA}（${SIZE}，未签名）"
echo "    Windows 侧：Sideloadly 打开这个 ipa → 填 Apple ID → Start"
