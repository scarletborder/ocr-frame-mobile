#!/usr/bin/env python3
"""M-LSD ONNX 参考实现：预处理 / 线段解码 / 四边形拟合。

**这份脚本是契约**：`impl/shard/src/engines/ort_mlsd.cpp` 与 `src/frame_lines.cpp`
是同一套约定的 C++ 移植，改这里必须同步改那边（与 `pipeline_reference.py` 同一规矩）。

约定（与官方 tflite 图内的解码器等价）：

    预处理  : RGB 拉伸到 HxW（模型输入边长）+ alpha=255 第 4 通道，值域 0–255，NHWC→NCHW
    中心点  : sigmoid(out[7]) → 3x3 局部极大 → 按分数取前 200 个 → score > 0.10
    线段    : (x + dx0, y + dy0) – (x + dx1, y + dy1)，位移在 h(=H/2) 尺度，乘 H/h 回到输入像素
    长度门限: |disp0 - disp1| > 20（h 尺度）
    四边形  : 合并共线线段 → 取最长的 25 条 → 两两近似平行 + 正交分组 → 四个交点 →
              面积 ≥ 5%、四角都离画面边 ≥ 3%、直角性打分，最终按
              `min(四边线支撑度) × 直角性 × sqrt(面积占比)` 取最优

用法：

    python verify_mlsd_onnx.py --model M-LSD_320_large_fp32.onnx --image D:/Downloads/IMG_2855.JPG
    python verify_mlsd_onnx.py --model ... --image ... --overlay out.png --json out.json
"""

from __future__ import annotations

import argparse
import itertools
import json
import sys

import cv2
import numpy as np
import onnxruntime as ort

SCORE_THRESHOLD = 0.10
DIST_THRESHOLD = 20.0
TOP_POINTS = 200
MERGE_ANGLE_TOL = 3.0     # 度
MERGE_DIST_TOL = 4.0      # 输入像素
TOP_LINES = 25
MIN_AREA_RATIO = 0.05
MARGIN_RATIO = 0.03
PARALLEL_TOL = 20.0       # 同族两条线的夹角上限（透视下不严格平行）
ORTHO_RANGE = (40.0, 140.0)
SIDE_ANGLE_TOL = 6.0      # 边与支撑线的夹角
SIDE_DIST_TOL = 3.0       # 边与支撑线的法向距离


# ---------------------------------------------------------------- 预处理 / 推理

def preprocess(image_bgr: np.ndarray, size: int) -> np.ndarray:
    rgb = cv2.cvtColor(image_bgr, cv2.COLOR_BGR2RGB)
    resized = cv2.resize(rgb, (size, size), interpolation=cv2.INTER_AREA)
    alpha = np.full((size, size, 1), 255, dtype=np.float32)
    rgba = np.concatenate([resized.astype(np.float32), alpha], axis=-1)
    return np.transpose(rgba, (2, 0, 1))[None, ...]


def sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-x))


def decode_segments(out: np.ndarray, size: int) -> np.ndarray:
    """out: [1,16,h,w] → [N,4] 线段，坐标在输入像素尺度。"""
    h = out.shape[2]
    center = sigmoid(out[0, 7])
    disp = out[0, 8:12]
    pooled = cv2.dilate(center, np.ones((3, 3), np.float32))
    peaks = (center >= pooled) & (center > SCORE_THRESHOLD)
    ys, xs = np.nonzero(peaks)
    scores = center[ys, xs]
    order = np.argsort(-scores)[:TOP_POINTS]
    ys, xs, scores = ys[order], xs[order], scores[order]

    scale = size / h
    segments = []
    for y, x, _ in zip(ys, xs, scores):
        d = disp[:, y, x]
        if np.hypot(d[0] - d[2], d[1] - d[3]) <= DIST_THRESHOLD:
            continue
        segments.append([(x + d[0]) * scale, (y + d[1]) * scale,
                         (x + d[2]) * scale, (y + d[3]) * scale])
    return np.array(segments, dtype=np.float64)


# ---------------------------------------------------------------- 线段合并

