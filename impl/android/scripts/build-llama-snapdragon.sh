#!/usr/bin/env bash
# 用 Qualcomm Snapdragon 工具链容器构建带 Hexagon HTP + Adreno OpenCL 的 llama.cpp。
#
# 为什么需要容器：Hexagon HTP 后端要 Qualcomm Hexagon SDK（DSP 编译器 + 签名工具）
# 和 OpenCL SDK，普通 Android NDK 没有。官方镜像已经把 NDK / OpenCL / Hexagon SDK
# 全部装好：ghcr.io/snapdragon-toolchain/arm64-android:v0.8
#
# 产物（供 CMake 的 VLCR_LLAMA_PREBUILT 模式消费）：
#   impl/android/build/snapdragon/llama.cpp/include/*.h
#   impl/android/build/snapdragon/llama.cpp/lib/libllama.so
#   impl/android/build/snapdragon/llama.cpp/lib/libmtmd.so
#   impl/android/build/snapdragon/llama.cpp/lib/libggml*.so
#   impl/android/build/snapdragon/llama.cpp/lib/libggml-htp-v*.so   （Hexagon skel）
#
# 需要：docker（GitHub ubuntu runner 自带）、git。
# 首次构建约 20–40 分钟；工作流会缓存整个 pkg 目录。
set -euo pipefail

# Flutter 工程根是 impl/android，Android 工程在 impl/android/android。
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../android" && pwd)"
SRC="${ROOT}/app/src/main/cpp/llama.cpp"
PKG="${ROOT}/../build/snapdragon/llama.cpp"
REF="${LLAMA_REF:-master}"
IMAGE="${SNAPDRAGON_IMAGE:-ghcr.io/snapdragon-toolchain/arm64-android:v0.8}"
JOBS="${SNAPDRAGON_JOBS:-4}"

command -v docker >/dev/null || { echo "缺少 docker" >&2; exit 1; }
command -v git >/dev/null || { echo "缺少 git" >&2; exit 1; }

if [ -d "${SRC}/.git" ]; then
  echo "==> 复用 llama.cpp 源码 ${SRC}"
  git -C "${SRC}" fetch --depth 1 origin "${REF}"
  # 上一次构建可能改过 src/CMakeLists.txt（去 SOVERSION 补丁）；先还原再切版本，
  # 否则 checkout 会因为本地改动而失败。
  git -C "${SRC}" checkout -q -- . || true
  git -C "${SRC}" checkout -q FETCH_HEAD
else
  echo "==> 克隆 llama.cpp (${REF})"
  mkdir -p "$(dirname "${SRC}")"
  git clone --depth 1 --branch "${REF}" https://github.com/ggml-org/llama.cpp "${SRC}"
fi

# Android 只打包 jniLibs 里的 *.so：libggml.so.0 这类带 SOVERSION 的文件 AGP 不会
# 收进 APK，真机会报 `dlopen failed: library "libggml.so.0" not found`。这里在配置前
# 去掉 llama/ggml 的 VERSION/SOVERSION，让 SONAME 就是 libxxx.so。
python3 - "${SRC}" <<'PY'
import os
import re
import sys

root = sys.argv[1]
pattern = re.compile(
    r"(?m)^[ \t]*VERSION \$\{(LLAMA|GGML)_VERSION(?:_BASE)?\}[ \t]*\r?\n"
    r"[ \t]*SOVERSION \$\{\1_VERSION_MAJOR\}[ \t]*\r?\n")
# 某些 ggml 目标只有 VERSION/SOVERSION 两个属性；只删属性行会留下
# set_target_properties(... PROPERTIES\n)，CMake 会报 missing PROPERTIES specifier。
empty_properties = re.compile(
    r"(?m)^[ \t]*set_target_properties\([^\r\n]*\bPROPERTIES[ \t]*\r?\n"
    r"[ \t]*\)[ \t]*(?:\r?\n)?")

changed = 0
for rel in ("src/CMakeLists.txt", "ggml/src/CMakeLists.txt"):
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        sys.exit("!! 找不到 %s" % path)
    text = open(path, encoding="utf-8").read()
    new, count = pattern.subn("", text)
    if count:
        new, empty_count = empty_properties.subn("", new)
        open(path, "w", encoding="utf-8", newline="\n").write(new)
        print("   %s: 去掉 %d 处 VERSION/SOVERSION、%d 个空属性块" %
              (rel, count, empty_count))
        changed += count
    leftovers = [token for token in
                 ("SOVERSION ${", "VERSION ${LLAMA_VERSION", "VERSION ${GGML_VERSION")
                 if token in new]
    if leftovers:
        sys.exit("!! %s 仍有 %s，无法保证产物是无版本 .so" % (rel, ", ".join(leftovers)))

