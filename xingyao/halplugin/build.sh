#!/bin/zsh
# Build XingyaoAudio.driver (HAL AudioServerPlugIn, x86_64) + probe tool.
# No Xcode required: clang from Command Line Tools + MacOSX26.5 SDK.
set -eu
DIR="${0:A:h}"
cd "$DIR"

SDK="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
[ -d "$SDK" ] || SDK="$(xcrun --sdk macosx --show-sdk-path)"
echo "SDK: $SDK"
xcrun --sdk macosx26.5 --show-sdk-version 2>/dev/null || true

BUNDLE="build/XingyaoAudio.driver"
rm -rf build
mkdir -p "$BUNDLE/Contents/MacOS"

FACTORY_UUID="5859A001-2026-41A1-8011-5859A11CE001"

echo "== compiling plug-in =="
clang++ -arch x86_64 \
  -isysroot "$SDK" \
  -mmacosx-version-min=14.2 \
  -bundle \
  -O2 -g -fvisibility=default \
  -I. \
  XingyaoAudio.mm engine.cpp \
  -framework CoreAudio -framework CoreFoundation -framework Foundation \
  -framework IOKit -framework Accelerate \
  -o "$BUNDLE/Contents/MacOS/XingyaoAudio"

rm -rf "$BUNDLE/Contents/MacOS/XingyaoAudio.dSYM"

echo "== Info.plist =="
cat > "$BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AudioServerPlugIn_LoadingConditions</key>
	<dict>
		<key>IOService Matching</key>
		<array>
			<dict>
				<key>IOProviderClass</key>
				<string>IOPlatformExpertDevice</string>
			</dict>
		</array>
	</dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>XingyaoAudio</string>
	<key>CFBundleIdentifier</key>
	<string>local.xingyao.hal-speaker</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>XingyaoAudio</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleSignature</key>
	<string>XXXX</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>CFPlugInFactories</key>
	<dict>
		<key>$FACTORY_UUID</key>
		<string>XingyaoAudioFactory</string>
	</dict>
	<key>CFPlugInTypes</key>
	<dict>
		<key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
		<array>
			<string>$FACTORY_UUID</string>
		</array>
	</dict>
	<key>LSMinimumSystemVersion</key>
	<string>14.2</string>
</dict>
</plist>
EOF
plutil -lint "$BUNDLE/Contents/Info.plist"

echo "== codesign (ad-hoc) =="
codesign --force --sign - --timestamp=none "$BUNDLE/Contents/MacOS/XingyaoAudio"
codesign --force --sign - --timestamp=none "$BUNDLE"
codesign --verify --verbose "$BUNDLE" || true

echo "== verifying =="
file "$BUNDLE/Contents/MacOS/XingyaoAudio"
lipo -info "$BUNDLE/Contents/MacOS/XingyaoAudio"
nm -gU "$BUNDLE/Contents/MacOS/XingyaoAudio" | grep -i xingyao || true

echo "== compiling probe tool =="
clang++ -arch x86_64 \
  -isysroot "$SDK" \
  -mmacosx-version-min=14.2 \
  -O2 -g \
  probe.mm \
  -framework CoreAudio -framework CoreFoundation -framework Foundation \
  -o build/probe

echo "BUILD OK: $BUNDLE"
find build -type f | sort
