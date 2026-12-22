plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "ai.ocrframe.vlocr"
    compileSdk = 36
    // CI 从 runner 预装的 ANDROID_NDK_HOME 取版本注入；本机则由 AGP 使用其默认 NDK。
    providers.environmentVariable("ANDROID_NDK_VERSION").orNull?.let { ndkVersion = it }

    defaultConfig {
        applicationId = "ai.ocrframe.vlocr"
        minSdk = 26
        targetSdk = 35
        versionCode = 1
        versionName = "0.1.0"

        // 0.9B 权重 + ONNX Runtime 只对 arm64 真机有意义
        ndk {
            abiFilters += listOf("arm64-v8a")
        }
        externalNativeBuild {
            cmake {
                arguments += listOf("-DANDROID_STL=c++_shared")
                cppFlags += listOf("-std=c++17")
                // CI / 本地可用环境变量切换 llama.cpp 的 GPU / NPU 后端：
                //   VLCR_LLAMA_OPENCL=ON  → Adreno GPU（默认 ON）
                //   VLCR_LLAMA_HEXAGON=ON → Snapdragon Hexagon HTP（需要 Qualcomm 工具链）
                providers.environmentVariable("VLCR_LLAMA_OPENCL").orNull?.let {
                    arguments += "-DVLCR_LLAMA_OPENCL=$it"
                }
                providers.environmentVariable("VLCR_LLAMA_HEXAGON").orNull?.let {
                    arguments += "-DVLCR_LLAMA_HEXAGON=$it"
                }
                // 预编译 llama.cpp（Hexagon/OpenCL 齐全的 .so）：
                //   VLCR_LLAMA_PREBUILT=ON + VLCR_LLAMA_PREBUILT_DIR=<含 include/ 与 lib/>
                providers.environmentVariable("VLCR_LLAMA_PREBUILT").orNull?.let {
                    arguments += "-DVLCR_LLAMA_PREBUILT=$it"
                }
                providers.environmentVariable("VLCR_LLAMA_PREBUILT_DIR").orNull?.let {
                    arguments += "-DVLCR_LLAMA_PREBUILT_DIR=$it"
                }
            }
        }
    }

    externalNativeBuild {
        cmake {
            path = file("src/main/cpp/CMakeLists.txt")
            version = providers.environmentVariable("ANDROID_CMAKE_VERSION").orNull ?: "3.22.1"
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildTypes {
        // Flutter Gradle 插件会无条件把 buildType 的 abiFilters 覆盖成默认三 ABI，
        // 这里在插件之后重新收敛为 arm64（ONNX Runtime / 模型只提供 arm64）。
        getByName("debug") {
            ndk {
                abiFilters.clear()
                abiFilters += listOf("arm64-v8a")
            }
        }
        release {
            // demo 用 debug 证书签 release：产物可直接 sideload，仓库里不需要任何 keystore/密钥。
            signingConfig = signingConfigs.getByName("debug")
            isMinifyEnabled = false
            isShrinkResources = false
            ndk {
                abiFilters.clear()
                abiFilters += listOf("arm64-v8a")
            }
        }
    }

    packaging {
        jniLibs {
            // 必须解压：Hexagon HTP 的 skel（libggml-htp-v*.so）要由 FastRPC 从真实
            // 文件路径加载。Android 默认的「从 APK 直接 mmap」拿不到目录路径，
            // ggml-hexagon 的 htp_lib_dir() 会找不到 skel，HTP 后端就不可用。
            useLegacyPackaging = true
            // skel 是 Hexagon DSP 的 ELF，不是 AArch64；让 AGP 跳过 llvm-strip，
            // 否则 strip 任务会因架构不匹配失败或损坏 skel。
            keepDebugSymbols += listOf("**/libggml-htp-*.so", "**/libQnnHtpV*Skel.so")
        }
    }
}

flutter {
    source = "../.."
}
