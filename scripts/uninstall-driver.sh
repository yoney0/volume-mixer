#!/bin/zsh
# 가상 오디오 드라이버를 지운다. 관리자 암호가 필요하고, 소리가 잠깐 끊긴다.
# 드라이버 때문에 소리가 나지 않을 때도 이 스크립트로 되돌릴 수 있다.
set -euo pipefail

sudo rm -rf /Library/Audio/Plug-Ins/HAL/VolumeMixerDriver.driver
sudo killall coreaudiod
echo "제거 완료"
