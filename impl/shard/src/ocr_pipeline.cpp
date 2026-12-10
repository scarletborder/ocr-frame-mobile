// 传统 OCR 线整页编排：版面区域检测（可选）→ 文本检测 → 文本识别 → 阅读顺序 → Markdown。
//
// 与 PP-StructureV3 的对应关系：
//   LayoutDetection（可选）  → 只用来给文本行**贴区域标签**与排阅读顺序，不做整块裁切识别；
//   TextDetection           → DB 检测出文本行；
//   TextRecognition         → 逐行 CTC 识别；
//   SealTextDetection       → 复用 DB 检测 + 识别，结果标 `seal`；
//   表格 / 公式 / 图表       → 子产线解码器尚未实装（与后端 FIX-20261113-01 同源缺口），
//                             开关打开时记一条可读日志并跳过，绝不让整页失败。
//
// 为什么是「行级 block」而不是「区域级 block」：端上叠加层按块画框、按块点选校对，
// 行级框才能点中具体一行；区域只作为标签来源，颜色与分组由 `RegionType(label)` 决定。
#include "vlcore/ocr.hpp"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <string>
#include <utility>
#include <vector>

namespace vlcore {
namespace {

void SetError(std::string* error, const std::string& message) {
    if (error != nullptr) *error = message;
}

std::string Fixed(double value, int precision) {
    char buffer[32];
    std::snprintf(buffer, sizeof(buffer), "%.*f", precision, value);
    return std::string(buffer);
}

double Since(const std::chrono::steady_clock::time_point& started) {
    return std::chrono::duration<double>(std::chrono::steady_clock::now() - started).count();
}

float IntersectionArea(const Rect& a, const Rect& b) {
    const float w = std::min(a.x2, b.x2) - std::max(a.x1, b.x1);
    const float h = std::min(a.y2, b.y2) - std::max(a.y1, b.y1);
    if (w <= 0.f || h <= 0.f) return 0.f;
    return w * h;
}

bool Contains(const Rect& outer, const Rect& inner) {
    return outer.x1 <= inner.x1 && outer.y1 <= inner.y1 &&
           outer.x2 >= inner.x2 && outer.y2 >= inner.y2;
}

/// 文本行归属的区域：merge_mode 与官方 `layout_merge_bboxes_mode` 语义对齐。
///   large（默认）：优先面积大的区域（正文大框吃掉落在里面的小框）；
///   small        ：优先面积小的区域（表格 / 图注等小框不被正文吞掉）；
///   union        ：取重叠面积最大的区域。
int RegionForLine(const Rect& line, const std::vector<Block>& regions, int merge_mode) {
    int best = -1;
    float best_score = 0.f;
    const float line_area = std::max(1.f, line.Area());
    for (size_t i = 0; i < regions.size(); i++) {
        const Rect& region = regions[i].box;
        const float overlap = IntersectionArea(line, region);
        if (overlap <= 0.f) continue;
        const bool inside = Contains(region, line);

        float score = 0.f;
        switch (merge_mode) {
        case 1:  // small：完全包含优先，其次按区域面积取小
            if (!inside && overlap / line_area < 0.5f) continue;
            score = 1.f / std::max(1.f, region.Area());
            break;
        case 2:  // union：重叠面积最大
            score = overlap;
            break;
        default:  // large：完全包含优先，其次按区域面积取大
            if (!inside && overlap / line_area < 0.5f) continue;
            score = region.Area();
            break;
        }
        if (score > best_score) {
            best_score = score;
            best = static_cast<int>(i);
        }
    }
    return best;
}

/// 把一组文本行块按阅读顺序摊平成 Markdown：同一行内用空格连接，换行 / 换区域另起段落。
std::string RenderText(const std::vector<Block>& blocks) {
    std::string out;
    const Block* previous = nullptr;
    for (const Block& block : blocks) {
        if (block.text.empty()) continue;
        if (!out.empty() && previous != nullptr) {
            const float gap = block.box.y1 - previous->box.y2;
            const float tolerance = std::max(8.f, previous->box.Height() * 0.8f);
            const bool same_row = previous->label == block.label && gap < tolerance &&
                                  gap > -previous->box.Height();
            out += same_row ? " " : "\n\n";
        }
        out += block.text;
        previous = &block;
    }
    return out;
}

}  // namespace

OcrPipeline::OcrPipeline(std::unique_ptr<LayoutEngine> layout,
                         std::unique_ptr<TextDetEngine> det,
                         std::unique_ptr<TextRecEngine> rec,
                         std::unique_ptr<TextDetEngine> seal,
                         const OcrParams& params)
    : layout_(std::move(layout)), det_(std::move(det)), rec_(std::move(rec)),
      seal_(std::move(seal)), params_(params) {}

bool OcrPipeline::Run(const RgbBuffer& page, const std::function<void(int, int)>& progress,
                      std::string* markdown, std::vector<Block>* blocks, double* seconds,
                      std::string* error) {
    const auto started = std::chrono::steady_clock::now();

    if (!page.Valid()) {
        SetError(error, "待识别图片无效（无法解码）。");
        return false;
    }
    if (det_ == nullptr) {
        SetError(error, "尚未加载文本检测模型，无法开始识别。");
        return false;
    }
    if (rec_ == nullptr) {
        SetError(error, "尚未加载文本识别模型，无法开始识别。");
        return false;
    }

    // ---- ① 版面区域（可选）----
    std::vector<Block> regions;
    if (layout_ != nullptr && params_.use_layout_detection) {
        LayoutInput input;
        LayoutParams layout_params;
        layout_params.score_threshold = params_.layout_threshold;
        if (!params_.layout_nms) {
            // 关闭 NMS：把同类 / 异类 IoU 阈值抬到不可能触发的值（官方 layout_nms=false 的等价做法）。
            layout_params.same_class_iou = 1.01f;
            layout_params.cross_class_iou = 1.01f;
        }
        if (BuildLayoutInput(page, &input)) {
            std::vector<float> rows;
            LayoutOrder order;
            int stride = 7;
            std::string layout_error;
            if (layout_->RunWithOrder(input, page.width, page.height, &rows, &order, &stride,
                                      &layout_error)) {
                const int row_count = stride > 0
                    ? static_cast<int>(rows.size() / static_cast<size_t>(stride)) : 0;
                // 版面槽位可与 VL 线共用同一份权重：V4 是 [N,10] 四点框 + D²RO 阅读顺序，
                // V3 是 [N,7] 矩形 + 末列 order_key。这里必须与 VL 线走同一套解码，
                // 否则把 V4 当 7 列读会让区域框错位、标签串到邻行。
                regions = stride >= 10
                    ? DecodeLayoutQuad(rows.data(), row_count, page.width, page.height,
                                       layout_params, order.Valid() ? &order : nullptr)
                    : DecodeLayout(rows.data(), row_count, page.width, page.height, layout_params);
                // layout_unclip_ratio：区域框按比例外扩（1.0 = 不扩），与官方同名字段一致。
                if (std::fabs(params_.layout_unclip_ratio - 1.f) > 1e-3f) {
                    for (Block& region : regions) {
                        const float cx = (region.box.x1 + region.box.x2) * 0.5f;
                        const float cy = (region.box.y1 + region.box.y2) * 0.5f;
                        const float half_w = region.box.Width() * 0.5f * params_.layout_unclip_ratio;
                        const float half_h = region.box.Height() * 0.5f * params_.layout_unclip_ratio;
                        region.box.x1 = std::max(0.f, cx - half_w);
                        region.box.y1 = std::max(0.f, cy - half_h);
                        region.box.x2 = std::min(static_cast<float>(page.width), cx + half_w);
                        region.box.y2 = std::min(static_cast<float>(page.height), cy + half_h);
                    }
                }
                LogLine(kLogInfo, "版面区域检测：检出 " + std::to_string(regions.size()) + " 个区域");
            } else {
                // 版面是可选模块：失败不阻断，退化成「整页纯文本」。
                LogLine(kLogWarn, "版面区域检测失败，本页按纯文本处理：" + layout_error);
            }
        } else {
            LogLine(kLogWarn, "版面区域检测预处理失败，本页按纯文本处理");
        }
    }

    // ---- ② 文本检测 ----
    std::vector<TextLine> lines;
    std::string det_error;
    if (!det_->Run(page, params_, &lines, &det_error)) {
        SetError(error, det_error.empty() ? std::string("文本检测失败。") : det_error);
        return false;
    }
    if (lines.empty()) {
        if (markdown != nullptr) *markdown = std::string();
        if (blocks != nullptr) blocks->clear();
        if (seconds != nullptr) *seconds = Since(started);
        LogLine(kLogWarn, "文本检测没有检出任何文本行（可能是空白页或图片过糊）");
        return true;
    }

    // ---- ③ 逐行识别（先按几何顺序跑，RTL 判定后再调整块顺序）----
    std::vector<int> order = OrderTextLines(lines);
    const int total = static_cast<int>(lines.size());
    std::vector<Block> text_blocks(static_cast<size_t>(total));
    int done = 0;
    int failed = 0;
    for (int index : order) {
        const TextLine& line = lines[static_cast<size_t>(index)];
        Block block;
        block.box = line.box;
        block.label = "text";
        block.score = line.score;

        const RgbBuffer crop = CropRgb(page, line.box, 0.02f);
        std::string text;
        float confidence = 0.f;
        std::string rec_error;
        if (crop.Valid() && rec_->Run(crop, &text, &confidence, &rec_error)) {
            block.text = text;
            block.recognized = true;
            if (confidence > 0.f) block.score = confidence;
            // text_rec_score_thresh：低于预设下限的行**保留**，但带一句人话提示，方便端上标「需校对」。
            if (params_.rec_score_thresh > 0.f && confidence > 0.f &&
                confidence < params_.rec_score_thresh) {
                block.error = "置信度低于预设下限（" + Fixed(params_.rec_score_thresh, 2) + "）";
            }
        } else {
            block.recognized = false;
            block.error = rec_error.empty() ? std::string("文本识别失败（无详细信息）") : rec_error;
            failed += 1;
        }
        text_blocks[static_cast<size_t>(index)] = std::move(block);

        done += 1;
        if (progress) progress(done, total);
    }

    // ---- ④ 印章文本（可选，独立一路检测）----
    std::vector<Block> seal_blocks;
    if (seal_ != nullptr && params_.use_seal_recognition) {
        std::vector<TextLine> seals;
        std::string seal_error;
        if (seal_->Run(page, params_, &seals, &seal_error)) {
            for (const TextLine& line : seals) {
                const RgbBuffer crop = CropRgb(page, line.box, 0.02f);
                if (!crop.Valid()) continue;
                Block block;
                block.box = line.box;
                block.label = "seal";
                block.score = line.score;
                std::string text;
                float confidence = 0.f;
                std::string rec_error;
                if (rec_->Run(crop, &text, &confidence, &rec_error)) {
                    block.text = text;
                    block.recognized = true;
                    if (confidence > 0.f) block.score = confidence;
                } else {
                    block.recognized = false;
                    block.error = rec_error;
                }
                seal_blocks.push_back(std::move(block));
            }
            LogLine(kLogInfo, "印章文本检测：检出 " + std::to_string(seals.size()) + " 行");
        } else {
            LogLine(kLogWarn, "印章文本检测失败，已跳过：" + seal_error);
        }
    }

    // ---- ⑤ 尚未实装的子产线：开关打开时明确说明跳过原因 ----
    if (params_.use_table_recognition) {
        LogLine(kLogWarn, "表格结构识别：本构建未实装该子产线，表格区域按文本行输出");
    }
    if (params_.use_formula_recognition) {
        LogLine(kLogWarn, "公式识别：本构建未实装该子产线，公式区域按文本行输出");
    }
    if (params_.use_chart_recognition) {
        LogLine(kLogWarn, "图表解析：本构建未实装该子产线，图表区域不输出内容");
    }

    // ---- ⑥ RTL 页面：行内改成从右到左（只调块顺序，不动文本内容）----
    std::string joined;
    for (const Block& block : text_blocks) joined += block.text;
    if (RtlRatio(joined) > 0.5f) {
        order = ReverseRowsRightToLeft(lines, order);
        LogLine(kLogInfo, "阅读顺序：识别为 RTL 页面，行内按右到左排序");
    }

    // rank[index] = 该文本行在阅读顺序里的位次（用于区域内排序）。
    std::vector<int> rank(static_cast<size_t>(total), 0);
    for (size_t i = 0; i < order.size(); i++) rank[static_cast<size_t>(order[i])] = static_cast<int>(i);

    // ---- ⑦ 区域标签 + 阅读顺序 ----
    std::vector<Block> result;
    result.reserve(text_blocks.size() + seal_blocks.size());
    if (!regions.empty()) {
        std::vector<std::vector<int>> by_region(regions.size());
        std::vector<int> loose;
        for (int index = 0; index < total; index++) {
            const int region = RegionForLine(text_blocks[static_cast<size_t>(index)].box, regions,
                                             params_.layout_merge_mode);
            if (region >= 0) by_region[static_cast<size_t>(region)].push_back(index);
            else loose.push_back(index);
        }
        const auto by_reading_order = [&](int a, int b) {
            return rank[static_cast<size_t>(a)] < rank[static_cast<size_t>(b)];
        };
        for (size_t r = 0; r < regions.size(); r++) {
            std::vector<int>& members = by_region[r];
            std::sort(members.begin(), members.end(), by_reading_order);
            const std::string label = regions[r].label;
            for (int index : members) {
                Block block = text_blocks[static_cast<size_t>(index)];
                block.label = label;
                result.push_back(std::move(block));
            }
            if (members.empty()) {
                // 没有文本行的区域（插图 / 图表 / 空表格）也保留一个块，端上能画出区域并说明原因。
                Block block = regions[r];
                block.text.clear();
                block.recognized = false;
                block.error = "该区域没有检出文本行";
                result.push_back(std::move(block));
            }
        }
        std::sort(loose.begin(), loose.end(), by_reading_order);
        for (int index : loose) result.push_back(text_blocks[static_cast<size_t>(index)]);
    } else {
        for (int index : order) result.push_back(text_blocks[static_cast<size_t>(index)]);
    }
    // 印章不在正文阅读流里，永远排在最后。
    for (Block& block : seal_blocks) result.push_back(std::move(block));

    for (size_t i = 0; i < result.size(); i++) result[i].order = static_cast<int>(i);

    // ---- ⑧ Markdown ----
    std::vector<Block> readable;
    readable.reserve(result.size());
    for (const Block& block : result) {
        if (!block.text.empty()) readable.push_back(block);
    }

    if (markdown != nullptr) *markdown = RenderText(readable);
    if (blocks != nullptr) *blocks = result;
    const double elapsed = Since(started);
    if (seconds != nullptr) *seconds = elapsed;
    LogLine(failed > 0 ? kLogWarn : kLogInfo,
            "传统 OCR 汇总：文本行 " + std::to_string(total) + "，未识别 " +
                std::to_string(failed) + "，总用时 " + Fixed(elapsed, 2) + " s");
    return true;
}

}  // namespace vlcore
