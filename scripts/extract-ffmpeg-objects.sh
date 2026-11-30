#!/usr/bin/env bash
# 解包静态库里的目标文件（object files）
#
# LGPL-2.1 §6 允许使用者把库替换成自己修改的版本后重新链接。对静态链接的 iOS
# App，最直接的做法就是拿到这些 .o，替换掉同名目标后重新链接。
#
# 用法：
#   ./scripts/extract-ffmpeg-objects.sh                 # 默认输出到 .ffmpeg-objects/
#   ./scripts/extract-ffmpeg-objects.sh <库目录> <输出目录>

set -euo pipefail

LIB_DIR="${1:-Vendor/scrcpy-mobile/libs/iphoneos/arm64}"
OUT_DIR="${2:-.ffmpeg-objects}"

if [ ! -d "$LIB_DIR" ]; then
  echo "找不到库目录：$LIB_DIR" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"

for lib in libavcodec libavformat libavutil libavfilter libswscale libswresample libavdevice; do
  archive="$LIB_DIR/$lib.a"
  [ -f "$archive" ] || continue
  target="$OUT_DIR/$lib"
  mkdir -p "$target"
  # ar 对路径敏感，进目录再解包
  (cd "$target" && ar x "$(cd -P "$OLDPWD/$LIB_DIR" && pwd)/$lib.a")
  echo "$lib → $target（$(find "$target" -name '*.o' | wc -l | tr -d ' ') 个目标文件）"
done

echo
echo "全部解包到 $OUT_DIR。"
echo "重新链接前把修改后的 .o 覆盖回对应目录，再用 Xcode / xtool 构建 App。"
