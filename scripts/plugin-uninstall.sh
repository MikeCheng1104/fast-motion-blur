#!/bin/zsh
# Removes exactly <root>/FastMotionBlur.plugin and <root>/fmb-settings.txt.
#
#   scripts/plugin-uninstall.sh
#
# Safe to run twice. Leaves the folder itself (it may hold nothing of ours any more);
# prints the optional sudo line to remove it. Refuses while Premiere, Media Encoder or
# PProHeadless is running.
set -uo pipefail
SCRIPT_NAME="plugin-uninstall.sh"
HERE="${0:A:h}"
source "$HERE/plugin-lib.zsh"

[[ $# -eq 0 ]] || { print -u2 "usage: scripts/plugin-uninstall.sh"; exit 64; }
fmb_resolve_root
ROOT="$FMB_ROOT"
fmb_running_check

if [[ ! -d "$ROOT" ]]; then
  print -r -- "nothing to remove: $ROOT does not exist"
  exit 0
fi
[[ -w "$ROOT" ]] || fmb_die "install folder is not writable: $ROOT"
trap fmb_release_lock EXIT
fmb_take_lock

BUNDLE="$ROOT/$FMB_BUNDLE_NAME"; SET="$ROOT/$FMB_SETTINGS_NAME"
[[ -L "$BUNDLE" ]] && fmb_die "refusing: $BUNDLE is a symlink" 73
[[ -L "$SET" ]] && fmb_die "refusing: $SET is a symlink" 73
removed=()
[[ -e "$BUNDLE" ]] && { rm -rf "$BUNDLE" || fmb_die "could not remove $BUNDLE"; removed+=("$BUNDLE"); }
[[ -e "$SET" ]] && { rm -f "$SET" || fmb_die "could not remove $SET"; removed+=("$SET"); }

if (( ${#removed} )); then print -r -- "removed:"; for r in $removed; do print -r -- "  $r"; done
else print -r -- "nothing of ours was installed in $ROOT"; fi
print -r -- "what remains in $ROOT:"
rem="$(ls -A "$ROOT" | grep -vxF "$FMB_LOCK_NAME")"
if [[ -n "$rem" ]]; then print -r -- "$rem" | sed 's/^/  /'; else print -r -- "  (empty)"; fi
print -r -- "Optional, run it yourself if the folder is empty and you want it gone:"
print -r -- "  sudo rmdir \"$ROOT\""
