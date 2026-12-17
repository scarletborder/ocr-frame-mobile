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
    另出 qi（检测行 → query 下标）与两个 [Q,Q] 关系矩阵（rel_logits / roor_logits），
    端上按 PaddleX 官方 D²RO 算法解码阅读顺序。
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


def _find_cycle(n: int, edges: dict[tuple[int, int], float]) -> list[int] | None:
    graph: list[list[int]] = [[] for _ in range(n)]
    for i, j in edges:
        graph[i].append(j)
    visited = [False] * n
    on_stack = [False] * n

    def dfs(node: int, path: list[int]) -> list[int] | None:
        visited[node] = True
        on_stack[node] = True
        path.append(node)
        for neighbor in graph[node]:
            if not visited[neighbor]:
                cycle = dfs(neighbor, path)
                if cycle is not None:
                    return cycle
            elif on_stack[neighbor]:
                return path[path.index(neighbor):]
        path.pop()
        on_stack[node] = False
        return None

    for node in range(n):
        if not visited[node]:
            cycle = dfs(node, [])
            if cycle:
                return cycle
    return None


def _remove_cycles(n: int, edges: dict[tuple[int, int], float]) -> list[tuple[int, int]]:
    remaining = dict(edges)
    while True:
        cycle = _find_cycle(n, remaining)
        if cycle is None:
            break
        weakest: tuple[int, int] | None = None
        weakest_conf = 1e8
        for i, j in zip(cycle, cycle[1:] + cycle[:1]):
            if (i, j) in remaining and remaining[(i, j)] < weakest_conf:
                weakest = (i, j)
                weakest_conf = remaining[(i, j)]
        if weakest is None:
            break
        del remaining[weakest]
    return list(remaining.keys())


def _topological_sort(n: int, edges: list[tuple[int, int]],
                      rel_matrix: np.ndarray) -> list[int]:
    indegree = [0] * n
    graph: list[list[int]] = [[] for _ in range(n)]
    for i, j in edges:
        graph[i].append(j)
        indegree[j] += 1
    candidates = [i for i in range(n) if indegree[i] == 0]
    result: list[int] = []
    while candidates:
        if len(candidates) == 1:
            best = candidates[0]
        else:
            best = -1
            best_score = -1.0
            for candidate in candidates:
                score = sum(float(rel_matrix[candidate, other])
                            for other in candidates if other != candidate)
                if score > best_score or (score == best_score and (best < 0 or candidate < best)):
                    best = candidate
                    best_score = score
        candidates.remove(best)
        result.append(best)
        for neighbor in graph[best]:
            indegree[neighbor] -= 1
            if indegree[neighbor] == 0:
                candidates.append(neighbor)
    return result


def _connected_components(n: int, edges: list[tuple[int, int]]) -> list[list[int]]:
    parent = list(range(n))

    def find(node: int) -> int:
        while parent[node] != node:
            parent[node] = parent[parent[node]]
            node = parent[node]
        return node

    for i, j in edges:
        root_i, root_j = find(i), find(j)
        if root_i != root_j:
            parent[root_i] = root_j
    components: dict[int, list[int]] = {}
    for node in range(n):
        components.setdefault(find(node), []).append(node)
    return list(components.values())


def _get_order_single_image(roor: np.ndarray, rel: np.ndarray) -> np.ndarray:
    """PaddleX `_get_order_single_image` 的逐行等价实现。"""
    n = roor.shape[0]
    candidates = roor > 0
    np.fill_diagonal(candidates, False)
    edges = {
        (int(i), int(j)): float(roor[i, j])
        for i, j in zip(*np.nonzero(candidates))
    }
    dag_edges = _remove_cycles(n, edges)
    components = _connected_components(n, dag_edges)

    rel_scores = np.where(
        rel >= 0,
        1.0 / (1.0 + np.exp(-np.abs(rel))),
        np.exp(-np.abs(rel)) / (1.0 + np.exp(-np.abs(rel))),
    )
    np.fill_diagonal(rel_scores, 0.0)
    node_votes = np.sum(rel_scores, axis=0)

    sequences: dict[int, list[int]] = {}
    for ci, component in enumerate(components):
        if len(component) == 1:
            sequences[ci] = list(component)
            continue
        component_set = set(component)
        sorted_component = sorted(component)
        old_to_new = {old: new for new, old in enumerate(sorted_component)}
        new_to_old = {new: old for old, new in old_to_new.items()}
        mapped_edges = [
            (old_to_new[u], old_to_new[v])
            for u, v in dag_edges if u in component_set and v in component_set
        ]
        local_rel = rel_scores[np.ix_(sorted_component, sorted_component)]
        local_order = _topological_sort(len(component), mapped_edges, local_rel)
        sequences[ci] = [new_to_old[index] for index in local_order]

    component_avg = [
        (float(np.mean([node_votes[node] for node in component])), ci)
        for ci, component in enumerate(components)
    ]
    component_avg.sort(key=lambda item: item[0])

    order_list: list[int] = []
    for _, ci in component_avg:
        order_list.extend(sequences[ci])
    positions = np.zeros(n, dtype=np.int64)
    for rank, node in enumerate(order_list):
        positions[node] = rank
    return positions


def decode_reading_order(precedence: np.ndarray, successor: np.ndarray,
                         query_index: np.ndarray, items: list[int]) -> list[int] | None:
    """与 core.cpp::DecodeReadingOrder 同算法的 PaddleX V4 官方 D²RO 参考实现。

    precedence / successor 是原始 logits；query_index 按检测行号保存 qi。
    items 是保留下来的检测行号；返回与之等长的排名（0 起，越小越靠前；
    同一 query 的多个检测结果共享排名）。
    """
    count = len(items)
    if count == 0:
        return []
    queries = precedence.shape[0]
    if precedence.shape != (queries, queries) or successor.shape != (queries, queries):
        return None
    qi = np.asarray(query_index, dtype=np.int64).reshape(-1)
    if any(item < 0 or item >= len(qi) for item in items):
        return None
    if count == 1:
        return [0]

    query_of_item = qi[items]
    if np.any(query_of_item < 0) or np.any(query_of_item >= queries):
        return None
    unique_qi, inverse = np.unique(query_of_item, return_inverse=True)
    sub_roor = successor[np.ix_(unique_qi, unique_qi)]
    sub_rel = precedence[np.ix_(unique_qi, unique_qi)]
    sub_pos = _get_order_single_image(sub_roor, sub_rel)
    return sub_pos[inverse].astype(np.int64).tolist()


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
        qi = next(
            (np.asarray(out).reshape(-1) for out in outputs
             if out.ndim in (1, 2) and np.issubdtype(out.dtype, np.integer) and out.size > 1),
            None,
        )
        relations = [out for out in outputs if out.ndim == 3 and out.shape[1] == out.shape[2]]
        if qi is not None and len(qi) >= len(detection) and len(relations) >= 2:
            # 后继矩阵把对角线置成大负数，rel_logits 的对角线是 0：按数据判，不靠导出顺序。
            first, second = relations[0][0], relations[1][0]
            if float(np.diag(first).mean()) < float(np.diag(second).mean()):
                successor, precedence = first, second
            else:
                successor, precedence = second, first
            rank = decode_reading_order(
                precedence, successor, qi[:len(detection)], [int(i) for i in kept]
            )
            if rank is None:
                print("!! qi 或关系矩阵不可用，改用几何顺序", file=sys.stderr)
        else:
            print("!! V4 缺少 qi 或两个阅读顺序关系矩阵，改用几何顺序", file=sys.stderr)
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
