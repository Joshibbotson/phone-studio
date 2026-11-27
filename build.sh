#!/bin/sh
# Builds the studio CLI and PhoneStudio.app, and puts the app in ./build.
set -e
cd "$(dirname "$0")"
swift build -c release
xcodegen generate --quiet
xcodebuild -project PhoneStudio.xcodeproj -scheme PhoneStudio -configuration Release \
  -derivedDataPath build/derived -quiet build
rm -rf build/PhoneStudio.app
cp -R build/derived/Build/Products/Release/PhoneStudio.app build/PhoneStudio.app
echo "App: $(pwd)/build/PhoneStudio.app"
echo "CLI: $(pwd)/.build/release/studio"
