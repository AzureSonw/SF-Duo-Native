#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
xcodebuild -project SFDuo.xcodeproj -scheme SFDuo -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
mkdir -p build/ipa-0.9.7/Payload
ditto build/Build/Products/Release-iphoneos/SFDuo.app build/ipa-0.9.7/Payload/SFDuo.app
xcrun strip -S build/ipa-0.9.7/Payload/SFDuo.app/SFDuo
(cd build/ipa-0.9.7 && zip -qrX -FS ../SFDuo-0.9.7-unsigned.ipa Payload -x '*/._*')
echo "build/SFDuo-0.9.7-unsigned.ipa"
