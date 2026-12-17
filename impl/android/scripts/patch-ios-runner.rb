#!/usr/bin/env ruby
# 给 `flutter create` 生成的 ios/Runner.xcodeproj 注入共享核心与原生框架。
#
# 为什么不用手改 pbxproj：Flutter 的 iOS 外壳由模板生成，不同 Flutter 版本的
# 工程结构会变；这里用 CocoaPods 自带的 xcodeproj gem 做幂等修改：
#   · Runner 的 Debug/Profile/Release 全部加上头文件 / 框架 / 链接参数
#   · 末尾追加一个 shell phase，把 llama.framework 与 libonnxruntime*.dylib
#     拷进 Runner.app/Frameworks（未签名构建不能依赖 Xcode 的 Embed & Sign）
#
# 产物由 ios-flutter-ipa.yml 准备：
#   impl/ios/Frameworks/{llama,onnxruntime}.xcframework
#   impl/android/build/ios-native/libvlcore.a
#
# 用法：ruby scripts/patch-ios-runner.rb [ios 目录]

require 'xcodeproj'

ios_dir = File.expand_path(ARGV[0] || File.join(__dir__, '..', 'ios'))
project_path = File.join(ios_dir, 'Runner.xcodeproj')
abort("!! 找不到 #{project_path}（先跑 flutter create / flutter build）") unless File.directory?(project_path)

impl_dir = File.expand_path(File.join(ios_dir, '..', '..'))       # mobile/impl
frameworks = File.join(impl_dir, 'ios', 'Frameworks')
core_archive = File.join(ios_dir, '..', 'build', 'ios-native', 'libvlcore.a')

abort("!! 缺少 #{core_archive}（先跑 scripts/build-ios-native.sh）") unless File.file?(core_archive)
abort("!! 缺少 #{frameworks}/llama.xcframework") unless File.directory?(File.join(frameworks, 'llama.xcframework'))
abort("!! 缺少 #{frameworks}/onnxruntime.xcframework") unless File.directory?(File.join(frameworks, 'onnxruntime.xcframework'))

opencv = File.join(frameworks, 'opencv2.framework')
has_opencv = File.directory?(opencv)
# 官方 OpenCV 4.10 的 iOS 包是静态框架（.a 归档）；如果换成动态构建，
# 就必须嵌入，否则设备上 dyld 找不到。按二进制形态决定。
opencv_dynamic = has_opencv &&
                 File.file?(File.join(opencv, 'opencv2')) &&
                 File.binread(File.join(opencv, 'opencv2'), 8) != "!<arch>\n"

ort_slice = File.join(frameworks, 'onnxruntime.xcframework', 'ios-arm64')
ort_framework = File.join(ort_slice, 'onnxruntime.framework')
ort_dylibs = Dir.glob(File.join(ort_slice, 'libonnxruntime*.dylib'))
has_ort_framework = File.directory?(ort_framework)
abort("!! #{ort_slice} 里既没有 libonnxruntime*.dylib 也没有 onnxruntime.framework") \
  if ort_dylibs.empty? && !has_ort_framework

# 官方 pod-archive 给的是 static framework（二进制是 ar 归档），镜像给的是 dylib。
# 两者链接方式不同：dylib 用 -l 且必须嵌入；static framework 用 -framework 但不嵌入。
ort_framework_dynamic = false
if has_ort_framework
  ort_binary = File.join(ort_framework, 'onnxruntime')
  ort_framework_dynamic = File.file?(ort_binary) && File.binread(ort_binary, 8) != "!<arch>\n"
end

project = Xcodeproj::Project.open(project_path)
target = project.targets.find { |t| t.name == 'Runner' }
abort('!! Runner.xcodeproj 里没有 Runner target') if target.nil?

def append_all(settings, key, values)
  existing = settings[key]
  list = case existing
         when Array then existing.dup
         when String then [existing]
         when nil then []
         else [existing.to_s]
         end
  values.each { |value| list << value unless list.include?(value) }
  settings[key] = list
end

def contains_sequence?(list, sequence)
  return false if sequence.empty? || list.length < sequence.length
  (0..(list.length - sequence.length)).any? { |i| list[i, sequence.length] == sequence }
end

# 与 append_all 不同：按「整段序列」去重，允许序列内部重复的 token（如多个
# `-framework <name>`）。append_all 的逐 token 去重会把第二个 `-framework` 吃掉，
# 导致后续框架名变成裸文件名传给 clang（No such file or directory: 'Accelerate'）。
def append_sequence(settings, key, values)
  existing = settings[key]
  list = case existing
         when Array then existing.dup
         when String then [existing]
         when nil then []
         else [existing.to_s]
         end
  additions = values.reject { |value| value == '$(inherited)' && list.include?('$(inherited)') }
  list.concat(additions) unless contains_sequence?(list, additions)
  settings[key] = list
end

framework_search = [
  '$(inherited)',
  '$(SRCROOT)/../../ios/Frameworks',
  '$(SRCROOT)/../../ios/Frameworks/llama.xcframework/ios-arm64',
]
framework_search << '$(SRCROOT)/../../ios/Frameworks/onnxruntime.xcframework/ios-arm64' \
  if has_ort_framework
library_search = ['$(inherited)']
library_search << '$(SRCROOT)/../../ios/Frameworks/onnxruntime.xcframework/ios-arm64' \
  unless ort_dylibs.empty?
header_search = [
  '$(inherited)',
  '$(SRCROOT)/../../shard/include',
]
if File.directory?(File.join(ort_slice, 'Headers'))
  header_search << '$(SRCROOT)/../../ios/Frameworks/onnxruntime.xcframework/ios-arm64/Headers'
