#!/usr/bin/env bash
# Wraps a finished macOS build in NSMBWCompiled.app.
# The app holds code translated from your own disc: keep it to yourself, never upload it.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../.." && pwd)
build=${1:-"$root/build-mac-E2"}
out=${2:-"$root/dist-mac"}
app="$out/NSMBWCompiled.app"
macos="$app/Contents/MacOS"; res="$app/Contents/Resources"; fw="$app/Contents/Frameworks"
version=$(sed -n 's/.*set(NSMBW_VERSION_DOT "\([0-9.]*\)").*/\1/p' "$root/runtime/cmake/NsmbwProduct.cmake")

libs=("$build"/NSMBWCompiled-*.dylib)
[[ -x "$build/NSMBWCompiled" && -f "${libs[0]}" ]] || { echo "No finished build in $build" >&2; exit 1; }

rm -rf "$app"; mkdir -p "$macos" "$res" "$fw"
cp "$build/NSMBWCompiled" "$build/nodtool" "${libs[@]}" "$macos/"
strip -S "$macos"/NSMBWCompiled-*.dylib
# Data belongs in Resources (codesign rejects it beside the executable); the game looks beside
# the executable, so link it there.
for item in dsp_coef.bin initial_pipeline_cache.db initial_texture_preload.txt wii_bootstrap nodtool-LICENSE; do
    [[ -e "$build/$item" ]] || { echo "Missing $item" >&2; exit 1; }
    cp -R "$build/$item" "$res/"
    ln -s "../Resources/$item" "$macos/$item"
done
cp "$root/LICENSE" "$root/THIRD-PARTY-NOTICES.md" "$res/"
rpaths() {
    otool -l "$1" | awk '/LC_RPATH/{r=1} r&&/ path /{sub(/^ *path /,"");sub(/ \(offset.*/,"");print;r=0}' | sort -u
}
# Shared libraries (SDL, libpng, ...) sit wherever CMake built them; the game library's own
# search paths say where. Repeat for what those libraries need in turn.
collect() {
    local name path
    while IFS= read -r name; do
        [[ "$name" == NSMBWCompiled-* || -f "$fw/$name" ]] && continue
        while IFS= read -r path; do
            [[ -f "$path/$name" ]] && { cp -L "$path/$name" "$fw/$name"; break; }
        done < <(rpaths "${libs[0]}")
        [[ -f "$fw/$name" ]] || { echo "Library not found: $name" >&2; exit 1; }
        chmod u+w "$fw/$name"
        collect "$fw/$name"
    done < <(otool -L "$1" | awk '$1 ~ /^@rpath\//{sub(/^@rpath\//,"",$1); print $1}' | sort -u)
}
collect "${libs[0]}"
collect "$build/NSMBWCompiled"

for file in "$macos/NSMBWCompiled" "$macos"/NSMBWCompiled-*.dylib "$fw"/*.dylib; do
    # Drop the build tree's search paths and look in the bundle only.
    rpaths "$file" |
        while IFS= read -r path; do install_name_tool -delete_rpath "$path" "$file" 2>/dev/null; done
    install_name_tool -add_rpath @loader_path/../Frameworks "$file" 2>/dev/null
done

# Icon: the project's own drawing, or your private picture in .nsmbw-local/icon.png (git-ignored).
icon="$root/projects/nsmbw/ios/icon.png"
[[ -f "$root/.nsmbw-local/icon.png" ]] && icon="$root/.nsmbw-local/icon.png"
iconset="$out/AppIcon.iconset"
rm -rf "$iconset"
swift "$root/projects/nsmbw/tools/make_mac_icon.swift" "$icon" "$iconset"
iconutil -c icns "$iconset" -o "$res/AppIcon.icns"

cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>NSMBWCompiled</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>io.github.nsmbwcompiled.mac</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>NSMBWCompiled</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleVersion</key><string>$version</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>GCSupportsGameMode</key><true/>
</dict></plist>
EOF

outside=$(for f in "$macos"/NSMBWCompiled* "$fw"/*; do otool -L "$f" | tail -n +2 | awk '{print $1}'; done |
    grep -vE '^(/usr/lib/|/System/|@rpath/|@loader_path/)' | sort -u || true)
[[ -z "$outside" ]] || { echo "Libraries outside the app: $outside" >&2; exit 1; }

find "$fw" "$macos" -type f -exec codesign --force --sign - {} + 2>/dev/null
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
echo "$app"
