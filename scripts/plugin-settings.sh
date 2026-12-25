#!/bin/zsh
# Writes or removes the Fast Motion Blur settings file next to the installed bundle.
#
#   scripts/plugin-settings.sh [fetch=0|1] [debugView=off|triptych|previous|next|diff] [log=0|1]
#                              [blur=0|1] [speed=auto|0.05..20] [fetchStep=0.25..8] [resize=0|1]
#   scripts/plugin-settings.sh --reset      (deletes the file: all defaults)
#   scripts/plugin-settings.sh              (only shows the current file)
#
# Replaces the file with exactly the keys given. Premiere reads it once per process, so
# quit Premiere first (this script refuses while it runs).
set -uo pipefail
SCRIPT_NAME="plugin-settings.sh"
HERE="${0:A:h}"
source "$HERE/plugin-lib.zsh"

usage() { print -u2 "usage: scripts/plugin-settings.sh [fetch=0|1] [debugView=off|triptych|previous|next|diff] [log=0|1] [blur=0|1] [speed=auto|0.05..20] [fetchStep=0.25..8] [resize=0|1] | --reset"; exit 64; }

# in_range <value> <lo> <hi>: plain decimal (digits, at most one dot) within [lo, hi].
in_range() {
  [[ "$1" =~ '^([0-9]+\.?[0-9]*|\.[0-9]+)$' ]] || return 1
  awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(v + 0 >= lo && v + 0 <= hi) }'
}

reset=0; typeset -A kv; order=()
for a in "$@"; do
  case "$a" in
    --reset) reset=1 ;;
    fetch=0|fetch=1|log=0|log=1|blur=0|blur=1|resize=0|resize=1|speed=auto|debugView=off|debugView=triptych|debugView=previous|debugView=next|debugView=diff)
      k="${a%%=*}"; [[ -n "${kv[$k]-}" ]] && fmb_die "given twice: $k" 64
      kv[$k]="${a#*=}"; order+=("$k") ;;
    speed=*|fetchStep=*)
      k="${a%%=*}"; v="${a#*=}"
      [[ -n "${kv[$k]-}" ]] && fmb_die "given twice: $k" 64
      if [[ $k == speed ]]; then in_range "$v" 0.05 20 || fmb_die "speed must be auto or a number from 0.05 to 20: $v" 64
      else in_range "$v" 0.25 8 || fmb_die "fetchStep must be a number from 0.25 to 8: $v" 64; fi
      kv[$k]="$v"; order+=("$k") ;;
    *) print -u2 -r -- "$SCRIPT_NAME: unknown argument: $a"; usage ;;
  esac
done
(( reset && ${#order} > 0 )) && fmb_die "--reset cannot be combined with settings" 64

fmb_resolve_root
ROOT="$FMB_ROOT"
FILE="$ROOT/$FMB_SETTINGS_NAME"

if (( ! reset && ${#order} == 0 )); then
  [[ -d "$ROOT" ]] || fmb_die "install folder does not exist: $ROOT"
  fmb_show_settings
  exit 0
fi

fmb_running_check
[[ -d "$ROOT" && -w "$ROOT" ]] || fmb_die "install folder is missing or not writable (run plugin-install.sh first): $ROOT"
[[ -L "$FILE" ]] && fmb_die "refusing: $FILE is a symlink" 73

if (( reset )); then
  rm -f "$FILE"
  print -r -- "removed $FILE (all defaults)"
else
  : > "$FILE" || fmb_die "could not write $FILE"
  for k in $order; do print -r -- "$k=${kv[$k]}" >> "$FILE"; done
  print -r -- "wrote $FILE"
fi
fmb_show_settings
print -r -- "Premiere reads this once per process: start it fresh, then Sequence > Delete Render Files, and export with Use Previews off."
