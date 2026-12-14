#!/usr/bin/env python3
"""Moire-Zero · MZNet（去摩尔纹）→ ONNX，给 Android / 通用 ONNX Runtime 使用。

与 `export_moire_mlpackage.py` 共用同一份网络构建与权重加载逻辑：

    PyTorch state_dict
      → Net(MZNet)                    # 与仓库 models/pipeline.py 的 Net 同构
      → torch.jit.trace(wrapper, dummy)
      → torch.onnx.export(..., opset=17)
      → MZNet_S_UHDM.onnx

端侧约定（`impl/shard/src/engines/ort_moire.cpp` 同源）：

    输入  image  [1,3,S,S] float32，RGB，取值 [0,1]（只 /255，不减均值）
    输出  output [1,3,S,S] float32，RGB，取值 [0,1]（已叠加残差、已 clamp 的整图）

    S 由本脚本的 --size 决定（默认 512）。端上不写死尺寸：它读模型输入形状，
    再按 S 分块处理整页。

用法（Windows + conda 环境 rocm-3.12 已验证）：

    python impl/ios/tools/export_moire_onnx.py \
        --repo-dir tmp/Moire-Zero \
        --ckpt tmp/MZNet_S_UHDM.pth \
        --size 512 \
        --output impl/pc/models/moire/MZNet_S_UHDM.onnx \
        --check

权重来源与 `.mlpackage` 版本一致，见 `export_moire_mlpackage.py` 与
`.github/workflows/moire-mlpackage.yml`。
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path

sys.stdout.reconfigure(encoding="utf-8", errors="replace")
sys.stderr.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(Path(__file__).resolve().parent))

from export_moire_mlpackage import build_net, load_config, resolve_config  # noqa: E402


def make_wrapper(net):
    import torch

    class Wrapper(torch.nn.Module):
        """只保留最终整图输出：中间两个 1/4、1/2 尺度结果只用于训练期多尺度监督。"""

        def __init__(self, module):
            super().__init__()
            self.mznet = module

        def forward(self, image):
            _, _, restored = self.mznet(image)
            return torch.clamp(restored, 0.0, 1.0)

    return Wrapper(net.mznet).eval()


def export(wrapper, dummy, output: Path, opset: int) -> None:
    import torch

    output.parent.mkdir(parents=True, exist_ok=True)
    if output.exists():
        output.unlink()
    started = time.time()
    torch.onnx.export(
        wrapper,
        dummy,
        str(output),
        input_names=["image"],
        output_names=["output"],
        opset_version=opset,
        do_constant_folding=True,
        dynamic_axes=None,
        export_params=True,
        # Torch 2.13 的默认 dynamo 导出不接受 ScriptModule；这里用成熟稳定的
        # TorchScript 导出器，MZNet 是纯卷积 / LayerNorm，没有动态控制流。
        dynamo=False,
    )
    print(f"==> 已写出 {output}（{time.time() - started:.1f}s）")


def check(output: Path, dummy, reference) -> int:
    import numpy as np
    import onnx
    import onnxruntime as ort

    model = onnx.load(str(output))
    onnx.checker.check_model(model)
    session = ort.InferenceSession(str(output), providers=["CPUExecutionProvider"])
    predicted = session.run(["output"], {"image": dummy.numpy()})[0]
    diff = float(np.max(np.abs(predicted - reference)))
    print(f"==> 与 PyTorch 对拍：最大绝对误差 {diff:.6f}（fp32 通常 < 1e-4）")
    if diff > 5e-2:
        print("!! 误差偏大：检查输入是否 [0,1]、输出是否 clamp、模型是否被重新导出过", file=sys.stderr)
        return 1
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Moire-Zero MZNet → ONNX")
    parser.add_argument("--repo-dir", required=True, type=Path,
                        help="Moire-Zero 仓库根目录（需包含 models/mznet.py）")
    parser.add_argument("--ckpt", required=True, type=Path,
                        help="训练好的权重，如 MZNet_S_UHDM.pth")
    parser.add_argument("--config", type=Path, default=None,
                        help="模型结构配置；默认按权重文件名在 <repo>/configs/*.yml 的 training.name 里匹配")
    parser.add_argument("--size", type=int, default=512,
                        help="固定输入边长（必须是 16 的倍数，默认 512）")
    parser.add_argument("--output", required=True, type=Path, help="输出 .onnx 路径")
    parser.add_argument("--opset", type=int, default=18)
    parser.add_argument("--check", action="store_true", help="导出后用 onnxruntime 复跑并与 PyTorch 对拍")
    args = parser.parse_args()

    repo_dir = args.repo_dir.expanduser().resolve()
    ckpt = args.ckpt.expanduser().resolve()
    config_path = resolve_config(repo_dir, args.config, ckpt)
    output = args.output.expanduser().resolve()

    if not (repo_dir / "models" / "mznet.py").exists():
        print(f"!! {repo_dir} 下没有 models/mznet.py，请先 clone "
              "https://github.com/sngryongLee/Moire-Zero", file=sys.stderr)
        return 2
    if not ckpt.exists():
        print(f"!! 找不到权重 {ckpt}", file=sys.stderr)
        return 2
    if args.size % 16 != 0:
        print("!! --size 必须是 16 的倍数（网络有 4 次 2× 下采样）", file=sys.stderr)
        return 2
    if not config_path.exists():
        print(f"!! 找不到配置 {config_path}", file=sys.stderr)
        return 2

    config = load_config(config_path)
    print(f"==> 结构配置：{config_path}")
    net = build_net(repo_dir, config, ckpt)
    params = sum(p.numel() for p in net.parameters())
    print(f"==> 权重已加载：{ckpt.name}，{params / 1e6:.2f} M 参数，输入 {args.size}×{args.size}")

    import torch

    wrapper = make_wrapper(net)
    dummy = torch.rand(1, 3, args.size, args.size)
    with torch.no_grad():
        reference = wrapper(dummy).numpy()
    export(wrapper, dummy, output, args.opset)

    print(f"==> 端侧约定：输入 image {tuple(dummy.shape)} → 输出 output {tuple(dummy.shape)}")
    print("   下一步：把 .onnx 拷进手机，在「设置 → 模型文件 → 去除摩尔纹」里选择，")
    print("   再到「设置 → 模型预设 → 去除摩尔纹」把检测方案切到 MZNet (.onnx)。")

    if args.check:
        return check(output, dummy, reference)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
