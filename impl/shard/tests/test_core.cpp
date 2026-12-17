// 共享核心的桌面单测：不需要任何模型，验证标签规则、版面后处理与 Markdown 合并。
//   cmake -S impl/shard -B build-shard && cmake --build build-shard && ctest --test-dir build-shard
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

#include "vlcore/core.hpp"
#include "vlcore/engines.hpp"
#include "vlcore/geometry.hpp"
#include "vlcore/pipeline.hpp"

namespace {

int g_failures = 0;

void Expect(bool condition, const std::string& message) {
    if (!condition) {
        std::printf("FAIL: %s\n", message.c_str());
        g_failures++;
    }
}

void ExpectNear(float actual, float expected, float tolerance, const std::string& message) {
    Expect(std::fabs(actual - expected) <= tolerance,
           message + "（actual=" + std::to_string(actual) + " expected=" + std::to_string(expected) + "）");
}

vlcore::RgbBuffer MakeImage(int width, int height, uint8_t value) {
    vlcore::RgbBuffer image;
    image.width = width;
    image.height = height;
    image.pixels.assign(static_cast<size_t>(width) * height * 3, value);
    return image;
}

void TestLabelTable() {
    Expect(vlcore::kLabels.size() == 25, "标签表必须是 25 类");
    Expect(std::string(vlcore::kLabels[0]) == "abstract", "class_id 0 = abstract");
    Expect(std::string(vlcore::kLabels[6]) == "doc_title", "class_id 6 = doc_title");
    Expect(std::string(vlcore::kLabels[22]) == "text", "class_id 22 = text");
    Expect(std::string(vlcore::kLabels[24]) == "vision_footnote", "class_id 24 = vision_footnote");
}

void TestLabelRules() {
    // 官方 SKIP_ORDER_LABELS：11 类
    int skip_count = 0;
    for (const char* label : vlcore::kLabels) {
        if (vlcore::IsSkipOrder(label)) skip_count++;
    }
    Expect(skip_count == 11, "跳过排序的标签必须正好 11 个");

    Expect(vlcore::IsSkipOrder("table"), "table 不参与阅读顺序编号");
    Expect(!vlcore::IsSkipOrder("text"), "text 参与阅读顺序编号");
    Expect(vlcore::IsMarkdownIgnored("header"), "header 不进 Markdown");
    Expect(!vlcore::IsMarkdownIgnored("paragraph_title"), "paragraph_title 进 Markdown");

    // 纯插图不送 VLM；chart / seal 在本预设下关闭识别
    Expect(!vlcore::ShouldRecognize("image"), "image 不送 VLM");
    Expect(!vlcore::ShouldRecognize("header_image"), "header_image 不送 VLM");
    Expect(!vlcore::ShouldRecognize("chart"), "chart 在本预设下不送 VLM");
    Expect(vlcore::ShouldRecognize("table"), "table 要送 VLM");

    Expect(vlcore::PromptFor("table") == "Table Recognition:", "table 提示词");
    Expect(vlcore::PromptFor("display_formula") == "Formula Recognition:", "公式提示词");
    Expect(vlcore::PromptFor("formula_number") == "OCR:", "formula_number 走 OCR 提示词");
    Expect(vlcore::PromptFor("text") == "OCR:", "正文提示词");

    Expect(vlcore::RegionType("doc_title") == "heading", "doc_title → heading");
    Expect(vlcore::RegionType("image") == "image", "image → image");
    Expect(vlcore::RegionType("aside_text") == "ignore", "aside_text → ignore");
}

void TestLayoutInput() {
    const vlcore::RgbBuffer image = MakeImage(400, 200, 255);
    vlcore::LayoutInput input;
    Expect(vlcore::BuildLayoutInput(image, &input), "版面预处理应成功");
    Expect(input.side == 800, "输入边长固定 800");
    Expect(input.chw.size() == static_cast<size_t>(800) * 800 * 3, "CHW 元素数");

    // 官方 norm_type=none → 只除以 255，白色像素应为 1.0（不做 mean/std）
    ExpectNear(input.chw[0], 1.f, 1e-3f, "白色像素只做 /255");

    // keep_ratio=false → 整张画布都是内容，右下角同样是白（不是补边灰）
    const size_t corner_index = static_cast<size_t>(799) * 800 + 799;
    ExpectNear(input.chw[corner_index], 1.f, 1e-3f, "右下角无补边");

    // 横竖各自拉伸：400x200 的图，y=799 映射回原图 y≈199、x=799 → x≈399，仍是白
    const size_t bottom_left = static_cast<size_t>(799) * 800;
    ExpectNear(input.chw[bottom_left], 1.f, 1e-3f, "底部一行仍是内容");

    // 拉伸而不是 letterbox：左半黑、右半白时，x=399/400 必须是黑白分界（letterbox 会把内容挤到左上）
    vlcore::RgbBuffer split = MakeImage(800, 400, 0);
    for (int y = 0; y < split.height; y++) {
        for (int x = 400; x < split.width; x++) {
            const size_t index = (static_cast<size_t>(y) * split.width + x) * 3;
            split.pixels[index] = split.pixels[index + 1] = split.pixels[index + 2] = 255;
        }
    }
    vlcore::LayoutInput stretched;
    Expect(vlcore::BuildLayoutInput(split, &stretched), "黑右白图应预处理成功");
    const size_t plane = static_cast<size_t>(800) * 800;
    ExpectNear(stretched.chw[static_cast<size_t>(400) * 800 + 399], 0.f, 1e-3f, "分界线左侧为黑");
    ExpectNear(stretched.chw[static_cast<size_t>(400) * 800 + 400], 1.f, 1e-3f, "分界线右侧为白");
    ExpectNear(stretched.chw[plane + static_cast<size_t>(799) * 800 + 799], 1.f, 1e-3f, "G 通道右下为白");
}

void TestCrop() {
    const vlcore::RgbBuffer image = MakeImage(100, 80, 10);
    const vlcore::Rect box{20.f, 10.f, 60.f, 50.f};
    const vlcore::RgbBuffer crop = vlcore::CropRgb(image, box);
    Expect(crop.Valid(), "裁块结果有效");
    Expect(crop.width >= 40 && crop.width <= 44, "裁块宽度含少量外扩");
    Expect(crop.height >= 40 && crop.height <= 44, "裁块高度含少量外扩");

    const vlcore::RgbBuffer outside = vlcore::CropRgb(image, vlcore::Rect{200.f, 200.f, 260.f, 260.f});
    Expect(!outside.Valid(), "完全越界的框返回空");
}

void TestNormalizeGridCoverage() {
    const int gw = 5, gh = 4;
    // 平直页：网格对称内收 20%（四边落在 ±0.8），归一化后必须放大到整页。
    std::vector<float> gx(gw * gh), gy(gw * gh);
    for (int r = 0; r < gh; ++r) {
        for (int c = 0; c < gw; ++c) {
            gx[r * gw + c] = -0.8f + 1.6f * c / (gw - 1);
            gy[r * gw + c] = -0.8f + 1.6f * r / (gh - 1);
        }
    }
    float sx = 1.f, cx = 0.f, sy = 1.f, cy = 0.f;
    std::string reason;
    Expect(vlcore::NormalizeGridCoverage(gx, gy, gw, gh, &sx, &cx, &sy, &cy, &reason),
           "内收网格应能归一化");
    ExpectNear(sx, 1.25f, 1e-4f, "x 缩放 = 2 / 1.6");
    ExpectNear(sy, 1.25f, 1e-4f, "y 缩放 = 2 / 1.6");
    ExpectNear(cx, 0.f, 1e-5f, "对称网格中心为 0");
    ExpectNear(cy, 0.f, 1e-5f, "对称网格中心为 0");

    // 边界倾斜（左边界 -0.9…-0.7）：必须按最靠内的 -0.7 放大，才能保证每一行都采到纸边。
    for (int r = 0; r < gh; ++r) {
        gx[r * gw] = -0.9f + 0.2f * r / (gh - 1);
    }
    Expect(vlcore::NormalizeGridCoverage(gx, gy, gw, gh, &sx, &cx, &sy, &cy, &reason),
           "倾斜边界网格应能归一化");
    float left_after = -10.f;
    for (int r = 0; r < gh; ++r) {
        left_after = std::max(left_after, (gx[r * gw] - cx) * sx);
    }
    Expect(left_after <= -1.f + 1e-4f, "最靠内的左边界也要落到 -1（否则仍会裁边）");

    // 已经覆盖整幅的网格保持原样（不缩小）。
    for (int r = 0; r < gh; ++r) {
        for (int c = 0; c < gw; ++c) {
            gx[r * gw + c] = -1.1f + 2.2f * c / (gw - 1);
            gy[r * gw + c] = -1.1f + 2.2f * r / (gh - 1);
        }
    }
    Expect(vlcore::NormalizeGridCoverage(gx, gy, gw, gh, &sx, &cx, &sy, &cy, &reason),
           "已覆盖整幅的网格应通过");
    ExpectNear(sx, 1.f, 1e-5f, "不向内收时不放大");
    ExpectNear(sy, 1.f, 1e-5f, "不向内收时不放大");

    // 退化网格（几乎收缩到一点）必须拒绝：调用方跳过展平，而不是输出废图。
    const std::vector<float> bad(static_cast<size_t>(gw) * gh, 0.f);
    Expect(!vlcore::NormalizeGridCoverage(bad, bad, gw, gh, &sx, &cx, &sy, &cy, &reason),
           "退化网格应被拒绝");
    Expect(!reason.empty(), "拒绝时要给出可读原因");
}

void TestDecodeLayout() {
    // 模型输出坐标已是原图像素（800x800 页面）
    std::vector<float> rows = {
        // doc_title，order_key=1
        6.f, 0.90f, 100.f, 50.f, 700.f, 120.f, 1.f,
        // 正文，order_key=2
        22.f, 0.80f, 100.f, 150.f, 700.f, 400.f, 2.f,
        // 与上一块同类的重复框 → NMS 丢弃
        22.f, 0.70f, 102.f, 152.f, 698.f, 398.f, 2.f,
        // 整页 image 伪框 → 丢弃
        14.f, 0.95f, 0.f, 0.f, 800.f, 800.f, 0.f,
        // 页脚，跳过排序
        8.f, 0.60f, 100.f, 700.f, 700.f, 780.f, 0.f,
        // 低分 → 阈值丢弃
        22.f, 0.10f, 100.f, 500.f, 700.f, 600.f, 3.f,
    };
    const vlcore::LayoutParams params;
    const std::vector<vlcore::Block> blocks =
        vlcore::DecodeLayout(rows.data(), static_cast<int>(rows.size() / 7), 800, 800, params);

    Expect(blocks.size() == 3, "NMS/阈值/伪框过滤后剩 3 块");
    if (blocks.size() == 3) {
        Expect(blocks[0].label == "doc_title" && blocks[0].order == 1, "第一块是标题 order=1");
        Expect(blocks[1].label == "text" && blocks[1].order == 2, "第二块是正文 order=2");
        Expect(blocks[2].label == "footer" && blocks[2].order == -1, "页脚不编号且垫后");
        ExpectNear(blocks[0].box.x1, 100.f, 0.5f, "坐标原样保留（不再除缩放比）");
    }
}

/// 官方 filter_boxes：行内公式被正文框住要去掉，碎框与 reference 也要去掉。
void TestOverlapFilter() {
    std::vector<float> rows = {
        // 正文块（order_key=1）
        22.f, 0.90f, 100.f, 100.f, 700.f, 200.f, 1.f,
        // 行内公式，完全嵌在正文里（小框重叠率=1.0）→ 必须丢弃
        15.f, 0.85f, 300.f, 120.f, 360.f, 150.f, 2.f,
        // 另一段正文（不重叠）
        22.f, 0.80f, 100.f, 300.f, 400.f, 400.f, 3.f,
        // 碎框（高 3px）→ 丢弃
        22.f, 0.70f, 500.f, 500.f, 600.f, 503.f, 4.f,
        // reference 区 → 丢弃（与官方一致）
        18.f, 0.65f, 100.f, 600.f, 700.f, 700.f, 5.f,
    };
    const vlcore::LayoutParams params;
    const std::vector<vlcore::Block> blocks =
        vlcore::DecodeLayout(rows.data(), static_cast<int>(rows.size() / 7), 800, 800, params);

    Expect(blocks.size() == 2, "嵌套行内公式/碎框/reference 都被过滤，只剩 2 段正文");
    if (blocks.size() == 2) {
        Expect(blocks[0].label == "text" && blocks[0].order == 1, "第一段正文 order=1");
        Expect(blocks[1].label == "text" && blocks[1].order == 2, "第二段正文 order=2");
    }
}

/// PP-DocLayoutV4：检测行是四点框（[N,10]），阅读顺序由关系矩阵解码。
void TestDecodeLayoutQuad() {
    // 四点顺序：左上 → 右上 → 右下 → 左下；故意让四边形略斜（y 不完全相等）。
    std::vector<float> rows = {
        // 右栏正文，行号 0
        22.f, 0.95f, 500.f, 60.f, 780.f, 62.f, 779.f, 160.f, 499.f, 158.f,
        // 左栏正文，行号 1
        22.f, 0.90f, 60.f, 60.f, 340.f, 61.f, 341.f, 159.f, 59.f, 158.f,
        // 页脚（不编号），行号 2
        8.f, 0.80f, 60.f, 700.f, 780.f, 700.f, 780.f, 740.f, 60.f, 740.f,
    };
    const vlcore::LayoutParams params;

    // ① 没有关系矩阵：退回几何顺序（上→下、左→右），页脚垫后。
    const std::vector<vlcore::Block> geometric =
        vlcore::DecodeLayoutQuad(rows.data(), 3, 800, 800, params, nullptr);
    Expect(geometric.size() == 3, "四点框：三块都保留");
    if (geometric.size() == 3) {
        Expect(geometric[0].label == "text" && geometric[0].order == 1, "几何顺序第一块是正文");
        Expect(geometric[2].label == "footer" && geometric[2].order == -1, "页脚不编号且垫后");
        // 没有关系矩阵时按几何兜底：左栏(x 59..341)先于右栏(x 499..780)，不是按分数排。
        ExpectNear(geometric[0].box.x1, 59.f, 0.01f, "几何顺序先出左栏（最小 x）");
        // 外接矩形：四点里的 min/max，不能只取前两点。
        ExpectNear(geometric[0].box.x2, 341.f, 0.01f, "外接矩形取四点最大 x");
        ExpectNear(geometric[0].box.y1, 60.f, 0.01f, "外接矩形取四点最小 y");
        ExpectNear(geometric[0].box.y2, 159.f, 0.01f, "外接矩形取四点最大 y");
    }

    // ② 关系矩阵指定顺序：右栏(0) 先于 左栏(1)，页脚(2) 最后。
    vlcore::LayoutOrder order;
    order.queries = 3;
    order.precedence.assign(9, 0.f);
    order.successor.assign(9, 0.f);
    order.query_index = {0, 1, 2};
    const auto set = [](std::vector<float>* matrix, int from, int to, float value) {
        (*matrix)[static_cast<size_t>(from) * 3 + static_cast<size_t>(to)] = value;
    };
    // 0 → 1 → 2 的后继链，precedence 同向。
    set(&order.successor, 0, 1, 5.f);
    set(&order.successor, 1, 2, 5.f);
    set(&order.precedence, 0, 1, 3.f);
    set(&order.precedence, 1, 0, -3.f);
    set(&order.precedence, 1, 2, 3.f);
    set(&order.precedence, 2, 1, -3.f);
    set(&order.precedence, 0, 2, 3.f);
    set(&order.precedence, 2, 0, -3.f);
    const std::vector<vlcore::Block> decoded =
        vlcore::DecodeLayoutQuad(rows.data(), 3, 800, 800, params, &order);
    Expect(decoded.size() == 3, "关系矩阵：三块都保留");
    if (decoded.size() == 3) {
        // 编号只发给参与排序的标签：右栏正文 1、左栏正文 2、页脚不编号。
        Expect(decoded[0].box.x1 > 400.f && decoded[0].order == 1, "关系矩阵把右栏排在最前");
        Expect(decoded[1].box.x1 < 400.f && decoded[1].order == 2, "关系矩阵把左栏排在第二");
        Expect(decoded[2].label == "footer", "页脚仍在最后");
    }
}

/// surya / dots / nuqta 的可选版面：必须与 Paddle VL 走同一条 V4 解码路径。
struct LayoutV4Stub final : vlcore::LayoutEngine {
    bool called_v4{false};

