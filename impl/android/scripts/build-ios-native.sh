#!/usr/bin/env bash
# 为 Flutter iOS 外壳构建共享核心静态库（impl/shard → libvlcore.a）。
#
# Flutter 的 Dart FFI 在 iOS 上走 `DynamicLibrary.process()`，所以核心不能做成
# dylib：直接把 impl/shard 编成静态库，由 Runner 链接时用 `-force_load`
# 整包拉进主可执行文件，`vlcore_*` 符号就能被 dlsym(RTLD_DEFAULT) 找到。
#
# 依赖（由 ios-flutter-ipa.yml / impl/ios/scripts/bootstrap.sh 准备）：
#   impl/ios/Frameworks/onnxruntime.xcframework
#   impl/ios/Frameworks/llama.xcframework
#   impl/ios/Frameworks/opencv2.framework          （可选；缺了只是没有传统 LSD 兜底）
#
# 产物：impl/android/build/ios-native/libvlcore.a
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"   # mobile/impl
SHARD="${ROOT}/shard"
FW="${ROOT}/ios/Frameworks"
OUT="${ROOT}/android/build/ios-native"
BUILD="${OUT}/cmake"
IOS_MIN="${IOS_MIN_OS_VERSION:-17.0}"

command -v cmake >/dev/null || { echo "缺少 cmake（需 3.28+）" >&2; exit 1; }
command -v xcrun >/dev/null || { echo "缺少 Xcode 命令行工具（xcrun）" >&2; exit 1; }

[ -f "${SHARD}/CMakeLists.txt" ] || { echo "找不到 ${SHARD}" >&2; exit 1; }
[ -d "${FW}/onnxruntime.xcframework/ios-arm64" ] || {
  echo "缺少 ${FW}/onnxruntime.xcframework（先跑 scripts/fetch-onnxruntime.sh）" >&2
  exit 1
}
[ -d "${FW}/llama.xcframework/ios-arm64/llama.framework" ] || {
  echo "缺少 ${FW}/llama.xcframework/ios-arm64/llama.framework（先跑 scripts/build-llama-xcframework.sh）" >&2
  exit 1
}

ORT_SLICE="${FW}/onnxruntime.xcframework/ios-arm64"
ORT_HEADERS="${ORT_SLICE}/Headers"
if [ ! -d "${ORT_HEADERS}" ] && [ -d "${ORT_SLICE}/onnxruntime.framework/Headers" ]; then
  # 官方 pod-archive 是 static framework 形态；镜像则是 Headers + dylib。
  ORT_HEADERS="${ORT_SLICE}/onnxruntime.framework/Headers"
fi
LLAMA_FW="${FW}/llama.xcframework/ios-arm64/llama.framework"
OPENCV_FW="${FW}/opencv2.framework"

[ -d "${ORT_HEADERS}" ] || { echo "缺少 ONNX Runtime 头文件：${ORT_HEADERS}" >&2; exit 1; }
[ -f "${LLAMA_FW}/Headers/llama.h" ] || { echo "缺少 llama 头文件：${LLAMA_FW}/Headers" >&2; exit 1; }

EXTRA_FLAGS=""
OPENCV_ARGS=()
if [ -d "${OPENCV_FW}/Headers" ]; then
  # 静态框架：编译期只需要头文件，链接由 Runner 的 -framework opencv2 完成。
  OPENCV_ARGS=(
    -DVLCORE_WITH_OPENCV=ON
    -DVLCORE_OPENCV_INCLUDE_DIR="${OPENCV_FW}/Headers"
  )
  EXTRA_FLAGS="${EXTRA_FLAGS} -F${FW}"
  echo "==> OpenCV：${OPENCV_FW}（静态框架，仅链接）"
else
  echo "!! 未找到 opencv2.framework：传统 LSD 兜底不可用（其余功能不受影响）" >&2
fi

rm -rf "${BUILD}"
mkdir -p "${OUT}"

echo "==> 配置 impl/shard（iOS arm64，部署目标 ${IOS_MIN}）"
cmake -S "${SHARD}" -B "${BUILD}" -G Xcode \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="${IOS_MIN}" \
  -DCMAKE_XCODE_ATTRIBUTE_SUPPORTED_PLATFORMS=iphoneos \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED=NO \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED=NO \
  -DCMAKE_XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY="" \
  -DCMAKE_XCODE_ATTRIBUTE_ONLY_ACTIVE_ARCH=NO \
  -DCMAKE_CXX_STANDARD=17 \
  -DCMAKE_CXX_FLAGS="-F${FW}/llama.xcframework/ios-arm64${EXTRA_FLAGS}" \
  -DVLCORE_BUILD_TESTS=OFF \
  -DVLCORE_WITH_ORT=ON \
  -DVLCORE_ORT_INCLUDE_DIR="${ORT_HEADERS}" \
  -DVLCORE_WITH_LLAMA=ON \
  -DVLCORE_LLAMA_INCLUDE_DIR="${LLAMA_FW}/Headers" \
  "${OPENCV_ARGS[@]}"

echo "==> 编译 vlcore（Release）"
cmake --build "${BUILD}" --config Release --target vlcore

ARCHIVE="$(find "${BUILD}" -name 'libvlcore.a' -type f -print -quit)"
[ -n "${ARCHIVE}" ] || { echo "!! 构建结束但找不到 libvlcore.a" >&2; exit 1; }

cp -f "${ARCHIVE}" "${OUT}/libvlcore.a"

# 关键符号自检：Dart 侧按名字 lookup，缺任何一个都会在真机启动时抛
# 「Failed to lookup symbol」而不是在链接期暴露。
for symbol in _vlcore_scan_create_with_options _vlcore_run_ex _vlcore_scan_remove_moire _vlcore_free_image; do
  if ! xcrun nm -gU "${OUT}/libvlcore.a" 2>/dev/null | grep -q " ${symbol}$"; then
    echo "!! libvlcore.a 未导出 ${symbol}" >&2
    exit 1
  fi
done

echo "==> 完成：${OUT}/libvlcore.a"
lipo -info "${OUT}/libvlcore.a" 2>/dev/null || true
