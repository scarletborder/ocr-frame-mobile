#!/usr/bin/env python3
"""在桌面端复跑 iOS 端完全相同的版面预处理/后处理，用于核对坐标与阈值。

本脚本是 impl/shard/src/core.cpp + src/engines/ort_layout.cpp 的参考实现，
两版模型共用同一套预处理（官方 `inference.yml` 逐条对齐）：
  · Resize：target_size 800x800、keep_ratio=false → 横竖各自**拉伸**，不补边
  · NormalizeImage：norm_type=none、mean 0、std 1 → **只除以 255**（不减均值不除方差）
  · im_shape=[原图高, 原图宽]、scale_factor=[1,1]

检测输出按列数区分：
  · PP-DocLayoutV3：[N,7] = [class_id, score, x1, y1, x2, y2, order]，顺序就在末列；
  · PP-DocLayoutV4：[N,10] = [class_id, score, 四点 x,y]（左上→右上→右下→左下），
    另出两个 [Q,Q] 关系矩阵（precedence / successor），端上按 D²RO 解码阅读顺序。
    两者的坐标都**已是原图像素**，再除一次缩放比会把正文缩到页面上半部分。

历史坑（2026-11-27 实测，同一页用官方 pdmodel 对照）：
  改用「letterbox + 补 114 + (x/255-mean)/std」后，整页只剩 3 条候选且正文被当成 image；
  再叠加「除一次缩放比」会把整段正文框缩到页面上半部分 → 端上表现为文本被截断。

用法：
    pip install onnxruntime numpy pillow
    python tools/verify_layout_onnx.py --model PP-DocLayoutV4.onnx --image page.png
"""
from __future__ import annotations

import argparse
import sys
from pathlib import Path

import numpy as np
from PIL import Image

SIDE = 800

LABELS = [
    "abstract", "algorithm", "aside_text", "chart", "content",
    "display_formula", "doc_title", "figure_title", "footer", "footer_image",
    "footnote", "formula_number", "header", "header_image", "image",
    "inline_formula", "number", "paragraph_title", "reference", "reference_content",
    "seal", "table", "text", "vertical_text", "vision_footnote",
]
SKIP_ORDER = {
    "figure_title", "vision_footnote", "image", "chart", "table",
    "header", "header_image", "footer", "footer_image", "footnote", "aside_text",
}


def stretch(image: Image.Image) -> np.ndarray:
    """官方：拉伸到 800x800（不保持比例、不补边），只 /255。"""
    array = np.asarray(image.convert("RGB").resize((SIDE, SIDE), Image.BILINEAR), dtype=np.float32)
    chw = np.transpose(array / 255.0, (2, 0, 1))[None, ...]
    return np.ascontiguousarray(chw)


def decode_reading_order(precedence: np.ndarray, successor: np.ndarray,
                         items: list[int]) -> list[int] | None:
    """与 core.cpp::DecodeReadingOrder 同算法的 D²RO 参考实现。

    precedence[i,j] > 0 → i 在 j 之前；successor[i,j] > 0 → j 直接接在 i 之后。
    items 是保留下来的检测行号；返回与之等长的排名（0 起，越小越靠前）。
    """
    count = len(items)
    queries = precedence.shape[0]
    if count == 0 or precedence.shape != (queries, queries) or successor.shape != (queries, queries):
        return None
    if any(item < 0 or item >= queries for item in items):
        return None

    def before(a: int, b: int) -> bool:
        return float(precedence[items[a], items[b]]) > 0.0

    # ① 后继关系 → DAG：按分数从强到弱贪心加边，成环的边丢掉。
    edges: list[tuple[int, int, float]] = []
    for a in range(count):
        for b in range(count):
            if a != b and float(successor[items[a], items[b]]) > 0.0:
                edges.append((a, b, float(successor[items[a], items[b]])))
    edges.sort(key=lambda edge: (-edge[2], edge[0], edge[1]))
    nxt: list[set[int]] = [set() for _ in range(count)]

    def reaches(start: int, target: int) -> bool:
        stack = [start]
        seen: set[int] = set()
        while stack:
            node = stack.pop()
            if node == target:
                return True
            if node in seen:
                continue
            seen.add(node)
            stack.extend(nxt[node])
        return False

    for a, b, _ in edges:
        if not reaches(b, a):
            nxt[a].add(b)

    # ② 弱连通分量
    parent = list(range(count))

    def find(node: int) -> int:
        while parent[node] != node:
            parent[node] = parent[parent[node]]
            node = parent[node]
        return node

    for a in range(count):
        for b in nxt[a]:
            ra, rb = find(a), find(b)
            if ra != rb:
                parent[rb] = ra
    components: dict[int, list[int]] = {}
    for i in range(count):
        components.setdefault(find(i), []).append(i)
    members_list = list(components.values())

    # ③ 分量内拓扑排序，同层按 precedence 票数
    indegree = [0] * count
    for a in range(count):
        for b in nxt[a]:
            indegree[b] += 1

    def votes(node: int, members: list[int]) -> int:
        return sum(1 for other in members if other != node and before(other, node))

    ordered: list[list[int]] = []
    for members in members_list:
        ready = [i for i in members if indegree[i] == 0]
        done: set[int] = set()
        sequence: list[int] = []
        while ready:
            ready.sort(key=lambda i: (votes(i, members), i))
            node = ready.pop(0)
            if node in done:
                continue
            done.add(node)
            sequence.append(node)
            for following in nxt[node]:
                if following in done:
                    continue
                indegree[following] -= 1
                if indegree[following] == 0:
                    ready.append(following)
        sequence.extend(i for i in members if i not in done)
        ordered.append(sequence)

    # ④ 分量之间按 precedence 投票
    wins = lambda a, b: (sum(1 for i in a for j in b if before(i, j))
                         - sum(1 for i in a for j in b if before(j, i)))
    scores = [sum(1 if wins(component, other) > 0 else (-1 if wins(component, other) < 0 else 0)
                  for k, other in enumerate(ordered) if k != index)
              for index, component in enumerate(ordered)]
    component_order = sorted(range(len(ordered)), key=lambda k: (-scores[k], ordered[k][0]))

    rank = [-1] * count
    position = 0
    for component in component_order:
        for node in ordered[component]:
            rank[node] = position
            position += 1
    return rank