    bool Run(const vlcore::LayoutInput&, int, int, std::vector<float>* rows,
             std::string*) override {
        // 旧 7 列路径：这个用例里不该被走到。
        *rows = {22.f, 0.9f, 0.f, 0.f, 100.f, 100.f, 1.f};
        return true;
    }

    bool RunWithOrder(const vlcore::LayoutInput&, int, int, std::vector<float>* rows,
                      vlcore::LayoutOrder* order, int* stride, std::string*) override {
        called_v4 = true;
        *stride = 10;
        // 两块四点框；没有关系矩阵 → 走几何兜底（上→下）。
        *rows = {
            22.f, 0.95f, 500.f, 60.f, 780.f, 62.f, 779.f, 160.f, 499.f, 158.f,
            22.f, 0.90f, 60.f, 300.f, 340.f, 301.f, 341.f, 399.f, 59.f, 398.f,
        };
        if (order != nullptr) *order = vlcore::LayoutOrder{};
        return true;
    }
};

void TestV4LayoutForOtherVlmFamilies() {
    for (vlcore::VlmFamily family : {vlcore::VlmFamily::DotsOcr, vlcore::VlmFamily::SuryaOcr,
                                     vlcore::VlmFamily::Nuqta}) {
        auto layout = std::make_unique<LayoutV4Stub>();
        auto* stub = layout.get();
        vlcore::VlmProfile profile;
        profile.family = family;
        vlcore::Pipeline pipeline(std::move(layout), nullptr, nullptr, profile);

        const vlcore::RgbBuffer page = MakeImage(800, 500, 200);
        std::vector<vlcore::Block> blocks;
        std::string error;
        Expect(pipeline.Detect(page, &blocks, &error), "非 Paddle 族也能用 V4 版面：" + error);
        Expect(stub->called_v4, "非 Paddle 族不能退回 V3 的 7 列解码");
        Expect(blocks.size() == 2, "V4 四点框留下 2 块");
        if (blocks.size() == 2) {
            ExpectNear(blocks[0].box.x1, 499.f, 0.01f, "几何兜底先出上方的右栏块");
            ExpectNear(blocks[1].box.x1, 59.f, 0.01f, "第二块是下方的左栏块");
        }
    }
}

/// D²RO 解码本身：后继链 → DAG → 分量内拓扑排序；成环的边必须被丢掉。
void TestReadingOrder() {
    const auto build = [](int queries) {
        vlcore::LayoutOrder order;
        order.queries = queries;
        order.precedence.assign(static_cast<size_t>(queries) * queries, 0.f);
        order.successor.assign(static_cast<size_t>(queries) * queries, 0.f);
        order.query_index.resize(static_cast<size_t>(queries));
        for (int i = 0; i < queries; i++) order.query_index[static_cast<size_t>(i)] = i;
        return order;
    };
    const auto set = [](std::vector<float>* matrix, int queries, int from, int to, float value) {
        (*matrix)[static_cast<size_t>(from) * static_cast<size_t>(queries) + static_cast<size_t>(to)] =
            value;
    };

    // 2 → 0 → 1 的后继链：排名必须是 2,0,1。
    vlcore::LayoutOrder chain = build(3);
    set(&chain.successor, 3, 2, 0, 4.f);
    set(&chain.successor, 3, 0, 1, 4.f);
    std::vector<int> rank = vlcore::DecodeReadingOrder(chain, {0, 1, 2});
    Expect(rank.size() == 3, "后继链解码出 3 个排名");
    if (rank.size() == 3) {
        Expect(rank[2] == 0 && rank[0] == 1 && rank[1] == 2, "后继链顺序 2 → 0 → 1");
    }

    // 成环（0 → 1 与 1 → 0）：丢掉弱的那条，仍然给出完整且唯一的排名。
    vlcore::LayoutOrder cycle = build(2);
    set(&cycle.successor, 2, 0, 1, 5.f);
    set(&cycle.successor, 2, 1, 0, 2.f);
    rank = vlcore::DecodeReadingOrder(cycle, {0, 1});
    Expect(rank.size() == 2, "成环时仍能解码");
    if (rank.size() == 2) {
        Expect(rank[0] == 0 && rank[1] == 1, "强边优先：0 在 1 之前");
    }

    // 没有后继边（只有 precedence）：按票数排，仍是确定顺序。
    vlcore::LayoutOrder votes = build(3);
    set(&votes.precedence, 3, 2, 0, 1.f);
    set(&votes.precedence, 3, 2, 1, 1.f);
    set(&votes.precedence, 3, 1, 0, 1.f);
    rank = vlcore::DecodeReadingOrder(votes, {0, 1, 2});
    Expect(rank.size() == 3, "无后继边时用 precedence 投票");
    if (rank.size() == 3) {
        Expect(rank[2] == 0 && rank[1] == 1 && rank[0] == 2, "票数最多的排最前");
    }

    // 官方 V4 先按 qi 去重：同一 query 的多个检测共享排名，不能把检测行号当 query。
    vlcore::LayoutOrder dedupe = build(3);
    dedupe.query_index = {0, 0, 1, 2};
    set(&dedupe.successor, 3, 2, 0, 4.f);
    set(&dedupe.successor, 3, 0, 1, 4.f);
    rank = vlcore::DecodeReadingOrder(dedupe, {0, 1, 2, 3});
    Expect(rank.size() == 4, "qi 去重后仍为每条检测返回排名");
    if (rank.size() == 4) {
        Expect(rank[3] == 0, "qi=2 的检测排第一");
        Expect(rank[0] == 1 && rank[1] == 1, "同一 qi=0 的两条检测共享排名");
        Expect(rank[2] == 2, "qi=1 的检测排最后");
    }

    // 只保留部分检测时，官方在唯一 query 子图上解码，而不是直接查完整矩阵。
    rank = vlcore::DecodeReadingOrder(dedupe, {1, 3});
    Expect(rank.size() == 2, "子集仍能解码");
    if (rank.size() == 2) {
        Expect(rank[0] == 1 && rank[1] == 0, "子集子图保持 2 → 0 的顺序");
    }

    // 矩阵不完整 / 行号越界：返回空数组，让调用方回退（绝不返回半截排名）。
    vlcore::LayoutOrder broken = build(3);
    broken.successor.clear();
    Expect(vlcore::DecodeReadingOrder(broken, {0, 1, 2}).empty(), "矩阵不完整时拒绝解码");
    Expect(vlcore::DecodeReadingOrder(chain, {0, 1, 9}).empty(), "行号越界时拒绝解码");
    dedupe.query_index[0] = 9;
    Expect(vlcore::DecodeReadingOrder(dedupe, {0, 1, 2, 3}).empty(), "qi 越界时拒绝解码");
}

void TestMarkdown() {
    std::vector<vlcore::Block> blocks;
    {
        vlcore::Block block;
        block.label = "doc_title";
        block.text = "  文献标题  ";
        block.recognized = true;
        block.order = 1;
        blocks.push_back(block);
    }
    {
        vlcore::Block block;
        block.label = "text";
        block.text = "第一段\n第二段";
        block.recognized = true;
        block.order = 2;
        blocks.push_back(block);
    }
    {
        vlcore::Block block;
        block.label = "footer";
        block.text = "页脚";
        block.recognized = true;
        block.order = -1;
        blocks.push_back(block);
    }
    {
        vlcore::Block block;
        block.label = "image";
        block.order = 3;
        block.recognized = false;
        blocks.push_back(block);
    }

    const std::string markdown = vlcore::RenderMarkdown(blocks);
    Expect(markdown.find("# 文献标题") != std::string::npos, "标题加 # 前缀并去空白");
    Expect(markdown.find("第一段\n第二段") != std::string::npos, "正文保留换行");
    Expect(markdown.find("页脚") == std::string::npos, "页脚不进 Markdown");
    Expect(markdown.find("![](block-3)") != std::string::npos, "插图输出占位");
}

void TestJson() {
    std::vector<vlcore::Block> blocks;
    vlcore::Block block;
    block.label = "text";
    block.text = "引号\"与换行\n";
    block.order = 1;
    block.score = 0.8765f;
    block.recognized = true;
    blocks.push_back(block);

    const std::string json = vlcore::BlocksToJson(blocks);
    Expect(json.find("\\\"与换行\\n") != std::string::npos, "JSON 转义引号与换行");
    Expect(json.find("\"order\":1") != std::string::npos, "JSON 含 order");
    Expect(vlcore::EscapeJson("\t") == "\\t", "EscapeJson 制表符");
}

// ---------------------------------------------------------------- 几何归一化

void SetPixel(vlcore::RgbBuffer* image, int x, int y, uint8_t value) {
    if (x < 0 || y < 0 || x >= image->width || y >= image->height) return;
    uint8_t* pixel = image->pixels.data() + (static_cast<size_t>(y) * image->width + x) * 3;
    pixel[0] = pixel[1] = pixel[2] = value;
}

uint8_t Luma(const vlcore::RgbBuffer& image, int x, int y) {
    const uint8_t* pixel = image.pixels.data() + (static_cast<size_t>(y) * image.width + x) * 3;
    return static_cast<uint8_t>((static_cast<int>(pixel[0]) * 299 + static_cast<int>(pixel[1]) * 587 +
                                 static_cast<int>(pixel[2]) * 114) / 1000);
}

/// 在白色页面上画一组倾角为 degrees 的横向条纹（模拟拍歪的文字行）。
vlcore::RgbBuffer MakeTiltedLines(int width, int height, float degrees, int period) {
    vlcore::RgbBuffer image = MakeImage(width, height, 255);
    const double slope = std::tan(static_cast<double>(degrees) * 3.14159265358979323846 / 180.0);
    for (int x = 0; x < width; x++) {
        for (int y = 0; y < height; y++) {
            const double center = height * 0.5 + x * slope;
            const double offset = std::fabs(static_cast<double>(y) - center);
            const double phase = std::fmod(offset, static_cast<double>(period));
            if (phase < 3.0 || phase > static_cast<double>(period) - 3.0) {
                SetPixel(&image, x, y, 20);
            }
        }
    }
    return image;
}

void TestRotateOrthogonal() {
    vlcore::RgbBuffer image = MakeImage(3, 2, 0);
    for (int y = 0; y < 2; y++) {
        for (int x = 0; x < 3; x++) SetPixel(&image, x, y, static_cast<uint8_t>(y * 3 + x));
    }

    // 语义与 np.rot90 一致：参数是**逆时针**角度（PaddleX doc_preprocessor 同源）。
    const vlcore::RgbBuffer ccw90 = vlcore::RotateOrthogonal(image, 90);
    Expect(ccw90.width == 2 && ccw90.height == 3, "逆时针 90° 后宽高互换");
    Expect(Luma(ccw90, 0, 0) == 2, "逆时针 90°：输出 (0,0) 来自原图右上角 (2,0)");
    Expect(Luma(ccw90, 1, 2) == 3, "逆时针 90°：原图左下角 (0,1) 落到右下角");

    const vlcore::RgbBuffer ccw180 = vlcore::RotateOrthogonal(image, 180);
    Expect(ccw180.width == 3 && ccw180.height == 2, "180° 宽高不变");
    Expect(Luma(ccw180, 2, 1) == 0, "180°：原图左上角落到右下角");

    const vlcore::RgbBuffer ccw270 = vlcore::RotateOrthogonal(image, 270);
    Expect(Luma(ccw270, 0, 0) == 3, "逆时针 270°（=顺时针 90°）：输出 (0,0) 来自原图左下 (0,1)");
    Expect(Luma(ccw270, 1, 0) == 0, "逆时针 270°：原图左上角落到右上角");

    const vlcore::RgbBuffer full = vlcore::RotateOrthogonal(image, 360);
    Expect(full.width == image.width && full.pixels == image.pixels, "360° 原样返回");
}

void TestEstimateSkew() {
    const vlcore::GeometryParams params;
    for (float degrees : {5.0f, -4.0f}) {
        const vlcore::RgbBuffer image = MakeTiltedLines(480, 360, degrees, 24);
        float confidence = 0.f;
        const float estimated = vlcore::EstimateSkewDegrees(image, params, &confidence);
        ExpectNear(estimated, degrees, 0.6f, "倾角估计应复现合成倾角（" + std::to_string(degrees) + "°）");
        Expect(confidence > 0.1f, "倾角估计应给出非零置信度");
    }

    // 水平条纹不应被误判成有倾角
    const vlcore::RgbBuffer level = MakeTiltedLines(480, 360, 0.f, 24);
    ExpectNear(vlcore::EstimateSkewDegrees(level, params), 0.f, 0.3f, "水平条纹的倾角应接近 0");

    // 纯白页没有墨迹：不能瞎猜一个角度
    const vlcore::RgbBuffer blank = MakeImage(320, 240, 255);
    ExpectNear(vlcore::EstimateSkewDegrees(blank, params), 0.f, 0.01f, "空白页不估计倾角");
}

void TestWarpPage() {
    const vlcore::GeometryParams params;
    const vlcore::RgbBuffer image = MakeTiltedLines(480, 360, 5.0f, 24);
    const float skew = vlcore::EstimateSkewDegrees(image, params);
    Expect(std::fabs(skew) > 3.f, "先要估出明显倾角");

    const vlcore::Quad quad = vlcore::PageQuad(image.width, image.height);
    const vlcore::RgbBuffer corrected = vlcore::WarpPage(image, quad, skew, 4000);
    Expect(corrected.Valid(), "倾角矫正应产出有效图像");

    // 校正后每一列「墨迹重心」应落在同一水平线上（残余倾斜 < 2px）。
    // 用加权重心的原因：图里有多条条纹，逐列取最暗点会在等深的条纹之间跳。
    // 只取中间 20% 的列：画布边角处内容被裁成三角形，重心本身就会偏（不是算法问题）。
    double minimum = 1e9;
    double maximum = -1e9;
    int sampled = 0;
    for (int x = corrected.width * 2 / 5; x < corrected.width * 3 / 5; x += 7) {
        double weight_sum = 0.0;
        double moment = 0.0;
        for (int y = 0; y < corrected.height; y++) {
            const double weight = 255.0 - static_cast<double>(Luma(corrected, x, y));
            weight_sum += weight;
            moment += weight * y;
        }
        if (weight_sum < 500.0) continue;  // 整列被填白（画布边角），跳过
        const double centroid = moment / weight_sum;
        minimum = std::min(minimum, centroid);
        maximum = std::max(maximum, centroid);
        sampled++;
    }
    Expect(sampled > 8, "应采样到足够多的有效列");
    Expect(maximum > 0 && maximum - minimum <= 2.0,
           "矫正后各行应对齐（重心漂移 " + std::to_string(maximum - minimum) + "px）");
}

/// 合成「深色桌面上的浅色纸张」：四个角给定，纸张内填亮色。
vlcore::RgbBuffer MakePageOnDesk(const vlcore::Quad& quad, int width, int height) {
    vlcore::RgbBuffer image = MakeImage(width, height, 40);
    const auto cross = [](vlcore::Point2f a, vlcore::Point2f b, float px, float py) {
        return (b.x - a.x) * (py - a.y) - (b.y - a.y) * (px - a.x);
    };
    for (int y = 0; y < height; y++) {
        for (int x = 0; x < width; x++) {
            bool inside = true;
            for (int i = 0; i < 4 && inside; i++) {
                const float px = static_cast<float>(x) + 0.5f;
                const float py = static_cast<float>(y) + 0.5f;
                const float side = cross(quad.p[i], quad.p[(i + 1) % 4], px, py);
                if (side < 0.f) inside = false;
            }
            if (inside) SetPixel(&image, x, y, 235);
        }
    }
    return image;
}

void TestDetectDocumentQuad() {
    vlcore::Quad expected;
    expected.p[0] = vlcore::Point2f{90.f, 70.f};
    expected.p[1] = vlcore::Point2f{520.f, 110.f};
    expected.p[2] = vlcore::Point2f{500.f, 720.f};
    expected.p[3] = vlcore::Point2f{70.f, 690.f};
    const vlcore::RgbBuffer image = MakePageOnDesk(expected, 600, 800);

    const vlcore::GeometryParams params;
    vlcore::Quad detected;
    Expect(vlcore::DetectDocumentQuad(image, params, &detected), "应检出桌面上的纸张四边形");
    for (int i = 0; i < 4; i++) {
        const float distance = std::hypot(detected.p[i].x - expected.p[i].x,
                                          detected.p[i].y - expected.p[i].y);
        Expect(distance <= 8.f, "第 " + std::to_string(i) + " 个角点偏差应 ≤ 8px（实际 " +
                                    std::to_string(distance) + "）");
    }

    // 整页都是纸（扫描件）时四角就是画布四角，不该检出「内缩的纸」
    const vlcore::RgbBuffer scan = MakeImage(600, 800, 240);
    vlcore::Quad scan_quad;
    if (vlcore::DetectDocumentQuad(scan, params, &scan_quad)) {
        Expect(std::fabs(scan_quad.p[0].x) < 8.f && std::fabs(scan_quad.p[0].y) < 8.f,
               "满页纸张的四边形应贴合画布");
    }
}

void TestNormalizePage() {
    vlcore::GeometryParams params;

    // ① 已经是正的扫描页：不重采样，原样返回（避免无谓开销与插值损失）
    const vlcore::RgbBuffer straight = MakeTiltedLines(480, 360, 0.f, 24);
    vlcore::GeometryResult geometry;
    Expect(vlcore::NormalizePage(straight, params, nullptr, &geometry), "归一化应成功");
    Expect(!geometry.transformed, "正立页不应做变换");
    Expect(!geometry.image.Valid(), "未变换时不复制整页图像（零拷贝路径）");
    Expect(geometry.width == straight.width && geometry.height == straight.height,
           "未变换时尺寸不变");
    Expect(geometry.note.find("未做几何矫正") != std::string::npos, "note 应说明未做矫正");

    // ② 拍歪的页：应做一次旋转，输出尺寸略有变化
    const vlcore::RgbBuffer tilted = MakeTiltedLines(480, 360, 6.f, 24);
    Expect(vlcore::NormalizePage(tilted, params, nullptr, &geometry), "倾斜页归一化应成功");
    Expect(geometry.transformed, "倾斜页应被矫正");
    Expect(std::fabs(geometry.skew_degrees) > 3.f, "应记录实际矫正的倾角");
    Expect(geometry.note.find("倾角") != std::string::npos, "note 应包含倾角");

    // ③ 关闭所有开关时必须是零改动（参数可退化为原始行为）
    vlcore::GeometryParams disabled;
    disabled.enable_orientation = false;
    disabled.enable_rectify = false;
    disabled.enable_deskew = false;
    Expect(vlcore::NormalizePage(tilted, disabled, nullptr, &geometry), "关闭开关后仍应成功");
    Expect(!geometry.transformed, "关闭开关后不做任何变换");
    Expect(geometry.width == tilted.width && geometry.height == tilted.height, "关闭开关后尺寸不变");

    // ④ 无效输入
    Expect(!vlcore::NormalizePage(vlcore::RgbBuffer{}, params, nullptr, &geometry), "空图应返回失败");
}

/// 假的方向引擎：不加载模型，只验证 NormalizePage 对「逆时针角度 + 置信度」的处理。
struct StubOrientation final : vlcore::OrientationEngine {
    int label{0};
    float confidence{0.9f};
    bool fail{false};