def merge_collinear(segments: np.ndarray) -> list[dict]:
    n = len(segments)
    parent = list(range(n))

    def find(a: int) -> int:
        while parent[a] != a:
            parent[a] = parent[parent[a]]
            a = parent[a]
        return a

    params = []
    for s in segments:
        dx, dy = s[2] - s[0], s[3] - s[1]
        length = float(np.hypot(dx, dy)) + 1e-6
        theta = float(np.degrees(np.arctan2(dy, dx))) % 180.0
        a, b = dy / length, -dx / length
        params.append((theta, a, b, a * s[0] + b * s[1]))

    for i in range(n):
        for j in range(i + 1, n):
            dtheta = abs(params[i][0] - params[j][0])
            if min(dtheta, 180.0 - dtheta) > MERGE_ANGLE_TOL:
                continue
            mi = ((segments[i][0] + segments[i][2]) / 2, (segments[i][1] + segments[i][3]) / 2)
            mj = ((segments[j][0] + segments[j][2]) / 2, (segments[j][1] + segments[j][3]) / 2)
            if abs(params[i][1] * mj[0] + params[i][2] * mj[1] - params[i][3]) > MERGE_DIST_TOL:
                continue
            if abs(params[j][1] * mi[0] + params[j][2] * mi[1] - params[j][3]) > MERGE_DIST_TOL:
                continue
            ri, rj = find(i), find(j)
            if ri != rj:
                parent[rj] = ri

    groups: dict[int, list[int]] = {}
    for i in range(n):
        groups.setdefault(find(i), []).append(i)

    lines = []
    for idxs in groups.values():
        pts = np.array([p for i in idxs for p in ((segments[i][0], segments[i][1]),
                                                  (segments[i][2], segments[i][3]))])
        mean = pts.mean(axis=0)
        _, _, vt = np.linalg.svd(pts - mean)
        direction = vt[0]
        proj = (pts - mean) @ direction
        lines.append({"p0": mean + direction * proj.min(),
                      "p1": mean + direction * proj.max(),
                      "len": float(proj.max() - proj.min())})
    return lines


# ---------------------------------------------------------------- 四边形拟合

def intersect(l1: dict, l2: dict):
    p, r = l1["p0"], l1["p1"] - l1["p0"]
    q, s = l2["p0"], l2["p1"] - l2["p0"]
    denom = r[0] * s[1] - r[1] * s[0]
    if abs(denom) < 1e-9:
        return None
    t = ((q[0] - p[0]) * s[1] - (q[1] - p[1]) * s[0]) / denom
    return p + r * t


def angle_between(l1: dict, l2: dict) -> float:
    d1, d2 = l1["p1"] - l1["p0"], l2["p1"] - l2["p0"]
    cos = abs(float(d1 @ d2)) / (float(np.linalg.norm(d1) * np.linalg.norm(d2)) + 1e-9)
    return float(np.degrees(np.arccos(min(1.0, cos))))


def order_quad(points) -> np.ndarray:
    pts = np.array(points, dtype=np.float64)
    center = pts.mean(axis=0)
    angles = np.arctan2(pts[:, 1] - center[1], pts[:, 0] - center[0])
    pts = pts[np.argsort(angles)]
    return np.roll(pts, -int(np.argmin(pts[:, 0] + pts[:, 1])), axis=0)


def quad_area(quad: np.ndarray) -> float:
    x, y = quad[:, 0], quad[:, 1]
    return 0.5 * abs(float(np.dot(x, np.roll(y, -1)) - np.dot(y, np.roll(x, -1))))


def quad_angles(quad: np.ndarray) -> list[float]:
    out = []
    for m in range(4):
        v1 = quad[(m - 1) % 4] - quad[m]
        v2 = quad[(m + 1) % 4] - quad[m]
        cos = float(v1 @ v2) / (float(np.linalg.norm(v1) * np.linalg.norm(v2)) + 1e-9)
        out.append(float(np.degrees(np.arccos(max(-1.0, min(1.0, -cos))))))
    return out


def side_support(quad: np.ndarray, lines: list[dict]) -> list[float]:
    """每条边：找平行且贴合的线，得分 = 覆盖比例 / (1 + 2 × 外延比例)。

    「外延」是关键判别量：文档的边框线止于自己的角点，而背景结构（显示器边框、
    桌面边缘、窗口分隔线）会一直延伸出候选四边形 —— 后者应当被扣分。
    """
    supports = []
    for m in range(4):
        a, b = quad[m], quad[(m + 1) % 4]
        length = float(np.linalg.norm(b - a))
        if length < 1e-6:
            supports.append(0.0)
            continue
        u = (b - a) / length
        normal = np.array([-u[1], u[0]])
        best = 0.0
        for line in lines:
            d = line["p1"] - line["p0"]
            ln = float(np.linalg.norm(d))
            if ln < 1e-6:
                continue
            du = d / ln
            if abs(abs(float(du @ u)) - 1.0) > np.sin(np.radians(SIDE_ANGLE_TOL)):
                continue
            if abs(float((line["p0"] - a) @ normal)) > SIDE_DIST_TOL:
                continue
            t0, t1 = 0.0, length
            l0, l1 = sorted([float((line["p0"] - a) @ u), float((line["p1"] - a) @ u)])
            cover = max(0.0, min(t1, l1) - max(t0, l0)) / length
            extend = (max(0.0, t0 - l0) + max(0.0, l1 - t1)) / length
            best = max(best, cover / (1.0 + 2.0 * extend))
        supports.append(best)
    return supports


