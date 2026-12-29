#!/bin/bash
# Builds the macOS app, and optionally the iPhone/iPad app, from your own disc image.
#   ./build_nsmbw_apple.sh "/path/to/game.rvz"             macOS app
#   ./build_nsmbw_apple.sh "/path/to/game.rvz" --iphone    also builds and installs the iPhone/iPad app
# Options: --iphone-only, --team <Apple team ID>, --device <UDID>, --no-install
# Nothing from the game is downloaded or uploaded. The finished apps contain code translated from
# your disc (the iPhone app its data too): keep them on your own devices, never share them.
set -euo pipefail
cd "$(dirname "$0")"

fail() { echo "error: $*" >&2; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

# xcode-select may point at the small Command Line Tools although Xcode is installed.
use_xcode() {
    xcodebuild -version >/dev/null 2>&1 && return
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    xcodebuild -version >/dev/null 2>&1
}
find_teams() {  # one Apple team ID per line, from the development certificates in the keychain
    security find-certificate -a -c "Apple Development" -p 2>/dev/null |
        awk '/BEGIN CERT/{f="openssl x509 -noout -subject -nameopt multiline"} {print | f} /END CERT/{close(f)}' |
        sed -n 's/^ *organizationalUnitName *= *//p' | sort -u
}
find_devices() {  # "UDID name" per line
    local list; list=$(mktemp)
    xcrun devicectl list devices --json-output "$list" >/dev/null 2>&1 || true
    /usr/bin/python3 -I - "$list" <<'PY'
import json, sys
try:
    found = json.load(open(sys.argv[1]))["result"]["devices"]
except (ValueError, KeyError):
    found = []
for d in found:
    hw = d.get("hardwareProperties", {})
    if (hw.get("deviceType") in ("iPhone", "iPad") and hw.get("reality") == "physical" and hw.get("udid")
            and d.get("connectionProperties", {}).get("pairingState") == "paired"):
        print(hw["udid"], hw.get("marketingName", hw["deviceType"]))
PY
    rm -f "$list"
}

image="" mac=1 iphone=0 install=1 team="" device=""
while [ $# -gt 0 ]; do
    case "$1" in
        --iphone) iphone=1; shift ;;
        --iphone-only) iphone=1; mac=0; shift ;;
        --no-install) install=0; shift ;;
        --team) team=${2:?--team needs a value}; shift 2 ;;
        --device) device=${2:?--device needs a value}; shift 2 ;;
        --list)  # for the builder app: what an iPhone build could use
            use_xcode || { echo "no-xcode"; exit 0; }
            find_teams | sed 's/^/team /'; find_devices | sed 's/^/device /'; exit 0 ;;
        -h|--help) sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 0 ;;
        -*) fail "unknown option: $1" ;;
        *) [ -z "$image" ] || fail "more than one disc given"; image=$1; shift ;;
    esac
done
[ -n "$image" ] || fail "name your disc image (.rvz, .iso or .wbfs) or an extracted disc folder; --help shows the options"
[ -e "$image" ] || fail "not found: $image"

# Tools
[ "$(uname -sm)" = "Darwin arm64" ] || fail "a Mac with Apple silicon is required"
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || fail "macOS 14 or newer is required"
if [ $iphone = 1 ]; then
    use_xcode || fail "the iPhone app needs Xcode: install it from the App Store and open it once"
else
    xcrun --find clang >/dev/null 2>&1 || fail "Apple's command line tools are missing. Run: xcode-select --install"
fi
# NSMBW_TRANSLATOR names a ready-made translator (the builder app brings one), which needs no .NET.
have_dotnet() { [ -n "${NSMBW_TRANSLATOR:-}" ] || { command -v dotnet >/dev/null && dotnet --list-sdks | grep -q '^8\.'; }; }
if ! have_dotnet; then
    prefix=/opt/homebrew/opt/dotnet@8
    [ -x "$prefix/bin/dotnet" ] && export PATH="$prefix/bin:$PATH" DOTNET_ROOT="$prefix/libexec"
