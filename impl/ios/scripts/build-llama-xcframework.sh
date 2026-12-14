#!/usr/bin/env bash
# 构建 llama.xcframework（含 libmtmd，多模态 C API）。
#
# 官方 build-xcframework.sh 默认 LLAMA_BUILD_MTMD=ON，会把 tools/mtmd 下的
# libmtmd.a 合进 llama.framework，并把 mtmd.h / mtmd-helper.h 一起拷进 Headers/。
# 因此 App 侧只需 import <llama/llama.h> 与 <llama/mtmd.h>，无需自带 C++ 源码。
#
# 需要：Xcode（xcrun）、cmake ≥ 3.28。首次构建约 10–20 分钟。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LLAMA_REF="${LLAMA_REF:-master}"
IOS_MIN="${IOS_MIN_OS_VERSION:-17.0}"
SRC="${LLAMA_SRC:-${ROOT}/.build/llama.cpp}"
# CI 只出真机 ipa 时可以只编 ios-device，省一半时间
PLATFORMS="${LLAMA_PLATFORMS:-ios-device ios-sim}"

command -v cmake >/dev/null || { echo "缺少 cmake（需 3.28+）：brew install cmake" >&2; exit 1; }
command -v xcrun >/dev/null || { echo "缺少 Xcode 命令行工具（xcrun）" >&2; exit 1; }

if [ ! -d "${SRC}/.git" ]; then
  echo "==> 克隆 llama.cpp (${LLAMA_REF}) 到 ${SRC}"
  mkdir -p "$(dirname "${SRC}")"
  git clone --depth 1 --branch "${LLAMA_REF}" https://github.com/ggml-org/llama.cpp "${SRC}"
else
  echo "==> 复用已有仓库 ${SRC}"
fi

cd "${SRC}"

# 上游 build-xcframework.sh 的 combine_static_libraries() 在拼 combined.a 时漏掉了
# vendor/wuffs（mtmd-helper 用它解码 JPEG/PNG/WebP 图像）。libmtmd 又把它声明成
# PRIVATE 依赖，所以缺这个归档时静态库能编过、最后 clang++ -dynamiclib 才报：
#   Undefined symbols for architecture arm64: _wuffs_image_free ...
#   ld: symbol(s) not found for architecture arm64
# 这里在每次构建前幂等地把归档补进 libs=(...) 数组；上游改了锚点就硬失败，
# 不能悄悄产出一个「mtmd 一加载图片就崩」的 framework。
echo "==> 给上游 build-xcframework.sh 打补丁：合入 vendor/wuffs"
python3 - "${SRC}/build-xcframework.sh" "${SRC}/vendor/wuffs/CMakeLists.txt" <<'PY'
import os
import sys

script = sys.argv[1]
wuffs_cmake = sys.argv[2]
src = open(script, encoding="utf-8").read()
cmake = open(wuffs_cmake, encoding="utf-8").read()

if "set(TARGET vendor-wuffs)" not in cmake:
    sys.exit("!! vendor/wuffs/CMakeLists.txt 里找不到 `set(TARGET vendor-wuffs)`，"
             "无法确认归档名 libvendor-wuffs.a")

anchor = '        "${base_dir}/${build_dir}/vendor/hash/${release_dir}/libvendor-hash.a"\n'
wuffs = '        "${base_dir}/${build_dir}/vendor/wuffs/${release_dir}/libvendor-wuffs.a"\n'

if wuffs in src:
    print("   已包含 vendor/wuffs，跳过")
    sys.exit(0)
if anchor not in src:
    sys.exit("!! build-xcframework.sh 的 libs=(...) 里找不到 vendor/hash 锚点，"
             "上游结构已变化，请检查 combine_static_libraries()")

src = src.replace(anchor, anchor + wuffs, 1)
open(script, "w", encoding="utf-8", newline="\n").write(src)
print("   已插入 vendor/wuffs/libvendor-wuffs.a")
PY

echo "==> 构建 iOS 切片（${PLATFORMS}），部署目标 iOS ${IOS_MIN}"
# shellcheck disable=SC2086
IOS_MIN_OS_VERSION="${IOS_MIN}" ./build-xcframework.sh ${PLATFORMS}

if [ ! -d "${SRC}/build-apple/llama.xcframework" ]; then
  echo "!! 构建产物缺失：${SRC}/build-apple/llama.xcframework" >&2
  exit 1
fi

mkdir -p "${ROOT}/Frameworks"
rm -rf "${ROOT}/Frameworks/llama.xcframework"
cp -R "${SRC}/build-apple/llama.xcframework" "${ROOT}/Frameworks/"

# 校验：mtmd_vlm.cpp 的 M-RoPE 求值依赖 mtmd-helper.h（mtmd_helper_eval_chunks）。
# 缺这个头时核心会静默退化成「不支持 M-RoPE」的实现，PaddleOCR-VL 会每块都失败，
# 症状是「版面块都在，但一块文本也没有」——所以这里必须硬失败，不能留到真机上才发现。
echo "==> 校验 framework 头文件与 mtmd 符号"
for slice in "${ROOT}/Frameworks/llama.xcframework"/*; do
  [ -d "${slice}/Headers" ] || continue
  for header in llama.h mtmd.h mtmd-helper.h; do
    if [ ! -f "${slice}/Headers/${header}" ]; then
      if [ -f "${SRC}/tools/mtmd/${header}" ]; then
        echo "    补齐 ${header} → $(basename "${slice}")/Headers/"
        cp "${SRC}/tools/mtmd/${header}" "${slice}/Headers/"
      elif [ -f "${SRC}/include/${header}" ]; then
        echo "    补齐 ${header} → $(basename "${slice}")/Headers/"
        cp "${SRC}/include/${header}" "${slice}/Headers/"
      else
        echo "!! $(basename "${slice}")/Headers 缺 ${header}，且 ${SRC} 里也找不到" >&2
        exit 1
      fi
    fi
  done

  binary="${slice}/llama.framework/llama"
  [ -f "${binary}" ] || binary="${slice}/Versions/A/llama"
  if [ -f "${binary}" ] && ! xcrun nm -gU "${binary}" 2>/dev/null | grep -q "_mtmd_helper_eval_chunks"; then
    echo "!! $(basename "${slice}") 未导出 mtmd_helper_eval_chunks（libmtmd 没合进 framework）" >&2
    exit 1
  fi
  # vendor/wuffs 的 CMake 设了 C_VISIBILITY_PRESET hidden，符号不会出现在
  # `nm -gU` 的导出表里；缺归档时链接阶段就会失败，所以这里只做提示，不能据此
  # 判定失败（否则修好链接反而会被这条检查误杀）。
  if [ -f "${binary}" ] && ! xcrun nm "${binary}" 2>/dev/null | grep -q "_wuffs_image_free"; then
    echo "    提示：符号表未包含 _wuffs_image_free（hidden/stripped），以链接成功为准" >&2
  fi
done

echo "==> 完成：impl/ios/Frameworks/llama.xcframework"
