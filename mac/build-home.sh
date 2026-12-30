#!/bin/sh
set -eu
client=${HOMENET_CLIENT:-../homeNET/apple-client}
build=mac/.build/combined
src=$build/Sources/homeNET
mkdir -p "$src"
cp mac/HomeNETPackage.swift "$build/Package.swift"
rsync -a --delete "$client/Sources/" "$src/"
cp mac/Sources/AmbiCapture/*.swift "$src/"
patch -s -F 0 -d "$src/UI" -p0 < mac/HomeNET.patch
# The command-line SDK lacks SwiftUIMacros. Use the SwiftUI property wrapper explicitly.
echo "import SwiftUI; typealias HomeState<Value> = SwiftUI.State<Value>" > "$src/HomeState.swift"
sed -i "" -e "s/@State /@HomeState /g" "$src"/UI/*.swift
swift build --package-path "$build" -c release
bin=$(swift build --package-path "$build" -c release --show-bin-path)
app=$build/homeNET.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$client/Resources/Assets.xcassets/desk-lamp.imageset/desk-lamp.png" "$app/Contents/Resources/"
cp "$bin/homeNET" "$app/Contents/MacOS/"
cp -R "$bin/SwiftProtobuf_SwiftProtobuf.bundle" "$app/Contents/Resources/"
plist=$app/Contents/Info.plist
sed -e 's/$(EXECUTABLE_NAME)/homeNET/g' -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/net.homenet.client/g' -e 's/$(MARKETING_VERSION)/0.2.0/g' -e 's/$(CURRENT_PROJECT_VERSION)/2/g' "$client/Resources/Info.plist" > "$plist"
plutil -insert LSMinimumSystemVersion -string 26.0 "$plist"
plutil -insert CFBundleIconFile -string AppIcon "$plist"
icons=$build/AppIcon.iconset
mkdir -p "$icons"
for n in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=''
        if [ "$scale" = 2 ]; then suffix=@2x; fi
        cp "$client/Resources/Assets.xcassets/AppIcon.appiconset/Icon-$((n*scale)).png" "$icons/icon_${n}x${n}${suffix}.png"
    done
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign "${MAC_SIGN_IDENTITY:--}" "$app"
codesign --verify --deep --strict "$app"