def main() -> int:
    parser = argparse.ArgumentParser(description="校验 PP-DocLayoutV3 / V4 ONNX 的 I/O 与坐标")
    parser.add_argument("--model", required=True, type=Path)
    parser.add_argument("--image", required=True, type=Path)
    parser.add_argument("--score", type=float, default=0.4)
    args = parser.parse_args()

    import onnxruntime as ort

    session = ort.InferenceSession(str(args.model), providers=["CPUExecutionProvider"])
    print("inputs :", [(item.name, item.shape, item.type) for item in session.get_inputs()])
    print("outputs:", [(item.name, item.shape, item.type) for item in session.get_outputs()])

    image = Image.open(args.image)
    width, height = image.size
    chw = stretch(image)

    feed: dict[str, np.ndarray] = {}
    for item in session.get_inputs():
        if item.name == "image":
            feed[item.name] = chw
        elif item.name == "im_shape":
            feed[item.name] = np.array([[height, width]], dtype=np.float32)
        elif item.name == "scale_factor":
            # 固定 1：图内已按 im_shape 反算回原图坐标，传 1/r 会二次缩放。
            feed[item.name] = np.array([[1.0, 1.0]], dtype=np.float32)
        else:
            print(f"!! 未知输入 {item.name}：模型不是 PaddleX 导出形态", file=sys.stderr)
            return 2

    outputs = session.run(None, feed)
    detection = next((out for out in outputs
                      if out.ndim == 2 and out.shape[-1] in (7, 10)), None)
    if detection is None:
        print("!! 没有 [N,7] / [N,10] 检测输出，实际 shape：",
              [out.shape for out in outputs], file=sys.stderr)
        return 2

    stride = int(detection.shape[-1])
    print(f"\n检测输出：{detection.shape} → "
          f"{'V4 四点框' if stride == 10 else 'V3 矩形框'}，原图 {width}x{height}")

    kept = np.where(detection[:, 1] >= args.score)[0]
    rows = detection[kept]
    print(f"共 {len(rows)} 个候选（score >= {args.score}）")

    def label_at(index: int) -> str:
        class_id = int(round(float(rows[index, 0])))
        return LABELS[class_id] if 0 <= class_id < len(LABELS) else f"cls{class_id}"

    order_column: list[int] = []
    rank: list[int] | None = None
    if stride == 10:
        relations = [out for out in outputs if out.ndim == 3 and out.shape[1] == out.shape[2]]
        if len(relations) >= 2:
            # 后继矩阵把对角线置成大负数，precedence 的对角线是 0：按数据判，不靠导出顺序。
            first, second = relations[0][0], relations[1][0]
            if float(np.diag(first).mean()) < float(np.diag(second).mean()):
                successor, precedence = first, second
            else:
                successor, precedence = second, first
            rank = decode_reading_order(precedence, successor, [int(i) for i in kept])
            if rank is None:
                print("!! 关系矩阵形状不符，改用几何顺序", file=sys.stderr)
        else:
            print("!! V4 缺少两个阅读顺序关系矩阵，改用几何顺序", file=sys.stderr)
        if rank is None:
            # 与 core.cpp 一致：V4 没有 order_key，按外接框上→下、左→右兜底。
            def geometry_key(index: int) -> tuple[float, float, int]:
                x1, y1 = rows[index, 2:10].reshape(4, 2).min(axis=0)
                return float(y1), float(x1), index

            order = sorted(range(len(kept)), key=geometry_key)
            order_column = list(range(len(kept)))
        else:
            order_column = rank
            order = sorted(range(len(kept)), key=lambda i: order_column[i])
    else:
        order = sorted(range(len(kept)), key=lambda i: float(rows[i, 6]))

    if stride == 10:
        # 与 core.cpp 一致：编号只发给参与阅读顺序的标签，skip 标签显示 "-"。
        numbered = [-1] * len(kept)
        next_number = 1
        for i in order:
            if label_at(i) not in SKIP_ORDER:
                numbered[i] = next_number
                next_number += 1
        order_column = numbered

    print(f"{'order':>6}{'label':<18}{'score':>7}   bbox(x1,y1,x2,y2)")
    for i in order:
        row = rows[i]
        label = label_at(i)
        if stride == 10:
            points = row[2:10].reshape(4, 2)
            x1, y1 = points.min(axis=0)
            x2, y2 = points.max(axis=0)
            order_text = str(order_column[i]) if order_column[i] > 0 else "-"
        else:
            x1, y1, x2, y2 = row[2:6]
            order_text = f"{row[6]:.0f}"
        skipped = "  (不排序)" if label in SKIP_ORDER else ""
        inside = 0 <= x1 and 0 <= y1 and x2 <= width and y2 <= height
        warn = "" if inside else "  !! 框越出页面"
        print(f"{order_text:>6}{label:<18}{row[1]:>7.3f}   "
              f"({x1:.0f},{y1:.0f},{x2:.0f},{y2:.0f}){skipped}{warn}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
