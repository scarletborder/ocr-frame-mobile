#!/usr/bin/env python3
"""PP-LCNet_x1_0_doc_ori（文档方向分类）→ ONNX，给 iOS / Android 的 ONNX Runtime 用。

两条路，优先第 1 条：

  1) 直接下官方已经转好的 ONNX（推荐，零转换误差）：
       huggingface-cli download PaddlePaddle/PP-LCNet_x1_0_doc_ori_onnx \
           --local-dir ~/models/PP-LCNet_x1_0_doc_ori_onnx
     把目录里的 inference.onnx（或任意 *.onnx）拷到手机 Models/ 即可。

  2) 从 PaddleX 静态图自己转（与版面模型同一套流程）：
       curl -L -o PP-LCNet_x1_0_doc_ori_infer.tar \\
         https://paddle-model-ecology.bj.bcebos.com/paddlex/official_inference_model/paddle3.0.0/PP-LCNet_x1_0_doc_ori_infer.tar
       tar -xf PP-LCNet_x1_0_doc_ori_infer.tar
       py -3.12 -m venv .venv && .venv/Scripts/activate     # paddle2onnx 无 cp313 轮子
       pip install paddle2onnx onnx onnxruntime pillow
       python tools/export_doc_ori_onnx.py --model-dir ~/models/PP-LCNet_x1_0_doc_ori_infer \\
           --output ~/models/PP-LCNet_x1_0_doc_ori.onnx

端侧约定（impl/shard/src/engines/ort_orientation.cpp 同源）：
  输入  [1,3,224,224] float32，RGB
  预处理 短边缩 256 → **中心**裁 224 → /255 → ImageNet mean/std → CHW
  输出  [1,4]，label_list = ['0','90','180','270']
        = 「把整页顺时针转多少度才正立」
"""
from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

OFFICIAL_ONNX_REPO = "PaddlePaddle/PP-LCNet_x1_0_doc_ori_onnx"


def resolve_paddle2onnx() -> list[str] | None:
    found = shutil.which("paddle2onnx")
    if found:
        return [found]
    for name in ("paddle2onnx.exe", "paddle2onnx"):
        candidate = Path(sys.executable).with_name(name)
        if candidate.exists():
            return [str(candidate)]
    probe = subprocess.run([sys.executable, "-m", "paddle2onnx", "--help"],
                           capture_output=True, text=True)
    if probe.returncode == 0:
        return [sys.executable, "-m", "paddle2onnx"]
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description="PP-LCNet_x1_0_doc_ori → ONNX")
    parser.add_argument("--model-dir", required=True, type=Path,
                        help="PP-LCNet_x1_0_doc_ori_infer 目录（含 inference.pdmodel / inference.pdiparams）")
    parser.add_argument("--output", default="PP-LCNet_x1_0_doc_ori.onnx", type=Path)
    parser.add_argument("--opset", type=int, default=14)
    args = parser.parse_args()

    model_dir: Path = args.model_dir.expanduser()
    pdmodel = model_dir / "inference.pdmodel"
    pdiparams = model_dir / "inference.pdiparams"
    if not pdmodel.exists() or not pdiparams.exists():
        print(f"!! {model_dir} 下没有 inference.pdmodel / inference.pdiparams", file=sys.stderr)
        print("   请确认下载的是 PaddleX 静态图推理模型（*_infer.tar 解包后的目录），"
              "不是 transformers 引擎用的 safetensors 目录。", file=sys.stderr)
        print(f"   也可以直接下官方 ONNX：{OFFICIAL_ONNX_REPO}（无需本脚本）", file=sys.stderr)
        return 2

    launcher = resolve_paddle2onnx()
    if launcher is None:
        print("!! 找不到 paddle2onnx。请先 pip install paddle2onnx（Python 3.10–3.12）", file=sys.stderr)
        print("   注意：paddle2onnx 没有 cp313 轮子，Python 3.13 装不上。", file=sys.stderr)
        return 2

    command = launcher + [
        "--model_dir", str(model_dir),
        "--model_filename", "inference.pdmodel",
        "--params_filename", "inference.pdiparams",
        "--save_file", str(args.output),
        "--opset_version", str(args.opset),
        "--enable_onnx_checker", "True",
    ]
    print("==>", " ".join(command))
    subprocess.run(command, check=True)
    print(f"==> 完成：{args.output}")
    print("   下一步：python tools/verify_doc_ori_onnx.py --model "
          f"{args.output} --image <一张正的/倒的页面图>")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