def fit_quad(lines: list[dict], size: int):
    lines = sorted(lines, key=lambda l: -l["len"])[:TOP_LINES]
    margin = MARGIN_RATIO * size
    best = None
    for combo in itertools.combinations(range(len(lines)), 4):
        sel = [lines[i] for i in combo]
        for (a1, a2), (b1, b2) in (((0, 1), (2, 3)), ((0, 2), (1, 3)), ((0, 3), (1, 2))):
            if angle_between(sel[a1], sel[a2]) > PARALLEL_TOL or angle_between(sel[b1], sel[b2]) > PARALLEL_TOL:
                continue
            if not ORTHO_RANGE[0] <= angle_between(sel[a1], sel[b1]) <= ORTHO_RANGE[1]:
                continue
            pts = [intersect(sel[a1], sel[b1]), intersect(sel[a1], sel[b2]),
                   intersect(sel[a2], sel[b2]), intersect(sel[a2], sel[b1])]
            if any(p is None or not np.all(np.isfinite(p)) for p in pts):
                continue
            if any(not (margin <= p[0] <= size - margin and margin <= p[1] <= size - margin) for p in pts):
                continue
            quad = order_quad(pts)
            area_ratio = quad_area(quad) / (size * size)
            if area_ratio < MIN_AREA_RATIO:
                continue
            angles = quad_angles(quad)
            if max(angles) > 150 or min(angles) < 30:
                continue
            rect = float(np.mean([max(0.0, 1.0 - abs(a - 90.0) / 60.0) for a in angles]))
            support = min(side_support(quad, lines))
            score = support * rect * np.sqrt(area_ratio)
            if best is None or score > best[0]:
                best = (score, quad, support, area_ratio)
    return best


# ---------------------------------------------------------------- CLI

def detect(image_bgr: np.ndarray, model: str):
    session = ort.InferenceSession(model, providers=["CPUExecutionProvider"])
    inp = session.get_inputs()[0]
    size = int(inp.shape[2])
    out = session.run(None, {inp.name: preprocess(image_bgr, size)})[0]
    segments = decode_segments(out, size)
    lines = merge_collinear(segments) if len(segments) else []
    best = fit_quad(lines, size) if lines else None
    return size, segments, lines, best


def main() -> int:
    parser = argparse.ArgumentParser(description="M-LSD ONNX 参考实现 / 单图验收")
    parser.add_argument("--model", required=True)
    parser.add_argument("--image", required=True)
    parser.add_argument("--overlay", help="把线段与四边形画出来")
    parser.add_argument("--json", help="把结果写成 JSON")
    args = parser.parse_args()

    image = cv2.imdecode(np.fromfile(args.image, dtype=np.uint8), cv2.IMREAD_COLOR)
    if image is None:
        print("读不到图片：%s" % args.image, file=sys.stderr)
        return 1
    height, width = image.shape[:2]
    size, segments, lines, best = detect(image, args.model)

    result = {"input": size, "segments": int(len(segments)), "lines": int(len(lines))}
    if best is not None:
        score, quad, support, area_ratio = best
        sx, sy = width / size, height / size
        pixel = np.stack([quad[:, 0] * sx, quad[:, 1] * sy], axis=1)
        result.update({"quad": pixel.round(1).tolist(), "score": round(float(score), 4),
                       "support": round(float(support), 3), "area": round(float(area_ratio), 3)})
        print("四边形 %s  分数 %.3f  最小边支撑 %.2f  面积占比 %.3f"
              % (pixel.round(0).astype(int).tolist(), score, support, area_ratio))
    else:
        result["quad"] = None
        print("未找到四边形（%d 条线段 / %d 条合并线）" % (len(segments), len(lines)))

    if args.json:
        with open(args.json, "w", encoding="utf-8") as handle:
            json.dump(result, handle, ensure_ascii=False, indent=2)
    if args.overlay:
        vis = image.copy()
        sx, sy = width / size, height / size
        for s in segments:
            cv2.line(vis, (int(s[0] * sx), int(s[1] * sy)), (int(s[2] * sx), int(s[3] * sy)), (0, 255, 255), 4)
        if best is not None:
            quad = np.stack([best[1][:, 0] * sx, best[1][:, 1] * sy], axis=1).astype(np.int32)
            cv2.polylines(vis, [quad], True, (0, 0, 255), 8)
        cv2.imwrite(args.overlay, cv2.resize(vis, (width // 3, height // 3)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