if changed == 0:
    print("   源码已是无版本共享库，跳过")
PY

echo "==> 在 ${IMAGE} 中构建（arm64-v8a，HTP + OpenCL）"
docker run --rm \
  --platform linux/amd64 \
  -u "$(id -u):$(id -g)" \
  -e HOME=/tmp \
  -v "${SRC}:/workspace" \
  "${IMAGE}" \
  bash -lc "set -euo pipefail
    cd /workspace
    git config --global --add safe.directory /workspace || true
    rm -rf build-snapdragon
    cp docs/backend/snapdragon/CMakeUserPresets.json .
    cmake --preset arm64-android-snapdragon-release -B build-snapdragon \
      -DANDROID_STL=c++_static \
      -DLLAMA_BUILD_COMMON=OFF \
      -DLLAMA_BUILD_TOOLS=OFF \
      -DLLAMA_BUILD_EXAMPLES=OFF \
      -DLLAMA_BUILD_TESTS=OFF \
      -DLLAMA_BUILD_SERVER=OFF \
      -DLLAMA_BUILD_APP=OFF \
      -DLLAMA_BUILD_MTMD=ON \
      -DLLAMA_CURL=OFF \
      -DGGML_OPENCL_EMBED_KERNELS=ON
    cmake --build build-snapdragon -j${JOBS}
    rm -rf /workspace/pkg-android
    cmake --install build-snapdragon --prefix /workspace/pkg-android/llama.cpp
    # ONNX Runtime 的 QNN EP 需要 libQnnHtp.so / libQnnSystem.so 与 HTP skel；
    # 它们不在 Maven AAR 里。不同版本的 Snapdragon 镜像把 QNN SDK 放在不同
    # 前缀（QNN_SDK_ROOT / /opt/qnn / /opt/qualcomm/qnn），这里逐个探测；
    # 没有也不影响构建，运行时 QNN 探测失败会自动走 NNAPI / CPU。
    qnn_dir=\"\"
    for candidate in \
      \"\${QNN_SDK_ROOT:-}/lib/aarch64-android\" \
      /opt/qnn/lib/aarch64-android \
      /opt/qualcomm/qnn/lib/aarch64-android \
      /usr/local/qnn/lib/aarch64-android; do
      if [ -d \"\${candidate}\" ]; then qnn_dir=\"\${candidate}\"; break; fi
    done
    if [ -z \"\${qnn_dir}\" ]; then
      qnn_dir=\"\$(find /opt /usr/local -maxdepth 7 -type d -path '*/lib/aarch64-android' 2>/dev/null | head -1 || true)\"
    fi
    if [ -n \"\${qnn_dir}\" ]; then
      echo \"==> 附带 QNN 运行库（\${qnn_dir}）\"
      mkdir -p /workspace/pkg-android/llama.cpp/lib
      find \"\${qnn_dir}\" -maxdepth 1 -name 'libQnn*.so' \
        -exec cp -f {} /workspace/pkg-android/llama.cpp/lib/ \;
      # skel 通常在 QNN SDK 的 lib/ 或 lib/hexagon-v*/ 下，名称带 HTP 架构号。
      find \"\$(dirname \"\${qnn_dir}\")\" -maxdepth 5 -name 'libQnnHtpV*Skel.so' \
        -exec cp -f {} /workspace/pkg-android/llama.cpp/lib/ \;
      ls /workspace/pkg-android/llama.cpp/lib/libQnn*.so 2>/dev/null || true
    else
      echo '==> 未找到 QNN SDK：ONNX Runtime 将回退 NNAPI（llama.cpp 仍走 Hexagon HTP）'
    fi"

INSTALLED="${SRC}/pkg-android/llama.cpp"
[ -f "${INSTALLED}/lib/libllama.so" ] || { echo "!! 构建产物缺少 libllama.so" >&2; exit 1; }
[ -f "${INSTALLED}/lib/libmtmd.so" ] || { echo "!! 构建产物缺少 libmtmd.so" >&2; exit 1; }
[ -n "$(find "${INSTALLED}/lib" -name 'libggml-htp-*.so' -print -quit)" ] || {
  echo "!! 构建产物缺少 Hexagon skel（libggml-htp-v*.so）" >&2
  exit 1
}

rm -rf "${PKG}"
mkdir -p "$(dirname "${PKG}")"
cp -R "${INSTALLED}" "${PKG}"

echo "==> 完成：${PKG}"
echo "    libllama/libmtmd/libggml*：" "$(ls "${PKG}/lib" | wc -l)" "个共享库"
