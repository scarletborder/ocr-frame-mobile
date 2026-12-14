#!/usr/bin/env bash
# 把 framework 里的「版本化布局 + 符号链接」摊平成平铺布局（真实文件，零符号链接）。
#
# 为什么必须做：iOS 安装器（installd）在 stage 阶段按 Info.plist 的 CFBundleExecutable
# 直接 open 框架二进制。官方 OpenCV 的 iOS framework 是 macOS 风格版本化布局：
#   opencv2.framework/opencv2          -> Versions/Current/opencv2
#   opencv2.framework/Versions/Current -> A
# 这条符号链进了 ipa（再经 Sideloadly 重签 / installd 解包）会被解析成环，装机直接失败：
#   APIInternalError ... Code=58
#   NSPOSIXErrorDomain Code=62 "Too many levels of symbolic links"
#   Failed to open executable at .../VLOCR.app/Frameworks/opencv2.framework/opencv2
# iOS 上的 framework 本来就是平铺布局（Info.plist / Headers / 可执行文件都在 .framework
# 根下），摊平不改变链接与加载行为，只是把符号链接换成它指向的真实内容。
#
# 用法：bash scripts/flatten-frameworks.sh <目录> [<目录>...]
#   目录可以是 Frameworks/（准备阶段）或 build/Payload（打包阶段）；脚本递归处理其中的
#   *.framework，幂等，可重复执行。需要 python3（macOS 自带）。
set -euo pipefail

[ "$#" -ge 1 ] || { echo "用法：$0 <目录> [<目录>...]" >&2; exit 2; }

python3 - "$@" <<'PY'
import os
import shutil
import sys
import tempfile


def copy_entry(src, dst):
    """把 src（可能是符号链接）按其真实内容复制到 dst；悬空链接直接跳过。"""
    real = os.path.realpath(src)
    if not os.path.exists(real):
        # 官方包里偶尔有指向空目录/不存在条目的链接（如 Resources）；iOS 侧没有用途，
        # 跳过即可，不能因此中断整个打包。
        print("   跳过悬空链接：%s" % os.path.relpath(src), file=sys.stderr)
        return False
    if os.path.isdir(real):
        shutil.copytree(real, dst, symlinks=False)
    else:
        shutil.copy2(real, dst)
    return True


def framework_dirs(root):
    """递归找 *.framework；找到后不再深入其内部继续找。"""
    for dirpath, dirnames, _ in os.walk(root):
        for name in list(dirnames):
            if name.endswith(".framework"):
                dirnames.remove(name)
                yield os.path.join(dirpath, name)


def flatten_versioned(fw):
    """Versions/A（+ Versions/Current 符号链接）→ 平铺。返回是否改动。"""
    versions = os.path.join(fw, "Versions")
    if os.path.islink(versions) or not os.path.isdir(versions):
        return False
    candidates = [
        d for d in sorted(os.listdir(versions))
        if d != "Current"
        and not os.path.islink(os.path.join(versions, d))
        and os.path.isdir(os.path.join(versions, d))
    ]
    if not candidates:
        raise SystemExit("!! %s/Versions 下找不到版本目录，无法摊平" % fw)
    src = os.path.join(versions, candidates[0])

    tmp = tempfile.mkdtemp(prefix="flat-fw-")
    try:
        for name in sorted(os.listdir(src)):
            copy_entry(os.path.join(src, name), os.path.join(tmp, name))
        # 版本化布局里框架根下的条目基本都是符号链接；只补版本目录里没有的真实条目。
        for name in sorted(os.listdir(fw)):
            if name == "Versions":
                continue
            dst = os.path.join(tmp, name)
            if os.path.lexists(dst):
                continue
            copy_entry(os.path.join(fw, name), dst)

        backup = fw + ".versioned"
        shutil.rmtree(backup, ignore_errors=True)
        os.rename(fw, backup)
        try:
            shutil.copytree(tmp, fw, symlinks=False)
        except BaseException:
            shutil.rmtree(fw, ignore_errors=True)
            os.rename(backup, fw)
            raise
        shutil.rmtree(backup, ignore_errors=True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return True


def ensure_root_info_plist(fw):
    """确保 framework 根下有 Info.plist，返回是否补写。

    官方 OpenCV 的 Info.plist 位于 Versions/A/Resources/Info.plist，根下只有
    Resources 符号链接，没有 Info.plist 链接。iOS 要求 Info.plist 在 framework
    根下，所以这里把它复制到根（保留 Resources 里的原文件）。

    必须在主循环里对**每个** framework 调用一次，不能只放在 flatten_versioned()
    里面：上一次构建失败可能已经把 Versions/ 摊掉，只留下一个没有根 Info.plist
    的平铺框架；此时 flatten_versioned() 会直接返回 False，修复就被跳过。
    """
    root_plist = os.path.join(fw, "Info.plist")
    if os.path.isfile(root_plist):
        return False
    candidates = [
        os.path.join(fw, "Resources", "Info.plist"),
        os.path.join(fw, "Versions", "Current", "Resources", "Info.plist"),
    ]
    source = next((p for p in candidates if os.path.isfile(os.path.realpath(p))), None)
    if source is None:
        for dirpath, _, filenames in os.walk(fw):
            if "Info.plist" in filenames:
                source = os.path.join(dirpath, "Info.plist")
                break
    if source is not None:
        shutil.copy2(os.path.realpath(source), root_plist)
        print("   Info.plist → framework 根目录：%s" % os.path.relpath(source, fw))
        return True
    return False


def deref_inside(fw, root):
    """摊平后仍残留的符号链接就地换成真实内容（目标在 root 内才处理）。返回处理条数。"""
    handled = 0
    root_abs = os.path.abspath(root)
    for dirpath, dirnames, filenames in os.walk(fw, followlinks=False):
        for name in list(dirnames) + list(filenames):
            path = os.path.join(dirpath, name)
            if not os.path.islink(path):
                continue
            real = os.path.realpath(path)
            if not os.path.exists(real):
                os.unlink(path)  # 悬空链接：包内没有任何用途
                handled += 1
                continue
            try:
                inside = os.path.commonpath([real, root_abs]) == root_abs
            except ValueError:
                inside = False
            if not inside:
                print("   保留包外符号链接（未处理）：%s -> %s" % (path, real), file=sys.stderr)
                continue
            os.unlink(path)
            if name in dirnames:
                dirnames.remove(name)
            if os.path.isdir(real):
                shutil.copytree(real, path, symlinks=False)
            else:
                shutil.copy2(real, path)
            handled += 1
    return handled


for root in [os.path.abspath(p) for p in sys.argv[1:]]:
    if not os.path.isdir(root):
        raise SystemExit("!! 目录不存在：%s" % root)
    for fw in sorted(framework_dirs(root)):
        label = os.path.relpath(fw, root)
        changed = flatten_versioned(fw)
        if ensure_root_info_plist(fw):
            changed = True
        if not os.path.isfile(os.path.join(fw, "Info.plist")):
            raise SystemExit("!! %s 摊平后没有 Info.plist（版本化布局解析异常）" % fw)
        residual = deref_inside(fw, root)
        if changed or residual:
            note = "（另解引用 %d 个符号链接）" % residual if residual else ""
            print("   摊平 %s%s" % (label, note))
PY
