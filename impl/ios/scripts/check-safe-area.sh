#!/usr/bin/env bash
# ============================================================================
# impl/ios/scripts/check-safe-area.sh
#
# 全屏页面安全区静态守卫（规范见 docs/03-ui-ux.md §4.1、README §4.1）：
#   ① 禁止手算 safeAreaInsets —— 该 inset 在部分机型 / 呈现方式下会读成 0，
#      顶部按钮直接压到状态栏 / 灵动岛下（已复发一次，见 docs/bugfix.csv）。
#   ② 内容层禁止裸用 .ignoresSafeArea() —— 只有背景层、或显式标注了
#      `// safe-area: allow <理由>` 的出血层（取景预览 / 与之同坐标系的框线）可以铺满整屏。
#
# 用法：bash scripts/check-safe-area.sh（package-ipa.sh 打包前会自动执行）
# ============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${ROOT}/VLOCR"

[ -d "${SRC}" ] || { echo "找不到源码目录：${SRC}" >&2; exit 1; }

fail=0
report() {
  printf '\033[31m[check-safe-area] FAILED:\033[0m %s\n' "$*" >&2
  fail=1
}

# grep 输出形如 `路径:行号:代码`；注释行（`//` 开头）不算违规。
# 返回 0 表示该命中位于注释里，应跳过。
is_comment() {
  local content="${1#*:*:}"
  content="${content#"${content%%[![:space:]]*}"}"
  case "${content}" in
    //*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- ① 手算安全区 ----------
while IFS= read -r hit; do
  [ -n "${hit}" ] || continue
  hit="${hit%$'\r'}"
  is_comment "${hit}" && continue
  report "${hit}  ← 禁止手算 safeAreaInsets；全屏页请用 FullScreenStage（Core/FullScreenStage.swift）"
done < <(grep -rn --include='*.swift' 'safeAreaInsets' "${SRC}" 2>/dev/null)

# ---------- ② 裸 ignoresSafeArea ----------
# 允许：容器实现本身 / 同一行带 Color 的背景 / 同行标注 // safe-area: allow <理由>
while IFS= read -r hit; do
  [ -n "${hit}" ] || continue
  hit="${hit%$'\r'}"
  is_comment "${hit}" && continue
  case "${hit}" in
    *FullScreenStage.swift*) continue ;;
    *"safe-area: allow"*) continue ;;
    *Color*) continue ;;
  esac
  report "${hit}  ← 只有背景层可以铺满整屏；确需出血请在同行写 // safe-area: allow <理由>"
done < <(grep -rn --include='*.swift' '\.ignoresSafeArea(' "${SRC}" 2>/dev/null)

if [ "${fail}" -ne 0 ]; then
  echo "" >&2
  echo "[check-safe-area] 修复方式：全屏页包一层 FullScreenStage，内容（按钮 / 标题 / 文本）留在安全区。" >&2
  echo "                  规范：mobile/docs/03-ui-ux.md §4.1；真机验收：DEVICE-TEST.md 用例 22。" >&2
  exit 1
fi

echo "[check-safe-area] OK：全屏页未手算安全区，出血层均有显式说明"
