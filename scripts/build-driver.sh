#!/bin/zsh
# 가상 오디오 드라이버를 빌드한다. 결과물: build/driver/VolumeMixerDriver.driver
set -euo pipefail
cd "${0:A:h}/.."

bundle=build/driver/VolumeMixerDriver.driver
rm -rf "$bundle"
mkdir -p "$bundle/Contents/MacOS"
cp VolumeMixerDriver/Info.plist "$bundle/Contents/Info.plist"
clang -bundle -O2 -std=c11 -Wall -Wextra -arch arm64 -mmacosx-version-min=26.0 \
    -framework CoreAudio -framework CoreFoundation \
    -o "$bundle/Contents/MacOS/VolumeMixerDriver" VolumeMixerDriver/VolumeMixerDriver.c
codesign --force --sign - "$bundle"
echo "빌드 완료: $bundle"
