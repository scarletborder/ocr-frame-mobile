// 传统 OCR 线（PP-StructureV3）的桌面单测：不需要任何模型，验证预处理尺寸、DB 后处理、
// CTC 解码与阅读顺序。
//   cmake -S impl/shard -B build-shard && cmake --build build-shard && ctest --test-dir build-shard
#include <cmath>
#include <cstdio>
#include <string>
#include <vector>

#include "vlcore/ocr.hpp"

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
           message + "（actual=" + std::to_string(actual) + " expected=" +
               std::to_string(expected) + "）");
}

vlcore::RgbBuffer MakeImage(int width, int height, uint8_t value) {
    vlcore::RgbBuffer image;
    image.width = width;
    image.height = height;
    image.pixels.assign(static_cast<size_t>(width) * height * 3, value);
    return image;
}

/// 在概率图上画一个实心矩形（模拟 DB 的输出）。
void FillRect(std::vector<float>* prob, int width, int x1, int y1, int x2, int y2, float value) {
    for (int y = y1; y <= y2; y++) {
        for (int x = x1; x <= x2; x++) {
            (*prob)[static_cast<size_t>(y) * width + x] = value;
        }
    }
}

void TestDetInputLimitMin() {
    const vlcore::RgbBuffer page = MakeImage(640, 480, 200);
    vlcore::OcrParams params;
    params.det_limit_side_len = 736;
    params.det_limit_type = 0;  // min：短边拉到 736

    vlcore::DetInput input;
    Expect(vlcore::BuildDetInput(page, params, &input), "检测预处理必须成功");
    // 480 -> 736，比例 1.5333；640 -> 981，向上取整到 32 的倍数 = 992。
    Expect(input.resized_h == 736, "短边缩放到 limit_side_len");
    Expect(input.resized_w == 981, "长边按比例缩放");
    Expect(input.width % 32 == 0, "网络输入宽必须是 32 的倍数");
    Expect(input.height % 32 == 0, "网络输入高必须是 32 的倍数");
    Expect(input.width >= input.resized_w, "补零后的宽不小于内容宽");
    Expect(input.chw.size() == static_cast<size_t>(3) * input.width * input.height,
           "CHW 张量大小必须匹配");
}

void TestDetInputLimitMax() {
    const vlcore::RgbBuffer page = MakeImage(3000, 4000, 128);
    vlcore::OcrParams params;
    params.det_limit_side_len = 960;
    params.det_limit_type = 1;  // max：长边压到 960

    vlcore::DetInput input;
    Expect(vlcore::BuildDetInput(page, params, &input), "检测预处理必须成功");
    Expect(input.resized_h == 960, "长边缩放到 limit_side_len");
    Expect(input.resized_w == 720, "短边按比例缩放");
    Expect(input.width % 32 == 0 && input.height % 32 == 0, "补零到 32 的倍数");
}

void TestRecInput() {
    const vlcore::RgbBuffer crop = MakeImage(200, 40, 255);
    vlcore::RecInput input;
    Expect(vlcore::BuildRecInput(crop, &input), "识别预处理必须成功");
    Expect(input.height == 48, "识别输入高固定 48");
    Expect(input.width == 320, "识别输入宽固定 320");
    Expect(input.resized_w == 240, "内容宽按比例缩放到 240");
    Expect(input.chw.size() == static_cast<size_t>(3) * 320 * 48, "CHW 张量大小必须匹配");
}

void TestDecodeDbBoxes() {
    constexpr int kWidth = 320;
    constexpr int kHeight = 320;
    std::vector<float> prob(static_cast<size_t>(kWidth) * kHeight, 0.f);
    FillRect(&prob, kWidth, 40, 100, 140, 120, 0.9f);
    FillRect(&prob, kWidth, 200, 200, 280, 212, 0.8f);

    vlcore::OcrParams params;
    params.det_thresh = 0.3f;
    params.det_box_thresh = 0.6f;
    params.det_unclip_ratio = 1.5f;
    params.det_use_dilation = false;

    const std::vector<vlcore::TextLine> lines =
        vlcore::DecodeDbBoxes(prob.data(), kWidth, kHeight, params, kWidth, kHeight, kWidth, kHeight);
    Expect(lines.size() == 2, "两个连通域必须解出两条文本行（实际 " +
                                  std::to_string(lines.size()) + "）");
    if (lines.size() != 2) return;

    // 上方的行先出现（DecodeDbBoxes 本身按扫描顺序，阅读顺序由 OrderTextLines 负责）。
    Expect(lines[0].box.y1 < lines[1].box.y1, "两条框的上下关系必须保留");
    // unclip 会向外扩：左边界应小于绘制时的 40，右边界大于 140。
    Expect(lines[0].box.x1 < 40.f, "unclip 必须向左外扩");
    Expect(lines[0].box.x2 > 140.f, "unclip 必须向右外扩");
    ExpectNear(lines[0].score, 0.9f, 0.01f, "框分数取连通域内概率均值");
}

