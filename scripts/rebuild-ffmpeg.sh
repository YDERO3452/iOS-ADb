#!/usr/bin/env bash
# 重建 FFmpeg 静态库（LGPL 模式），替换 Vendor/scrcpy-mobile/libs/iphoneos/arm64 下的产物
#
# 背景：App 静态链接了 FFmpeg n8.1.1（LGPL-2.1-or-later）。LGPL 要求分发者提供
# 能重建该库的源码与构建脚本，使用者可据此替换成自己修改的版本并重新链接。
#
# 依赖：macOS + Xcode 命令行工具。iOS 目标无法在 Linux 上编译。
#
# 用法：
#   ./scripts/rebuild-ffmpeg.sh
#   OUT_DIR=/somewhere/else ./scripts/rebuild-ffmpeg.sh

set -euo pipefail

FFMPEG_VERSION="${FFMPEG_VERSION:-n8.1.1}"
BUILD_DIR="${BUILD_DIR:-$PWD/.ffmpeg-build}"
OUT_DIR="${OUT_DIR:-$PWD/Vendor/scrcpy-mobile/libs/iphoneos/arm64}"

if ! command -v xcrun >/dev/null 2>&1; then
  echo "需要在 macOS 上运行：FFmpeg 的 iOS arm64 目标依赖 Xcode 工具链。" >&2
  exit 1
fi

mkdir -p "$BUILD_DIR"
cd "$BUILD_DIR"

TARBALL="ffmpeg-${FFMPEG_VERSION}.tar.xz"
if [ ! -f "$TARBALL" ]; then
  echo "下载 $TARBALL …"
  curl -fLO "https://ffmpeg.org/releases/${TARBALL}"
fi

rm -rf "ffmpeg-${FFMPEG_VERSION}"
tar xf "$TARBALL"
cd "ffmpeg-${FFMPEG_VERSION}"

SDK_PATH="$(xcrun -sdk iphoneos --show-sdk-path)"
CC_BIN="$(xcrun -sdk iphoneos -f clang)"

# 与仓库内产物一致的关键点：LGPL 模式、不含 GPL 组件、启用 VideoToolbox 硬解
./configure \
  --arch=arm64 \
  --target-os=darwin \
  --enable-cross-compile \
  --cc="$CC_BIN" \
  --sysroot="$SDK_PATH" \
  --enable-lgpl \
  --disable-gpl \
  --disable-nonfree \
  --disable-programs \
  --disable-doc \
  --disable-debug \
  --enable-videotoolbox

make -j"$(sysctl -n hw.ncpu)"

mkdir -p "$OUT_DIR"
for lib in libavcodec libavformat libavutil libavfilter libswscale libswresample libavdevice; do
  src="$lib.a"
  if [ -f "$src" ]; then
    cp "$src" "$OUT_DIR/"
    echo "已替换 $OUT_DIR/$lib.a"
  fi
done

echo "完成。用同样的 Swift Package 重新构建 App 即可链接到重建的库。"
echo "若只需替换库而不重编 App，可解包目标文件：./scripts/extract-ffmpeg-objects.sh"
