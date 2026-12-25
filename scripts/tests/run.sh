#!/bin/zsh
# Tests of the install-loop scripts. Everything happens under a scratch folder in $TMPDIR (with a
# space in its name); nothing is installed anywhere real and no Adobe-named process is started.
#
#   scripts/tests/run.sh [--rounds=N]        (needs a built out/plugin/FastMotionBlur.plugin)
#
# FMB_SCRIPTS_DIR points the tests at another copy of the scripts (used to prove a test fails on old code).
# Ends with the line "scripts tests: OK".
set -uo pipefail
HERE="${0:A:h}"
ROOT="${HERE:h:h}"
SCRIPTS="${FMB_SCRIPTS_DIR:-$ROOT/scripts}"
BUNDLE="$ROOT/out/plugin/FastMotionBlur.plugin"
ROUNDS=10
for a in "$@"; do case "$a" in --rounds=*) ROUNDS="${a#--rounds=}" ;; *) print -u2 "unknown argument $a"; exit 64 ;; esac; done
[[ -d "$BUNDLE" ]] || { print -u2 "scripts tests: build first: plugin/build.sh"; exit 2; }

fail() { print -u2 -r -- "scripts tests: FAIL: $1"; exit 1; }
n=0; ok() { n=$((n+1)); }

DIAG_REAL="$HOME/Library/Logs/DiagnosticReports"
snap() { ls "$DIAG_REAL" 2>/dev/null | grep -E '^(Adobe Premiere Pro|Adobe Media Encoder|PProHeadless)' | sort; }
BEFORE="$(snap)"

T="$(mktemp -d "${TMPDIR:-/tmp}/fmb scripts tests.XXXXXX")" || fail "no scratch folder"
T="${T:A}"
trap 'rm -rf "$T"' EXIT
export TMPDIR="$T"

