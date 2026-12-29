#!/bin/bash
# Packages "NSMBW Builder.app": the window around build_nsmbw_apple.sh, this repository's committed
# source and the build tools. No game files go in, so unlike the game's own packages this
# one may be published. Result: dist-builder/NSMBW-Builder-<version>.zip
#   package_builder_macos.sh <version>
set -euo pipefail
cd "$(dirname "$0")/../../.."
version=${1:?usage: package_builder_macos.sh <version>}
[ -z "$(git status --porcelain)" ] || { echo "commit first: the app ships the committed source" >&2; exit 1; }

out=dist-builder cache=.nsmbw-local/builder-tools
app="$out/NSMBW Builder.app" res="$out/NSMBW Builder.app/Contents/Resources"
rm -rf "$out"; mkdir -p "$app/Contents/MacOS" "$res/Licenses" "$cache" "$out/tools"

fetch() {  # url sha256/sha512 file
    [ -f "$cache/$3" ] || curl -sfL "$1" -o "$cache/$3"
    echo "$2  $cache/$3" | shasum -a $((${#2} * 4)) -c - >/dev/null
}
cmake=4.5.1 ninja=1.13.2 dotnet=8.0.428
fetch https://github.com/Kitware/CMake/releases/download/v$cmake/cmake-$cmake-macos10.10-universal.tar.gz \
    29ad70d56b42f3281671cf64b9731feab7f4628c097cc61aa5eb7cc40c33ed43 cmake.tar.gz
fetch https://github.com/ninja-build/ninja/releases/download/v$ninja/ninja-mac.zip \
    c99048673aa765960a99cf10c6ddb9f1fad506099ff0a0e137ad8960a88f321b ninja.zip
# Microsoft's own .NET: the runtime that Homebrew's puts in a published program points into Homebrew.
fetch https://builds.dotnet.microsoft.com/dotnet/Sdk/$dotnet/dotnet-sdk-$dotnet-osx-arm64.tar.gz \
    c2930ce6363417165142e5610992df1430b1cf93f4b5ac31027da611a6bc089a73e7062eed0200be3e4a32db893a92c86fc27816a53521e5b041aafba0aa1215 dotnet.tar.gz
[ -x "$cache/dotnet/dotnet" ] || { mkdir -p "$cache/dotnet"; tar -xzf "$cache/dotnet.tar.gz" -C "$cache/dotnet"; }
export DOTNET_ROOT="$PWD/$cache/dotnet" DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 NUGET_PACKAGES="$PWD/$cache/nuget"
curl -sfL https://raw.githubusercontent.com/ninja-build/ninja/v$ninja/COPYING -o "$res/Licenses/ninja.txt"

# Tools: CMake's command line program and its modules, Ninja, and the translator with its own .NET runtime.
tar -xzf "$cache/cmake.tar.gz" -C "$out/tools"
from=$(echo "$out"/tools/cmake-*/CMake.app/Contents)
mkdir -p "$out/tools/cmake/bin" "$out/tools/cmake/share"
cp "$from/bin/cmake" "$out/tools/cmake/bin/"
cp -R "$from"/share/cmake-* "$out/tools/cmake/share/"
rm -rf "$out"/tools/cmake/share/cmake-*/Help
license=$(find "$from" -iname 'LICENSE.rst' -o -iname 'Copyright.txt' | head -1)
cp "$license" "$res/Licenses/cmake.txt"
rm -rf "$out"/tools/cmake-*
unzip -q "$cache/ninja.zip" -d "$out/tools"
"$DOTNET_ROOT/dotnet" publish translator/src/Translator.Cli/Translator.Cli.csproj -c Release -r osx-arm64 --self-contained true \
    -p:DebugType=none -p:ContinuousIntegrationBuild=true -o "$out/tools/translator" >/dev/null
pack=$(echo "$NUGET_PACKAGES"/microsoft.netcore.app.runtime.osx-arm64/*)
cp "$pack/LICENSE.TXT" "$res/Licenses/dotnet.txt"
cp "$pack/THIRD-PARTY-NOTICES.TXT" "$res/Licenses/dotnet-third-party.txt"
cp LICENSE THIRD-PARTY-NOTICES.md "$res/"
"$out/tools/cmake/bin/cmake" --version >/dev/null
# Nothing may point at this Mac's Homebrew or at a newer macOS than the app promises.
if find "$out/tools" -type f \( -perm +111 -o -name '*.dylib' \) -exec otool -L {} + 2>/dev/null | grep -E '^\s+(/opt|/usr/local)/'; then
    echo "a bundled tool needs Homebrew" >&2; exit 1
fi

# Archives instead of loose files, so macOS doesn't judge each tool in a downloaded app separately.
# Pictures of the game (README screenshots) are not needed to build.
COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname '' --gname '' -czf "$res/tools.tar.gz" -C "$out/tools" .
git archive --format=tar.gz -o "$res/source.tar.gz" HEAD -- . ':(exclude)docs/images' ':(exclude)NSMBWRECOMPART.png'

swiftc -O -gnone -parse-as-library -swift-version 5 -target arm64-apple-macos14.0 -file-prefix-map "$PWD=." \
    projects/nsmbw/macos_builder/Builder.swift -o "$app/Contents/MacOS/NSMBW Builder"
strip -S -x "$app/Contents/MacOS/NSMBW Builder"
swift projects/nsmbw/tools/make_mac_icon.swift projects/nsmbw/ios/icon.png "$out/AppIcon.iconset"
iconutil -c icns "$out/AppIcon.iconset" -o "$res/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>de</string></array>
  <key>CFBundleExecutable</key><string>NSMBW Builder</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>io.github.nsmbwcompiled.builder</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>NSMBW Builder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$app"
codesign --verify --strict "$app"
rm -rf "$out/tools" "$out/AppIcon.iconset"
ditto -c -k --norsrc --keepParent "$app" "$out/NSMBW-Builder-$version.zip"
shasum -a 256 "$out/NSMBW-Builder-$version.zip"
du -sh "$out"/*
