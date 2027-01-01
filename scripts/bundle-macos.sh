#!/bin/bash
# Builds build/Bismuth.app from a release build: the UI executable, the bismuth-engine, bismuth-engine-mlx and bismuth-cli
# helpers in Contents/Helpers, llama.framework in Contents/Frameworks (only bismuth-engine links it), and MetalUI's resource
# bundles in Contents/Resources. mlx-swift_Cmlx.bundle (default.metallib) also lands in Contents/Resources: bismuth-engine-mlx
# finds it from Contents/Helpers through MLX's colocated ../Resources/mlx-swift_Cmlx.bundle lookup.
# Bismuth_BismuthBrowse.bundle (the browser's page scripts) rides along with the other bundles.
# Sparkle.framework (the updater, linked by the UI executable only) is embedded in Contents/Frameworks too.
# So are the Swift libraries that systems older than the building toolchain lack (see embed_swift_libraries).
# Everything is signed inside-out (frameworks, helpers, app) without --deep.
#
# Usage: scripts/bundle-macos.sh [--version X.Y.Z] [--build N]
#   --version  CFBundleShortVersionString (default: the value in Info.plist)
#   --build    CFBundleVersion, a monotonically increasing integer
#
# Signing: with BISMUTH_SIGN_IDENTITY set the app is signed with the hardened runtime, a secure timestamp and
# Packaging/macOS/Bismuth.entitlements; otherwise it is signed ad hoc. Notarisation and the DMG are scripts/release-macos.sh.
#
# Sparkle: BISMUTH_SPARKLE_PUBLIC_KEY (the base64 EdDSA public key printed by Sparkle's generate_keys) replaces the
# SUPublicEDKey placeholder in Info.plist. It is required when signing with an identity (a release build); without it
# the key is removed from the bundled plist and the app never starts the updater. Identity-signed builds also get
# BismuthReleaseBuild=true, which makes the app ignore the BISMUTH_UPDATE_FEED_URL test-feed override.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=""
BUILD=""
while [ $# -gt 0 ]; do
    case "$1" in
        --version) [ $# -ge 2 ] || { echo "error: --version needs a value" >&2; exit 2; }; VERSION=$2; shift 2 ;;
        --build) [ $# -ge 2 ] || { echo "error: --build needs a value" >&2; exit 2; }; BUILD=$2; shift 2 ;;
        *) echo "usage: $0 [--version X.Y.Z] [--build N]" >&2; exit 2 ;;
    esac
done
if [ -n "$VERSION" ]; then
    echo "$VERSION" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || { echo "error: --version must look like 1.2.3" >&2; exit 2; }
fi
if [ -n "$BUILD" ]; then
    echo "$BUILD" | grep -Eq '^[0-9]+$' || { echo "error: --build must be an integer" >&2; exit 2; }
fi

NAME=Bismuth
HELPER=bismuth-engine
# The MLX helper. It links MLX and mlx-swift-lm, never llama.
MLX_HELPER=bismuth-engine-mlx
# The terminal command (Settings links ~/.local/bin/bismuth to it). It links only BismuthCore: no llama, no MetalUI.
CLI=bismuth-cli
IDENTITY="${BISMUTH_SIGN_IDENTITY:-}"
SPARKLE_KEY="${BISMUTH_SPARKLE_PUBLIC_KEY:-}"
if [ -n "$IDENTITY" ] && [ -z "$SPARKLE_KEY" ]; then
    echo "error: BISMUTH_SPARKLE_PUBLIC_KEY is not set; a release build needs the Sparkle EdDSA public key (run Sparkle's generate_keys)" >&2
    exit 1
