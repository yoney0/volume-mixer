#!/bin/zsh
# 자동 실행을 해제하고 ~/Applications의 앱을 지운다. 관리자 암호는 필요 없다.
# 가상 오디오 드라이버는 그대로 남으며, 지우려면 uninstall-driver.sh를 실행한다.
set -euo pipefail

label=com.yun.VolumeMixer
installed_app="$HOME/Applications/VolumeMixer.app"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

if [[ -e /Applications/VolumeMixer.app ]]; then
    echo "응용 프로그램 폴더에 설치된 앱이 있습니다. 제거 패키지(dist/volume-mixer-uninstall-<버전>.pkg)를 실행하세요." >&2
    exit 1
fi

launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
pkill -x VolumeMixer 2>/dev/null || true
for _ in {1..30}; do
    pgrep -x VolumeMixer >/dev/null || break
    /bin/sleep 0.1
done

rm -f "$HOME/Library/LaunchAgents/$label.plist"
if [[ -d "$installed_app" ]]; then
    "$lsregister" -u "$installed_app" 2>/dev/null || true
    rm -rf "$installed_app"
fi
echo "제거 완료"
