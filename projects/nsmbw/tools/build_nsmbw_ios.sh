#!/bin/bash
# Builds, signs and optionally installs the iPhone/iPad app.
#   build_nsmbw_ios.sh --team <Apple team ID> --disc <extracted disc folder> [--install <device UDID>] [--version E2|P1]
# The translated sources must exist (docs/BUILDING.md, macOS section). The app holds the game's code
# and data: it is for your own devices, never upload or share it.
set -euo pipefail
cd "$(dirname "$0")/../../.."

team="" disc="" device="" bundle="" version=E2 build="" out=dist-ios
while [ $# -gt 0 ]; do
    case "$1" in
        --team) team=$2; shift 2 ;;
        --disc) disc=$2; shift 2 ;;
        --install) device=$2; shift 2 ;;
        --bundle-id) bundle=$2; shift 2 ;;
        --build-dir) build=$2; shift 2 ;;
        --version) version=$2; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -n "$team" ] || { echo "--team is required (Xcode > Settings > Accounts)" >&2; exit 2; }
[ -f "$disc/sys/boot.bin" ] || { echo "--disc must name an extracted disc (with sys/ and files/)" >&2; exit 2; }
build=${build:-build-ios-$version}
experimental=OFF; [ "$version" = E2 ] && experimental=ON
bundle=${bundle:-io.github.$(echo "$team" | tr 'A-Z' 'a-z').nsmbw}

dawn=https://github.com/encounter/dawn-build/releases/download/v20260603.191052/dawn-ios-arm64.tar.gz
if [ ! -f "$build/build.ninja" ]; then
    cmake -S runtime -B "$build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_SYSTEM_PROCESSOR=arm64 -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 \
        -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
        -DAURORA_SDL3_PROVIDER=vendor -DAURORA_SDL3_LINKAGE=static -DSDL_SHARED=OFF -DSDL_STATIC=ON \
        -DAURORA_DAWN_PROVIDER=package -DAURORA_DAWN_LINKAGE=static -DAURORA_DAWN_PACKAGE_URL="$dawn" \
        -DAURORA_DAWN_PACKAGE_URL_HASH=SHA256=a361fcca75929fa5c766cfcde979c010a6da7d805e5db8e15c75e73fd8260e78 \
        -DCMAKE_DISABLE_FIND_PACKAGE_PNG=ON -DCMAKE_DISABLE_FIND_PACKAGE_Freetype=ON \
        -DMKW_BUILD_MKW=OFF -DMKW_BUILD_NSMBW=ON -DNSMBW_RELEASE=ON \
        -DNSMBW_GAME_VERSION="$version" -DNSMBW_EXPERIMENTAL_E2=$experimental
fi
cmake --build "$build" --target NSMBWGame

app=$out/NSMBW.app
rm -rf "$app"; mkdir -p "$app"
cp "$build/NSMBWCompiled" "$app/"
strip -S -x "$app/NSMBWCompiled"
sed "s/@BUNDLE_ID@/$bundle/" projects/nsmbw/ios/Info.plist > "$app/Info.plist"
cp projects/nsmbw/assets/pipeline/initial_pipeline_cache.db projects/nsmbw/assets/textures/initial_texture_preload.txt \
   runtime/assets/dsp/dsp_coef.bin LICENSE "$app/"
cp -R runtime/assets/wii "$app/wii_bootstrap"
cp -Rc "$disc" "$app/disc"

# Icon: the project's own drawing, or your private picture in .nsmbw-local/icon.png (git-ignored).
icon=projects/nsmbw/ios/icon.png
[ -f .nsmbw-local/icon.png ] && icon=.nsmbw-local/icon.png
icons=$out/Icons.xcassets
rm -rf "$icons"; mkdir -p "$icons/AppIcon.appiconset"
sips -s format jpeg -s formatOptions 100 "$icon" --out "$out/icon.jpg" >/dev/null  # drops alpha
sips -s format png "$out/icon.jpg" --out "$icons/AppIcon.appiconset/icon.png" >/dev/null
echo '{"info":{"version":1,"author":"xcode"}}' > "$icons/Contents.json"
echo '{"images":[{"filename":"icon.png","idiom":"universal","platform":"ios","size":"1024x1024"}],"info":{"version":1,"author":"xcode"}}' \
    > "$icons/AppIcon.appiconset/Contents.json"
xcrun actool "$icons" --compile "$app" --platform iphoneos --minimum-deployment-target 17.0 --app-icon AppIcon \
    --target-device iphone --target-device ipad --output-partial-info-plist "$out/icon.plist" >/dev/null
/usr/libexec/PlistBuddy -c "Merge $out/icon.plist" "$app/Info.plist"

# Provisioning profile through Xcode's automatic signing.
stub=$out/signing
# Naming the device registers it with the team, which a profile for a new device needs.
destination=generic/platform=iOS register=()
[ -n "$device" ] && destination="id=$device" register=(-allowProvisioningDeviceRegistration)
cmake -S projects/nsmbw/ios/signing_stub -B "$stub" -G Xcode -DCMAKE_SYSTEM_NAME=iOS \
    -DBUNDLE_ID="$bundle" -DTEAM="$team" >/dev/null
xcodebuild -project "$stub/NsmbwSigning.xcodeproj" -scheme stub -configuration Release \
    -destination "$destination" -derivedDataPath "$stub/dd" \
    -allowProvisioningUpdates ${register[@]+"${register[@]}"} build > "$out/signing.log" 2>&1 || { grep 'error:' "$out/signing.log"; exit 1; }
signed=$(find "$stub" -name stub.app -path '*iphoneos*' | head -1)
cp "$signed/embedded.mobileprovision" "$app/"
codesign -d --entitlements "$out/entitlements.plist" --xml "$signed" 2>/dev/null
identity=$(codesign -dvv "$signed" 2>&1 | sed -n 's/^Authority=\(Apple Development.*\)/\1/p' | head -1)
codesign --force --sign "$identity" --entitlements "$out/entitlements.plist" --generate-entitlement-der "$app"
codesign --verify --strict "$app"
echo "built $app ($(du -sh "$app" | cut -f1))"

if [ -n "$device" ]; then
    xcrun devicectl device install app --device "$device" "$app"
fi
