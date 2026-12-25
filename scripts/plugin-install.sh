#!/bin/zsh
# Installs a built Fast Motion Blur bundle into the Adobe plug-in folder.
#
#   scripts/plugin-install.sh <FastMotionBlur.plugin>
#
# Install root: /Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur
# (override with FMB_INSTALL_ROOT, only for tests under $TMPDIR). The script never runs sudo:
# if the folder is missing or not writable it prints the commands for you to run.
# Refuses while Premiere, Media Encoder or PProHeadless is running, when the source is the
# installed copy itself, while another install/uninstall holds the lock, and unless the
# bundle passes plugin/tools/check_bundle.sh. The new copy is staged beside the live one and
# verified there; the live bundle is replaced only after that.
set -uo pipefail
SCRIPT_NAME="plugin-install.sh"
HERE="${0:A:h}"
REPO="${HERE:h}"
source "$HERE/plugin-lib.zsh"

[[ $# -eq 1 ]] || { print -u2 "usage: scripts/plugin-install.sh <FastMotionBlur.plugin>"; exit 64; }
SRC="${1%/}"
[[ -d "$SRC" && "${SRC:t}" == "$FMB_BUNDLE_NAME" ]] || fmb_die "not a $FMB_BUNDLE_NAME bundle: $1" 66
SRC="${SRC:A}"

fmb_resolve_root
ROOT="$FMB_ROOT"
DEST="$ROOT/$FMB_BUNDLE_NAME"
[[ "$SRC" == "$DEST" ]] && fmb_die "refusing: the source is the installed bundle itself ($DEST); install from out/plugin/" 64
fmb_running_check
trap fmb_release_lock EXIT
if [[ -d "$ROOT" && -w "$ROOT" ]]; then fmb_take_lock; fi

print -r -- "checking the bundle (host-free) ..."
CHECK_OUT="$("$REPO/plugin/tools/check_bundle.sh" "$SRC" 2>&1)"; rc=$?
if (( rc != 0 )) || [[ "$(print -r -- "$CHECK_OUT" | tail -1)" != "check_bundle: OK" ]]; then
  print -r -- "$CHECK_OUT" | tail -15 >&2
  fmb_die "refusing: the bundle did not pass check_bundle.sh" 1
fi
print -r -- "check_bundle: OK"

if [[ ! -d "$ROOT" || ! -w "$ROOT" ]]; then
  print -u2 -r -- "$SCRIPT_NAME: the install folder is missing or not writable: $ROOT"
  print -u2 -r -- ""
  print -u2 -r -- "Option A (one time, then this script works without sudo; run it yourself):"
  print -u2 -r -- "  sudo mkdir -p \"$ROOT\" && sudo chown \"\$USER\":staff \"$ROOT\""
  print -u2 -r -- ""
  print -u2 -r -- "Option B (every install, run it yourself):"
  print -u2 -r -- "  sudo mkdir -p \"$ROOT\" && sudo cp -R \"$SRC\" \"$ROOT/\" && sudo touch \"$ROOT/$FMB_BUNDLE_NAME\" \"$ROOT/$FMB_BUNDLE_NAME/Contents\""
  exit 1
fi

[[ -L "$DEST" ]] && fmb_die "refusing: $DEST is a symlink" 73
NEW="$ROOT/.FastMotionBlur.plugin.new"; OLD="$ROOT/.FastMotionBlur.plugin.old"
PREV_ID="none"; [[ -d "$DEST" ]] && PREV_ID="$(fmb_build_id "$DEST")"

# Stage and verify beside the live bundle. Until the swap below, the installed one is untouched.
stage_fail() { rm -rf "$NEW"; fmb_die "$1 (previous install left unchanged: $PREV_ID)"; }
rm -rf "$NEW" "$OLD"
cp -R "$SRC" "$NEW" || stage_fail "copy failed"
xattr -cr "$NEW"
codesign --verify --strict --deep "$NEW" 2>&1 || stage_fail "signature check failed on the staged copy"
quar="$(xattr -p com.apple.quarantine "$NEW" 2>/dev/null || true)"
[[ -z "$quar" ]] || stage_fail "the staged copy still carries a quarantine mark"

# Swap: old bundle aside, new one in, old one removed only when the new one is in place.
if [[ -e "$DEST" ]]; then
  mv "$DEST" "$OLD" || stage_fail "could not move the old bundle aside"
fi
if ! mv "$NEW" "$DEST"; then
  if [[ -e "$OLD" ]]; then mv "$OLD" "$DEST" 2>/dev/null && fmb_die "could not move the new bundle into place (previous install restored: $PREV_ID)"; fi
  fmb_die "could not move the new bundle into place. NOTHING valid is installed in $ROOT now (the previous bundle, if any, is kept as $OLD); run this script again or plugin-uninstall.sh"
fi
rm -rf "$OLD"
touch "$DEST" "$DEST/Contents"

bad() { fmb_die "$1. The folder $ROOT now holds a BAD bundle; run this script again, or plugin-uninstall.sh to remove it"; }
codesign --verify --strict --deep "$DEST" 2>&1 || bad "signature check failed in place: $DEST"
print -r -- "signature: valid ($(codesign -dv "$DEST" 2>&1 | sed -n 's/^Signature=//p'))"
quar="$(xattr -p com.apple.quarantine "$DEST" 2>/dev/null || true)"
[[ -z "$quar" ]] || bad "the installed bundle still carries a quarantine mark"

print -r -- "installed:  $DEST"
print -r -- "build id:   $(fmb_build_id "$DEST")"
fmb_show_settings
print -r -- "Next: start Premiere, then scripts/plugin-check-loaded.sh"
