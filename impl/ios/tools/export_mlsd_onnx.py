#!/usr/bin/env python3
"""M-LSD（Mobile Line Segment Detection）TFLite → ONNX。

官方 tflite 把「中心点 TopK + 坐标除法取模」也一起导进了图里，端上不需要这部分：
`vlcore` 的 C++ 后处理自己找峰、解码线段、拟合四边形（见 `impl/shard/src/frame_lines.cpp`）。
所以这里**只导出 CNN 主干**，输出「16 通道 raw map」：

    input  : float32 [1,4,H,W]      RGB + 常量 alpha 通道，0–255（归一化在图里：/255-0.5）
    output : float32 [1,16,H/2,W/2] ch0–6 未用；ch7 = 中心点 logits；ch8–11 = 两端点位移

这样 tiny / large、320 / 512、fp16 / fp32 的模型走**同一套**推理与后处理逻辑，
量化等级只影响权重精度，不影响流程（`frame_lines.cpp` 从模型形状推分辨率）。

依赖（conda 环境 rocm-3.12 已验证）：

    pip install tflite2onnx onnx onnxruntime
    python -m pip install --index-url https://pypi.org/simple tflite2onnx

用法：

    # 单个
    python export_mlsd_onnx.py --src Q:/models/M-LSD_320_large_fp32.tflite \
        --dst impl/pc/models/mlsd/M-LSD_320_large_fp32.onnx
    # 目录里全部 M-LSD_*.tflite
    python export_mlsd_onnx.py --src-dir Q:/models --dst-dir impl/pc/models/mlsd

产物落在 `impl/pc/models/`（已 gitignore）：那里是桌面验证器与真机共用的模型目录，
把 .onnx 拷进 App 的「文件」里即可在「模型文件 → 文档边缘检测 · M-LSD」中选用。
"""

from __future__ import annotations

import argparse
import glob
import os
import sys

import numpy as np
import onnx
import tflite
import tflite2onnx
from tflite.Tensor import Tensor as TfTensor
from tflite2onnx.op.common import OpFactory, Operator
from tflite2onnx.op.padding import Padding
from tflite2onnx.tensor import Tensor as T2OTensor

# ---------------------------------------------------------------- tflite2onnx 补丁
#
# 0.4.1 对这批模型有三个硬伤，全部是「形状/缓冲区为空」的边界情况，跟转换语义无关：
#   a) 多个 PAD 共用同一个 paddings 常量，第二次进来时它已被压平成一维 → IndexError
#   b) fp16 模型的空形状张量 ShapeAsNumpy() 返回标量 → TypeError
#   c) 空 buffer 的张量 data 为 None → isScalar 里 len(None) 抛异常
# 另外解码器分支用到 DIV / EQUAL / CAST / TOPK_V2 / FLOOR_DIV / FLOOR_MOD，
# tflite2onnx 不支持；这里给它们注册通用转换器让整图能转出来，随后 extract_model
# 只保留到 raw map 为止的 CNN 子图，解码器节点全部被裁掉。

_orig_padding_transform = Padding.transform


def _safe_padding_transform(self):
    data = np.asarray(self.inputs[1].data)
    if data.ndim == 1 and data.size == int(np.prod(self.inputs[1].shape)):
        return  # 已被共享同一个 paddings 的 PAD 处理过
    _orig_padding_transform(self)


Padding.transform = _safe_padding_transform

_orig_shape_as_numpy = TfTensor.ShapeAsNumpy


def _shape_as_numpy(self):
    value = _orig_shape_as_numpy(self)
    if self.ShapeLength() == 0:
        return np.array([], dtype=np.int32)
    if isinstance(value, (int, np.integer)):
        return np.array([value], dtype=np.int32)
    return np.atleast_1d(value)


TfTensor.ShapeAsNumpy = _shape_as_numpy


def _is_scalar(self):
    return (self.layout is None) and (len(self.shape) == 0) and \
        (self.data is not None) and (len(self.data) == 1)


T2OTensor.isScalar = property(_is_scalar)

_orig_tensor_transform = T2OTensor.transform


def _safe_tensor_transform(self):
    if self.layout is None or len(self.shape) != len(self.layout.perm):
        return  # 标量/低秩张量不参与 NHWC<->NCHW 换轴
    _orig_tensor_transform(self)


T2OTensor.transform = _safe_tensor_transform


