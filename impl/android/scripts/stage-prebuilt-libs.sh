#!/usr/bin/env bash
# 把 Snapdragon 预编译包里的共享库放进 jniLibs，并按 **SONAME** 命名。
#
# 为什么不能直接 `cp lib/*.so`：llama.cpp 的共享库带 VERSION/SOVERSION，
# 安装目录里是 libggml.so、libggml.so.0、libggml.so.0.x.y 三个名字；真正被
# DT_NEEDED 引用的是 SONAME（如 libggml.so.0）。APK 的 nativeLibraryDir 里
# 必须存在与 SONAME 完全同名的文件，否则真机启动会报
#   dlopen failed: library "libggml.so.0" not found
#
# 用法：bash scripts/stage-prebuilt-libs.sh [<pkg 目录>]
# 默认 pkg 目录：impl/android/build/snapdragon/llama.cpp
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../android" && pwd)"
PKG="${1:-${ROOT}/../build/snapdragon/llama.cpp}"
JNI="${ROOT}/app/src/main/jniLibs/arm64-v8a"
PRE="${ROOT}/app/src/main/cpp/llama-prebuilt"

[ -d "${PKG}/include" ] || { echo "!! 预编译包缺少 include/：${PKG}" >&2; exit 1; }
[ -d "${PKG}/lib" ] || { echo "!! 预编译包缺少 lib/：${PKG}" >&2; exit 1; }

rm -rf "${PRE}"
mkdir -p "${PRE}"
cp -R "${PKG}/include" "${PKG}/lib" "${PRE}/"

mkdir -p "${JNI}"
# 只清理本脚本负责的库，保留 fetch-onnxruntime-android.sh 放的 libonnxruntime.so。
rm -f "${JNI}"/libllama.so* "${JNI}"/libmtmd.so* "${JNI}"/libggml*.so* \
      "${JNI}"/libQnn*.so* "${JNI}"/libc++_shared.so

copied=0
for file in "${PKG}"/lib/*.so*; do
  [ -e "${file}" ] || continue
  real="$(readlink -f "${file}")"
  [ -f "${real}" ] || continue
  soname="$(readelf -d "${real}" 2>/dev/null \
    | sed -n 's/.*SONAME.*\[\(.*\)\].*/\1/p' | head -1)"
  [ -n "${soname}" ] || soname="$(basename "${real}")"
  case "${soname}" in
    libllama.so*|libmtmd.so*|libggml.so*|libggml-*.so*|libc++_shared.so*) ;;
    *) continue ;;
  esac
  # 同一个 SONAME 会被 libggml.so / libggml.so.0 / libggml.so.0.x.y 命中多次，
  # 内容相同，重复复制无害；这里用 -L 把符号链接解引用成真实文件。
  cp -Lf "${real}" "${JNI}/${soname}"
  copied=$((copied + 1))
done

[ "${copied}" -gt 0 ] || { echo "!! 没有复制任何 llama.cpp 共享库" >&2; exit 1; }

# Hexagon skel 不是普通 AArch64 共享库（也没有 SONAME），按原文件名放进 lib。
shopt -s nullglob
skels=("${PKG}"/lib/libggml-htp-*.so)
shopt -u nullglob
[ "${#skels[@]}" -gt 0 ] || { echo "!! 预编译包缺少 Hexagon skel" >&2; exit 1; }
for skel in "${skels[@]}"; do
  cp -Lf "${skel}" "${JNI}/$(basename "${skel}")"
done

# 可选：QNN SDK 的 HTP 后端与 skel（见 build-llama-snapdragon.sh）。没有时
# libonnxruntime.so 的 QNN EP 探测会自动失败，回退 NNAPI。
shopt -s nullglob
qnn_libs=("${PKG}"/lib/libQnn*.so)
shopt -u nullglob
for lib in "${qnn_libs[@]}"; do
  cp -Lf "${lib}" "${JNI}/$(basename "${lib}")"
done
[ "${#qnn_libs[@]}" -eq 0 ] || echo "==> 随包附带 QNN 运行库：${#qnn_libs[@]} 个"

echo "==> jniLibs 内容："
ls -lh "${JNI}"
