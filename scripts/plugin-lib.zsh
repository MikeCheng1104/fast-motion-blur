# Shared helpers for the Fast Motion Blur install scripts. Sourced, not run.
# Needs SCRIPT_NAME to be set by the caller. Never runs sudo, never touches
# anything outside the install root it resolves.

FMB_DEFAULT_ROOT="/Library/Application Support/Adobe/Common/Plug-ins/7.0/MediaCore/FastMotionBlur"
FMB_BUNDLE_NAME="FastMotionBlur.plugin"
FMB_SETTINGS_NAME="fmb-settings.txt"

fmb_die() { print -u2 -r -- "$SCRIPT_NAME: $1"; exit "${2:-1}"; }

# Sets FMB_ROOT (resolved path). Refuses a symlink, and any path that neither
# ends in /MediaCore/FastMotionBlur nor lies under $TMPDIR.
fmb_resolve_root() {
  local given="${FMB_INSTALL_ROOT:-$FMB_DEFAULT_ROOT}"
  [[ "$given" == /* ]] || fmb_die "install root must be an absolute path: $given" 64
  given="${given%/}"
  [[ -n "$given" ]] || fmb_die "install root is empty" 64
  [[ -L "$given" ]] && fmb_die "refusing: install root is a symlink: $given" 73
  local real="${given:A}"
  [[ -L "$real" ]] && fmb_die "refusing: install root is a symlink: $real" 73
  local ok=0
  [[ "$real" == */MediaCore/FastMotionBlur ]] && ok=1
  if [[ $ok -eq 0 && -n "${TMPDIR:-}" ]]; then
    local t="${TMPDIR:A}"; t="${t%/}"
    [[ -n "$t" && "$real" == "$t"/?* ]] && ok=1
  fi
  (( ok )) || fmb_die "refusing: install root is neither .../MediaCore/FastMotionBlur nor under \$TMPDIR: $real" 73
  FMB_ROOT="$real"
}

# Refuses while Premiere, Media Encoder or PProHeadless runs; prints what matched.
fmb_running_check() {
  local n pids hit=0
  for n in "Adobe Premiere Pro 2026" "Adobe Media Encoder 2026" "PProHeadless"; do
    pids="$(pgrep -x "$n" 2>/dev/null | tr '\n' ' ')"
    if [[ -n "$pids" ]]; then
      print -u2 -r -- "$SCRIPT_NAME: running: $n (pid ${pids% })"
      hit=1
    fi
  done
  (( hit )) && fmb_die "quit the program(s) above first, then run this again" 75
  return 0
}

# Prints the build id compiled into a bundle's executable ("<git hash> <UTC time>"), or "unknown".
fmb_build_id() {
  local exe="$1/Contents/MacOS/FastMotionBlur" id
  [[ -f "$exe" ]] || { print -r -- unknown; return; }
  id="$(strings -a "$exe" | grep -E '^([0-9a-f]+|nogit)(-dirty)? 20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9:]+Z$' | head -1)"
  print -r -- "${id:-unknown}"
}

# Prints the settings file content as the plugin will read it, and warns unless all are defaults.
fmb_show_settings() {
  local f="$FMB_ROOT/$FMB_SETTINGS_NAME"
  if [[ ! -f "$f" ]]; then
    print -r -- "settings: no $FMB_SETTINGS_NAME (all defaults: fetch=0 debugView=off log=0 blur=1 speed=auto fetchStep=1 resize=0)"
    return
  fi
  print -r -- "settings file: $f"
  sed 's/^/  /' "$f"
  local line k v nondefault=0
  while IFS= read -r line; do
    [[ "$line" == *=* ]] || continue
    k="${line%%=*}"; v="${line#*=}"
    k="${${k## }%% }"; v="${${v## }%% }"
    case "$k=$v" in
      fetch=0|debugView=off|log=0|blur=1|speed=auto|fetchStep=1|fetchStep=1.0|resize=0) ;;
      fetch=*|debugView=*|log=*|blur=*|speed=*|fetchStep=*|resize=*) nondefault=1 ;;
    esac
  done < "$f"
  (( nondefault )) && print -r -- "WARNING: settings are not all defaults (fetch=0 debugView=off log=0 blur=1 speed=auto fetchStep=1 resize=0). Use scripts/plugin-settings.sh --reset for a normal test."
  return 0
}

# Install/uninstall lock: a directory inside the install root, so two runs cannot interleave.
# fmb_take_lock takes it (exit 75 if another run holds it). The calling script must then put
# `trap fmb_release_lock EXIT` at its top level (a trap set inside a function would fire as soon as
# the function returns), so the lock and any half-made staging copy go away however the script ends.
# Call after fmb_resolve_root, and only when the root exists and is writable.
FMB_LOCK_NAME=".fmb-install.lock"
FMB_LOCK_HELD=""
fmb_take_lock() {
  local lock="$FMB_ROOT/$FMB_LOCK_NAME"
  if ! mkdir "$lock" 2>/dev/null; then
    fmb_die "another install/uninstall is running (if none is, remove $lock and run this again)" 75
  fi
  FMB_LOCK_HELD="$lock"
}
fmb_release_lock() {
  [[ -n "$FMB_LOCK_HELD" ]] || return 0
  rm -rf "$FMB_ROOT/.FastMotionBlur.plugin.new"
  rmdir "$FMB_LOCK_HELD" 2>/dev/null
  FMB_LOCK_HELD=""
}
