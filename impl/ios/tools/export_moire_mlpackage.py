#!/usr/bin/env python3
"""Moire-Zero · MZNet（去摩尔纹）→ Core ML `.mlpackage`，给 iOS 的 Core ML 用。

链路（最短，ANE 调度效率最高）：

    PyTorch state_dict
      → Net(MZNet)                    # 与仓库 models/pipeline.py 的 Net 同构
      → torch.jit.trace(wrapper, dummy)
      → coremltools.convert(..., compute_precision=ct.precision.FLOAT16)
      → MZNet_S_UHDM.mlpackage

端侧约定（`VLOCR/Core/MoireRemover.swift` 同源，改一处必须同步另一处）：

    输入  image  [1,3,S,S] float32，RGB，取值 [0,1]（只 /255，不减均值）
    输出  output [1,3,S,S] float32，RGB，取值 [0,1]（已叠加残差、已 clamp 的整图）

    S 由本脚本的 --size 决定（默认 512）。端上不写死尺寸：它读模型的
    MLMultiArray 约束，再按 S 分块处理整页。

前置（macOS；coremltools 官方只发 macOS / Linux 轮子，Windows 装不上）：

    git clone https://github.com/sngryongLee/Moire-Zero ~/Moire-Zero
    pip install "torch==2.4.0" "coremltools==8.1" "numpy<2" pyyaml

不想本地装环境时，直接用 `.github/workflows/moire-mlpackage.yml`（仅手动触发）：
它用 gdown 从 Moire-Zero 的 Google Drive 文件夹取权重，再调本脚本产出 `.mlpackage` 作为 artifact。

用法：

    python tools/export_moire_mlpackage.py \
        --repo-dir ~/Moire-Zero \
        --ckpt ~/Downloads/MZNet_S_UHDM.pth \
        --size 512 \
        --output ~/models/MZNet_S_UHDM.mlpackage

    # 转换后与 PyTorch 对拍（同一张随机图，看最大绝对误差；fp16 约 1e-3 量级）
    python tools/export_moire_mlpackage.py ... --check

产物拷进手机：Finder → 设备 → 文件共享 → 「VL 识别」→ 放进 `Models/`，
或在 App 的「设置 → 模型文件 → 去除摩尔纹」里直接选择整个 `.mlpackage` 文件夹。
"""

from __future__ import annotations

import argparse
import sys
import time
from pathlib import Path
from types import SimpleNamespace

DEFAULT_CONFIG = "configs/UHDM_s.yml"  # MZNet_S + UHDM（width=32, enc/dec=[2,2,2,2]）


def namespace(value):
    """YAML dict → 可点号访问的 Namespace（仓库里 dict2namespace 的等价物）。"""
    if isinstance(value, dict):
        return SimpleNamespace(**{k: namespace(v) for k, v in value.items()})
    return value


def resolve_config(repo_dir: Path, config_arg, ckpt: Path) -> Path:
    """定位结构配置：显式 --config 优先；否则按 `training.name == 权重文件名` 在 configs/*.yml 里找。

    M 与 S 的 enc/dec 块数不同（UHDM_m 是 [2,2,4,6]/[6,4,2,2]，UHDM_s 是 [2,2,2,2]），配错会 strict 失败。
    """
    if config_arg:
        return config_arg.expanduser().resolve()
    import yaml

    for candidate in sorted((repo_dir / "configs").glob("*.yml")):
        try:
            with open(candidate, "r", encoding="utf-8") as handle:
                raw = yaml.safe_load(handle) or {}
        except Exception:  # 配置坏了不该阻断：交给后面显式指定的那份
            continue
        # Drive 上的文件名是 `MZNet_M_FHDMi.pth`，配置里写的是 `MZNet_M_FHDMI`：忽略大小写。
        name = (raw.get("training") or {}).get("name")
        if isinstance(name, str) and name.lower() == ckpt.stem.lower():
            return candidate
    return repo_dir / DEFAULT_CONFIG


def load_config(config_path: Path):
    import yaml

    with open(config_path, "r", encoding="utf-8") as handle:
        raw = yaml.safe_load(handle)
    config = namespace(raw)
    # 仓库的配置把路径留空（训练/评估时自己填）；导出只需要 model / data 段，补默认值避免属性缺失。
    if not hasattr(config, "device"):
        config.device = "cpu"
    return config