elsif has_ort_framework
  header_search << '$(SRCROOT)/../../ios/Frameworks/onnxruntime.xcframework/ios-arm64/onnxruntime.framework/Headers'
end
linker = [
  '$(inherited)',
  # Dart FFI 用 DynamicLibrary.process() 按名字查符号；主可执行文件必须把
  # 全局符号保留在动态符号表里，否则 Release 的 dead-strip 会把没人直接调用的
  # vlcore_* 全部裁掉（App 启动后才在 lookup 时报错）。
  '-Wl,-export_dynamic',
  '-force_load', '$(SRCROOT)/../build/ios-native/libvlcore.a',
  '-framework', 'llama',
  '-lc++', '-lz',
  '-framework', 'Accelerate',
  '-framework', 'Metal',
  '-framework', 'Foundation',
]
if !ort_dylibs.empty?
  linker += ['-lonnxruntime']
elsif has_ort_framework
  # 静态 framework 不带依赖信息，官方包可能启用 Core ML / Security 等系统库。
  linker += [
    '-framework', 'onnxruntime',
    '-framework', 'CoreML',
    '-framework', 'CoreFoundation',
    '-framework', 'Security',
  ]
end
if has_opencv
  # 官方 opencv2.framework 是静态框架：只能参与链接，不能嵌入。
  linker += [
    '-framework', 'opencv2',
    '-framework', 'AVFoundation',
    '-framework', 'AssetsLibrary',
    '-framework', 'CoreGraphics',
    '-framework', 'CoreImage',
    '-framework', 'CoreMedia',
    '-framework', 'CoreVideo',
    '-framework', 'QuartzCore',
    '-framework', 'UIKit',
    '-framework', 'VideoToolbox',
  ]
end

target.build_configurations.each do |config|
  settings = config.build_settings
  append_all(settings, 'FRAMEWORK_SEARCH_PATHS', framework_search)
  append_all(settings, 'LIBRARY_SEARCH_PATHS', library_search)
  append_all(settings, 'HEADER_SEARCH_PATHS', header_search)
  append_sequence(settings, 'OTHER_LDFLAGS', linker)
  append_all(settings, 'LD_RUNPATH_SEARCH_PATHS', ['$(inherited)', '@executable_path/Frameworks'])
  settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.0'
  settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
  settings['CLANG_CXX_LANGUAGE_STANDARD'] = 'c++17'
  settings['DEAD_CODE_STRIPPING'] = 'NO'
end

# Flutter 模板的 RunnerTests 默认 12.0；Podfile / Pods 都是 17.0，保持同口径。
project.targets.select { |t| t.name == 'RunnerTests' }.each do |test_target|
  test_target.build_configurations.each do |config|
    config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '17.0'
  end
end

phase_name = 'Embed VLOCR Native Frameworks'
target.build_phases
      .select { |phase| phase.respond_to?(:name) && phase.name == phase_name }
      .each { |phase| target.build_phases.delete(phase) }

phase = target.new_shell_script_build_phase(phase_name)
phase.always_out_of_date = '1' if phase.respond_to?(:always_out_of_date=)
ort_embed = if !ort_dylibs.empty?
              'dylib'
            elsif ort_framework_dynamic
              'framework'
            else
              'static'
            end
phase.shell_script = <<~SH
  set -euo pipefail
  DEST="${TARGET_BUILD_DIR}/${FRAMEWORKS_FOLDER_PATH}"
  ROOT="${SRCROOT}/../../ios/Frameworks"
  if [ "${PLATFORM_NAME:-iphoneos}" = "iphonesimulator" ]; then
    SLICE="ios-arm64-simulator"
  else
    SLICE="ios-arm64"
  fi
  echo "==> 嵌入 VLOCR 原生框架（${SLICE}）"
  mkdir -p "${DEST}"
  rm -rf "${DEST}/llama.framework"
  cp -R "${ROOT}/llama.xcframework/${SLICE}/llama.framework" "${DEST}/"
  ORT_EMBED="#{ort_embed}"
  if [ "${ORT_EMBED}" = "dylib" ]; then
    find "${ROOT}/onnxruntime.xcframework/${SLICE}" -maxdepth 1 -name 'libonnxruntime*.dylib' \
      -exec cp -f {} "${DEST}/" \;
    chmod +x "${DEST}"/libonnxruntime*.dylib
  elif [ "${ORT_EMBED}" = "framework" ]; then
    rm -rf "${DEST}/onnxruntime.framework"
    cp -R "${ROOT}/onnxruntime.xcframework/${SLICE}/onnxruntime.framework" "${DEST}/"
  fi
  if [ "#{opencv_dynamic}" = "true" ]; then
    rm -rf "${DEST}/opencv2.framework"
    cp -R "${ROOT}/opencv2.framework" "${DEST}/"
  fi
  # 未签名构建 / 缓存里的旧签名会挡住 Sideloadly 重签，直接剔除。
  find "${DEST}/llama.framework" -name '_CodeSignature' -type d -prune -exec rm -rf {} + 2>/dev/null || true
  find "${DEST}/onnxruntime.framework" -name '_CodeSignature' -type d -prune -exec rm -rf {} + 2>/dev/null || true
  find "${DEST}/opencv2.framework" -name '_CodeSignature' -type d -prune -exec rm -rf {} + 2>/dev/null || true
SH

# 必须排在 Flutter 的 Thin Binary 之后，否则 embed_and_thin 可能重写 Frameworks 目录。
target.build_phases.move(phase, target.build_phases.length - 1)

project.save

puts "==> 已注入 Runner：libvlcore.a + llama.framework + onnxruntime" \
     "#{has_opencv ? ' + opencv2.framework（静态链接）' : ''}"