fi
# BISMUTH_BUILD_PATH selects a separate SwiftPM scratch path. The bundle test sets it: `swift test` holds the lock on
# .build, so a nested build in the same directory would wait forever.
set -- -c release --arch arm64
[ -z "${BISMUTH_BUILD_PATH:-}" ] || set -- "$@" --scratch-path "$BISMUTH_BUILD_PATH"
swift build "$@" --product "$NAME"
swift build "$@" --product "$HELPER"
swift build "$@" --product "$MLX_HELPER"
swift build "$@" --product "$CLI"
BIN=$(swift build "$@" --show-bin-path)
APP="build/$NAME.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Helpers" "$APP/Contents/Frameworks"
cp "$BIN/$NAME" "$APP/Contents/MacOS/"
cp "$BIN/$HELPER" "$APP/Contents/Helpers/"
cp "$BIN/$MLX_HELPER" "$APP/Contents/Helpers/"
cp "$BIN/$CLI" "$APP/Contents/Helpers/"

# llama.framework: the release build dir has a copy; otherwise the SwiftPM binary artifact (macOS slice).
FW="$BIN/llama.framework"
if [ ! -d "$FW" ]; then
    FW=$(find "${BISMUTH_BUILD_PATH:-.build}/artifacts" -type d -path '*macos-arm64*' -name llama.framework -prune -print | head -n 1 || true)
fi
[ -d "$FW" ] || { echo "bundle-macos: llama.framework not found" >&2; exit 1; }
ditto "$FW" "$APP/Contents/Frameworks/llama.framework"

# Sparkle.framework, the same way: the build dir's copy, else the SwiftPM binary artifact (macOS slice).
SPARKLE_FW="$BIN/Sparkle.framework"
if [ ! -d "$SPARKLE_FW" ]; then
    SPARKLE_FW=$(find "${BISMUTH_BUILD_PATH:-.build}/artifacts" -type d -path '*macos-arm64*' -name Sparkle.framework -prune -print | head -n 1 || true)
fi
[ -d "$SPARKLE_FW" ] || { echo "bundle-macos: Sparkle.framework not found" >&2; exit 1; }
ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"

# The linker leaves absolute build-machine paths (the Xcode toolchain, the build directory) as LC_RPATH entries.
# They are useless in a shipped app and leak local paths, so they are deleted; @executable_path and @loader_path
# entries stay. Idempotent: with nothing to delete it does nothing and succeeds.
# BEGIN strip_build_rpaths
strip_build_rpaths() {
    rpath_list=$(otool -l "$1" | awk '$1 == "cmd" && $2 == "LC_RPATH" { want = 1 } want && $1 == "path" { print $2; want = 0 }')
    while IFS= read -r rp; do
        case "$rp" in
            /Applications/*|/Library/Developer/*|/var/run/*|/Users/*) install_name_tool -delete_rpath "$rp" "$1" ;;
        esac
    done <<RPATHS
$rpath_list
RPATHS
}
# END strip_build_rpaths
strip_build_rpaths "$APP/Contents/MacOS/$NAME"
strip_build_rpaths "$APP/Contents/Helpers/$HELPER"
strip_build_rpaths "$APP/Contents/Helpers/$MLX_HELPER"
strip_build_rpaths "$APP/Contents/Helpers/$CLI"
# The helper finds llama.framework in the bundle: Contents/Helpers/../Frameworks.
HELPER_LOAD_COMMANDS=$(otool -l "$APP/Contents/Helpers/$HELPER")
if ! grep -q '@executable_path/../Frameworks' <<<"$HELPER_LOAD_COMMANDS"; then
    install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/Helpers/$HELPER"
fi

# A Swift toolchain newer than the oldest supported macOS adds libraries that older systems do not have
# (libswiftCompatibilitySpan.dylib before macOS 26). The linker records them as @rpath/libswift…, so each one is copied
# from the toolchain that built the app into Contents/Frameworks, and every file that links it gets an rpath there. That
# rpath comes after /usr/lib/swift, so a system with its own copy loads that one. (swift-stdlib-tool is not used: it
# copies from xcrun's toolchain, which need not be the one `swift build` ran, and it adds no rpaths.)
# The library is copied as the toolchain ships it (universal, like the other embedded frameworks).
# BEGIN embed_swift_libraries
embed_swift_libraries() {
    local app=$1 resources files file libs lib name source rpath up commands
    resources=$(swift -print-target-info | plutil -extract paths.runtimeResourcePath raw -)
    files=$(find "$app/Contents" -type f)
    while IFS= read -r file; do
        case "$(file -b "$file")" in *Mach-O*) ;; *) continue ;; esac
        libs=$(otool -L "$file" | awk '$1 ~ /^@rpath\/libswift[^\/]*\.dylib$/ { print $1 }' | sort -u)
        [ -n "$libs" ] || continue
        while IFS= read -r lib; do
            name=${lib#@rpath/}
            [ ! -f "$app/Contents/Frameworks/$name" ] || continue
            source=$(find "$(dirname "$resources")"/swift-*/macosx -maxdepth 1 -name "$name" | head -n 1)
            [ -n "$source" ] || { echo "bundle-macos: $name, needed by $(basename "$file"), is not in the toolchain at $resources" >&2; return 1; }
            mkdir -p "$app/Contents/Frameworks"
            cp "$source" "$app/Contents/Frameworks/$name"
        done <<LIBS
