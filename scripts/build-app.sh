#!/bin/zsh
# 앱을 Release로 빌드한다. 결과물: build/DerivedData/Build/Products/Release/VolumeMixer.app
set -euo pipefail
cd "${0:A:h}/.."

# 빌드마다 번들 버전을 올려 설치된 앱과 구분한다.
xcodebuild -project VolumeMixer.xcodeproj -scheme VolumeMixer -configuration Release -derivedDataPath build/DerivedData \
    CURRENT_PROJECT_VERSION="$(date +%Y%m%d%H%M)" build
