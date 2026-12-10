#!/usr/bin/env bash
# 一条命令准备 iOS demo 工程：
#   1. 拉 onnxruntime.xcframework（版面 / 文档边缘检测 / 几何三件套）
#   2. 拉 opencv2.framework（传统 LSD 兜底；可选，缺了只是没有兜底）
#   3. 构建 llama.xcframework（VLM，含 libmtmd）
#   4. xcodegen 生成 VLOCR.xcodeproj
#
# 用法（不需要可执行位，直接 bash 调用）：
#   bash scripts/bootstrap.sh              # 全量：本地版面 + 本地 VLM
#   bash scripts/bootstrap.sh --no-llama   # 只拉 onnxruntime + opencv，先跑「远程服务」模式
#   bash scripts/bootstrap.sh --no-opencv  # 不拉 OpenCV（传统 LSD 兜底不可用）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"
mkdir -p Frameworks

SKIP_LLAMA=0
SKIP_OPENCV=0
for arg in "$@"; do
  case "${arg}" in
    --no-llama) SKIP_LLAMA=1 ;;
    --no-opencv) SKIP_OPENCV=1 ;;
    *) echo "未知参数：${arg}" >&2; exit 1 ;;
  esac
done

if [ ! -d Frameworks/onnxruntime.xcframework ]; then
  bash scripts/fetch-onnxruntime.sh
fi

if [ "${SKIP_OPENCV}" -eq 0 ] && [ ! -d Frameworks/opencv2.framework ]; then
  # 下载失败不阻断工程生成：缺 OpenCV 时 vlcore_scan_lsd_built() 返回 0，
  # App 仍可用，只是没有「2 秒无边框 → 传统 LSD 兜底」。
  bash scripts/fetch-opencv.sh || echo "!! OpenCV 未就绪：传统 LSD 兜底不可用（其余功能不受影响）" >&2
fi

if [ "${SKIP_LLAMA}" -eq 0 ] && [ ! -d Frameworks/llama.xcframework ]; then
  bash scripts/build-llama-xcframework.sh
fi

command -v xcodegen >/dev/null || {
  echo "缺少 xcodegen：brew install xcodegen" >&2
  exit 1
}

# 官方 opencv2.framework 是 macOS 风格版本化布局（Versions/A + Versions/Current 符号链接）。
# 这种布局进 .app 后 installd stage 会解析成环，装机报 Code=62 "Too many levels of
# symbolic links"。这里（以及 package-ipa.sh 打包前）统一摊平成平铺布局，幂等。
bash scripts/flatten-frameworks.sh Frameworks

# opencv2 的嵌入方式必须按二进制形态决定，不能写死：
#   静态框架（官方 iOS release 就是 .a 归档）→ 只链接，嵌入会被 Xcode 抽掉 .a 再塞 stub dylib
#   动态框架（dylib）                      → 必须嵌入，否则设备上 dyld 找不到
OPENCV_EMBED="false"
if [ -f Frameworks/opencv2.framework/opencv2 ] && \
   file -b Frameworks/opencv2.framework/opencv2 | grep -q 'shared library'; then
  OPENCV_EMBED="true"
fi

# project.yml 里对 llama / opencv2 的依赖是「框架必须存在」的强约束；缺哪个就从临时 spec 里
# 剥掉对应的依赖块，保证「先跑链路」的路径始终可编译。
python3 - "${ROOT}" "${OPENCV_EMBED}" <<'PY'
import os
import re
import sys

root = sys.argv[1]
opencv_embed = sys.argv[2] == "true"
spec = open(os.path.join(root, "project.yml"), encoding="utf-8").read()
missing = [name for name, path in (
    ("llama", "Frameworks/llama.xcframework"),
    ("opencv2", "Frameworks/opencv2.framework"),
) if not os.path.isdir(os.path.join(root, path))]

for name in missing:
    # 依赖块 = 一行 `- framework: Frameworks/<name>.<ext>` + 后续更深缩进的属性行。
    spec = re.sub(rf"(?m)^[ \t]*- framework: Frameworks/{name}\.[^\n]*\n(?:[ \t]+\w+: [^\n]*\n)*", "", spec)
    # 紧跟其上的注释也一并去掉，避免留下指向不存在框架的说明。
    spec = re.sub(rf"(?m)^[ \t]*#[^\n]*\n(?=[ \t]*#[^\n]*\n[ \t]*- framework: Frameworks/{name}\.)", "", spec)


def rewrite_opencv(match):
    indent = match.group(1)
    flag = "true" if opencv_embed else "false"
    return (f"{indent}- framework: Frameworks/opencv2.framework\n"
            f"{indent}  embed: {flag}\n"
            f"{indent}  codeSign: {flag}\n")


if "opencv2" not in missing:
    spec, replaced = re.subn(
        r"(?m)^([ \t]*)- framework: Frameworks/opencv2\.framework\n(?:[ \t]+\w+: [^\n]*\n)*",
        rewrite_opencv,
        spec,
        count=1,
    )
    if replaced == 0:
        sys.exit("!! project.yml 里没找到 opencv2 依赖块，无法按形态写回 embed")

out = os.path.join(root, "project.no-llama.yml")
open(out, "w", encoding="utf-8").write(spec)
print("   缺少的框架：" + (", ".join(missing) if missing else "无"))
if "opencv2" not in missing:
    print("   opencv2.framework：" + ("动态框架 → 嵌入" if opencv_embed else "静态框架 → 仅链接，不嵌入"))
PY

xcodegen generate --spec project.no-llama.yml

if [ -d Frameworks/llama.xcframework ]; then
  echo "==> 已生成 VLOCR.xcodeproj（含本地 VLM 引擎）"
else
  echo "!! 未构建 Frameworks/llama.xcframework：本地 VLM 不可用，请在 App 设置里改用「远程服务」模式。" >&2
fi
if [ -d Frameworks/opencv2.framework ]; then
  echo "==> 传统 LSD 兜底已可用（opencv2.framework）"
else
  echo "!! 未准备 Frameworks/opencv2.framework：文档边缘检测没有传统兜底。" >&2
fi

cat <<'NEXT'

下一步：
  1. open VLOCR.xcodeproj
  2. Signing & Capabilities 里选自己的 Team（免费 Apple ID 也可以，7 天有效期）
  3. 真机（iPhone 17）插上，选中设备后 Cmd+R
  4. 首次运行后到「设置」里选模型（详见 impl/ios/DEVICE-TEST.md）
NEXT
