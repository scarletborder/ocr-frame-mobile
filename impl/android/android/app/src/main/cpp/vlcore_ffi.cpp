// Flutter / dart:ffi 入口。
//
// 这里不实现任何逻辑：impl/shard 的 C 门面（vlcore_c.cpp）通过 --whole-archive
// 整体链接进 libvlocr.so，Dart 侧用 DynamicLibrary.lookup 直接取 vlcore_* 符号。
// 保留一个显式导出函数，方便构建后快速确认 .so 已正确打包。
#include <stdint.h>

extern "C" int vlcore_ffi_ready(void) { return 1; }
