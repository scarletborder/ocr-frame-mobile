"""移动端图像流水线参考实现（Windows + onnxruntime 已验证，供 iOS/Android 移植对照）。

四个模型的 I/O 契约与预处理/后处理：

  1) docaligner-lcnet100.onnx
     IN  img     [1,3,256,256] float32   RGB, /255, ImageNet mean/std, CHW
     OUT heatmap [1,4,128,128] float32   4 通道 = 左上/右上/右下/左下，逐通道 argmax
     后处理: 四个峰值均 ≥0.2 后按热图像素中心映射回原图

  2) PP-LCNet_x1_0_doc_ori_onnx.onnx
     IN  x           [1,3,224,224] float32  短边缩 256 -> 中心裁 224 -> /255 -> ImageNet mean/std
     OUT fetch_name_0[1,4]                  ['0','90','180','270'] = 逆时针转多少度才正立

  3) UVDoc_grid.onnx
     IN  image   [1,3,720,496] float32   RGB, /255（H=720, W=496）
     OUT grid_2d [1,2,45,31] float32     采样网格 (x,y)，归一化到 [-1,1]
     后处理: 按边界覆盖归一化（见 normalize_grid_coverage）-> 双线性上采样到原图尺寸
             -> 归一化坐标转像素 -> 双线性 remap

  4) docres.onnx
     IN  input [1,6,H,W] float32   前 3 通道 BGR(/255) + 后 3 通道 prompt(/255)，H/W 必须是 8 的倍数
     OUT       [1,3,8*(H//8),8*(W//8)] float32   输出 BGR，clamp[0,1] 后 *255
     prompt（严格按官方 inference.py）:
       appearance  : 255 - |plane - medianBlur(dilate(plane,7x7),21)| 逐通道 MINMAX
       deshadowing : medianBlur(dilate(plane,7x7),21) 背景图
       deblurring  : Sobel x/y 绝对值 0.5 加权 -> 灰度 -> 3 通道

用法:
    python pipeline_reference.py --model-dir /path/to/other_models --image page.png --out ./out
"""
from __future__ import annotations

import argparse
import os

import numpy as np
import onnxruntime as ort
from PIL import Image, ImageFilter

MEAN = np.array([0.485, 0.456, 0.406], np.float32)
STD = np.array([0.229, 0.224, 0.225], np.float32)
ORI_LABELS = ["0", "90", "180", "270"]
UVDOC_IN_W, UVDOC_IN_H = 496, 720
DOCRES_PREVIEW_LONG = 768
DOCRES_TILE = 128
DOCRES_HALO = 16


def _sess(model_dir: str, name: str) -> ort.InferenceSession:
    return ort.InferenceSession(os.path.join(model_dir, name), providers=["CPUExecutionProvider"])


def docres_session(path: str) -> ort.InferenceSession:
    options = ort.SessionOptions()
    options.intra_op_num_threads = 2
    options.enable_cpu_mem_arena = False
    options.enable_mem_pattern = False
    return ort.InferenceSession(path, sess_options=options, providers=["CPUExecutionProvider"])


def _chw(rgb: np.ndarray) -> np.ndarray:
    return rgb.transpose(2, 0, 1)[None].astype(np.float32)


# ---------------------------------------------------------------- docaligner

def detect_corners(sess: ort.InferenceSession, rgb: np.ndarray) -> list[tuple[float, float]]:
    h, w = rgb.shape[:2]
    arr = (np.asarray(Image.fromarray(rgb).resize((256, 256), Image.BILINEAR), np.float32) / 255.0 - MEAN) / STD
    hm = sess.run(None, {"img": _chw(arr)})[0][0]  # [4,128,128]
    pts = []
    for c in range(4):
        y, x = np.unravel_index(int(np.argmax(hm[c])), hm[c].shape)
        if not np.isfinite(hm[c, y, x]) or hm[c, y, x] < 0.2:
            return []
        pts.append(((x + 0.5) / 128.0 * w, (y + 0.5) / 128.0 * h))
    return pts


# ---------------------------------------------------------------- doc_ori

