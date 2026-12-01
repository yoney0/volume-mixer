#!/bin/zsh
# 가상 오디오 드라이버를 설치한다. 관리자 암호가 필요하고, 소리가 잠깐 끊긴다.
set -euo pipefail
cd "${0:A:h}/.."

source_bundle=build/driver/VolumeMixerDriver.driver
target=/Library/Audio/Plug-Ins/HAL/VolumeMixerDriver.driver
if [[ ! -d "$source_bundle" ]]; then
    echo "먼저 scripts/build-driver.sh를 실행하세요." >&2
    exit 1
fi
sudo rm -rf "$target"
sudo cp -R "$source_bundle" "$target"
sudo chown -R root:wheel "$target"
sudo killall coreaudiod
echo "설치 완료: $target"
