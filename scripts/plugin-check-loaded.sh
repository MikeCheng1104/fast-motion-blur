#!/bin/zsh
# Read-only: shows whether Premiere loaded our bundle, which build and settings were
# active, and whether any Adobe crash since the install involved our code.
#
#   scripts/plugin-check-loaded.sh
#
# 1. Lines about our bundle in Premiere's "Plugin Loading.log".
# 2. Our os_log lines (build id, settings) from the last hour.
# 3. Every Premiere / Media Encoder / PProHeadless crash report newer than the install,
#    parsed as .ips JSON: does any frame of the crashed thread lie in our image? Reports whose
#    process path is not under /Applications/ are listed but not judged (stand-ins, test hosts).
# Test overrides (read-only paths): FMB_PLUGIN_LOADING_LOG, FMB_DIAGNOSTICS_DIR.
set -uo pipefail
SCRIPT_NAME="plugin-check-loaded.sh"
HERE="${0:A:h}"
source "$HERE/plugin-lib.zsh"

fmb_resolve_root
ROOT="$FMB_ROOT"
BUNDLE="$ROOT/$FMB_BUNDLE_NAME"
PL_LOG="${FMB_PLUGIN_LOADING_LOG:-$HOME/Library/Application Support/Adobe/Premiere Pro/26.0/Plugin Loading.log}"
DIAG="${FMB_DIAGNOSTICS_DIR:-$HOME/Library/Logs/DiagnosticReports}"

print -r -- "== Installed bundle =="
if [[ -d "$BUNDLE" ]]; then
  print -r -- "path:     $BUNDLE"
  print -r -- "build id: $(fmb_build_id "$BUNDLE")"
  print -r -- "modified: $(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$BUNDLE")"
  fmb_show_settings
  REF="$BUNDLE"
else
  print -r -- "not installed at $BUNDLE"
  REF=""
fi

print -r -- ""
print -r -- "== Premiere's Plugin Loading.log (lines about our bundle) =="
if [[ -f "$PL_LOG" ]]; then
  print -r -- "file: $PL_LOG ($(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$PL_LOG"))"
  hits="$(grep -i -E 'FastMotionBlur|Fast Motion Blur|fastmotionblur' "$PL_LOG" 2>/dev/null)"
  if [[ -n "$hits" ]]; then print -r -- "$hits" | sed 's/^/  /'
  else print -r -- "  (no line mentions our bundle: Premiere has not loaded it, or the log is from before)"; fi
else
  print -r -- "  log file not found: $PL_LOG"
fi

print -r -- ""
print -r -- "== Our os_log lines, last hour (build id and settings) =="
LOGOUT="$(log show --last 1h --info --style compact --predicate 'subsystem == "com.fastmotionblur.effect"' 2>/dev/null | grep -E 'Fast Motion Blur build|settings ' )"
if [[ -n "$LOGOUT" ]]; then print -r -- "$LOGOUT" | sed 's/^/  /'
else print -r -- "  (none: the plugin has not run in the last hour, or logging was not visible to this user)"; fi

print -r -- ""
print -r -- "== Crash reports of Premiere / Media Encoder / PProHeadless since the install =="
if [[ -n "$REF" ]]; then SINCE_DESC="newer than the install ($(stat -f '%Sm' -t '%Y-%m-%d %H:%M:%S' "$REF"))"
else SINCE_DESC="from the last 24 hours (nothing is installed, so there is no install time)"; fi
print -r -- "reports $SINCE_DESC in $DIAG"
setopt local_options null_glob
reports=()
for f in "$DIAG"/Adobe\ Premiere\ Pro*.ips "$DIAG"/Adobe\ Media\ Encoder*.ips "$DIAG"/PProHeadless*.ips; do
  if [[ -n "$REF" ]]; then [[ "$f" -nt "$REF" ]] && reports+=("$f")
  else [[ -n "$(find "$f" -mtime -1 2>/dev/null)" ]] && reports+=("$f"); fi
done
if (( ${#reports} == 0 )); then
  print -r -- "  none"
else
  for f in $reports; do
    print -r -- "  $f"
    /usr/bin/python3 -I - "$f" <<'PY' | sed 's/^/    /'
import json, sys
path = sys.argv[1]
try:
    raw = open(path, encoding="utf-8", errors="replace").read()
    head, _, body = raw.partition("\n")
    d = json.loads(body)
except Exception as e:
    print("could not parse as .ips JSON: %s" % e); sys.exit(0)
images = d.get("usedImages", [])
def ours(i):
    if not isinstance(i, int) or i < 0 or i >= len(images): return False
    im = images[i]
    return "FastMotionBlur" in (im.get("path", "") + "/" + im.get("name", ""))
loaded = any(ours(i) for i in range(len(images)))
ft = d.get("faultingThread")
threads = d.get("threads", [])
th = threads[ft] if isinstance(ft, int) and 0 <= ft < len(threads) else None
exc = d.get("exception", {})
print("process: %s, exception: %s %s" % (d.get("procName", "?"), exc.get("type", "?"), exc.get("signal", "")))
proc_path = d.get("procPath", "") or ""
print("process path: %s" % (proc_path or "(not in report)"))
if not proc_path.startswith("/Applications/"):
    # Only a program installed under /Applications counts as Premiere / Media Encoder. Anything
    # else with such a name (a stand-in, a test host) is not judged, so it cannot be mistaken
    # for a real Premiere crash. If Premiere really lives elsewhere, read the report yourself.
    print("not an Adobe app under /Applications (test stand-in?): no verdict. Open the report if Premiere is installed elsewhere.")
    sys.exit(0)
print("our image listed among loaded images: %s" % ("yes" if loaded else "no"))
if th is None:
    print("crashed thread: not found in report"); sys.exit(0)
frames = th.get("frames", [])
mine = [f for f in frames if ours(f.get("imageIndex"))]
lastexc = d.get("lastExceptionBacktrace", []) or []
mine_exc = [f for f in lastexc if ours(f.get("imageIndex"))]
print("crashed thread %d: %d frames, %d in our image" % (ft, len(frames), len(mine)))
if mine:
    print("VERDICT: our code IS on the crashed thread. Frames: " + "; ".join("%s+%s" % (f.get("symbol", "?"), f.get("symbolLocation", f.get("imageOffset", "?"))) for f in mine[:5]))
else:
    print("VERDICT: no frame of the crashed thread lies in our image")
if mine_exc:
    print("also: %d frame(s) of the last exception backtrace lie in our image" % len(mine_exc))
PY
  done
fi
