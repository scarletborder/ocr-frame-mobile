#!/usr/bin/env python3
"""在桌面端复跑 iOS 端完全相同的方向分类预处理，用于核对模型与接口约定。

本脚本就是 impl/shard/src/engines/ort_orientation.cpp 的参考实现，
**逐条对齐官方 PP-LCNet_x1_0_doc_ori 的 `inference.yml`**：

  PreProcess:
    - ResizeImage:  resize_short: 256        # 短边缩到 256，保持比例
    - CropImage:    size: 224                # 中心裁 224x224
    - NormalizeImage: scale=1/255, mean=[0.485,0.456,0.406], std=[0.229,0.224,0.225], order=''
    - ToCHWImage
  PostProcess:
    - Topk: topk=1, label_list=['0','90','180','270']

label 的语义 = 「把整页**逆时针**转多少度才正立」。PaddleX `doc_preprocessor` 用
`rotate_image(img, label)` + `cv2.getRotationMatrix2D`（正角 = 逆时针），等价
`np.rot90(img, label/90)`；端侧 `vlcore::RotateOrthogonal` 同为逆时针，不要取反。

常见坑：
  · 把这一步当成「只 /255」（那是版面模型 PP-DocLayoutV3/V4 的 norm_type=none），
    分类结果会退化成恒定输出某一类，表现为「所有页都被判成 0°」。
  · 90 与 270 互相误判：退化扫描件 + 黑边时模型常把 90 判成 270（本脚本只做单次推理，
    端侧另有「裁黑边 + 低置信反查对向角度」两道对策，见 ort_orientation.cpp）。

用法：
    pip install onnxruntime numpy pillow
    # 拿一张正的页面图，再手动转 90/180/270 各存一份（**顺时针**转），四个角度都要对得上
    python tools/verify_doc_ori_onnx.py --model PP-LCNet_x1_0_doc_ori.onnx --image page_90.png --expect 90
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

SIDE = 224
RESIZE_SHORT = 256
MEAN = np.array([0.485, 0.456, 0.406], dtype=np.float32)
STD = np.array([0.229, 0.224, 0.225], dtype=np.float32)
LABELS = [0, 90, 180, 270]


def preprocess(image: Image.Image) -> np.ndarray:
    """短边缩 256 → 中心裁 224 → /255 → ImageNet 归一化 → CHW。"""
    rgb = image.convert("RGB")
    width, height = rgb.size
    short = min(width, height)
    factor = RESIZE_SHORT / float(short)
    resized = rgb.resize((max(SIDE, round(width * factor)), max(SIDE, round(height * factor))),
                         Image.BILINEAR)
    left = (resized.size[0] - SIDE) // 2
    top = (resized.size[1] - SIDE) // 2
    cropped = resized.crop((left, top, left + SIDE, top + SIDE))

    array = np.asarray(cropped, dtype=np.float32) / 255.0
    array = (array - MEAN) / STD
    return np.ascontiguousarray(np.transpose(array, (2, 0, 1))[None, ...])


def softmax(values: np.ndarray) -> np.ndarray:
    shifted = values - values.max()
    exponent = np.exp(shifted)
    return exponent / exponent.sum()


def main() -> int:
    parser = argparse.ArgumentParser(description="校验 PP-LCNet_x1_0_doc_ori ONNX 的 I/O 与角度语义")
    parser.add_argument("--model", required=True, type=Path)
    parser.add_argument("--image", required=True, type=Path)
    parser.add_argument("--expect", type=int, choices=LABELS,
                        help="期望的逆时针修正角（把正的图顺时针转了 90° 存盘 → 填 90）")
    args = parser.parse_args()

    import onnxruntime as ort

    session = ort.InferenceSession(str(args.model), providers=["CPUExecutionProvider"])
    print("inputs :", [(item.name, item.shape, item.type) for item in session.get_inputs()])
    print("outputs:", [(item.name, item.shape, item.type) for item in session.get_outputs()])

    image = Image.open(args.image)
    tensor = preprocess(image)

    feed: dict[str, np.ndarray] = {}
    for item in session.get_inputs():
        # 分类模型一般只有一个输入（PaddleX 静态图叫 `x`）；形状必须是 3x224x224。
        if len(item.shape) == 4 and int(item.shape[1]) == 3:
            feed[item.name] = tensor
            break
    if not feed:
        print("!! 没有 3x224x224 的输入，模型不是文档方向分类模型？", file=sys.stderr)
        return 2

    outputs = session.run(None, feed)
    scores = next((out.reshape(-1) for out in outputs if out.size == 4), None)
    if scores is None:
        print("!! 没有 4 类输出，实际 shape：", [out.shape for out in outputs], file=sys.stderr)
        return 2

    # 官方导出的图通常已含 softmax；明显不是概率分布时自己补一次（与端侧一致）。
    if scores.min() < 0.0 or scores.max() > 1.0 or abs(float(scores.sum()) - 1.0) > 0.2:
        scores = softmax(scores.astype(np.float32))

    best = int(np.argmax(scores))
    angle = LABELS[best]
    print(f"\n图像 {image.size[0]}x{image.size[1]} → 判为 {angle}°（置信度 {scores[best]:.3f}）")
    print("四类概率：" + "  ".join(f"{LABELS[i]}°={scores[i]:.3f}" for i in range(4)))

    if args.expect is not None and angle != args.expect:
        print(f"!! 与期望 {args.expect}° 不一致 —— 先检查预处理是否被改成「只 /255」",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