def load_mznet_module(repo_dir: Path):
    """按文件路径加载 `models/mznet.py`。

    仓库的 `models/__init__.py` 会 `from models.pipeline import *`（依赖 tqdm / 损失函数等训练侧依赖），
    导出只需要网络定义，不该被这些依赖拖住；`mznet.py` 自己只 import torch。
    """
    import importlib.util

    module_path = repo_dir / "models" / "mznet.py"
    spec = importlib.util.spec_from_file_location("moire_mznet", module_path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"!! 无法加载 {module_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def patch_layernorm(mznet_module) -> None:
    """把 `LayerNorm2d` 里自定义的 `torch.autograd.Function` 换成等价的纯 torch 写法。

    `torch.jit.trace` **不会内联** `Function.apply`：图里会留一个 `prim::PythonOp`，
    coremltools 直接报 `PyTorch convert function for op 'pythonop' not implemented`
    （定位在 `mznet/…/norm1/input.3`）。这里只替换前向，公式与原实现逐项相同：

        mu  = x.mean(1, keepdim=True)
        var = (x - mu)^2.mean(1, keepdim=True)
        y   = (x - mu) / sqrt(var + eps)
        out = weight.view(1,C,1,1) * y + bias.view(1,C,1,1)

    反向不再需要（导出只跑 eval），所以去掉自定义 backward 不损失任何东西。
    """
    import torch

    def forward(self, x):
        channels = x.shape[1]
        mean = x.mean(1, keepdim=True)
        var = (x - mean).pow(2).mean(1, keepdim=True)
        y = (x - mean) / torch.sqrt(var + self.eps)
        return self.weight.view(1, channels, 1, 1) * y + self.bias.view(1, channels, 1, 1)

    mznet_module.LayerNorm2d.forward = forward


def patch_check_image_size(mznet_module) -> None:
    """去掉 `MZNet.check_image_size` 的 padding 分支。

    `padder_size = 2 ** len(encoders) = 16`，而本脚本强制 `--size` 是 16 的倍数，
    所以 `mod_pad_h = mod_pad_w = 0`，那次 `F.pad` 是恒等操作。但追踪图里仍会留下
    `aten::size → aten::remainder → aten::Int → aten::pad` 一串「用 int 张量算 pad 量」的节点，
    coremltools 对此支持很差（容易直接失败，或把整段调度降级到 CPU）。
    直接返回原图，前向结果完全一致（pad 本来就是 0；末尾的 `x[:, :, :H, :W]` 也仍是恒等）。
    """
    mznet_module.MZNet.check_image_size = lambda self, x: x


def build_net(repo_dir: Path, config, ckpt: Path):
    """按仓库代码构建 MZNet 并严格加载权重。"""
    import torch

    module = load_mznet_module(repo_dir)
    patch_layernorm(module)
    patch_check_image_size(module)
    MZNet = module.MZNet

    class Net(torch.nn.Module):
        """与仓库 models/pipeline.py 的 Net 同构：子模块名必须是 `mznet`，权重键才对得上。"""

        def __init__(self, cfg):
            super().__init__()
            self.mznet = MZNet(cfg)

    net = Net(config)
    state = torch.load(str(ckpt), map_location="cpu", weights_only=True)
    if isinstance(state, dict) and any(key.startswith("module.") for key in state):
        state = {key.replace("module.", "", 1): value for key, value in state.items()}
    net.load_state_dict(state, strict=True)
    net.eval()
    return net


def trace(net, size: int):
    import torch

    class Wrapper(torch.nn.Module):
        """只保留最终整图输出：中间两个 1/4、1/2 尺度结果只用于训练期多尺度监督。"""

        def __init__(self, module):
            super().__init__()
            self.mznet = module

        def forward(self, image):
            _, _, restored = self.mznet(image)
            return torch.clamp(restored, 0.0, 1.0)

    # 注意包一层的是 `net.mznet`（真正的 MZNet），不是外层 Net —— Net 只有 forward 的兄弟逻辑。
    wrapper = Wrapper(net.mznet).eval()
    dummy = torch.rand(1, 3, size, size)
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, dummy, strict=False)
        reference = wrapper(dummy).numpy()

    # coremltools 只认 TorchScript 里的 aten/prim 节点；残留 PythonOp 会直接转换失败，
    # 在这里提前给出可行动的报错，而不是让用户在 2716 个 op 的进度条里找原因。
    inlined = str(traced.inlined_graph)
    if "PythonOp" in inlined:
        raise SystemExit(
            "!! 追踪图里仍有 prim::PythonOp（自定义 torch.autograd.Function）。"
            "coremltools 无法转换：请把所有 Function.apply 换成等价纯 torch 写法（见 patch_layernorm）。"
        )
    return traced, dummy, reference


