add_executable(vlcore_tests test_core.cpp)
target_link_libraries(vlcore_tests PRIVATE vlcore)
add_test(NAME vlcore_tests COMMAND vlcore_tests)

# 传统 OCR 线（PP-StructureV3）的纯逻辑单测：预处理 / DB 后处理 / CTC / 阅读顺序。
add_executable(vlcore_ocr_tests test_ocr.cpp)
target_link_libraries(vlcore_ocr_tests PRIVATE vlcore)
add_test(NAME vlcore_ocr_tests COMMAND vlcore_ocr_tests)

# 文档边缘检测的纯逻辑单测：共线合并 + 四边形拟合（M-LSD 与 OpenCV LSD 共用）。
add_executable(vlcore_frame_tests test_frame.cpp)
target_link_libraries(vlcore_frame_tests PRIVATE vlcore)
add_test(NAME vlcore_frame_tests COMMAND vlcore_frame_tests)

# 真模型冒烟（排障工具，不进 ctest：需要仓库里没有的权重）。
add_executable(vlcore_ocr_smoke ocr_smoke.cpp)
target_link_libraries(vlcore_ocr_smoke PRIVATE vlcore)

# 翻译引擎基准：只在链接了 llama.cpp 的构建里生成（否则没有推理后端）。
if(VLCORE_WITH_LLAMA)
    add_executable(vlcore_translate_bench translate_bench.cpp)
    target_link_libraries(vlcore_translate_bench PRIVATE vlcore)
endif()