def classify_orientation(sess: ort.InferenceSession, rgb: np.ndarray) -> tuple[str, np.ndarray]:
    h, w = rgb.shape[:2]
    s = 256.0 / min(w, h)
    rw, rh = max(256, int(round(w * s))), max(256, int(round(h * s)))
    r = Image.fromarray(rgb).resize((rw, rh), Image.BILINEAR)
    left, top = (rw - 224) // 2, (rh - 224) // 2
    r = r.crop((left, top, left + 224, top + 224))
    arr = (np.asarray(r, np.float32) / 255.0 - MEAN) / STD
    logits = sess.run(None, {"x": _chw(arr)})[0][0]
    prob = np.exp(logits - logits.max())
    prob /= prob.sum()
    return ORI_LABELS[int(np.argmax(prob))], prob


# ---------------------------------------------------------------- UVDoc

def uvdoc_grid(sess: ort.InferenceSession, rgb: np.ndarray) -> np.ndarray:
    arr = np.asarray(Image.fromarray(rgb).resize((UVDOC_IN_W, UVDOC_IN_H), Image.BILINEAR), np.float32) / 255.0
    return sess.run(None, {"image": _chw(arr)})[0][0]  # [2,45,31]


def _upsample_grid(grid: np.ndarray, w: int, h: int) -> np.ndarray:
    out = np.empty((2, h, w), np.float32)
    for c in range(2):
        out[c] = np.asarray(Image.fromarray(grid[c], mode="F").resize((w, h), Image.BILINEAR), np.float32)
    return out


def normalize_grid_coverage(grid: np.ndarray) -> tuple[np.ndarray, float, float]:
    """把网格按「最靠内」的边界样本放大到整页，避免模型裁掉纸张四周。

    UVDoc 带「文档只占画面一部分」的先验：平面 A4 也会把输出四边映射到输入内部约
    87%（左右各裁 6.4%、上下各 5.3%）。扫描链路传进来的已经是按四边裁好的整页，
    所以必须保证输出四边至少落在输入四边，内容才不会被压缩。与 C++
    `NormalizeGridCoverage`（src/engines/ort_scan.cpp）逐项对应。
    """
    gx, gy = grid[0], grid[1]
    left_in, right_in = float(gx[:, 0].max()), float(gx[:, -1].min())
    top_in, bottom_in = float(gy[0, :].max()), float(gy[-1, :].min())
    span_x, span_y = right_in - left_in, bottom_in - top_in
    if span_x <= 0.2 or span_y <= 0.2:
        raise ValueError("UVDoc 网格异常（边界覆盖不足）")
    need_x, need_y = 2.0 / span_x, 2.0 / span_y
    if need_x > 2.0 or need_y > 2.0:
        raise ValueError("UVDoc 网格异常（边界收缩过大）")
    scale_x = need_x if span_x < 2.0 else 1.0
    scale_y = need_y if span_y < 2.0 else 1.0
    center_x = (left_in + right_in) / 2 if span_x < 2.0 else 0.0
    center_y = (top_in + bottom_in) / 2 if span_y < 2.0 else 0.0
    out = grid.copy()
    out[0] = (gx - center_x) * scale_x
    out[1] = (gy - center_y) * scale_y
    return out, scale_x, scale_y


def remap_from_grid(rgb: np.ndarray, grid: np.ndarray) -> np.ndarray:
    """grid 为 normalized [-1,1] 的 (x,y) 采样网格（内部先做整页覆盖归一化）。

    归一化后网格会略微越界（保证四边都被采到）；越界处填白，与 C++ 和 `WarpPage`
    的界外处理一致，避免把边缘一列像素拉成色带。
    """
    h, w = rgb.shape[:2]
    grid, _, _ = normalize_grid_coverage(grid)
    g = _upsample_grid(grid, w, h)
    u = (g[0] + 1.0) * 0.5 * (w - 1)
    v = (g[1] + 1.0) * 0.5 * (h - 1)
    inside = (u >= -0.5) & (v >= -0.5) & (u <= w - 0.5) & (v <= h - 0.5)
    u = np.clip(u, 0, w - 1)
    v = np.clip(v, 0, h - 1)
    x0, y0 = np.floor(u).astype(int), np.floor(v).astype(int)
    x1, y1 = np.clip(x0 + 1, 0, w - 1), np.clip(y0 + 1, 0, h - 1)
    wx, wy = (u - x0)[..., None], (v - y0)[..., None]
    a = rgb.astype(np.float32)
    out = (a[y0, x0] * (1 - wx) * (1 - wy) + a[y0, x1] * wx * (1 - wy)
           + a[y1, x0] * (1 - wx) * wy + a[y1, x1] * wx * wy)
    out[~inside] = 255.0
    return out.astype(np.uint8)


