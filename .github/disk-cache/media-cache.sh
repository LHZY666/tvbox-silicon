#!/bin/bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

# Match the build scripts' signatures so only their completed recipe output is cached.
library=${1:?Expected sherpa-onnx, ffmpeg, libass or mpv}
case "$library" in
  sherpa-onnx)
    signature="$({ sed -n '/^# RECIPE$/,/^# END$/p' Scripts/build-apple-sherpa-onnx.sh; cat Scripts/sherpa-onnx-extras/*; } | shasum -a 256 | cut -c1-16)"
    output="${TVBOX_SHERPA_CACHE:-$HOME/Library/Caches/tvbox-sherpa-onnx}/$signature/SherpaOnnx.xcframework"
    ;;
  ffmpeg)
    signature="$(sed -n '/^# RECIPE$/,/^# END$/p' Scripts/build-apple-ffmpeg.sh | shasum -a 256 | cut -c1-16)"
    if [ "${TVBOX_APPLE_PLATFORM:-all}" = ios-simulator ]; then signature="$signature-ios-simulator"; fi
    output="${TVBOX_FFMPEG_CACHE:-$HOME/Library/Caches/tvbox-ffmpeg}/$signature/FFmpeg.xcframework"
    ;;
  libass)
    signature="$(sed -n '/^# RECIPE$/,/^# END$/p' Scripts/build-apple-libass.sh | shasum -a 256 | cut -c1-16)"
    if [ "${TVBOX_APPLE_PLATFORM:-all}" = ios-simulator ]; then signature="$signature-ios-simulator"; fi
    output="${TVBOX_LIBASS_CACHE:-$HOME/Library/Caches/tvbox-libass}/$signature/LibASS.xcframework"
    ;;
  mpv)
    ffmpeg="$(readlink build/FFmpeg/FFmpeg.xcframework)"
    libass="$(readlink build/LibASS/LibASS.xcframework)"
    test -f "$ffmpeg/Info.plist"
    test -f "$libass/Info.plist"
    signature="$({ sed -n '/^# RECIPE$/,/^# END$/p' Scripts/build-apple-mpv.sh; cat Vendor/MPV/patches/*.patch; echo "$ffmpeg $libass"; } | shasum -a 256 | cut -c1-16)"
    all_slices="macos-arm64 macos-x86_64 ios ios-simulator tvos tvos-simulator"
    slices="${MPV_SLICES:-$all_slices}"
    [ "$slices" = "$all_slices" ] || signature="$signature-$(echo "$slices" | tr ' ' '+')"
    output="${TVBOX_MPV_CACHE:-$HOME/Library/Caches/tvbox-mpv}/$signature/MPV.xcframework"
    ;;
  *) echo "Unknown media library: $library" >&2; exit 1 ;;
esac
printf '%s\n' "signature=$signature" "path=$output"
