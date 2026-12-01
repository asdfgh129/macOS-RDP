#!/bin/bash
# M1-Skeleton 单测构建：纯 Foundation，不依赖 WindowServer / AppKit。
set -euo pipefail
cd "$(dirname "$0")"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
CLANG="$(xcrun --sdk macosx --find clang)"
P1SRC="../P1-ClientProbe/src"
SOURCES=(
  "src/M1Pairing.m"
  "src/M1Takeover.m"
  "src/M1SessionCoordinator.m"
  "src/M1DriverLogic.m"
  "src/M1WindowLayout.m"
  "src/M1InputLogic.m"
  "src/M1InputInjector.m"
  "src/M1PipelineTypes.m"
  "src/M1DatagramSink.m"
  "src/M1FrameSender.m"
  "src/M1MessageSink.m"
  "src/M1ControlChannel.m"
  "src/M1ControlSession.m"
  "$P1SRC/ProtocolCodec.m"
  "$P1SRC/P1SessionState.m"
  "$P1SRC/P1InputCodec.m"
  "tests/test_skeleton.m"
)
for f in "${SOURCES[@]}"; do
  if [ ! -f "$f" ]; then echo "缺文件 $f" >&2; exit 1; fi
done
"$CLANG" -fobjc-arc -fmodules -O0 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I src -I "$P1SRC" \
  -Wall -Wno-unused-parameter \
  "${SOURCES[@]}" -framework Foundation -framework Security -framework ApplicationServices \
  -o ./test_skeleton
./test_skeleton

# 负向安全测试：宿主没实现 --guardian 时，守护握手必须失败（禁止无兜底禁屏）。
# 不做任何显示配置变更，可安全运行。
"$CLANG" -fobjc-arc -fmodules -O1 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I ../P0-TahoeProbe/src -I ../P0V-DisplayIsolation/src \
  -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
  ../P0-TahoeProbe/src/ProbeUtil.m ../P0V-DisplayIsolation/src/P0VDisplayControl.m \
  tests/guardian_handshake_test.m -framework Foundation -framework CoreGraphics \
  -o ./guardian_handshake_test
./guardian_handshake_test

# 控制面静默判定（M1StreamSession 看门狗）纯函数测试；不建链、不改显示配置。
"$CLANG" -fobjc-arc -fmodules -O1 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I ../Packages/RDPKit/Sources/Session \
  -Wall -Wno-unused-parameter \
  tests/liveness_policy_test.m -framework Foundation \
  -o ./liveness_policy_test
./liveness_policy_test

# 音频抖动缓冲（M4.2）纯逻辑测试：注入时间，不建链、不开音频设备。
"$CLANG" -fobjc-arc -fmodules -O1 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I ../Packages/RDPKit/Sources/Audio \
  -Wall -Wno-unused-parameter \
  ../Packages/RDPKit/Sources/Audio/M1AudioJitterBuffer.m \
  tests/audio_jitter_test.m -framework Foundation \
  -o ./audio_jitter_test
./audio_jitter_test

# 音频编解码（M4.2）：合成正弦 → AAC-ELD 编码 → 'A' 打包/解包 → 解码。
# 不建链、不开音频设备（解码不需要），仅依赖 AudioToolbox。
"$CLANG" -fobjc-arc -fmodules -O1 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I ../Packages/RDPKit/Sources/Audio -I "$P1SRC" \
  -Wall -Wno-unused-parameter \
  ../Packages/RDPKit/Sources/Audio/M1AudioEncoder.m \
  ../Packages/RDPKit/Sources/Audio/M1AudioDecoder.m \
  "$P1SRC/ProtocolCodec.m" ../Tests/audio_codec_selftest.m \
  -framework Foundation -framework AudioToolbox \
  -o ./audio_codec_selftest
./audio_codec_selftest

# 剪贴板（M4.3）：CB/'K' 编解码 + M1ClipTransfer 可靠传输（丢包重传/latest-wins）
# + 敏感/文件类型过滤。不碰真实剪贴板、不建链（AppKit 仅用于 NSPasteboard 类型常量）。
"$CLANG" -fobjc-arc -fmodules -O1 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I ../Packages/RDPKit/Sources/Clipboard -I "$P1SRC" \
  -Wall -Wno-unused-parameter \
  ../Packages/RDPKit/Sources/Clipboard/M1ClipTransfer.m \
  ../Packages/RDPKit/Sources/Clipboard/M1ClipboardMonitor.m \
  "$P1SRC/ProtocolCodec.m" ../Tests/clipboard_selftest.m \
  -framework Foundation -framework AppKit \
  -o ./clipboard_selftest
./clipboard_selftest

# B4：Keychain 配对持久化（临时 service，测后删除；首次运行可能弹一次钥匙串授权）。
"$CLANG" -fobjc-arc -fmodules -O1 -g -mmacosx-version-min=13.0 \
  -isysroot "$SDKROOT" -I ../Packages/RDPKit/Sources/Control \
  -Wall -Wno-unused-parameter \
  src/M1Pairing.m tests/keychain_store_test.m \
  -framework Foundation -framework Security \
  -o ./keychain_store_test
./keychain_store_test
