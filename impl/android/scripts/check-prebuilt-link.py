#!/usr/bin/env python3
"""Regression: prebuilt llama link closure includes ggml-base.

Flutter Android links libvlocr.so with --no-undefined. The shard header
llama_devices.hpp calls ggml_backend_dev_backend_reg / reg_name / dev_name,
which live in libggml-base.so. Imported CMake targets carry no transitive
dependencies, so forgetting ggml-base makes ':app:buildCMakeRelease' fail with
undefined symbols even though the native build succeeds.
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCE = ROOT / "android/app/src/main/cpp/CMakeLists.txt"
REQUIRED = ("llama", "mtmd", "ggml", "ggml-base")


def main() -> int:
    text = SOURCE.read_text(encoding="utf-8")
    block = re.search(
        r"foreach\(lib ([^)]+)\)\s*if\(NOT EXISTS .*?endforeach\(\)",
        text, re.DOTALL,
    )
    linked = re.search(
        r"target_link_libraries\(vlcore PUBLIC (llama[^\n]*)\)", text
    )
    if not block or not linked:
        print("FAIL: could not locate prebuilt import/link block", file=sys.stderr)
        return 1

    imported = block.group(1).split()
    link_libs = linked.group(1).split()
    if any(lib not in imported for lib in REQUIRED):
        print("FAIL: missing imports:", set(REQUIRED) - set(imported), file=sys.stderr)
        return 1
    if any(lib not in link_libs for lib in REQUIRED):
        print("FAIL: missing links:", set(REQUIRED) - set(link_libs), file=sys.stderr)
        return 1
    if "libggml-base.so" not in text:
        print("FAIL: no explicit fatal check for libggml-base.so", file=sys.stderr)
        return 1
    print("PASS: prebuilt package imports and links ggml-base")
    return 0


if __name__ == "__main__":
    sys.exit(main())
