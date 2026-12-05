add_executable(vlcore_tests test_core.cpp)
target_link_libraries(vlcore_tests PRIVATE vlcore)
add_test(NAME vlcore_tests COMMAND vlcore_tests)

# 传统 OCR 线（PP-StructureV3）的纯逻辑单测：预处理 / DB 后处理 / CTC / 阅读顺序。
add_executable(vlcore_ocr_tests test_ocr.cpp)
target_link_libraries(vlcore_ocr_tests PRIVATE vlcore)
add_test(NAME vlcore_ocr_tests COMMAND vlcore_ocr_tests)

# 翻译引擎基准：只在链接了 llama.cpp 的构建里生成（否则没有推理后端）。
if(VLCORE_WITH_LLAMA)
    add_executable(vlcore_translate_bench translate_bench.cpp)
    target_link_libraries(vlcore_translate_bench PRIVATE vlcore)
endif()
