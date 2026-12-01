#!/bin/zsh
# 앱을 빌드해 ~/Applications에 설치하고, 로그인할 때 자동으로 실행되도록 등록한다.
# 비정상 종료되면 다시 켠다. 정상 종료하면 다음 로그인까지 켜지 않는다.
# 관리자 암호는 필요 없고, 앱이 재시작되어 소리가 잠깐 끊긴다.
set -euo pipefail
cd "${0:A:h}/.."

label=com.yun.VolumeMixer
built_products=build/DerivedData/Build/Products/Release
built_app="$PWD/$built_products/VolumeMixer.app"
installed_app="$HOME/Applications/VolumeMixer.app"
agent_plist="$HOME/Library/LaunchAgents/$label.plist"
domain="gui/$(id -u)"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# 디스크 이미지로 설치한 앱과 함께 있으면 같은 번들 ID와 자동 실행 이름이 겹친다.
if [[ -e /Applications/VolumeMixer.app ]]; then
    echo "응용 프로그램 폴더에 설치된 앱이 있습니다. 제거 패키지로 먼저 지우거나 scripts/build-dmg.sh로 새 디스크 이미지를 만드세요." >&2
    exit 1
fi

scripts/build-app.sh | grep -E 'error:|BUILD (SUCCEEDED|FAILED)' || true
if [[ ! -d "$built_app" ]]; then
    echo "빌드 결과물이 없습니다." >&2
    exit 1
fi

# 실행 중인 앱을 정상 종료한다. 기본 출력이 실제 장치로 돌아간다.
launchctl bootout "$domain/$label" 2>/dev/null || true
pkill -x VolumeMixer 2>/dev/null || true
for _ in {1..30}; do
    pgrep -x VolumeMixer >/dev/null || break
    /bin/sleep 0.1
done

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$installed_app"
ditto "$built_app" "$installed_app"

# 같은 번들 ID가 두 곳에 있으면 시스템이 어느 쪽을 열지 알 수 없다.
"$lsregister" -u "$built_app" 2>/dev/null || true
rm -rf "$built_app"
"$lsregister" -f "$installed_app"

cat > "$agent_plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$label</string>
	<key>ProgramArguments</key>
	<array>
		<string>$installed_app/Contents/MacOS/VolumeMixer</string>
	</array>
	<key>AssociatedBundleIdentifiers</key>
	<array>
		<string>$label</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<dict>
		<key>SuccessfulExit</key>
		<false/>
	</dict>
	<key>LimitLoadToSessionType</key>
	<string>Aqua</string>
	<key>ProcessType</key>
	<string>Interactive</string>
</dict>
</plist>
PLIST
plutil -lint "$agent_plist" >/dev/null
launchctl bootstrap "$domain" "$agent_plist"
echo "설치 완료: $installed_app"
