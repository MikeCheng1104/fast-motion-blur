#!/bin/zsh
# Builds the Fast Motion Blur effect bundle from plugin/src and the Adobe SDK
# headers in sdk/ (read by path only, never copied, never written to).
#
#   plugin/build.sh                        -> out/plugin/FastMotionBlur.plugin
#   plugin/build.sh --sanitize=address     -> out/plugin-asan/ (C++ side instrumented, plain Swift library; never installed)
#   plugin/build.sh --sanitize=thread      -> out/plugin-tsan/ (C++ side and the Swift bridge + BlurEngine built with
#                                             -sanitize=thread, separate SwiftPM scratch path; never installed)
#
# There is one build: the Swift bridge (plugin/bridge, with the BlurEngine of the root
# package) is always linked. --swift is still accepted and ignored.
#
# The bundle path is the last line printed. Nothing is installed anywhere.
set -euo pipefail

HERE="${0:A:h}"
ROOT="${HERE:h}"
EX="$ROOT/sdk/AfterEffectsSDK/Examples"
SRC="$HERE/src"
NAME=FastMotionBlur
MIN_MACOS=15.4

sanitize=""
for a in "$@"; do
  case "$a" in
    --swift) ;;   # accepted and ignored: the bridge is always linked
    --sanitize=address|--sanitize=thread) sanitize="${a#--sanitize=}" ;;
    *) echo "build.sh: unknown argument: $a" >&2; exit 64 ;;
  esac
done

OUTDIR="$ROOT/out/plugin"
[[ $sanitize == address ]] && OUTDIR="$ROOT/out/plugin-asan"
[[ $sanitize == thread ]] && OUTDIR="$ROOT/out/plugin-tsan"

if [[ ! -d "$EX/Headers" ]]; then
  echo "build.sh: Adobe SDK not found at $EX (sdk/ is not part of the repository)" >&2; exit 2
fi

SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
BUNDLE="$OUTDIR/$NAME.plugin"
OBJ="$OUTDIR/obj"
rm -rf "$BUNDLE" "$OBJ"
mkdir -p "$OBJ" "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

GIT_HASH="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo nogit)"
if ! git -C "$ROOT" diff --quiet HEAD -- plugin 2>/dev/null; then GIT_HASH="$GIT_HASH-dirty"; fi
BUILD_ID="$GIT_HASH $(date -u +%Y-%m-%dT%H:%M:%SZ)"

INC=(-I"$SRC" -I"$EX/Headers" -I"$EX/Headers/SP" -I"$EX/Util" -I"$EX/Resources")
SAN=()
[[ -n $sanitize ]] && SAN=(-fsanitize=$sanitize -fno-omit-frame-pointer)
CXXFLAGS=(-x c++ -arch arm64 -mmacosx-version-min=$MIN_MACOS -isysroot "$SDKROOT" -std=c++17 -O2 -g
          -fvisibility=hidden -fvisibility-inlines-hidden -Wall -Wno-four-char-constants
          -DFMB_BUILD_ID="\"$BUILD_ID\"" $SAN)
# The Swift bridge. SwiftPM output stays under out/ (never in plugin/bridge/.build); the thread-sanitizer
# build has its own scratch path, so the plain and the instrumented library never mix.
CXXFLAGS+=(-DFMB_WITH_SWIFT -I"$HERE/bridge/include")
SWIFTPM="$OUTDIR/swiftpm"
mkdir -p "$SWIFTPM"
SWIFTFLAGS=()
[[ $sanitize == thread ]] && SWIFTFLAGS=(-Xswiftc -sanitize=thread)
(cd "$HERE/bridge" && swift build -c release --product FMBBridge --scratch-path "$SWIFTPM" "${SWIFTFLAGS[@]}" >&2) || { echo "build.sh: swift build failed" >&2; exit 1; }
SWIFTLIB="$(find "$SWIFTPM" -name libFMBBridge.a -path '*Release*' | head -1)"
[[ -f "$SWIFTLIB" ]] || { echo "build.sh: libFMBBridge.a not found" >&2; exit 1; }
TOOLCHAIN_SWIFT="$(dirname "$(dirname "$(xcrun --find swiftc)")")/lib/swift/macosx"
SWIFT_LINK=("$SWIFTLIB" -L"$SDKROOT/usr/lib/swift" -L"$TOOLCHAIN_SWIFT" -Wl,-rpath,/usr/lib/swift)

objs=()
for f in "$SRC"/*.cpp; do
  o="$OBJ/${f:t:r}.o"
  xcrun clang++ "${CXXFLAGS[@]}" "${INC[@]}" -c "$f" -o "$o"
  objs+=("$o")
done

xcrun clang++ -arch arm64 -mmacosx-version-min=$MIN_MACOS -isysroot "$SDKROOT" -bundle -Wl,-dead_strip \
  -Wl,-exported_symbol,_EffectMain -Wl,-exported_symbol,_PluginDataEntryFunction2 $SAN \
  "${objs[@]}" "${SWIFT_LINK[@]}" -o "$BUNDLE/Contents/MacOS/$NAME"

# PiPL: Rez compiles the .r into a data-fork resource file inside the bundle.
xcrun Rez -o "$BUNDLE/Contents/Resources/$NAME.rsrc" -d SystemSevenOrLater=1 -useDF -script Roman \
  -define __MACH__ -arch arm64 -i "$SRC" -i "$EX/Headers" -i "$EX/Headers/SP" -i "$EX/Util" -i "$EX/Resources" \
  -isysroot "$SDKROOT" "$SRC/FastMotionBlurPiPL.r"

cat > "$BUNDLE/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>com.fastmotionblur.effect</string>
<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>Fast Motion Blur</string>
<key>CFBundlePackageType</key><string>eFKT</string>
<key>CFBundleSignature</key><string>FXTC</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
</dict></plist>
PL
plutil -lint "$BUNDLE/Contents/Info.plist" >/dev/null
printf 'eFKTFXTC' > "$BUNDLE/Contents/PkgInfo"

# Ad-hoc signature goes on last, after every file is in place.
codesign --force --sign - "$BUNDLE" 2>/dev/null

# ---- Verify the result; any failure makes the build fail ----
fail() { echo "build.sh: verification failed: $1" >&2; exit 1; }
codesign --verify --strict "$BUNDLE" 2>/dev/null || fail "codesign --verify --strict"
archs="$(lipo -archs "$BUNDLE/Contents/MacOS/$NAME")"
[[ "$archs" == "arm64" ]] || fail "lipo -archs is '$archs', expected arm64"
syms="$(nm -gU "$BUNDLE/Contents/MacOS/$NAME" | awk '{print $NF}' | sort | tr '\n' ' ')"
[[ "$syms" == "_EffectMain _PluginDataEntryFunction2 " ]] || fail "exported symbols are '$syms'"
if xattr -lr "$BUNDLE" | grep -q 'com.apple.quarantine'; then fail "quarantine attribute present"; fi
[[ "$(cat "$BUNDLE/Contents/PkgInfo")" == "eFKTFXTC" ]] || fail "PkgInfo"

otool -L "$BUNDLE/Contents/MacOS/$NAME" | grep -q libswiftCore || fail "the bundle does not link libswiftCore"

echo "$BUNDLE"
