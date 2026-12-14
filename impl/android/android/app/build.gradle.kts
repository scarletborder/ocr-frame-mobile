plugins {
    id("com.android.application")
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
            useLegacyPackaging = false
        }
    }
}

flutter {
    source = "../.."
}
