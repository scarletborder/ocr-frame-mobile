#!/usr/bin/env python3
"""Regression: iOS Flutter CI must not leak checkout credentials into CocoaPods.

actions/checkout persists its token via http.<host>/.extraheader by default.
CocoaPods clones third-party GitHub repos (DKImagePickerController via
file_picker) with that header; a repo-scoped GITHUB_TOKEN returns 401 there,
and git then tries to prompt for a username -> "Device not configured".

Full verification needs a CI run; this check locks the configuration that
prevents the failure.
"""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[3]
WORKFLOW = ROOT / ".github/workflows/ios-flutter-ipa.yml"


def main() -> int:
    text = WORKFLOW.read_text(encoding="utf-8")

    start = text.index("- uses: actions/checkout@v4")
    rest = text[start + 1:]
    end = rest.find("\n      - name:")
    checkout = rest[:end] if end != -1 else rest
    if "persist-credentials: false" not in checkout:
        print("FAIL: actions/checkout persists credentials into pod install", file=sys.stderr)
        return 1

    pod = text.index("pod install")
    if "http.https://github.com/.extraheader" not in text[:pod]:
        print("FAIL: no defensive extraheader cleanup before pod install", file=sys.stderr)
        return 1

    print("PASS: checkout credentials are not persisted into CocoaPods clones")
    return 0


if __name__ == "__main__":
    sys.exit(main())