$libs
LIBS
        case "${file#"$app/Contents/"}" in
            MacOS/*|Helpers/*) rpath=@executable_path/../Frameworks ;;
            # Anything deeper (a framework): up from its own folder to Contents.
            *) up=$(dirname "${file#"$app/Contents/"}" | sed 's/[^\/][^\/]*/../g'); rpath=@loader_path/$up/Frameworks ;;
        esac
        commands=$(otool -l "$file")
        grep -qF " $rpath " <<<"$commands" || install_name_tool -add_rpath "$rpath" "$file"
    done <<FILES
$files
FILES
}
# END embed_swift_libraries
embed_swift_libraries "$APP"

# Every SwiftPM resource bundle the build produced (MetalUI's shaders and so on), not the test bundles.
for b in "$BIN"/*.bundle; do
    [ -d "$b" ] || continue
    case "$(basename "$b")" in *Tests.bundle) continue ;; esac
    cp -R "$b" "$APP/Contents/Resources/"
done
# MetalUI's ShaderLibrary looks for this bundle in Contents/Resources; without it the app cannot draw.
[ -d "$APP/Contents/Resources/MetalUI_MetalUIRender.bundle" ] || {
    echo "bundle-macos: MetalUI_MetalUIRender.bundle was not copied from $BIN" >&2
    exit 1
}
# The browser's page scripts: Bundle.module finds this bundle through Bundle.main.resourceURL, which is Contents/Resources.
[ -f "$APP/Contents/Resources/Bismuth_BismuthBrowse.bundle/Contents/Resources/Scripts/Readability.js" ] || {
    echo "bundle-macos: Bismuth_BismuthBrowse.bundle (page scripts) was not copied from $BIN" >&2
    exit 1
}
# MLX's Metal kernels: bismuth-engine-mlx looks for default.metallib in this bundle, next to Contents/Helpers.
[ -f "$APP/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ] || {
    echo "bundle-macos: mlx-swift_Cmlx.bundle (default.metallib) was not copied from $BIN" >&2
    exit 1
}
# swift-transformers' Bundle.module (the fallback tokenizer config) looks only beside the executable, which for the helpers
# is Contents/Helpers, so the MLX helper gets its own copy there. It is signed below, before the app.
[ -d "$BIN/swift-transformers_Hub.bundle" ] || {
    echo "bundle-macos: swift-transformers_Hub.bundle was not built in $BIN" >&2
    exit 1
}
cp -R "$BIN/swift-transformers_Hub.bundle" "$APP/Contents/Helpers/"
cp Packaging/macOS/Info.plist "$APP/Contents/Info.plist"
cp Packaging/macOS/THIRD-PARTY-NOTICES.txt "$APP/Contents/Resources/"
# Without a key (dev / ad hoc builds) the key is removed rather than shipping the invalid placeholder.
if [ -n "$SPARKLE_KEY" ]; then
    plutil -replace SUPublicEDKey -string "$SPARKLE_KEY" "$APP/Contents/Info.plist"
else
    plutil -remove SUPublicEDKey "$APP/Contents/Info.plist"
fi
# Identity-signed builds are release builds: this flag makes the app ignore BISMUTH_UPDATE_FEED_URL.
if [ -n "$IDENTITY" ]; then
    plutil -insert BismuthReleaseBuild -bool YES "$APP/Contents/Info.plist"
fi
[ -z "$VERSION" ] || plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
[ -z "$BUILD" ] || plutil -replace CFBundleVersion -string "$BUILD" "$APP/Contents/Info.plist"

if [ -f Packaging/icon-1024.png ]; then
    ICONSET="$(mktemp -d)/$NAME.iconset"
    mkdir -p "$ICONSET"
    for n in 16 32 128 256 512; do
        sips -z $n $n Packaging/icon-1024.png --out "$ICONSET/icon_${n}x${n}.png" >/dev/null
        sips -z $((n * 2)) $((n * 2)) Packaging/icon-1024.png --out "$ICONSET/icon_${n}x${n}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/$NAME.icns"
    rm -rf "$(dirname "$ICONSET")"
fi

plutil -lint "$APP/Contents/Info.plist" >/dev/null

if [ -n "$IDENTITY" ]; then
    # Hardened runtime + secure timestamp (both required for notarisation). The helper and the framework carry the
    # same identity, so library validation accepts the framework without extra entitlements.
    sign() { codesign --force --sign "$IDENTITY" --options runtime --timestamp "$@"; }
    sign_app() { sign --entitlements Packaging/macOS/Bismuth.entitlements "$@"; }
else
    sign() { codesign --force --sign - "$@"; }
    sign_app() { sign "$@"; }
fi

# Inside-out, no --deep. Sparkle first: its XPC services and helper apps (deepest paths first), its own executables, then the
# framework. Lists are captured first and looped over without a pipe, so a failing codesign stops the script.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
nested_list=$(find "$SPARKLE" -type d \( -name '*.xpc' -o -name '*.app' \) -prune -print | awk '{ print length($0) " " $0 }' | sort -rn | cut -d' ' -f2-)
while IFS= read -r nested; do
    [ -n "$nested" ] || continue
    sign --preserve-metadata=entitlements "$nested" || { echo "error: codesign failed for $nested" >&2; exit 1; }
done <<EOF
$nested_list
EOF
exe_list=$(cd "$SPARKLE" && find Versions -maxdepth 2 -type f -perm -u+x ! -path '*.xpc/*' ! -path '*.app/*')
while IFS= read -r exe; do
    [ -n "$exe" ] || continue
    sign "$SPARKLE/$exe" || { echo "error: codesign failed for $SPARKLE/$exe" >&2; exit 1; }
done <<EOF
$exe_list
EOF
sign "$SPARKLE" || { echo "error: codesign failed for Sparkle.framework" >&2; exit 1; }
# Then the Swift libraries embed_swift_libraries copied (same identity, so library validation accepts them),
# llama.framework, the helpers (the engine links llama), and the app that seals everything.
for lib in "$APP"/Contents/Frameworks/*.dylib; do
    [ -f "$lib" ] || continue
    sign "$lib" || { echo "error: codesign failed for $lib" >&2; exit 1; }
done
sign "$APP/Contents/Frameworks/llama.framework" || { echo "error: codesign failed for llama.framework" >&2; exit 1; }
sign "$APP/Contents/Helpers/swift-transformers_Hub.bundle" || { echo "error: codesign failed for swift-transformers_Hub.bundle" >&2; exit 1; }
sign "$APP/Contents/Helpers/$CLI" || { echo "error: codesign failed for $CLI" >&2; exit 1; }
sign "$APP/Contents/Helpers/$MLX_HELPER" || { echo "error: codesign failed for $MLX_HELPER" >&2; exit 1; }
sign "$APP/Contents/Helpers/$HELPER" || { echo "error: codesign failed for $HELPER" >&2; exit 1; }
sign_app "$APP" || { echo "error: codesign failed for $APP" >&2; exit 1; }
codesign --verify --strict --deep "$APP"
echo "$APP"