class _Generic(Operator):
    """tflite 算子 → 同名 ONNX 算子（无属性）。只用于解码器分支，随后被裁掉。"""

    TypeMapping: dict = {}

    def __init__(self, TFactory, index):
        super().__init__(TFactory, index)
        self.setInited()

    @property
    def type(self):
        return self.TypeMapping[self.model.OperatorCodes(self.tflite.OpcodeIndex()).BuiltinCode()]

    def parse(self):
        for i in range(self.tflite.InputsLength()):
            if self.tflite.Inputs(i) >= 0:
                self.parseInput(i)
        for i in range(self.tflite.OutputsLength()):
            if self.tflite.Outputs(i) >= 0:
                self.parseOutput(i)
        self.setParsed()

    def propagatableTensors(self):
        return self.inputs + self.outputs

    def transform(self):
        pass


class _Cast(_Generic):
    TypeMapping = {tflite.BuiltinOperator.CAST: "Cast"}

    def parse(self):
        super().parse()
        out_type = self.graph.Tensors(self.tflite.Outputs(0)).Type()
        self.attrs["to"] = {
            tflite.TensorType.FLOAT32: onnx.TensorProto.FLOAT,
            tflite.TensorType.FLOAT16: onnx.TensorProto.FLOAT16,
            tflite.TensorType.INT32: onnx.TensorProto.INT32,
            tflite.TensorType.INT64: onnx.TensorProto.INT64,
            tflite.TensorType.BOOL: onnx.TensorProto.BOOL,
        }[out_type]


for _opcode, _onnx_type in {
    tflite.BuiltinOperator.DIV: "Div",
    tflite.BuiltinOperator.EQUAL: "Equal",
    tflite.BuiltinOperator.TOPK_V2: "TopK",
    tflite.BuiltinOperator.FLOOR_DIV: "Div",
    tflite.BuiltinOperator.FLOOR_MOD: "Mod",
}.items():
    if _opcode not in OpFactory.registry:
        OpFactory.registry[_opcode] = type(
            "Generic_%s_%d" % (_onnx_type, _opcode), (_Generic,), {"TypeMapping": {_opcode: _onnx_type}})
if tflite.BuiltinOperator.CAST not in OpFactory.registry:
    OpFactory.registry[tflite.BuiltinOperator.CAST] = _Cast


# ---------------------------------------------------------------- 导出

def export(src: str, dst: str) -> None:
    tmp = dst + ".full.onnx"
    tflite2onnx.convert(src, tmp)
    model = onnx.load(tmp)

    # Identity_2 = 位移图切片；它的输入就是 16 通道 raw map。
    # large 直接来自 conv，tiny 先双线性放大一档（80→160），所以按数据流回溯，不能写死名字。
    slice_node = next((n for n in model.graph.node if "Identity_2" in n.output), None)
    if slice_node is None:
        raise RuntimeError("模型里没有 Identity_2 输出，可能不是 M-LSD tflite。")
    raw = slice_node.input[0]
    onnx.utils.extract_model(tmp, dst, [model.graph.input[0].name], [raw])
    os.remove(tmp)

    cnn = onnx.load(dst)
    shape_in = [d.dim_value for d in cnn.graph.input[0].type.tensor_type.shape.dim]
    shape_out = [d.dim_value for d in cnn.graph.output[0].type.tensor_type.shape.dim]
    if len(shape_in) != 4 or shape_in[1] != 4:
        raise RuntimeError("导出结果不是 [1,4,H,W]：%s" % shape_in)
    if len(shape_out) != 4 or shape_out[1] != 16:
        raise RuntimeError("导出结果不是 [1,16,h,w]：%s" % shape_out)
    print("%s -> %s  in %s  out %s" % (os.path.basename(src), dst, shape_in, shape_out))


def main() -> int:
    parser = argparse.ArgumentParser(description="M-LSD tflite → ONNX（仅 CNN 主干）")
    parser.add_argument("--src", help="单个 .tflite")
    parser.add_argument("--dst", help="输出 .onnx")
    parser.add_argument("--src-dir", help="批量：目录里的 M-LSD_*.tflite")
    parser.add_argument("--dst-dir", help="批量输出目录")
    args = parser.parse_args()

    if args.src and args.dst:
        export(args.src, args.dst)
        return 0
    if args.src_dir and args.dst_dir:
        os.makedirs(args.dst_dir, exist_ok=True)
        files = sorted(glob.glob(os.path.join(args.src_dir, "M-LSD_*.tflite")))
        if not files:
            print("目录里没有 M-LSD_*.tflite：%s" % args.src_dir, file=sys.stderr)
            return 1
        for path in files:
            name = os.path.splitext(os.path.basename(path))[0]
            export(path, os.path.join(args.dst_dir, name + ".onnx"))
        return 0
    parser.print_help()
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