    bool Classify(const vlcore::RgbBuffer&, int* ccw_degrees, float* out_confidence,
                  std::string* error) override {
        if (fail) {
            if (error != nullptr) *error = "stub failure";
            return false;
        }
        *ccw_degrees = label;
        *out_confidence = confidence;
        return true;
    }
};

void TestNormalizeWithOrientation() {
    vlcore::GeometryParams params;
    params.enable_rectify = false;   // 只验方向这一步
    params.enable_deskew = false;
    const vlcore::RgbBuffer page = MakeImage(400, 300, 250);

    StubOrientation stub;
    stub.label = 90;
    vlcore::GeometryResult geometry;
    Expect(vlcore::NormalizePage(page, params, &stub, &geometry), "方向矫正应成功");
    Expect(geometry.orientation_degrees == 90, "记录 90° 逆时针修正");
    Expect(geometry.transformed, "方向非 0 时必须真正变换");
    Expect(geometry.image.Valid() && geometry.image.width == 300 && geometry.image.height == 400,
           "逆时针 90° 后宽高互换（400x300 → 300x400）");
    Expect(geometry.width == 300 && geometry.height == 400, "宽高字段与图像一致");

    // 置信度太低时不转：宁可不动，也不能把页面转歪
    stub.label = 270;
    stub.confidence = 0.4f;
    Expect(vlcore::NormalizePage(page, params, &stub, &geometry), "低置信方向应安全跳过");
    Expect(!geometry.transformed && geometry.orientation_degrees == 0, "低置信不旋转");

    // 引擎报错时同样跳过，不影响其余步骤
    stub.fail = true;
    stub.confidence = 0.99f;
    Expect(vlcore::NormalizePage(page, params, &stub, &geometry), "方向分类失败不应中断归一化");
    Expect(!geometry.transformed, "方向分类失败时按原图继续");
}

struct CaptureLayout final : vlcore::LayoutEngine {
    int width{0};
    int height{0};

