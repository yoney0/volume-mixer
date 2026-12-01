#!/bin/zsh -f
# 앱에 든 가상 오디오 드라이버를 시스템 위치에 설치하고 오디오 서비스를 재시작한다.
# 앱이 첫 실행 때 관리자 권한으로 실행한다. 인자: 앱 안의 드라이버 경로
set -eu
export PATH=/usr/bin:/bin:/usr/sbin:/sbin

# 앱이 받은 관리자 권한은 유효 사용자만 root일 수 있다. killall 등은 실제 사용자를 보므로 맞춘다.
if [[ $EUID -eq 0 && $UID -ne 0 ]]; then
    UID=0
fi
if [[ $EUID -ne 0 ]]; then
    print -u2 "관리자 권한으로 실행해야 합니다."
    exit 1
fi

source_bundle=${1:-}
if [[ $source_bundle != */VolumeMixerDriver.driver || ! -d $source_bundle ]]; then
    print -u2 "드라이버를 찾지 못했습니다: $source_bundle"
    exit 2
fi

target=/Library/Audio/Plug-Ins/HAL/VolumeMixerDriver.driver
temporary=$target.installing

# 복사에 실패해도 쓰던 드라이버가 남도록 다 복사한 뒤 바꾼다.
mkdir -p "${target:h}"
rm -rf "$temporary"
ditto --noqtn "$source_bundle" "$temporary"
chown -R root:wheel "$temporary"
rm -rf "$target"
mv "$temporary" "$target"

previous_audio_pid=$(pgrep -x coreaudiod || true)
killall coreaudiod 2>/dev/null || true
for _ in {1..50}; do
    current_audio_pid=$(pgrep -x coreaudiod || true)
    if [[ -n $current_audio_pid && $current_audio_pid != "$previous_audio_pid" ]]; then
        break
    fi
    sleep 0.2
done