fi
missing=()
command -v cmake >/dev/null || missing+=(cmake)
command -v ninja >/dev/null || missing+=(ninja)
have_dotnet || missing+=(dotnet@8)
[ ${#missing[@]} -eq 0 ] || fail "missing tools. With Homebrew (https://brew.sh): brew install ${missing[*]}"

# Find the team and the device before the long build, not after it.
if [ $iphone = 1 ]; then
    if [ -z "$team" ]; then
        teams=$(find_teams)
        [ -n "$teams" ] || fail "no Apple Development certificate. In Xcode > Settings > Accounts, add your Apple ID, then Manage Certificates > + > Apple Development"
        [ "$(echo "$teams" | wc -l)" -eq 1 ] || fail "several Apple teams found, pick one with --team: $(echo $teams)"
        team=$teams
    fi
    if [ $install = 1 ] && [ -z "$device" ]; then
        devices=$(find_devices)
        [ -n "$devices" ] || fail "no paired iPhone or iPad. Connect it by cable, unlock it, tap Trust, and turn on Settings > Privacy & Security > Developer Mode"
        [ "$(echo "$devices" | wc -l)" -eq 1 ] || fail "several devices found, pick one with --device:
$devices"
        device=${devices%% *}
        echo "Device: ${devices#* }"
    fi
fi

# Inputs that are not in the repository (all git-ignored)
maps=e681c0654b4965cd32847274347efbe2fe34c6b4  # the NSMBW-Maps revision these builds were tested with
if [ ! -f NSMBW-Maps/address-map.txt ]; then
    step "Fetching the community address map"
    git init -q NSMBW-Maps
    git -C NSMBW-Maps fetch -q --depth 1 https://github.com/NSMBW-Community/NSMBW-Maps.git $maps
    git -C NSMBW-Maps checkout -q FETCH_HEAD
fi
nodtool=.nsmbw-local/tools/nodtool
if [ ! -x $nodtool/nodtool ]; then
    step "Fetching nodtool"
    mkdir -p $nodtool
    cmake -DOUT="$PWD/$nodtool" -P projects/nsmbw/linux/fetch_nodtool.cmake
fi

if [ -f "$image" ]; then
    step "Extracting the disc"
    discs=.nsmbw-local/disc
    trap 'rm -rf .nsmbw-local/disc/new' EXIT
    rm -rf $discs/new; mkdir -p $discs/new
    $nodtool/nodtool extract -q "$image" $discs/new
    disc=$discs/new
else
    disc=$image
fi
[ -f "$disc/sys/boot.bin" ] || disc=$disc/DATA
[ -f "$disc/sys/boot.bin" ] || fail "no sys/boot.bin in the disc"
id=$(head -c 6 "$disc/sys/boot.bin")
revision=$(od -An -tu1 -j7 -N1 "$disc/sys/boot.bin" | tr -d ' ')
case "$id-$revision" in
    SMNE01-2) version=E2 translate=(--experimental-e2) suffix=-E2-candidate ;;
    SMNP01-1) version=P1 translate=() suffix=
        echo "note: the PAL disc has never been tried on macOS or iOS. Please report how it goes." ;;
    SMN*) fail "this disc is $id revision $revision. This script supports USA revision 2 (tested) and PAL revision 1 (untested)." ;;
    *) fail "this is not New Super Mario Bros. Wii (disc ID $id)" ;;
esac
if [ -f "$image" ]; then
    rm -rf "${discs:?}/$version"; mv "$disc" "$discs/$version"; rm -rf $discs/new
    disc=$discs/$version
fi
echo "Disc: $id revision $revision ($version)"

step "Translating the game code"
/usr/bin/python3 projects/nsmbw/tools/build_from_disc_linux.py --version $version ${translate[@]+"${translate[@]}"} \
    --translate-only --threads "$(sysctl -n hw.perflevel0.physicalcpu)" "$disc"
[ -d "generated_nsmbw$suffix/build_shards" ] || fail "the translation left no build shards"

if [ $mac = 1 ]; then
    step "Building the macOS app"
    build=build-mac-$version
    options=(-DNSMBW_GAME_VERSION=$version)
    [ $version = E2 ] && options+=(-DNSMBW_EXPERIMENTAL_E2=ON)
    # SDL is shared because the launcher and the game library both use it.
    cmake -S runtime -B $build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
        -DAURORA_SDL3_PROVIDER=vendor -DAURORA_SDL3_LINKAGE=shared -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
        -DCMAKE_DISABLE_FIND_PACKAGE_PNG=ON -DCMAKE_DISABLE_FIND_PACKAGE_Freetype=ON \
        -DMKW_BUILD_MKW=OFF -DMKW_BUILD_NSMBW=ON -DNSMBW_RELEASE=ON "${options[@]}"
    cmake --build $build --target NSMBWCompiled
    projects/nsmbw/tools/package_nsmbw_macos.sh "$PWD/$build"
fi

if [ $iphone = 1 ]; then
    step "Building the iPhone/iPad app"
    options=(--team "$team" --disc "$disc" --version $version)
    [ $install = 1 ] && options+=(--install "$device")
    projects/nsmbw/tools/build_nsmbw_ios.sh "${options[@]}"
fi

step "Done"
[ $mac = 0 ] || echo "macOS app: $PWD/dist-mac/NSMBWCompiled.app (choose your disc image at the first start)"
[ $iphone = 0 ] || [ $install = 1 ] || echo "iPhone app: $PWD/dist-ios/NSMBW.app"
[ $iphone = 0 ] || [ $install = 0 ] || echo "The app is on your device. If it won't open: Settings > General > VPN & Device Management > trust your Apple ID."
