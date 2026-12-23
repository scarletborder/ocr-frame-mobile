#!/usr/bin/env bash
# ============================================================================
# impl/ios/scripts/check-app-intents.sh
#
# AppIntents 打包前守卫：提前拦住 Xcode 16 / iOS 18 SDK 下的已知写法错误。
# 这里不是替代 Swift 编译，而是让常见 API 误用在 archive 前得到直接、可定位的提示。
# ============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${ROOT}/VLOCR"

[ -d "${SRC}" ] || { echo "找不到源码目录：${SRC}" >&2; exit 1; }

fail=0
report() {
  printf '\033[31m[check-app-intents] FAILED:\033[0m %s\n' "$*" >&2
  fail=1
}

# InputConnectionBehavior 的有效成员：default / never / connectToPreviousIntentResult。
while IFS= read -r hit; do
  [ -n "${hit}" ] || continue
  hit="${hit%$'\r'}"
  case "${hit}" in
    *check-app-intents.sh*) continue ;;
    *".connectToPreviousOutput"*) continue ;;
  esac
  report "${hit}  ← 无此 InputConnectionBehavior 成员；请用 .connectToPreviousIntentResult"
done < <(grep -rn --include='*.swift' --include='*.md' 'connectToPreviousOutput' "${ROOT}" 2>/dev/null)

# IntentFile 不能作为 ParameterSummaryString 的键路径插值参数；摘要保持固定文案。
while IFS= read -r hit; do
  [ -n "${hit}" ] || continue
  report "${hit}  ← 不要在 Summary 中插值 IntentFile；此模型请使用固定摘要「翻译截屏」"
done < <(grep -nF 'Summary("翻译 \' "${SRC}/Features/QuickTranslate/QuickTranslateIntent.swift" 2>/dev/null)

# connectToPreviousIntentResult 在 iOS 18 才可用；部署目标为 iOS 17，声明它的 Intent
# 必须带可用性标记，否则宏展开会在 Swift 编译阶段报「add @available attribute」。
if ! grep -B 1 -F 'struct QuickTranslateIntent: AppIntent {' "${SRC}/Features/QuickTranslate/QuickTranslateIntent.swift" | grep -qF '@available(iOS 18.0, *)'; then
  report "${SRC}/Features/QuickTranslate/QuickTranslateIntent.swift  ← connectToPreviousIntentResult 需要 iOS 18；请给 QuickTranslateIntent 加 @available(iOS 18.0, *)"
fi

if [ "${fail}" -ne 0 ]; then
  echo "" >&2
  echo "[check-app-intents] 规范：AppIntents InputConnectionBehavior；参数摘要不得插值 IntentFile。" >&2
  exit 1
fi

echo "[check-app-intents] OK：快捷指令参数与摘要使用有效 AppIntents API"