# ---------------------------------------------------------------- DocRes

def _dilate_median(plane: np.ndarray) -> np.ndarray:
    im = Image.fromarray(plane, mode="L").filter(ImageFilter.MaxFilter(7))
    return np.asarray(im.filter(ImageFilter.MedianFilter(21)), np.uint8)


def _norm_minmax(x: np.ndarray) -> np.ndarray:
    lo, hi = float(x.min()), float(x.max())
    return np.zeros_like(x, np.uint8) if hi - lo < 1e-6 else ((x - lo) / (hi - lo) * 255.0).astype(np.uint8)


def _sobel(plane: np.ndarray, dx: bool) -> np.ndarray:
    k = np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]], np.float32)
    if not dx:
        k = k.T
    p = np.pad(plane.astype(np.float32), 1, mode="edge")
    h, w = plane.shape
    out = np.zeros((h, w), np.float32)
    for i in range(3):
        for j in range(3):
            out += p[i:i + h, j:j + w] * k[i, j]
    return np.clip(np.abs(out), 0, 255).astype(np.uint8)


def appearance_prompt(bgr: np.ndarray) -> np.ndarray:
    planes = []
    for c in range(3):
        p = bgr[:, :, c]
        diff = 255 - np.abs(p.astype(np.int16) - _dilate_median(p).astype(np.int16)).astype(np.uint8)
        planes.append(_norm_minmax(diff))
    return np.stack(planes, -1)


def deshadow_prompt(bgr: np.ndarray) -> np.ndarray:
    return np.stack([_dilate_median(bgr[:, :, c]) for c in range(3)], -1)


def deblur_prompt(bgr: np.ndarray) -> np.ndarray:
    gx = np.stack([_sobel(bgr[:, :, c], True) for c in range(3)], -1).astype(np.float32)
    gy = np.stack([_sobel(bgr[:, :, c], False) for c in range(3)], -1).astype(np.float32)
    weights = np.array([0.114, 0.587, 0.299], dtype=np.float32)
    hf = np.clip(((0.5 * gx + 0.5 * gy) * weights).sum(-1), 0, 255).astype(np.uint8)
    return np.stack([hf] * 3, -1)


PROMPTS = {"appearance": appearance_prompt, "deshadowing": deshadow_prompt, "deblurring": deblur_prompt}