# ---- 1. no script starts a program under an Adobe name ----
if grep -nE '(cp|ln|exec)[^#]*[/ "]PProHeadless"?( |$)|\$SF/PProHeadless|\$SF/Adobe' "$ROOT/plugin/tools/check_bundle.sh" "$SCRIPTS"/*.sh 2>/dev/null; then
  fail "a script copies or runs something named like an Adobe process"
fi
ok

# ---- 1b. nothing from the git-ignored .superpowers/ folder is tracked ----
[[ -z "$(git -C "$ROOT" ls-files .superpowers)" ]] || fail "files under .superpowers/ are tracked by git"
ok

# ---- 2. check-loaded: only a program under /Applications gets a verdict ----
D="$T/diag"; mkdir -p "$D"
mkips() { # <file> <procPath>
  /usr/bin/python3 -I - "$1" "$2" <<'PY'
import json, sys
body = {"procName": "PProHeadless", "procPath": sys.argv[2], "faultingThread": 0,
        "exception": {"type": "EXC_BAD_ACCESS", "signal": "SIGSEGV"},
        "usedImages": [{"name": "FastMotionBlur", "path": "/x/FastMotionBlur.plugin/Contents/MacOS/FastMotionBlur"}],
        "threads": [{"frames": [{"imageIndex": 0, "symbol": "Render", "imageOffset": 4}]}]}
open(sys.argv[1], "w").write(json.dumps({"app_name": "x"}) + "\n" + json.dumps(body))
PY
}
mkips "$D/PProHeadless-2026-01-01-000000.ips" "$T/fake host/PProHeadless"
EMPTYROOT="$T/rootA/MediaCore/FastMotionBlur"; mkdir -p "$EMPTYROOT"
LOADED() { FMB_INSTALL_ROOT="$EMPTYROOT" FMB_DIAGNOSTICS_DIR="$D" FMB_PLUGIN_LOADING_LOG="$T/none.log" zsh "$SCRIPTS/plugin-check-loaded.sh" 2>&1; }
out="$(LOADED)"
print -r -- "$out" | grep -q "process path: $T/fake host/PProHeadless" || fail "check-loaded does not print the process path. Got: $out"
print -r -- "$out" | grep -q "VERDICT: our code IS on the crashed thread" && fail "a stand-in outside /Applications got a VERDICT"
ok
mkips "$D/PProHeadless-2026-01-01-000001.ips" "/Applications/Adobe Premiere Pro 2026/Adobe Premiere Pro 2026.app/Contents/MacOS/PProHeadless"
out="$(LOADED)"
print -r -- "$out" | grep -q "VERDICT: our code IS on the crashed thread" || fail "a crash of a program under /Applications lost its VERDICT. Got: $out"
ok

# ---- install / uninstall ----
R="$T/inst root/MediaCore/FastMotionBlur"; mkdir -p "$R"
export FMB_INSTALL_ROOT="$R"
INST() { zsh "$SCRIPTS/plugin-install.sh" "$@"; }
valid() { codesign --verify --strict --deep "$R/FastMotionBlur.plugin" >/dev/null 2>&1; }
clean() { [[ ! -e "$R/.fmb-install.lock" && ! -e "$R/.FastMotionBlur.plugin.new" && ! -e "$R/.FastMotionBlur.plugin.old" ]]; }
nested() { [[ -e "$R/FastMotionBlur.plugin/FastMotionBlur.plugin" ]]; }

out="$(INST "$BUNDLE" 2>&1)" || fail "first install failed: $out"
valid || fail "first install: signature not valid"; clean || fail "first install left staging or lock files"; ok

# The first install above ran the real check_bundle.sh, and the last one below does again. The installs in between test
# the installer's locks and copies with the same bundle, so they run it from a copy of the scripts next to a quick
# stand-in for that check.
mkdir -p "$T/quick/plugin/tools"; cp -R "$SCRIPTS" "$T/quick/scripts"
print -r -- $'#!/bin/zsh\nsleep 0.2\nprint "check_bundle: OK"' > "$T/quick/plugin/tools/check_bundle.sh"
chmod +x "$T/quick/plugin/tools/check_bundle.sh"
QUICK() { zsh "$T/quick/scripts/plugin-install.sh" "$@"; }

# self-install: refused, installed bundle still there and valid
out="$(INST "$R/FastMotionBlur.plugin" 2>&1)"; rc=$?
[[ $rc == 64 ]] || fail "self-install: exit $rc, expected 64. $out"
[[ -d "$R/FastMotionBlur.plugin" ]] && valid || fail "self-install removed or broke the installed bundle"; clean || fail "self-install left files"; ok

# lock held by someone else: refused with 75, installed bundle untouched
mkdir "$R/.fmb-install.lock"
out="$(INST "$BUNDLE" 2>&1)"; rc=$?
[[ $rc == 75 ]] || fail "held lock: exit $rc, expected 75. $out"
[[ -d "$R/.fmb-install.lock" ]] || fail "a refused run removed somebody else's lock"
valid || fail "held lock: installed bundle damaged"
rmdir "$R/.fmb-install.lock"; ok

# failed copy: non-zero exit, previous bundle unchanged, nothing left behind
mkdir "$T/stub"; cat > "$T/stub/cp" <<'STUB'
#!/bin/sh
for last; do :; done
case "$last" in *.FastMotionBlur.plugin.new) exit 1 ;; esac
exec /bin/cp "$@"
STUB
chmod +x "$T/stub/cp"
ID_BEFORE="$(strings -a "$R/FastMotionBlur.plugin/Contents/MacOS/FastMotionBlur" | md5)"
out="$(PATH="$T/stub:$PATH" QUICK "$BUNDLE" 2>&1)"; rc=$?
(( rc != 0 )) || fail "failed copy: install reported success"
print -r -- "$out" | grep -q "previous install left unchanged" || fail "failed copy: message does not say what is installed. $out"
[[ -d "$R/FastMotionBlur.plugin" ]] && valid || fail "failed copy: the previous bundle is gone or broken"
[[ "$(strings -a "$R/FastMotionBlur.plugin/Contents/MacOS/FastMotionBlur" | md5)" == "$ID_BEFORE" ]] || fail "failed copy changed the installed bundle"
clean || fail "failed copy left staging or lock files"; ok

# two installs at once, repeated
for i in {1..$ROUNDS}; do
  QUICK "$BUNDLE" >"$T/a.log" 2>&1 & pa=$!
  QUICK "$BUNDLE" >"$T/b.log" 2>&1 & pb=$!
  wait $pa; ra=$?; wait $pb; rb=$?
  (( ra == 0 || rb == 0 )) || fail "round $i: both installs failed (rc $ra / $rb): $(cat "$T/a.log" "$T/b.log")"
  nested && fail "round $i: nested FastMotionBlur.plugin inside the bundle"
  valid || fail "round $i: installed bundle has an invalid signature (rc $ra / $rb)"
  clean || fail "round $i: staging or lock files left behind"
done
ok

# a bundle that fails the check is refused, and the installed one stays
print -r -- $'#!/bin/zsh\nprint "check_bundle: FAIL"; exit 1' > "$T/quick/plugin/tools/check_bundle.sh"
out="$(QUICK "$BUNDLE" 2>&1)"; rc=$?
[[ $rc == 1 ]] || fail "failed check: exit $rc, expected 1. $out"
valid || fail "failed check: installed bundle damaged"; clean || fail "failed check left files"; ok

# the real check once more, over an installed bundle
out="$(INST "$BUNDLE" 2>&1)" || fail "install over an installed bundle failed: $out"
valid || fail "second real install: signature not valid"; clean || fail "second real install left files"; ok

# uninstall leaves no lock and removes the bundle
out="$(zsh "$SCRIPTS/plugin-uninstall.sh" 2>&1)" || fail "uninstall failed: $out"
[[ ! -e "$R/FastMotionBlur.plugin" ]] || fail "uninstall left the bundle"; clean || fail "uninstall left a lock"
mkdir "$R/.fmb-install.lock"; zsh "$SCRIPTS/plugin-uninstall.sh" >/dev/null 2>&1; rc=$?
[[ $rc == 75 ]] || fail "uninstall ignored a held lock (exit $rc)"; rmdir "$R/.fmb-install.lock"; ok

# ---- settings script: writes and resets the newer keys, refuses bad values ----
SR="$T/set root/MediaCore/FastMotionBlur"; mkdir -p "$SR"
SET() { FMB_INSTALL_ROOT="$SR" zsh "$SCRIPTS/plugin-settings.sh" "$@" 2>&1; }
out="$(SET fetch=1 fetchStep=2 speed=2.5 resize=1 blur=0 log=1)" || fail "settings: valid new keys refused: $out"
[[ "$(cat "$SR/fmb-settings.txt")" == $'fetch=1\nfetchStep=2\nspeed=2.5\nresize=1\nblur=0\nlog=1' ]] || fail "settings: file content wrong: $(cat "$SR/fmb-settings.txt")"
print -r -- "$out" | grep -q "WARNING: settings are not all defaults" || fail "settings: no warning for non-default values"; ok
out="$(SET speed=auto fetchStep=0.25 blur=1 resize=0)" || fail "settings: edge values refused: $out"
[[ "$(cat "$SR/fmb-settings.txt")" == $'speed=auto\nfetchStep=0.25\nblur=1\nresize=0' ]] || fail "settings: edge file wrong"
print -r -- "$out" | grep -q "WARNING" || fail "settings: no warning for fetchStep=0.25"; ok
SET speed=auto blur=1 resize=0 fetchStep=1 >/dev/null || fail "settings: defaults refused"
SET speed=auto blur=1 resize=0 fetchStep=1 | grep -q "WARNING" && fail "settings: warning for all-default values"; ok
for bad in speed=0.04 speed=20.1 speed=fast speed= speed=-1 speed=1e1 fetchStep=0.24 fetchStep=8.1 fetchStep=abc fetchStep= blur=2 resize=yes; do
  echo keep > "$SR/fmb-settings.txt"
  out="$(SET "$bad")"; rc=$?
  [[ $rc == 64 ]] || fail "settings: '$bad' gave exit $rc, expected 64. $out"
  [[ "$(cat "$SR/fmb-settings.txt")" == keep ]] || fail "settings: a refused '$bad' changed the file"
done; ok
out="$(SET speed=2 speed=3)"; rc=$?; [[ $rc == 64 ]] || fail "settings: repeated key accepted (exit $rc)"; ok
out="$(SET fetchStep=2)"; out="$(SET --reset)" || fail "settings: reset failed: $out"
[[ ! -e "$SR/fmb-settings.txt" ]] || fail "settings: reset left the file"; ok

# ---- nothing Adobe-named was left in the real crash-report folder ----
AFTER="$(snap)"
[[ "$BEFORE" == "$AFTER" ]] || fail "new Adobe-named crash report(s) appeared in $DIAG_REAL: $(diff <(print -r -- "$BEFORE") <(print -r -- "$AFTER"))"
ok

print -r -- "scripts tests: $n groups passed"
print -r -- "scripts tests: OK"