def convert(traced, dummy, output: Path, precision: str):
    import coremltools as ct

    compute_precision = ct.precision.FLOAT16 if precision == "float16" else ct.precision.FLOAT32
    started = time.time()
    model = ct.convert(
        traced,
        inputs=[ct.TensorType(name="image", shape=tuple(dummy.shape))],
        outputs=[ct.TensorType(name="output")],
        # mlprogram + FLOAT16：权重半精度、图跑在 ANE；CPU/GPU 仍是回退路径。
        convert_to="mlprogram",
        compute_precision=compute_precision,
        minimum_deployment_target=ct.target.iOS17,
    )
    model.short_description = "Moire-Zero MZNet：去摩尔纹（输入/输出均为 [1,3,S,S] RGB，[0,1]）"
    model.input_description["image"] = "RGB，[0,1]，shape [1,3,S,S]"
    model.output_description["output"] = "RGB，[0,1]，shape [1,3,S,S]"
    output.parent.mkdir(parents=True, exist_ok=True)
    if output.is_dir():
        import shutil

        shutil.rmtree(output)
    elif output.exists():
        output.unlink()
    model.save(str(output))
    print(f"==> 已写出 {output}（{time.time() - started:.1f}s）")
    return model


def check(output: Path, dummy, reference) -> int:
    """把刚导出的 .mlpackage 装回 Core ML 复跑一次，与 PyTorch 输出对拍。"""
    import coremltools as ct
    import numpy as np

    loaded = ct.models.MLModel(str(output), compute_units=ct.ComputeUnit.ALL)
    predicted = loaded.predict({"image": dummy.numpy()})["output"]
    diff = float(np.max(np.abs(predicted - reference)))
    print(f"==> 与 PyTorch 对拍：最大绝对误差 {diff:.6f}（fp16 通常 < 2e-3）")
    if diff > 5e-2:
        print("!! 误差偏大：检查输入是否 [0,1]、输出是否 clamp、模型是否被重新导出过", file=sys.stderr)
        return 1
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Moire-Zero MZNet → Core ML .mlpackage")
    parser.add_argument("--repo-dir", required=True, type=Path,
                        help="Moire-Zero 仓库根目录（需包含 models/mznet.py）")
    parser.add_argument("--ckpt", required=True, type=Path,
                        help="训练好的权重，如 MZNet_S_UHDM.pth")
    parser.add_argument("--config", type=Path, default=None,
                        help="模型结构配置；默认按权重文件名在 <repo>/configs/*.yml 的 training.name 里匹配")
    parser.add_argument("--size", type=int, default=512,
                        help="固定输入边长（必须是 16 的倍数，默认 512）")
    parser.add_argument("--output", required=True, type=Path, help="输出 .mlpackage 路径")
    parser.add_argument("--precision", choices=["float16", "float32"], default="float16")
    parser.add_argument("--check", action="store_true", help="转换后在 Core ML 上复跑一次并与 PyTorch 对拍")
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

    traced, dummy, reference = trace(net, args.size)
    convert(traced, dummy, output, args.precision)

    print(f"==> 端侧约定：输入 image {tuple(dummy.shape)} → 输出 output {tuple(dummy.shape)}")
    print("   下一步：把 .mlpackage 拷进手机 Models/，在「设置 → 模型文件 → 去除摩尔纹」里选择，")
    print("   再到「设置 → 模型预设 → 去除摩尔纹」打开开关。")

    if args.check:
        return check(output, dummy, reference)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