def _tile_spans(padded: int, extent: int):
    tile = min(padded, DOCRES_TILE)
    alignment = 8 if padded % 8 == 0 and tile % 8 == 0 else 1
    travel = (padded - tile) // alignment
    if travel == 0:
        yield 0, tile, 0, extent
        return
    step = max(1, (tile - 2 * DOCRES_HALO) // alignment)
    intervals = (travel + step - 1) // step
    start = 0
    for index in range(intervals + 1):
        origin = index * travel // intervals * alignment
        next_origin = (index + 1) * travel // intervals * alignment
        stop = extent if index == intervals else min(extent, (origin + tile + next_origin) // 2)
        yield origin, tile, start, stop
        start = stop


def _window(size: int, fade: int) -> np.ndarray:
    idx = np.arange(size, dtype=np.float32)
    edge = np.minimum(idx, size - 1 - idx)
    return np.clip((edge + 1) / (fade + 1), 0.05, 1.0)


def run_docres(sess: ort.InferenceSession, bgr: np.ndarray, task: str, mode: str = "fused") -> np.ndarray:
    """mode: fused（默认，分块+羽化融合）/ tiled（分块硬拼接，对照）/ full（整页，内存风险）。"""
    source = bgr
    h, w = bgr.shape[:2]
    s = DOCRES_PREVIEW_LONG / max(h, w)
    if s < 1:
        bgr = np.asarray(Image.fromarray(bgr).resize((max(1, int(w * s)), max(1, int(h * s))), Image.BILINEAR))
    h, w = bgr.shape[:2]
    ph, pw = (8 - h % 8) % 8, (8 - w % 8) % 8
    if ph or pw:
        bgr = np.pad(bgr, ((0, ph), (0, pw), (0, 0)), mode="edge")
    six = np.concatenate([bgr, PROMPTS[task](bgr)], -1).astype(np.float32) / 255.0
    if mode == "full":
        result = sess.run(None, {"input": _chw(six)})[0][0]
        if result.shape != (3, h + ph, w + pw) or not np.isfinite(result).all():
            raise ValueError("Invalid DocRes output")
        pixels = (np.clip(result, 0, 1) * 255).transpose(1, 2, 0).astype(np.uint8)
        return _restore_docres_detail(source, bgr[:h, :w], pixels[:h, :w])
    out = np.empty((h, w, 3), dtype=np.uint8)
    accum = np.zeros((h + ph, w + pw, 3), np.float32) if mode == "fused" else None
    weight = np.zeros((h + ph, w + pw), np.float32) if mode == "fused" else None
    for origin_y, tile_h, top, bottom in _tile_spans(h + ph, h):
        for origin_x, tile_w, left, right in _tile_spans(w + pw, w):
            tile = six[origin_y:origin_y + tile_h, origin_x:origin_x + tile_w]
            result = sess.run(None, {"input": _chw(tile)})[0][0]
            if result.shape != (3, tile_h, tile_w) or not np.isfinite(result).all():
                raise ValueError("Invalid DocRes output")
            pixels = np.clip(result, 0, 1).transpose(1, 2, 0)
            if mode == "fused":
                wgt = _window(tile_h, DOCRES_HALO)[:, None] * _window(tile_w, DOCRES_HALO)[None, :]
                accum[origin_y:origin_y + tile_h, origin_x:origin_x + tile_w] += pixels * wgt[..., None]
                weight[origin_y:origin_y + tile_h, origin_x:origin_x + tile_w] += wgt
            else:
                out[top:bottom, left:right] = (pixels[top-origin_y:bottom-origin_y,
                                                     left-origin_x:right-origin_x] * 255).astype(np.uint8)
    if mode == "fused":
        fused = accum / np.maximum(weight, 1e-6)[..., None]
        out[:, :] = (np.clip(fused[:h, :w], 0, 1) * 255).astype(np.uint8)
    return _restore_docres_detail(source, bgr[:h, :w], out)


def _restore_docres_detail(source: np.ndarray, reduced: np.ndarray, enhanced: np.ndarray) -> np.ndarray:
    if source.shape == enhanced.shape:
        return enhanced
    h, w = source.shape[:2]
    result = np.empty_like(source)
    for channel in range(3):
        delta = enhanced[..., channel].astype(np.float32) - reduced[..., channel]
        correction = np.asarray(Image.fromarray(delta).resize((w, h), Image.Resampling.BILINEAR))
        result[..., channel] = np.clip(source[..., channel] + correction + 0.5, 0, 255).astype(np.uint8)
    return result


# ---------------------------------------------------------------- CLI

def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--image", required=True)
    ap.add_argument("--out", default="./out")
    ap.add_argument("--tiled", action="store_true", help="分块硬拼接（不融合，对照）")
    ap.add_argument("--full", action="store_true", help="整页一次推理（内存风险，对照）")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    rgb = np.asarray(Image.open(args.image).convert("RGB"))
    bgr = rgb[:, :, ::-1].copy()

    corners = detect_corners(_sess(args.model_dir, "docaligner-lcnet100.onnx"), rgb)
    print("corners:", [(round(x, 1), round(y, 1)) for x, y in corners])

    angle, prob = classify_orientation(_sess(args.model_dir, "PP-LCNet_x1_0_doc_ori_onnx.onnx"), rgb)
    print("orientation:", angle, [round(float(p), 4) for p in prob])

    grid = uvdoc_grid(_sess(args.model_dir, "UVDoc_grid.onnx"), rgb)
    Image.fromarray(remap_from_grid(rgb, grid)).save(os.path.join(args.out, "uvdoc_flat.png"))

    docres = docres_session(os.path.join(args.model_dir, "docres.onnx"))
    mode = "full" if args.full else ("tiled" if args.tiled else "fused")
    for task in PROMPTS:
        out_bgr = run_docres(docres, bgr, task, mode=mode)
        Image.fromarray(out_bgr[:, :, ::-1]).save(os.path.join(args.out, f"docres_{task}.png"))
    print("out ->", args.out)


if __name__ == "__main__":
    main()
