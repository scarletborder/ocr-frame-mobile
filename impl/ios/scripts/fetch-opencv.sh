#!/usr/bin/env bash
# 取 OpenCV 的 iOS framework（只用于「文档边缘检测」的传统 LSD 兜底）。
#
# 为什么需要它：任何检测方案在连续 2 秒给不出有效边框后都要有一条传统兜底，
# 实现是 `cv::createLineSegmentDetector`（OpenCV 4.x imgproc 自带，不需要 contrib）。
# 共享核心按 `__has_include(<opencv2/imgproc.hpp>)` 自动探测；没有框架时
# `vlcore_scan_lsd_built()` 返回 0，App 仍可运行，只是没有兜底。
#
# 来源（官方 release，含 device arm64 + simulator 切片，动态 framework）：
#   https://github.com/opencv/opencv/releases/download/4.10.0/opencv-4.10.0-ios-framework.zip
# 可用环境变量覆盖：
#   OPENCV_VERSION=4.10.0
#   OPENCV_IOS_FRAMEWORK_URL / OPENCV_IOS_FRAMEWORK_SHA256
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${ROOT}/Frameworks/opencv2.framework"
VERSION="${OPENCV_VERSION:-4.10.0}"
URL="${OPENCV_IOS_FRAMEWORK_URL:-https://github.com/opencv/opencv/releases/download/${VERSION}/opencv-${VERSION}-ios-framework.zip}"
EXPECTED_SHA="${OPENCV_IOS_FRAMEWORK_SHA256:-}"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT

hash_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    sha256sum "$1" | cut -d' ' -f1
  fi
}

echo "==> 下载 OpenCV iOS framework ${VERSION}"
echo "    ${URL}"
zip="${WORK}/opencv-ios.zip"
if ! curl -fL --retry 2 --connect-timeout 20 "${URL}" -o "${zip}"; then
  echo "!! 下载失败。手工兜底：下载后把 opencv2.framework 整个目录放到 impl/ios/Frameworks/ 下" >&2
  exit 1
fi
[ -s "${zip}" ] || { echo "!! 下载文件为空（TLS/网络失败）" >&2; exit 1; }
unzip -t -q "${zip}" >/dev/null 2>&1 || { echo "!! 压缩包损坏" >&2; exit 1; }

if [ -n "${EXPECTED_SHA}" ]; then
  actual="$(hash_of "${zip}")"
  [ "${actual}" = "${EXPECTED_SHA}" ] || {
    echo "!! SHA256 不匹配（expected ${EXPECTED_SHA}, actual ${actual}）" >&2
    exit 1
  }
  echo "    SHA256 校验通过"
fi

unpack="${WORK}/unpack"
unzip -q -o "${zip}" -d "${unpack}" || { echo "!! 解压失败" >&2; exit 1; }
fw="$(find "${unpack}" -maxdepth 3 -name 'opencv2.framework' -print -quit)"
[ -n "${fw}" ] || { echo "!! 包里没有 opencv2.framework" >&2; exit 1; }
[ -f "${fw}/Headers/imgproc.hpp" ] || { echo "!! 框架缺 Headers/imgproc.hpp" >&2; exit 1; }
if [ -f "${fw}/Versions/A/opencv2" ] || [ -f "${fw}/opencv2" ]; then
  :
else
  echo "!! 框架缺二进制（根下与 Versions/A 下都没有 opencv2）" >&2
  exit 1
fi

mkdir -p "${ROOT}/Frameworks"
rm -rf "${DEST}"
# 先整份搬过来并保留 Versions/Current 等符号链接（-P 不解引用），否则这一步就读不到 Headers。
cp -R -P "${fw}" "${DEST}"
# 再摊平成平铺布局：官方包是 macOS 风格版本化布局，iOS 安装器 stage 带符号链接的框架时
# 会把 opencv2 -> Versions/Current/opencv2 解析成环，报 Code=62 "Too many levels of
# symbolic links"，整个 App 装不上。详见 scripts/flatten-frameworks.sh 头部说明。
bash "${ROOT}/scripts/flatten-frameworks.sh" "${ROOT}/Frameworks"
[ -z "$(find "${DEST}" -type l -print -quit)" ] || { echo "!! opencv2.framework 摊平后仍含符号链接" >&2; exit 1; }
[ -f "${DEST}/opencv2" ] || { echo "!! 摊平后缺少可执行文件 opencv2" >&2; exit 1; }
[ -f "${DEST}/Headers/imgproc.hpp" ] || { echo "!! 摊平后缺少 Headers/imgproc.hpp" >&2; exit 1; }
echo "==> 完成：impl/ios/Frameworks/opencv2.framework（平铺布局，$(du -sh "${DEST}" | cut -f1)）"