    bool Run(const vlcore::LayoutInput&, int image_width, int image_height, std::vector<float>* rows,
             std::string*) override {
        width = image_width;
        height = image_height;
        *rows = {22.f, 0.95f, 10.f, 10.f, 40.f, 40.f, 1.f};
        return true;
    }
};

struct CaptureVlm final : vlcore::VlmEngine {
    vlcore::RgbBuffer image;

    bool Generate(const vlcore::RgbBuffer& crop, const std::string&, int, std::string* text,
                  std::string*) override {
        image = crop;
        *text = "selected page";
        return true;
    }
};

void TestPreparedScanFeedsLayoutAndVlm() {
    auto layout = std::make_unique<CaptureLayout>();
    auto orientation = std::make_unique<StubOrientation>();
    auto vlm = std::make_unique<CaptureVlm>();
    auto* layout_input = layout.get();
    auto* vlm_input = vlm.get();
    orientation->label = 90;
    vlcore::Pipeline pipeline(std::move(layout), std::move(orientation), std::move(vlm));
    vlcore::GeometryParams params;
    params.enable_deskew = false;
    pipeline.set_geometry_params(params);

    auto scan = MakeImage(340, 240, 16);
    for (int row = 40; row < 200; row++) {
        for (int column = 55; column < 285; column++) {
            auto offset = (static_cast<size_t>(row) * scan.width + column) * 3;
            std::fill_n(scan.pixels.begin() + offset, 3, 250);
        }
    }
    vlcore::GeometryResult geometry;
    std::vector<vlcore::Block> blocks;
    std::string markdown, error;
    Expect(pipeline.Run(scan, {}, &markdown, &blocks, nullptr, &geometry, &error, true),
           "扫描页应送入版面与识别：" + error);
    Expect(!geometry.transformed && !geometry.rectified && geometry.orientation_degrees == 0,
           "扫描页不得重新旋转或选取纸张区域");
    Expect(layout_input->width == scan.width && layout_input->height == scan.height,
           "版面收到扫描页的原始尺寸");
    Expect(vlm_input->image.Valid() && vlm_input->image.pixels.front() == 16,
           "OCR 裁块来自用户采纳的扫描页，而不是重新切出的亮色纸张");

    Expect(pipeline.Run(scan, {}, &markdown, &blocks, nullptr, &geometry, &error), "原有整页入口仍能识别");
    Expect(geometry.orientation_degrees == 90, "非扫描入口保留原有自动方向矫正");
}

struct LogCapture {
    std::vector<int> levels;
    std::vector<std::string> lines;
    int reentry = 0;
};

void CaptureSink(int level, const char* message, void* user) {
    auto* capture = static_cast<LogCapture*>(user);
    if (capture == nullptr || message == nullptr) return;
    capture->levels.push_back(level);
    capture->lines.push_back(message);
    // sink 内部再打一行日志：验证 LogLine 不会在持锁状态下回调（否则这里就死锁了）。
    if (capture->reentry < 1) {
        capture->reentry += 1;
        vlcore::LogLine(vlcore::kLogDebug, "重入");
    }
}

void TestLogSink() {
    Expect(!vlcore::LogActive(), "默认没有 sink");

    LogCapture capture;
    vlcore::SetLogSink(CaptureSink, &capture);
    Expect(vlcore::LogActive(), "安装后 sink 生效");

    vlcore::LogLine(vlcore::kLogWarn, "第一行");
    Expect(capture.lines.size() == 2, "sink 收到日志（含一次重入）");
    Expect(!capture.levels.empty() && capture.levels.front() == vlcore::kLogWarn,
           "级别按原值透传");
    Expect(!capture.lines.empty() && capture.lines.front() == "第一行", "正文原样透传");

    vlcore::SetLogSink(nullptr, nullptr);
    Expect(!vlcore::LogActive(), "卸载后 sink 失效");
    const size_t before = capture.lines.size();
    vlcore::LogLine(vlcore::kLogError, "卸载后的日志");
    Expect(capture.lines.size() == before, "卸载后不再回调");
}

void TestVlmFamilies() {
    // 对话包装按族不同：这是「换模型必须换协议」的核心断言。
    const std::string paddle =
        vlcore::BuildVlmMessage(vlcore::VlmFamily::PaddleOcrVl, "<M>", "OCR:");
    Expect(paddle == "User: <M>OCR:\nAssistant:\n", "PaddleOCR-VL 包装");
    const std::string dots = vlcore::BuildVlmMessage(vlcore::VlmFamily::DotsOcr, "<M>", "P");
    Expect(dots.find("<|user|><M>P<|endofuser|>") == 0, "dots.ocr 包装");
    const std::string chatml = vlcore::BuildVlmMessage(vlcore::VlmFamily::Nuqta, "<M>", "P");
    Expect(chatml.find("<|im_start|>user\n<M>P<|im_end|>") == 0, "ChatML 包装");

    // 块提示词：PaddleOCR-VL 按 label 选，其余族固定。
    Expect(vlcore::PromptForBlock(vlcore::VlmFamily::PaddleOcrVl, "table") == "Table Recognition:",
           "Paddle 表格提示词");
    Expect(vlcore::PromptForBlock(vlcore::VlmFamily::SuryaOcr, "table") == "OCR this block image to HTML.",
           "surya 块提示词");

    // 输出清洗：去围栏 / 去空 think / 去末尾特殊 token。
    Expect(vlcore::CleanModelText("```json\n{\"a\":1}\n```") == "{\"a\":1}", "去 JSON 围栏");
    // 注意：开口标记拆成两段写，避免源码里的 "<" "think>" 被当成控制 token 吞掉。
    const std::string think_open = "<" "think>";
    Expect(vlcore::CleanModelText(think_open + "\n\n</think>正文") == "正文", "去空 think 块");
    Expect(vlcore::CleanModelText("正文<|im_end|>") == "正文", "去末尾特殊 token");

    // dots.ocr 整页 JSON → 块（bbox 是输入图像素，按比例映回页面）。
    const std::string dots_json =
        "[{\"bbox\":[10,20,110,60],\"category\":\"Title\",\"text\":\"标题\"},"
        "{\"bbox\":[10,80,110,180],\"category\":\"Table\",\"text\":\"<table></table>\"}]";
    const auto dots_blocks =
        vlcore::ParsePageBlocks(vlcore::VlmFamily::DotsOcr, dots_json, 1000, 2000, 2000, 4000);
    Expect(dots_blocks.size() == 2, "dots 解析出 2 块");
    Expect(dots_blocks[0].label == "doc_title", "dots Title → doc_title");
    ExpectNear(dots_blocks[0].box.x2, 220.f, 0.5f, "dots bbox 按比例放大");
    Expect(dots_blocks[1].label == "table", "dots Table → table");

    // surya 整页 div → 块（bbox 0–1000 归一化）。
    const std::string surya_html =
        "<div data-label=\"Text\" data-bbox=\"0 0 500 100\">正文</div>"
        "<div data-label=\"Image\" data-bbox=\"0 100 500 500\"></div>";
    const auto surya_blocks =
        vlcore::ParsePageBlocks(vlcore::VlmFamily::SuryaOcr, surya_html, 1000, 1000, 1000, 1000);
    Expect(surya_blocks.size() == 2, "surya 解析出 2 块");
    Expect(surya_blocks[0].label == "text", "surya Text → text");
    ExpectNear(surya_blocks[1].box.y2, 500.f, 0.5f, "surya bbox 归一化换算");
    Expect(surya_blocks[1].label == "image", "surya Image → image");

    // nuqta：没有坐标 → 一个覆盖整页的 text 块，正文不丢（兜底标记走出参，不进 error）。
    bool nuqta_fallback = false;
    const auto nuqta_blocks = vlcore::ParsePageBlocks(vlcore::VlmFamily::Nuqta, "纯文本", 800, 1000,
                                                     800, 1000, &nuqta_fallback);
    Expect(nuqta_blocks.size() == 1, "nuqta 只有一块");
    Expect(nuqta_blocks[0].text == "纯文本", "nuqta 正文保留");
    Expect(nuqta_fallback, "nuqta 走整页兜底标记");
    Expect(nuqta_blocks[0].error.empty(), "兜底标记不能写进 error（端上会当成报错）");
    ExpectNear(nuqta_blocks[0].box.y2, 1000.f, 0.5f, "nuqta 覆盖整页");
}

}  // namespace

int main() {
    TestLabelTable();
    TestLabelRules();
    TestLayoutInput();
    TestCrop();
    TestNormalizeGridCoverage();
    TestDecodeLayout();
    TestDecodeLayoutQuad();
    TestV4LayoutForOtherVlmFamilies();
    TestReadingOrder();
    TestOverlapFilter();
    TestMarkdown();
    TestJson();
    TestLogSink();
    TestRotateOrthogonal();
    TestEstimateSkew();
    TestWarpPage();
    TestDetectDocumentQuad();
    TestNormalizePage();
    TestNormalizeWithOrientation();
    TestPreparedScanFeedsLayoutAndVlm();
    TestVlmFamilies();

    if (g_failures == 0) {
        std::printf("PASS: 全部共享核心用例通过\n");
        return 0;
    }
    std::printf("FAILED: %d 个断言失败\n", g_failures);
    return 1;
}
