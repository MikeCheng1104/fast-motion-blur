#!/bin/zsh
# Packs a built bundle into out/release/FastMotionBlur-<version>-macOS-arm64.zip and prints its SHA-256.
# Does not build, install or upload anything.
#
#   scripts/package-release.sh <FastMotionBlur.plugin>
set -euo pipefail

ROOT="${0:A:h:h}"
NAME=FastMotionBlur.plugin
die() { print -u2 -r -- "package-release.sh: $1"; exit "${2:-1}"; }

[[ $# -eq 1 ]] || die "usage: scripts/package-release.sh <$NAME>" 64
SRC="${1%/}"
[[ -d "$SRC" && "${SRC:t}" == "$NAME" ]] || die "not a $NAME bundle: $1" 66
SRC="${SRC:A}"

LICENSE="$ROOT/LICENSE"
[[ -f "$LICENSE" ]] || LICENSE="$ROOT/public/LICENSE"
[[ -f "$LICENSE" ]] || die "LICENSE not found"

codesign --verify --strict "$SRC" || die "signature check failed: $SRC"
EXE="$SRC/Contents/MacOS/FastMotionBlur"
[[ "$(lipo -archs "$EXE")" == arm64 ]] || die "expected an arm64-only executable"
if otool -L "$EXE" | grep -q 'libclang_rt'; then die "this is a sanitizer build; package a plain build"; fi
# A build made inside a home folder can carry that folder's path in the binary.
if LC_ALL=C grep -rqaF "/Use""rs/" "$SRC"; then die "the bundle contains a home-folder path; refusing to publish it. Build from a copy of the repository outside your home folder (e.g. under /private/tmp) and package that bundle."; fi

VERSION="$(plutil -extract CFBundleShortVersionString raw "$SRC/Contents/Info.plist")"
[[ "$VERSION" =~ '^[0-9]+(\.[0-9]+)*$' ]] || die "unexpected version string: $VERSION"

FULL="FastMotionBlur-$VERSION-macOS-arm64"
REL="$ROOT/out/release"
ZIP="$REL/$FULL.zip"
mkdir -p "$REL"
TMP="$(mktemp -d "$REL/.stage.XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
STAGE="$TMP/$FULL"
mkdir "$STAGE"

ditto --norsrc --noextattr "$SRC" "$STAGE/$NAME"
cp "$LICENSE" "$STAGE/LICENSE"
cat > "$STAGE/INSTALL.txt" <<'TXT'
Fast Motion Blur - install

Needs: Apple Silicon Mac, macOS 15.4 or newer, Adobe Premiere Pro (tested with 2026).
This build is ad-hoc signed and NOT notarized by Apple. Install it only if you trust where you got it.

1. Quit Premiere Pro.
2. In Terminal, cd into this folder and run:

DIR="/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
sudo mkdir -p "$DIR"
sudo rm -rf "$DIR/FastMotionBlur.plugin"
sudo cp -R FastMotionBlur.plugin "$DIR/"
sudo xattr -dr com.apple.quarantine "$DIR/FastMotionBlur.plugin"

3. Start Premiere Pro and search for "Fast Motion Blur" in the Effects panel.

Uninstall: quit Premiere Pro, then run
sudo rm -rf "/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"

----------------------------------------

Fast Motion Blur 安装说明

要求：Apple 芯片的 Mac，macOS 15.4 或更高版本，Adobe Premiere Pro（在 2026 版上测过）。
本版本只做了临时（ad-hoc）签名，没有经过苹果公证。请确认信任下载来源后再安装。

1. 退出 Premiere Pro。
2. 打开“终端”，cd 进入本文件夹，运行：

DIR="/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
sudo mkdir -p "$DIR"
sudo rm -rf "$DIR/FastMotionBlur.plugin"
sudo cp -R FastMotionBlur.plugin "$DIR/"
sudo xattr -dr com.apple.quarantine "$DIR/FastMotionBlur.plugin"

3. 启动 Premiere Pro，在“效果”面板里搜索 Fast Motion Blur。

卸载：退出 Premiere Pro，然后运行
sudo rm -rf "/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
TXT

# Verify what will actually be shipped: pack, unpack again, check the signature.
ditto -c -k --norsrc --noextattr --keepParent "$STAGE" "$TMP/$FULL.zip"
ditto -x -k "$TMP/$FULL.zip" "$TMP/check"
codesign --verify --strict "$TMP/check/$FULL/$NAME" || die "signature check failed after unpacking the zip"
mv -f "$TMP/$FULL.zip" "$ZIP"

print -r -- "wrote:   $ZIP"
print -r -- "SHA-256: $(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