void TestDecodeDbBoxesFiltersLowScore() {
    constexpr int kWidth = 128;
    constexpr int kHeight = 128;
    std::vector<float> prob(static_cast<size_t>(kWidth) * kHeight, 0.f);
    FillRect(&prob, kWidth, 10, 10, 60, 30, 0.35f);  // 过 thresh，但低于 box_thresh

    vlcore::OcrParams params;
    params.det_thresh = 0.3f;
    params.det_box_thresh = 0.6f;

    const std::vector<vlcore::TextLine> lines =
        vlcore::DecodeDbBoxes(prob.data(), kWidth, kHeight, params, kWidth, kHeight, kWidth, kHeight);
    Expect(lines.empty(), "低于 box_thresh 的框必须被过滤");
}

void TestDecodeCtc() {
    // 3 个字符的字符表：a / b / c；类别 = blank(0) + 3 = 4。
    const std::vector<std::string> dict = {"a", "b", "c"};
    // 时间步 6：a a blank b b c  → 贪心去重去 blank 得 "abc"。
    const int steps = 6;
    const int classes = 4;
    const float logits[6 * 4] = {
        0.1f, 0.8f, 0.05f, 0.05f,
        0.1f, 0.7f, 0.1f, 0.1f,
        0.9f, 0.03f, 0.03f, 0.04f,
        0.1f, 0.1f, 0.75f, 0.05f,
        0.1f, 0.1f, 0.7f, 0.1f,
        0.05f, 0.05f, 0.05f, 0.85f,
    };
    float score = 0.f;
    const std::string text = vlcore::DecodeCtc(logits, steps, classes, dict, &score);
    Expect(text == "abc", "CTC 贪心解码应得 abc（实际 " + text + "）");
    Expect(score > 0.7f && score <= 1.f, "置信度取各步最大概率均值");
}

void TestDecodeCtcSpaceChar() {
    // 字符表 2 项，类别 4 = blank + 2 字符 + 1 空格。
    const std::vector<std::string> dict = {"a", "b"};
    const int steps = 3;
    const int classes = 4;
    const float logits[3 * 4] = {
        0.05f, 0.8f, 0.1f, 0.05f,
        0.05f, 0.05f, 0.1f, 0.8f,   // 索引 3 = 字符表末尾之后的空格
        0.1f, 0.05f, 0.8f, 0.05f,
    };
    const std::string text = vlcore::DecodeCtc(logits, steps, classes, dict, nullptr);
    Expect(text == "a b", "字符表末尾多出的一类按空格处理（实际 " + text + "）");
}

void TestOrderTextLines() {
    std::vector<vlcore::TextLine> lines(4);
    // 两行两列，乱序放入。
    lines[0].box = vlcore::Rect{300, 10, 400, 30};   // 第一行右
    lines[1].box = vlcore::Rect{10, 100, 200, 120};  // 第二行左
    lines[2].box = vlcore::Rect{10, 10, 200, 30};    // 第一行左
    lines[3].box = vlcore::Rect{300, 100, 400, 120}; // 第二行右

    const std::vector<int> order = vlcore::OrderTextLines(lines);
    Expect(order.size() == 4, "顺序序列长度必须等于行数");
    Expect(order[0] == 2 && order[1] == 0, "第一行内按 x 从左到右");
    Expect(order[2] == 1 && order[3] == 3, "第二行同样从左到右");
}

void TestReverseRowsRightToLeft() {
    std::vector<vlcore::TextLine> lines(4);
    lines[0].box = vlcore::Rect{300, 10, 400, 30};
    lines[1].box = vlcore::Rect{10, 100, 200, 120};
    lines[2].box = vlcore::Rect{10, 10, 200, 30};
    lines[3].box = vlcore::Rect{300, 100, 400, 120};

    const std::vector<int> order = vlcore::OrderTextLines(lines);
    const std::vector<int> reversed = vlcore::ReverseRowsRightToLeft(lines, order);
    Expect(reversed.size() == 4, "倒序后长度不变");
    Expect(reversed[0] == 0 && reversed[1] == 2, "RTL 第一行从右到左");
    Expect(reversed[2] == 3 && reversed[3] == 1, "RTL 第二行从右到左（行序不变）");
}

void TestRtlRatio() {
    // 「مرحبا」= 阿拉伯文 hello
    const std::string arabic = "\xD9\x85\xD8\xB1\xD8\xAD\xD8\xA8\xD8\xA7";
    Expect(vlcore::RtlRatio(arabic) > 0.99f, "纯阿拉伯文 RTL 占比必须接近 1");
    Expect(vlcore::RtlRatio("hello world") < 0.01f, "纯拉丁文 RTL 占比必须接近 0");
    Expect(vlcore::RtlRatio("") == 0.f, "空串 RTL 占比为 0");
    Expect(vlcore::RtlRatio("12345") == 0.f, "纯数字不算任何一侧");
}

}  // namespace

int main() {
    TestDetInputLimitMin();
    TestDetInputLimitMax();
    TestRecInput();
    TestDecodeDbBoxes();
    TestDecodeDbBoxesFiltersLowScore();
    TestDecodeCtc();
    TestDecodeCtcSpaceChar();
    TestOrderTextLines();
    TestReverseRowsRightToLeft();
    TestRtlRatio();

    if (g_failures == 0) {
        std::printf("PASS: 传统 OCR 线全部用例通过\n");
        return 0;
    }
    std::printf("FAILED: %d 个断言失败\n", g_failures);
    return 1;
}
