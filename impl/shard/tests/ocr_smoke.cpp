// 传统 OCR 线的**真模型**冒烟：在桌面上用手机要用的同一份权重验证「能不能加载 / 能不能出字」。
//
// 它不是 ctest 用例（需要真实权重，仓库里没有），而是排障工具：
//
//   cmake -S impl/shard -B build-shard -DVLCORE_WITH_ORT=ON \
//         -DONNXRUNTIME_INCLUDE_DIR=<ort>/include -DONNXRUNTIME_LIBRARY=<ort>/lib/onnxruntime.lib
//   cmake --build build-shard --target vlcore_ocr_smoke
//   ./build-shard/tests/vlcore_ocr_smoke <det.onnx> <rec.onnx> <dict.txt> [image.raw] [layout.onnx]
//
// image.raw 是「4 字节宽 + 4 字节高（小端 int32）+ RGB 紧排」的裸数据，可用 Pillow 一行生成：
//   python -c "from PIL import Image;import struct,pathlib;i=Image.open('p.png').convert('RGB');\
//              pathlib.Path('p.raw').write_bytes(struct.pack('<ii',*i.size)+i.tobytes())"
//
// 输出里每一行都能直接回答一个常见问题：
//   · LoadRecDict FAILED     → 字符表路径错了 / 不是 UTF-8 / 行数太少
//   · TextDetEngine FAILED   → 检测模型坏了（半截、格式不对、不是 PP-OCR 的 DB 结构）
//   · TextRecEngine FAILED   → 识别模型或字符表不配套
//   · vlcore_ocr_run FAILED  → 引擎能装但不能跑（形状/算子不支持，看 error 原文）
//
// 端上出现 `Load model from ... failed:Protobuf parsing failed` 时，先用同一份文件跑这个工具：
// 桌面能加载就说明文件本身没问题，坏的是**设备上那一份**（传输不完整 / 还在 iCloud 下载）。
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "vlcore/ocr.hpp"
#include "vlcore/vlcore_c.h"

int main(int argc, char** argv) {
    if (argc < 4) {
        std::printf("usage: vlcore_ocr_smoke <det.onnx> <rec.onnx> <dict.txt> [image.raw] [layout.onnx]\n");
        return 2;
    }
    const char* det = argv[1];
    const char* rec = argv[2];
    const char* dict = argv[3];

    {
        std::vector<std::string> table;
        std::string error;
        if (!vlcore::LoadRecDict(dict, &table, &error)) {
            std::printf("LoadRecDict FAILED: %s\n", error.c_str());
        } else {
            std::printf("LoadRecDict OK: %zu entries, first=[%s]\n", table.size(),
                        table.empty() ? "" : table.front().c_str());
        }
    }
    {
        std::string error;
        vlcore::TextDetEngine* engine = vlcore::CreateOrtTextDetEngine(det, &error);
        std::printf("TextDetEngine: %s %s\n", engine != nullptr ? "OK" : "FAILED", error.c_str());
        delete engine;
    }
    {
        std::string error;
        vlcore::TextRecEngine* engine = vlcore::CreateOrtTextRecEngine(rec, dict, &error);
        std::printf("TextRecEngine: %s %s\n", engine != nullptr ? "OK" : "FAILED", error.c_str());
        delete engine;
    }

    vlcore_ocr_options options{};
    options.use_layout_detection = argc > 5 ? 1 : 0;
    options.det_limit_side_len = 736;
    options.det_limit_type = 0;
    char* message = nullptr;
    vlcore_ocr_engine_t* engine = vlcore_ocr_create(argc > 5 ? argv[5] : nullptr, det, rec, dict,
                                                    nullptr, &options, &message);
    if (engine == nullptr) {
        std::printf("vlcore_ocr_create FAILED: %s\n", message != nullptr ? message : "(null)");
        vlcore_free_string(message);
        return 1;
    }
    std::printf("vlcore_ocr_create OK\n");

    if (argc > 4) {
        std::FILE* file = std::fopen(argv[4], "rb");
        if (file == nullptr) {
            std::printf("open image failed: %s\n", argv[4]);
            return 1;
        }
        std::fseek(file, 0, SEEK_END);
        const long size = std::ftell(file);
        std::fseek(file, 0, SEEK_SET);
        std::vector<uint8_t> raw(static_cast<size_t>(size));
        const bool read_ok = std::fread(raw.data(), 1, raw.size(), file) == raw.size();
        std::fclose(file);
        if (!read_ok || raw.size() < 12) {
            std::printf("read image failed\n");
            return 1;
        }
        int width = 0;
        int height = 0;
        std::memcpy(&width, raw.data(), 4);
        std::memcpy(&height, raw.data() + 4, 4);
        const std::vector<uint8_t> pixels(raw.begin() + 8, raw.end());
        if (width <= 0 || height <= 0 ||
            pixels.size() != static_cast<size_t>(width) * static_cast<size_t>(height) * 3) {
            std::printf("bad raw image: %dx%d, payload %zu\n", width, height, pixels.size());
            return 1;
        }
        std::printf("image %dx%d\n", width, height);

        uint8_t* out = nullptr;
        int out_w = 0;
        int out_h = 0;
        char* json = vlcore_ocr_run(engine, pixels.data(), width, height, nullptr, nullptr,
                                    &out, &out_w, &out_h, &message);
        if (json == nullptr) {
            std::printf("vlcore_ocr_run FAILED: %s\n", message != nullptr ? message : "(null)");
        } else {
            std::printf("vlcore_ocr_run OK: %zu bytes\n%.1500s\n", std::strlen(json), json);
            vlcore_free_string(json);
        }
        vlcore_free_image(out);
    }

    vlcore_ocr_destroy(engine);
    return 0;
}
