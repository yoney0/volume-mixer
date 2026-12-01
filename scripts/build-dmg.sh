#!/bin/zsh
# 드라이버와 앱을 빌드해 설치용 디스크 이미지와 제거 패키지를 만든다.
# 결과물: dist/volume-mixer-<버전>.dmg, dist/volume-mixer-uninstall-<버전>.pkg
# 관리자 암호는 필요 없고, 이 스크립트는 아무것도 설치하지 않는다.
set -euo pipefail
cd "${0:A:h}/.."

built_products=build/DerivedData/Build/Products/Release
built_app="$PWD/$built_products/VolumeMixer.app"
driver_bundle=build/driver/VolumeMixerDriver.driver
work="$PWD/build/dmg"
stage="$work/stage"
staged_app="$stage/VolumeMixer.app"
uninstall_scripts=Packaging/uninstall/scripts
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# 같은 번들 ID가 두 곳에 있으면 시스템이 어느 쪽을 열지 알 수 없으므로
# 빌드 결과물과 임시 복사본은 시스템 목록에서 빼고 지운다.
unregister_app() {
    if [[ -d $1 ]]; then
        "$lsregister" -u "$1" 2>/dev/null || true
    fi
}

cleanup() {
    unregister_app "$built_app"
    rm -rf "$built_app"
    unregister_app "$staged_app"
    rm -rf "$work"
    for installed in /Applications/VolumeMixer.app "$HOME/Applications/VolumeMixer.app"; do
        if [[ -d $installed ]]; then
            "$lsregister" -f "$installed" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT

rm -rf "$built_app" "$work"
scripts/build-driver.sh
scripts/build-app.sh | grep -E 'error:|BUILD (SUCCEEDED|FAILED)' || true
if [[ ! -d $built_app ]]; then
    echo "앱 빌드 결과물이 없습니다." >&2
    exit 1
fi

info="$built_app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$info")
package_version="$version.$(plutil -extract CFBundleVersion raw "$info")"

mkdir -p "$stage" "$work/packages" dist
ditto "$built_app" "$staged_app"

# 첫 실행 때 설치할 드라이버와 설치 스크립트를 앱에 넣고 앱만 다시 서명한다. 앱의 권한 설정은 그대로 둔다.
ditto "$driver_bundle" "$staged_app/Contents/PlugIns/VolumeMixerDriver.driver"
mkdir -p "$staged_app/Contents/Resources"
cp Packaging/install-driver.sh "$staged_app/Contents/Resources/install-driver.sh"
chmod 755 "$staged_app/Contents/Resources/install-driver.sh"
zsh -n "$staged_app/Contents/Resources/install-driver.sh"
codesign --force --sign - --preserve-metadata=entitlements,flags "$staged_app"
codesign --verify --deep --strict "$staged_app"

# 제거 패키지. 파일을 설치하지 않고 제거 스크립트만 실행한다.
chmod 755 "$uninstall_scripts/postinstall"
zsh -n "$uninstall_scripts/postinstall"
pkgbuild --quiet --nopayload --scripts "$uninstall_scripts" \
    --identifier com.yun.VolumeMixer.uninstall --version "$package_version" \
    "$work/packages/volume-mixer-uninstall-component.pkg"
sed "s/@VERSION@/$package_version/" Packaging/uninstall/distribution.xml > "$work/uninstall-distribution.xml"
uninstall_output="dist/volume-mixer-uninstall-$version.pkg"
rm -f "$uninstall_output"
productbuild --quiet --distribution "$work/uninstall-distribution.xml" --package-path "$work/packages" \
    --resources Packaging/uninstall/resources "$uninstall_output"

# 디스크 이미지. 앱, 응용 프로그램 폴더 바로 가기, 제거 패키지를 담는다.
# 이름을 바꾸면 Packaging/make-dmg-layout.py의 아이콘 위치도 함께 바꾼다.
ln -s /Applications "$stage/응용 프로그램"
cp "$uninstall_output" "$stage/볼륨 믹서 제거.pkg"
/usr/bin/python3 Packaging/make-dmg-layout.py "$stage/.DS_Store"
output="dist/volume-mixer-$version.dmg"
rm -f "$output"
hdiutil create -quiet -fs HFS+ -format UDZO -volname "볼륨 믹서" -srcfolder "$stage" "$output"
hdiutil verify -quiet "$output"

echo "디스크 이미지: $PWD/$output"
echo "제거 패키지: $PWD/$uninstall_output"
