#!/bin/zsh
# Host-free check of a built Fast Motion Blur bundle.
#
#   plugin/tools/check_bundle.sh <bundle.plugin>
#   plugin/tools/check_bundle.sh --sanitize=address|thread [--threads=N] [--frames=N]
#
# 1. Reads the PiPL (the Rez-compiled resource) with DeRez.
# 2. Loads the bundle in a fake host (one process per scenario) and asks the
#    code for its name, match name, category, entry point, version, flags and
#    reserved info.
# 3. Fails unless code and PiPL agree and the Premiere setup calls are right.
# 3b. The effect blurs. Real-bridge checks (the host calls the Swift bridge itself for a
#    reference picture) and stand-in-bridge checks (a second bundle built from the same effect sources and a
#    stub bridge, to inject statuses and read back what the effect asked for) run through the same host.
# 4. Renders fake frames (one process per settings combination, because the plugin reads
#    its settings once per process) and checks checkouts, check-ins, output and threads.
#
# With --sanitize the script builds the plugin (plugin/build.sh --sanitize=...) and the fake
# host with the same sanitizer and runs everything with that pair; the bundle argument is not
# needed. --threads and --frames set the size of the multi-thread run (default 4 and 20). --jobs=N: how many
# checks run at once (at most 3 of the real-bridge ones, and the 8-thread one alone: they share the GPU).
# Ends with the line "check_bundle: OK" on success. Does not touch Adobe software.
set -uo pipefail
zmodload zsh/zselect zsh/parameter

HERE="${0:A:h}"
ROOT="${HERE:h:h}"
EX="$ROOT/sdk/AfterEffectsSDK/Examples"
BUNDLE=""; SANITIZE=""; THREADS=4; FRAMES=20; JOBS=$(( $(sysctl -n hw.ncpu) / 2 ))
for a in "$@"; do
  case "$a" in
    --sanitize=address|--sanitize=thread) SANITIZE="${a#--sanitize=}" ;;
    --threads=*) THREADS="${a#--threads=}" ;;
    --frames=*) FRAMES="${a#--frames=}" ;;
    --jobs=*) JOBS="${a#--jobs=}" ;;
    -*) echo "check_bundle: unknown argument: $a" >&2; exit 64 ;;
    *) BUNDLE="$a" ;;
  esac
done
(( JOBS >= 1 )) || JOBS=1

die() { echo "check_bundle: FAIL: $1" >&2; exit 1; }

SANFLAGS=(); SUFFIX=""
if [[ -n "$SANITIZE" ]]; then
  SANFLAGS=(-fsanitize=$SANITIZE -fno-omit-frame-pointer)
  SUFFIX="-${SANITIZE}"
  BUNDLE="$("$ROOT/plugin/build.sh" --sanitize=$SANITIZE | tail -1)" || die "sanitized plugin build failed"
  # One named false positive (the Metal completion hand-over, see the file); the path has a space, so it is quoted.
  [[ $SANITIZE == thread && -z "${TSAN_OPTIONS:-}" ]] && export TSAN_OPTIONS="suppressions='$HERE/tsan.supp'"
fi

[[ -n "$BUNDLE" && -d "$BUNDLE" ]] || { echo "check_bundle: bundle not found: ${BUNDLE:-<none>}" >&2; exit 2; }
BUNDLE="${BUNDLE:A}"
RSRC="$BUNDLE/Contents/Resources/FastMotionBlur.rsrc"
[[ -f "$RSRC" ]] || die "PiPL resource missing: $RSRC"
[[ -f "$BUNDLE/Contents/MacOS/FastMotionBlur" ]] || die "executable missing"
[[ -d "$EX/Headers" ]] || die "Adobe SDK not found at $EX"

# ---- build the fake host (output under out/, SDK read by path only) ----
# The host links its own copy of the Swift bridge (the one the plugin build made) to compute reference pictures.
TOOLS_OUT="$ROOT/out/plugin-tools"; mkdir -p "$TOOLS_OUT"
HOST="$TOOLS_OUT/check_bundle_host$SUFFIX"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
SWIFTLIB="$(find "${BUNDLE:h}/swiftpm" -name libFMBBridge.a -path '*Release*' 2>/dev/null | head -1)"
[[ -f "$SWIFTLIB" ]] || die "libFMBBridge.a not found under ${BUNDLE:h}/swiftpm (build the plugin with plugin/build.sh first)"
TOOLCHAIN_SWIFT="$(dirname "$(dirname "$(xcrun --find swiftc)")")/lib/swift/macosx"
if [[ ! -x "$HOST" || "$HERE/check_bundle.cpp" -nt "$HOST" || "$SWIFTLIB" -nt "$HOST" || "$HERE/../bridge/include/fmb_bridge.h" -nt "$HOST" ]]; then
  xcrun clang++ -x c++ -arch arm64 -mmacosx-version-min=15.4 -isysroot "$SDKROOT" -std=c++17 -O0 -g -Wall -Wno-four-char-constants "${SANFLAGS[@]}" \
    -I"$EX/Headers" -I"$EX/Headers/SP" -I"$EX/Util" -I"$ROOT/plugin/bridge/include" -I"$ROOT/plugin/src" "$HERE/check_bundle.cpp" \
    -x none "$SWIFTLIB" -L"$SDKROOT/usr/lib/swift" -L"$TOOLCHAIN_SWIFT" -Wl,-rpath,/usr/lib/swift -o "$HOST" || die "could not build the fake host"
fi

# ---- the stand-in bundle: the effect's own sources, the stub bridge from check_bundle.cpp instead of Swift ----
STUB_DIR="$TOOLS_OUT/stub-bundle$SUFFIX"; rm -rf "$STUB_DIR"; mkdir -p "$STUB_DIR/obj" "$STUB_DIR/FastMotionBlur.plugin/Contents/MacOS"
STUB="$STUB_DIR/FastMotionBlur.plugin"
STUBCXX=(xcrun clang++ -x c++ -arch arm64 -mmacosx-version-min=15.4 -isysroot "$SDKROOT" -std=c++17 -O1 -g -Wall -Wno-four-char-constants
         "${SANFLAGS[@]}" -DFMB_BUILD_ID='"stub-bridge"' -I"$ROOT/plugin/src" -I"$EX/Headers" -I"$EX/Headers/SP" -I"$EX/Util"
         -I"$EX/Resources" -I"$ROOT/plugin/bridge/include")
stub_objs=()
for f in "$ROOT"/plugin/src/*.cpp; do
  "${STUBCXX[@]}" -fvisibility=hidden -fvisibility-inlines-hidden -c "$f" -o "$STUB_DIR/obj/${f:t:r}.o" || die "could not compile $f for the stand-in bundle"
  stub_objs+=("$STUB_DIR/obj/${f:t:r}.o")
done
"${STUBCXX[@]}" -DFMB_STUB_BRIDGE_ONLY -c "$HERE/check_bundle.cpp" -o "$STUB_DIR/obj/stub_bridge.o" || die "could not compile the stub bridge"
xcrun clang++ -arch arm64 -mmacosx-version-min=15.4 -isysroot "$SDKROOT" -bundle "${SANFLAGS[@]}" "${stub_objs[@]}" "$STUB_DIR/obj/stub_bridge.o" \
  -o "$STUB/Contents/MacOS/FastMotionBlur" || die "could not link the stand-in bundle"

# ---- PiPL values ----
PIPL="$(xcrun DeRez -useDF "$RSRC" -i "$EX/Headers" -i "$EX/Resources" "$EX/Resources/AE_General.r")" || die "DeRez failed"
# value of a block like:  Key {\n  "value"\n }   (first value line after the key)
pipl_one() { print -r -- "$PIPL" | awk -v k="$1" '$1==k && $2=="{" {getline; gsub(/^[ \t]+|[ \t,]+$/,""); gsub(/"/,""); print; exit}'; }
P_NAME="$(pipl_one Name)"
P_CAT="$(pipl_one Category)"
P_ENTRY="$(pipl_one CodeMacARM64)"
P_VER="$(pipl_one AE_Effect_Version)"
P_F1="$(pipl_one AE_Effect_Global_OutFlags)"
P_F2="$(pipl_one AE_Effect_Global_OutFlags_2)"
P_MATCH="$(pipl_one AE_Effect_Match_Name)"
P_RES="$(pipl_one AE_Reserved_Info)"
P_SPEC="$(print -r -- "$PIPL" | awk '$1=="AE_Effect_Spec_Version"{getline a; getline b; gsub(/[ \t,]/,"",a); gsub(/[ \t,]/,"",b); print a"."b; exit}')"
for v in P_NAME P_CAT P_ENTRY P_VER P_F1 P_F2 P_MATCH P_RES P_SPEC; do
  [[ -n "${(P)v}" ]] || die "could not read $v from the PiPL"
done

# ---- run the fake host ----
run() { "$HOST" "$BUNDLE" "$@" 2>&1; }
OUT_PR="$(run PrMr)" || die "fake host failed (PrMr): $OUT_PR"
OUT_AE="$(run FXTC)" || die "fake host failed (FXTC): $OUT_AE"
OUT_R9="$(run PrMr refuse9)" || die "fake host failed (PrMr, refuse9): $OUT_R9"

# The value of the first "key=value" line (called thousands of times, so no sed and head processes).
val() { local line; for line in "${(@f)2}"; do if [[ "$line" == "$1="* ]]; then print -r -- "${line#*=}"; return 0; fi; done; }
expect_eq() { [[ "$2" == "$3" ]] || die "$1: code says '$2', PiPL says '$3'"; }

for label in PrMr FXTC; do
  case $label in PrMr) O="$OUT_PR";; FXTC) O="$OUT_AE";; esac
  [[ "$(val done "$O")" == 1 ]] || die "[$label] fake host did not finish: $O"
  expect_eq "[$label] name" "$(val name "$O")" "$P_NAME"
  expect_eq "[$label] match name" "$(val match_name "$O")" "$P_MATCH"
  expect_eq "[$label] category" "$(val category "$O")" "$P_CAT"
  expect_eq "[$label] entry point" "$(val entry "$O")" "$P_ENTRY"
  expect_eq "[$label] version" "$(val my_version "$O")" "$P_VER"
  expect_eq "[$label] out_flags" "$(val out_flags "$O")" "$P_F1"
  expect_eq "[$label] out_flags2" "$(val out_flags2 "$O")" "$P_F2"
  expect_eq "[$label] reserved info" "$(val reserved "$O")" "$P_RES"
  expect_eq "[$label] SDK spec version" "$(val api "$O")" "$P_SPEC"
  expect_eq "[$label] GLOBAL_SETUP error" "$(val global_setup_err "$O")" "0"
  expect_eq "[$label] registration error" "$(val register_err "$O")" "0"
  expect_eq "[$label] params_setup error" "$(val params_setup_err "$O")" "0"
  expect_eq "[$label] unknown commands" "$(val unknown_cmd_errors "$O")" "0"
  expect_eq "[$label] render with nothing" "$(val render_null_err "$O")" "0"
  expect_eq "[$label] num_params" "$(val num_params "$O")" "2"
  expect_eq "[$label] added params" "$(val added_params "$O")" "1"
  expect_eq "[$label] the slider" "$(print -r -- "$O" | sed -n 's/^param=//p')" "Blur Amount|type=$(print -r -- "$O" | sed -n 's/^param=.*|type=\([0-9]*\)|.*/\1/p')|id=1|min=0|max=2|default=1.5"
  expect_eq "[$label] suites released = acquired" "$(val suites_released "$O")" "$(val suites_acquired "$O")"
done

# Premiere: exact call order. After Rez/DeRez, values are plain decimals.
calls() { print -r -- "$1" | sed -n 's/^call=//p'; }
want_pr=$'clear_formats\nadd_format BGRA_4444_32f\nadd_format BGRA_4444_8u\nwant_matching_checkouts via version 9'
[[ "$(calls "$OUT_PR")" == "$want_pr" ]] || die "Premiere call order wrong. Got:"$'\n'"$(calls "$OUT_PR")"
want_r9=$'clear_formats\nadd_format BGRA_4444_32f\nadd_format BGRA_4444_8u\nwant_matching_checkouts via version 5'
[[ "$(calls "$OUT_R9")" == "$want_r9" ]] || die "Premiere call order with version 9 refused wrong. Got:"$'\n'"$(calls "$OUT_R9")"
# version 4 must never be asked for; with 9 refused the code asks 9,8,7,6,5 in that order.
print -r -- "$OUT_PR$OUT_R9" | grep -q 'PF Utility Suite v4 ' && die "asked for Utility Suite version 4"
got_acq="$(print -r -- "$OUT_R9" | sed -n 's/^acquire=PF Utility Suite //p' | tr '\n' ',')"
[[ "$got_acq" == "v9 refused,v8 refused,v7 refused,v6 refused,v5 granted," ]] || die "Utility suite versions asked: $got_acq"
# Other host: no Premiere setup at all.
[[ -z "$(calls "$OUT_AE")" ]] || die "non-Premiere host must make no pixel-format calls. Got: $(calls "$OUT_AE")"
[[ -z "$(print -r -- "$OUT_AE" | sed -n 's/^acquire=//p')" ]] || die "non-Premiere host must not acquire suites"

# ---- Swift bridge: exports, runtime link and the bridge log line ----
EXE="$BUNDLE/Contents/MacOS/FastMotionBlur"
EXPORTS="$(nm -gU "$EXE" | awk '{print $NF}' | sort | tr '\n' ' ')"
[[ "$EXPORTS" == "_EffectMain _PluginDataEntryFunction2 " ]] || die "exported symbols are '$EXPORTS', expected exactly _EffectMain and _PluginDataEntryFunction2"
otool -L "$EXE" | grep -q 'libswiftCore' || die "the bundle does not link the Swift runtime (the bridge is always linked)"
# The fake host captures os_log through its stderr mirror (OS_ACTIVITY_DT_MODE=1).
SWL="$(OS_ACTIVITY_DT_MODE=1 "$HOST" "$BUNDLE" PrMr 2>&1)" || die "fake host failed (bridge): $SWL"
print -r -- "$SWL" | grep -q 'swift bridge version 6' || die "log line 'swift bridge version 6' missing. Got: $SWL"
SWR="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS= "$HOST" "$BUNDLE" PrMr --render 2>&1)" || die "fake host failed (bridge render): $SWR"
print -r -- "$SWR" | grep -q 'swift bridge version 6' || die "first RENDER does not log the bridge version"
print -r -- "$SWL" | grep -Eq 'admission turns (4|8|16) per frame size, chosen from [0-9]+ GB of memory' || die "log line 'admission turns N per frame size, chosen from N GB of memory' missing. Got: $SWL"
print -r -- "$SWR" | grep -Eq 'admission turns (4|8|16) per frame size, chosen from [0-9]+ GB of memory' || die "first RENDER does not log the admission turns"
echo "swift bridge: runtime linked, bridge version 6 logged, admission turns logged, 2 exports"

# ---- Fake renders: one process per settings combination ----
# rr <settings> <host args...>  -> output of the fake host with FMB_SETTINGS=<settings>
rr() { local st="$1"; shift; FMB_SETTINGS="$st" "$HOST" "$BUNDLE" "$@" 2>&1; }
n=0
# Every check is a process of its own, so up to JOBS of them run at once (--jobs=N, half the cores by default). par
# counts and starts one; sync waits for all of them and fails if any failed. A failed check prints its own line.
FAILED="$TOOLS_OUT/failed$SUFFIX.$$"; rm -f "$FAILED"
par() {
  while (( ${#jobstates[@]} >= JOBS )); do zselect -t 1; done
  [[ ! -e "$FAILED" ]] || sync
  { ( "$@" ) || touch "$FAILED"; } &
  n=$((n+1))
}
sync() { wait; if [[ -e "$FAILED" ]]; then rm -f "$FAILED"; die "a check failed, see above"; fi; }
rcheck() { par do_rcheck "$@"; }
lcheck() { par do_lcheck "$@"; }
gcheck() { par do_gcheck "$@"; }
scheck() { par do_scheck "$@"; }
sgcheck() { par do_sgcheck "$@"; }
ordercheck() { par do_ordercheck "$@"; }
# rcheck <label> <settings> "<expected key=value list>" -- <host args...>
do_rcheck() {
  local label="$1" st="$2" want="$3"; shift 4
  local o; o="$(rr "$st" "$@")" || die "[$label] fake host failed: $o"
  [[ "$(val done "$o")" == 1 ]] || die "[$label] fake host did not finish: $o"
  local kv
  for kv in ${=want}; do
    [[ "$(val "${kv%%=*}" "$o")" == "${kv#*=}" ]] || die "[$label] ${kv%%=*} is '$(val "${kv%%=*}" "$o")', expected '${kv#*=}'. Settings '$st', args: $*"
  done
  n=$((n+1))
}
BAL="render_errors=0 bad_checkouts=0 outstanding=0"   # no error to the host, only valid checkouts, all checked in
FLAT="render_frames=1 output_equals_input_frames=1"
for fmt in 8 32; do
  P=(PrMr --render --format=$fmt)
  rcheck "fetch=0 fmt$fmt"        "fetch=0"                    "$BAL $FLAT checkouts=0 checkins=0"                          -- $P
  rcheck "defaults fmt$fmt"       ""                           "$BAL $FLAT checkouts=0 checkins=0"                          -- $P
  rcheck "fetch=1 fmt$fmt"        "fetch=1"                    "$BAL $FLAT checkouts=2 checkins=2 checkout_prev=1 checkout_next=1 checkout_same=0" -- $P
  rcheck "diff fmt$fmt"           "fetch=1,debugView=diff"     "$BAL render_frames=1 checkouts=3 checkins=3 checkout_same=1 first_frame_samples=0,0,0,255;0,0,0,255;0,0,0,255" -- $P
  rcheck "triptych fmt$fmt"       "debugView=triptych"         "$BAL render_frames=1 checkouts=2 checkins=2 first_frame_samples=100,110,120,255;10,20,30,255;200,210,220,255" -- $P
  rcheck "previous fmt$fmt"       "debugView=previous"         "$BAL checkouts=2 checkins=2 first_frame_samples=100,110,120,255;100,110,120,255;100,110,120,255" -- $P
  rcheck "next fmt$fmt"           "debugView=next"             "$BAL checkouts=2 checkins=2 first_frame_samples=200,210,220,255;200,210,220,255;200,210,220,255" -- $P
  for nb in error null; do
    rcheck "$nb fmt$fmt"          "fetch=1"                    "$BAL $FLAT checkouts=2 checkins=2"                          -- $P --neighbour=$nb
    rcheck "$nb+diff fmt$fmt"     "fetch=1,debugView=diff"     "$BAL checkouts=3 checkins=3"                                -- $P --neighbour=$nb
    rcheck "$nb+triptych fmt$fmt" "debugView=triptych"         "$BAL checkouts=2 checkins=2"                                -- $P --neighbour=$nb
  done
  rcheck "smaller fmt$fmt"        "fetch=1"                    "$BAL $FLAT checkouts=2 checkins=2"                          -- $P --neighbour=smaller
  rcheck "smaller+triptych fmt$fmt" "debugView=triptych"       "$BAL $FLAT checkouts=2 checkins=2"                          -- $P --neighbour=smaller
  rcheck "smaller+diff fmt$fmt"   "debugView=diff"             "$BAL $FLAT checkouts=3 checkins=3"                          -- $P --neighbour=smaller
  rcheck "time-step 0 fmt$fmt"    "fetch=1,debugView=triptych" "$BAL $FLAT checkouts=0 checkins=0"                          -- $P --time-step=0
  rcheck "time-step -5 fmt$fmt"   "fetch=1"                    "$BAL $FLAT checkouts=0 checkins=0"                          -- $P --time-step=-5
  rcheck "time-scale 0 fmt$fmt"   "fetch=1,debugView=diff"     "$BAL $FLAT checkouts=0 checkins=0"                          -- $P --time-scale=0
done
# Settings: unknown keys and values mean defaults; whitespace is tolerated.
rcheck "unknown key"      "bogus=1, fetch = 1"        "$BAL $FLAT checkouts=2 checkins=2"  -- PrMr --render
rcheck "unknown view"     "debugView=sparkle"         "$BAL $FLAT checkouts=0 checkins=0"  -- PrMr --render
rcheck "bad fetch value"  "fetch=yes"                 "$BAL $FLAT checkouts=0 checkins=0"  -- PrMr --render
# Another host (After Effects id): 8-bit ARGB worlds, no Premiere calls.
rcheck "FXTC fetch=1"     "fetch=1"                   "$BAL $FLAT checkouts=2 checkins=2"  -- FXTC --render
rcheck "FXTC triptych"    "debugView=triptych"        "$BAL checkouts=2 checkins=2 first_frame_samples=100,110,120,255;10,20,30,255;200,210,220,255" -- FXTC --render
# log=1 (Premiere, utility suite v9): per frame 1+1+1+1+3 utility calls; log=0 makes none.
rcheck "log=1"            "fetch=1,log=1"             "$BAL $FLAT util_calls=7"            -- PrMr --render
rcheck "log=0"            "fetch=1"                   "$BAL $FLAT util_calls=0"            -- PrMr --render
rcheck "log=1, v9 refused" "fetch=1,log=1"            "$BAL $FLAT util_calls=0"            -- PrMr --render refuse9
# Several instances on several threads, in any time order.
T="$THREADS"; F="$FRAMES"; TF=$((T*F))
rcheck "threads fetch"    "fetch=1"                   "$BAL render_frames=$TF output_equals_input_frames=$TF checkouts=$((2*TF)) checkins=$((2*TF))" -- PrMr --render --threads=$T --frames=$F
rcheck "threads diff+log" "fetch=1,debugView=diff,log=1" "$BAL render_frames=$TF checkouts=$((3*TF)) checkins=$((3*TF)) util_calls=$((7*TF))" -- PrMr --render --threads=$T --frames=$F
rcheck "threads error"    "debugView=triptych"        "$BAL render_frames=$TF checkouts=$((2*TF)) checkins=$((2*TF))" -- PrMr --render --threads=$T --frames=$F --neighbour=error --format=32
rcheck "threads smaller"  "fetch=1"                   "$BAL render_frames=$TF output_equals_input_frames=$TF" -- PrMr --render --threads=$T --frames=$F --neighbour=smaller

# A debug view that cannot be drawn shows the plain picture; the plugin says so once per process,
# even with log=0 (the fake host mirrors os_log to stderr with OS_ACTIVITY_DT_MODE=1).
# lcheck <label> <settings> <expected number of "debug view not drawn" lines> -- <host args...>
do_lcheck() {
  local label="$1" st="$2" want="$3"; shift 4
  local o c; o="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS="$st" "$HOST" "$BUNDLE" "$@" 2>&1)" || die "[$label] fake host failed: $o"
  [[ "$(val done "$o")" == 1 ]] || die "[$label] fake host did not finish: $o"
  c="$(print -r -- "$o" | grep -c 'debug view not drawn')"
  [[ "$c" == "$want" ]] || die "[$label] 'debug view not drawn' logged $c times, expected $want. Settings '$st', args: $*"
  n=$((n+1))
}
for fmt in 8 32; do
  P=(PrMr --render --format=$fmt)
  lcheck "fallback log: diff ok fmt$fmt"        "debugView=diff"        0 -- $P
  lcheck "fallback log: triptych ok fmt$fmt"    "debugView=triptych"    0 -- $P
  lcheck "fallback log: off fmt$fmt"            "fetch=1"               0 -- $P
  lcheck "fallback log: triptych error fmt$fmt" "debugView=triptych"    0 -- $P --neighbour=error
  lcheck "fallback log: diff smaller fmt$fmt"   "debugView=diff"        1 -- $P --neighbour=smaller
  lcheck "fallback log: triptych smaller fmt$fmt" "debugView=triptych"  1 -- $P --neighbour=smaller
  lcheck "fallback log: diff step 0 fmt$fmt"    "debugView=diff"        1 -- $P --time-step=0
  lcheck "fallback log: threads smaller fmt$fmt" "debugView=triptych"   1 -- $P --neighbour=smaller --threads=$THREADS --frames=$FRAMES
done
for nb in error null; do
  lcheck "fallback log: diff $nb" "debugView=diff" 1 -- PrMr --render --neighbour=$nb
done

# ---- test-mode neighbour distance, resize, extra log fields ----
for fmt in 8 32; do
  P=(PrMr --render --format=$fmt)
  # fetchStep x speed x time step: 1001 is the fake host's step.
  rcheck "fetchStep=2 fmt$fmt"        "fetch=1,fetchStep=2"             "$BAL $FLAT checkouts=2 checkins=2 checkout_prev=1 checkout_next=1" -- $P --expect-offset=2002
  rcheck "fetchStep=2 default offset is wrong fmt$fmt" "fetch=1,fetchStep=2" "render_errors=0 outstanding=0 bad_checkouts=2" -- $P
  rcheck "speed=2 fmt$fmt"            "fetch=1,speed=2"                 "$BAL checkout_prev=1 checkout_next=1"                              -- $P --expect-offset=2002
  rcheck "speed=2 step=1.5 fmt$fmt"   "debugView=triptych,speed=2,fetchStep=1.5" "$BAL checkouts=2 checkins=2 first_frame_samples=100,110,120,255;10,20,30,255;200,210,220,255" -- $P --expect-offset=3003
  rcheck "half-way rounds up fmt$fmt" "fetch=1,speed=3,fetchStep=0.5"   "$BAL checkout_prev=1 checkout_next=1"                              -- $P --expect-offset=1502
  rcheck "speed=auto fmt$fmt"         "fetch=1,speed=auto,fetchStep=1"  "$BAL checkout_prev=1 checkout_next=1"                              -- $P
  rcheck "diff keeps same time fmt$fmt" "fetch=1,debugView=diff,fetchStep=2" "$BAL checkouts=3 checkins=3 checkout_same=1 checkout_prev=1 checkout_next=1" -- $P --expect-offset=2002
  rcheck "bad fetchStep = 1 fmt$fmt"  "fetch=1,fetchStep=9"             "$BAL checkout_prev=1 checkout_next=1"                              -- $P
  rcheck "bad speed = auto fmt$fmt"   "fetch=1,speed=21"                "$BAL checkout_prev=1 checkout_next=1"                              -- $P
  rcheck "no fetch, no checkouts fmt$fmt" "fetchStep=2,speed=2,resize=1,blur=0" "$BAL $FLAT checkouts=0 checkins=0"                       -- $P
  rcheck "threads fetchStep fmt$fmt"  "fetch=1,fetchStep=2"             "$BAL checkouts=$((2*TF)) checkins=$((2*TF)) checkout_prev=$TF checkout_next=$TF" -- $P --threads=$T --frames=$F --expect-offset=2002
  # resize=1: neighbours of another size are scaled; three strips with the right pictures.
  for sz in smaller larger; do
    rcheck "resize $sz fmt$fmt"       "debugView=triptych,resize=1"     "$BAL checkouts=2 checkins=2 first_frame_samples=100,110,120,255;10,20,30,255;200,210,220,255" -- $P --neighbour=$sz
    rcheck "resize $sz diff fmt$fmt"  "debugView=diff,resize=1"         "$BAL checkouts=3 checkins=3 first_frame_samples=0,0,0,255;0,0,0,255;0,0,0,255" -- $P --neighbour=$sz
    rcheck "resize $sz previous fmt$fmt" "debugView=previous,resize=1"  "$BAL checkouts=2 checkins=2 first_frame_samples=100,110,120,255;100,110,120,255;100,110,120,255" -- $P --neighbour=$sz
    rcheck "threads resize $sz fmt$fmt" "debugView=triptych,resize=1"   "$BAL render_frames=$TF checkouts=$((2*TF)) checkins=$((2*TF)) first_frame_samples=100,110,120,255;10,20,30,255;200,210,220,255" -- $P --neighbour=$sz --threads=$T --frames=$F
    lcheck "resize $sz drawn fmt$fmt" "debugView=triptych,resize=1"     0 -- $P --neighbour=$sz
    lcheck "no resize $sz not drawn fmt$fmt" "debugView=triptych"       1 -- $P --neighbour=$sz
    lcheck "resize=0 $sz not drawn fmt$fmt"  "debugView=triptych,resize=0" 1 -- $P --neighbour=$sz
  done
  rcheck "resize absent neighbour fmt$fmt" "debugView=triptych,resize=1" "$BAL checkouts=2 checkins=2"                                    -- $P --neighbour=null
done
# Extra per-frame log fields, GLOBAL_SETDOWN line. gcheck <label> <settings> <regex> <expected count> -- <host args...>
do_gcheck() {
  local label="$1" st="$2" re="$3" want="$4"; shift 5
  local o c; o="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS="$st" "$HOST" "$BUNDLE" "$@" 2>&1)" || die "[$label] fake host failed: $o"
  [[ "$(val done "$o")" == 1 ]] || die "[$label] fake host did not finish: $o"
  c="$(print -r -- "$o" | grep -Ec -- "$re")"
  [[ "$c" == "$want" ]] || die "[$label] /$re/ matched $c lines, expected $want. Settings '$st', args: $*. Output: $o"
  n=$((n+1))
}
gcheck "log: asked times"      "fetch=1,log=1,fetchStep=2"  'frame proc .* ask prev -2002 next 2002 ' 1 -- PrMr --render --expect-offset=2002
gcheck "log: asked times x speed" "fetch=1,log=1,speed=2"   'frame proc .* ask prev -2002 next 2002 ' 1 -- PrMr --render --expect-offset=2002
gcheck "log: not fetched"      "log=1"                      'frame proc .* ask none ' 1 -- PrMr --render
gcheck "log: quality"          "log=1"                      'frame proc .* quality 0 ' 1 -- PrMr --render
gcheck "log: main thread flag" "log=1"                      'frame proc .* main 0 ' 1 -- PrMr --render
gcheck "log: abort zero"       "log=1"                      'frame proc .* abort 0 ' 1 -- PrMr --render
gcheck "log: abort non-zero"   "log=1"                      'frame proc .* abort 1 ' 1 -- PrMr --render --abort=1
gcheck "log: sequence time"    "log=1"                      'frame proc .* seq 254016000000 ' 1 -- PrMr --render
gcheck "log: AE host has the fields too" "log=1"            'frame proc .* abort 0 main 0 ask none ' 1 -- FXTC --render
gcheck "log: one line per frame" "log=1,fetch=1"            'frame proc ' 6 -- PrMr --render --threads=2 --frames=3
gcheck "no frame lines with log=0" "fetch=1"                'frame proc ' 0 -- PrMr --render
gcheck "GLOBAL_SETDOWN logged with thread" "log=0"          'GLOBAL_SETDOWN tid [0-9]+ main 1' 1 -- PrMr
# PF_ABORT is only asked when logging (log=0 makes no host calls for it).
[[ "$(val abort_calls "$(rr "fetch=1" PrMr --render)")" == 0 ]] || die "log=0 must not call the abort callback"
[[ "$(val abort_calls "$(rr "fetch=1,log=1" PrMr --render)")" == 1 ]] || die "log=1 must call the abort callback once per frame"
n=$((n+2))

# ---- the blur path ----
# scheck <label> <settings> "<ENV=value ...>" "<expected key=value list>" -- <host args...>   (stand-in bridge)
do_scheck() {
  local label="$1" st="$2" envs="$3" want="$4"; shift 5
  local o; o="$(env FMB_SETTINGS="$st" ${=envs} "$HOST" "$STUB" "$@" 2>&1)" || die "[$label] fake host failed: $o"
  [[ "$(val done "$o")" == 1 ]] || die "[$label] fake host did not finish: $o"
  local kv
  for kv in ${=want}; do
    [[ "$(val "${kv%%=*}" "$o")" == "${kv#*=}" ]] || die "[$label] ${kv%%=*} is '$(val "${kv%%=*}" "$o")', expected '${kv#*=}'. Settings '$st', env '$envs', args: $*"
  done
  n=$((n+1))
}
# sgcheck <label> <settings> "<ENV=value ...>" <regex> <expected count> -- <host args...>   (stand-in bridge, log lines)
do_sgcheck() {
  local label="$1" st="$2" envs="$3" re="$4" want="$5"; shift 6
  local o c; o="$(env OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS="$st" ${=envs} "$HOST" "$STUB" "$@" 2>&1)" || die "[$label] fake host failed: $o"
  [[ "$(val done "$o")" == 1 ]] || die "[$label] fake host did not finish: $o"
  c="$(print -r -- "$o" | grep -Ec -- "$re")"
  [[ "$c" == "$want" ]] || die "[$label] /$re/ matched $c lines, expected $want. Settings '$st', env '$envs', args: $*. Output: $o"
  n=$((n+1))
}
# ordercheck <label> <settings> "<ENV=value ...>" <expected sequence of one frame> <frames> -- <host args...>
# Runs with --trace-checkouts and compares the stub:/host: lines on stderr, in order, with the sequence repeated per frame.
do_ordercheck() {
  local label="$1" st="$2" envs="$3" per="$4" frames="$5"; shift 6
  local o seq want i; o="$(env FMB_SETTINGS="$st" ${=envs} "$HOST" "$STUB" "$@" --trace-checkouts 2>&1)" || die "[$label] fake host failed: $o"
  [[ "$(val done "$o")" == 1 ]] || die "[$label] fake host did not finish: $o"
  seq="$(print -r -- "$o" | grep -E '^(stub|host): ' | sed -e 's/^stub: /s:/' -e 's/^host: /h:/' | tr '\n' ',')"
  want=""; for i in {1..$frames}; do want+="$per,"; done
  [[ "$seq" == "$want" ]] || die "[$label] call order is '$seq', expected '$want'. Settings '$st', env '$envs', args: $*"
  n=$((n+1))
}
BLUR="render_errors=0 bad_checkouts=0 outstanding=0 guard_violations=0 padding_violations=0"
STUBSAMPLE8="first_frame_samples=66,66,66,66;66,66,66,66;66,66,66,66"
for fmt in 8 32; do
  P=(PrMr --render --format=$fmt --amount=1.5)
  scheck "blur basic fmt$fmt"        "" "" "$BLUR render_frames=1 checkouts=2 checkins=2 checkout_prev=1 checkout_next=1 stub_calls=1 stub_with_prev=1 stub_with_next=1 stub_amount_milli=1500 stub_on_main=0 output_equals_input_frames=0 $STUBSAMPLE8 stub_note_calls=1 stub_note_time=0 stub_note_step=1001 stub_admits=1 stub_leaves=1 stub_admit_refused=0 stub_admit_on_main=0" -- $P
  scheck "blur clip times fmt$fmt"   "" "" "$BLUR stub_note_time=5005 stub_note_step=1001" -- $P --start-frame=5
  scheck "amount above 2 fmt$fmt"    "" "" "$BLUR stub_calls=1 stub_amount_milli=2000" -- PrMr --render --format=$fmt --amount=3
  scheck "amount 0 fmt$fmt"          "" "" "$BLUR $FLAT checkouts=0 checkins=0 stub_calls=0 util_calls=0 stub_note_calls=0" -- PrMr --render --format=$fmt --amount=0
  scheck "amount 0.004 fmt$fmt"      "" "" "$BLUR $FLAT checkouts=0 checkins=0 stub_calls=0 util_calls=0" -- PrMr --render --format=$fmt --amount=0.004
  scheck "amount 0.005 fmt$fmt"      "" "" "$BLUR checkouts=2 stub_calls=1" -- PrMr --render --format=$fmt --amount=0.005
  scheck "blur=0 fmt$fmt"            "blur=0" "" "$BLUR $FLAT checkouts=0 checkins=0 stub_calls=0 util_calls=0" -- $P
  scheck "debug view, no blur fmt$fmt" "debugView=triptych" "" "$BLUR checkouts=2 checkins=2 stub_calls=0" -- $P
  scheck "fetch=1, no blur fmt$fmt"  "fetch=1" "" "$BLUR $FLAT checkouts=2 checkins=2 stub_calls=0" -- $P
  # Neighbour distance and amount follow the speed (forced, else clip speed, else the clip times, else 1).
  scheck "speed=2 fmt$fmt"           "speed=2" "FMBSTUB_NOTE=5" "$BLUR checkout_prev=1 checkout_next=1 stub_calls=1 stub_amount_milli=1500 stub_note_calls=0" -- $P --expect-offset=2002
  scheck "speed=1.5 fmt$fmt"         "speed=1.5" "" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=1125" -- $P --expect-offset=2002
  scheck "speed=0.62 fmt$fmt"        "speed=0.62" "" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=930" -- $P --expect-offset=1001
  scheck "speed=20 fmt$fmt"          "speed=20" "" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=1500" -- $P --expect-offset=8008
  scheck "forced beats clip fmt$fmt" "speed=3" "FMBSTUB_NOTE=5" "$BLUR checkout_prev=1 checkout_next=1 stub_note_calls=0" -- $P --expect-offset=3003 --clip-speed=2
  scheck "clip speed 2 fmt$fmt"      "" "FMBSTUB_NOTE=5" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=1500 stub_note_calls=0" -- $P --expect-offset=2002 --clip-speed=2
  scheck "clip speed -2 fmt$fmt"     "" "" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=1500" -- $P --expect-offset=2002 --clip-speed=-2
  scheck "clip speed 1.0005 -> times fmt$fmt" "" "FMBSTUB_NOTE=3" "$BLUR checkout_prev=1 checkout_next=1 stub_note_calls=1" -- $P --expect-offset=3003 --clip-speed=1.0005
  scheck "times 0.62 fmt$fmt"        "" "FMBSTUB_NOTE=0.62" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=930" -- $P --expect-offset=1001
  scheck "times unknown = 1 fmt$fmt" "" "FMBSTUB_NOTE=0" "$BLUR checkout_prev=1 checkout_next=1 stub_amount_milli=1500" -- $P --expect-offset=1001
  # Neighbours that are missing or unusable.
  for nb in error null; do
    scheck "$nb neighbours fmt$fmt"  "" "" "$BLUR checkouts=2 checkins=2 stub_calls=1 stub_with_prev=0 stub_with_next=0 output_equals_input_frames=0 $STUBSAMPLE8" -- $P --neighbour=$nb
  done
  scheck "prev missing fmt$fmt"      "" "" "$BLUR checkouts=2 checkins=2 stub_calls=1 stub_with_prev=0 stub_with_next=1" -- $P --null-prev
  scheck "next missing fmt$fmt"      "" "" "$BLUR checkouts=2 checkins=2 stub_calls=1 stub_with_prev=1 stub_with_next=0" -- $P --null-next
  for nb in smaller larger; do
    scheck "$nb neighbours fmt$fmt"  "" "" "$BLUR $FLAT checkouts=1 checkins=1 checkout_next=0 stub_calls=0" -- $P --neighbour=$nb
  done
  # Output one row and one column smaller: pass-through of the overlap, nothing outside the output.
  scheck "output smaller fmt$fmt"    "" "" "$BLUR $FLAT checkouts=0 checkins=0 stub_calls=0" -- $P --out-smaller
  scheck "output smaller negrb fmt$fmt" "" "" "$BLUR $FLAT checkouts=0 checkins=0 stub_calls=0" -- $P --out-smaller --negrb
  scheck "negative row bytes fmt$fmt" "" "" "$BLUR render_frames=1 checkouts=2 checkins=2 stub_calls=1 $STUBSAMPLE8" -- $P --negrb
  # The host wants the render to stop: its value comes back, check-ins balanced, output not written.
  scheck "abort fmt$fmt"             "" "" "render_errors=1 first_render_err=1 bad_checkouts=0 outstanding=0 checkouts=2 checkins=2 stub_calls=0 output_untouched_frames=1" -- $P --abort=1
  # No instance id (Utility Suite refused, or the call fails), another host, no usable time step.
  scheck "instance id fails fmt$fmt" "" "" "$BLUR $FLAT checkouts=0 stub_calls=0" -- $P --instance-fail
  scheck "no utility suite v9 fmt$fmt" "" "" "$BLUR $FLAT checkouts=0 stub_calls=0" -- $P refuse9
  scheck "time step 0 fmt$fmt"       "" "" "$BLUR $FLAT checkouts=0 stub_calls=0" -- $P --time-step=0
  scheck "time scale 0 fmt$fmt"      "" "" "$BLUR $FLAT checkouts=0 stub_calls=0" -- $P --time-scale=0
  # Bridge answers: every status ends in the untouched picture and no error for the host.
  for st in 1 -1 -2 -3; do
    scheck "bridge status $st fmt$fmt" "" "FMBSTUB_STATUS=$st" "$BLUR $FLAT checkouts=2 checkins=2 stub_calls=1 stub_passed=1" -- $P
    scheck "bridge status $st threads fmt$fmt" "" "FMBSTUB_STATUS=$st" "$BLUR render_frames=$TF output_equals_input_frames=$TF stub_calls=$TF stub_passed=$TF checkouts=$((2*TF)) checkins=$((2*TF))" -- $P --threads=$T --frames=$F
    sgcheck "bridge status $st logged once fmt$fmt" "" "FMBSTUB_STATUS=$st" "blur not done, status $st " 1 -- $P --threads=$T --frames=$F
  done
  scheck "threads, stand-in fmt$fmt" "" "" "$BLUR render_frames=$TF checkouts=$((2*TF)) checkins=$((2*TF)) stub_calls=$TF stub_with_prev=$TF stub_with_next=$TF stub_admits=$TF stub_leaves=$TF" -- $P --threads=$T --frames=$F
done
# Another host (After Effects id, ARGB worlds): never blurred.
scheck "FXTC is not blurred"    "" "" "$BLUR $FLAT checkouts=0 stub_calls=0" -- FXTC --render --amount=1.5
# The log: one line per kind, the rule for Transform, the counters.
sgcheck "log: neighbour size rule" "" "" 'put Fast Motion Blur above Transform' 1 -- PrMr --render --amount=1.5 --neighbour=smaller --threads=$T --frames=$F
sgcheck "log: neighbour size rule (larger)" "" "" 'put Fast Motion Blur above Transform' 1 -- PrMr --render --amount=1.5 --neighbour=larger
sgcheck "log: no instance id once" "" "" 'filter instance id is not available' 1 -- PrMr --render --amount=1.5 --instance-fail --threads=$T --frames=$F
sgcheck "log: layout once" "" "" 'blur skipped: input' 1 -- PrMr --render --amount=1.5 --out-smaller --threads=$T --frames=$F
sgcheck "log: nothing when all is well" "" "" 'blur not done|blur skipped' 0 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "log: passed-through counter at GLOBAL_SETDOWN" "" "FMBSTUB_STATUS=-3" 'blur frames passed through: effect 5 of 5, bridge 5' 1 -- PrMr --render --amount=1.5 --frames=5 --setdown-after
sgcheck "log: counter every 1000 frames" "" "FMBSTUB_STATUS=-3" 'blur: [0-9]+ frames so far' 2 -- PrMr --render --amount=1.5 --frames=2000
sgcheck "log: counter 1000" "" "FMBSTUB_STATUS=-3" 'blur: 1000 frames so far, 1000 passed through' 1 -- PrMr --render --amount=1.5 --frames=2000
sgcheck "log: no counter line under 1000" "" "FMBSTUB_STATUS=-3" 'blur: [0-9]+ frames so far' 0 -- PrMr --render --amount=1.5 --frames=999
sgcheck "log: frame line, default speed" "log=1" "" 'frame blur speed 1 \(default\) steps 1 amount 1.5 -> 1.5 status 0 bridge [0-9]+\.[0-9]{3} ms \| admit [0-9.]+ lock [0-9.]+ held [0-9.]+ in [0-9.]+ flowP [0-9.]+ flowN [0-9.]+ smear [0-9.]+ out [0-9.]+ flows [0-9]+\+[0-9]+' 1 -- PrMr --render --amount=1.5
sgcheck "log: frame line, forced speed" "log=1,speed=2" "" 'frame blur speed 2 \(forced\) steps 2 amount 1.5 -> 1.5 status 0' 1 -- PrMr --render --amount=1.5 --expect-offset=2002
sgcheck "log: frame line, clip speed" "log=1" "" 'frame blur speed 1.5 \(clip\) steps 2 amount 1.5 -> 1.125 status 0' 1 -- PrMr --render --amount=1.5 --clip-speed=1.5 --expect-offset=2002
sgcheck "log: frame line, times" "log=1" "FMBSTUB_NOTE=0.62" 'frame blur speed 0.62 \(times\) steps 1 amount 1.5 -> 0.93 status 0' 1 -- PrMr --render --amount=1.5
sgcheck "log: frame line, bridge status" "log=1" "FMBSTUB_STATUS=-3" 'frame blur .* status -3 ' 1 -- PrMr --render --amount=1.5
sgcheck "log: no frame lines with log=0" "" "" 'frame blur' 0 -- PrMr --render --amount=1.5
# The admission ticket comes before the neighbour checkouts and is given back after the check-ins.
ADMIT_SEQ="s:admit,h:checkout,h:checkout,h:checkin,h:checkin,s:leave"
ordercheck "admission order" "" "" "$ADMIT_SEQ" 1 -- PrMr --render --amount=1.5
ordercheck "admission order, 3 frames" "" "" "$ADMIT_SEQ" 3 -- PrMr --render --amount=1.5 --frames=3
ordercheck "admission order, 32 bit" "" "" "$ADMIT_SEQ" 1 -- PrMr --render --format=32 --amount=1.5
ordercheck "admission order, bridge pass-through status" "" "FMBSTUB_STATUS=-3" "$ADMIT_SEQ" 2 -- PrMr --render --amount=1.5 --frames=2
ordercheck "abort after admit" "" "" "$ADMIT_SEQ" 1 -- PrMr --render --amount=1.5 --abort=1
scheck "abort after admit: interrupt returned" "" "" "render_errors=1 first_render_err=1 bad_checkouts=0 outstanding=0 checkouts=2 checkins=2 stub_calls=0 stub_admits=1 stub_leaves=1 output_untouched_frames=1" -- PrMr --render --amount=1.5 --abort=1
ordercheck "size rule: gate, one checkout, leave" "" "" "s:admit,h:checkout,h:checkin,s:leave" 1 -- PrMr --render --amount=1.5 --neighbour=smaller
scheck "admission refused: no checkout" "" "FMBSTUB_ADMIT=0" "$BLUR $FLAT checkouts=0 checkins=0 stub_calls=0 stub_admits=0 stub_admit_refused=1 stub_leaves=0" -- PrMr --render --amount=1.5
scheck "admission refused, threads" "" "FMBSTUB_ADMIT=0" "$BLUR render_frames=$TF output_equals_input_frames=$TF checkouts=0 checkins=0 stub_calls=0 stub_admit_refused=$TF stub_leaves=0" -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "admission refused: logged once" "" "FMBSTUB_ADMIT=0" 'waited too long for a turn' 1 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
# "Always blur": a wait that ran out the limit is blurred anyway, without a slot.
scheck "admission wait ran out: blurred without a slot" "" "FMBSTUB_ADMIT=timeout" "$BLUR render_frames=1 checkouts=2 checkins=2 stub_calls=1 stub_admit_refused=0 stub_admit_no_slot=1 stub_leaves=0" -- PrMr --render --amount=1.5
scheck "admission wait ran out, threads" "" "FMBSTUB_ADMIT=timeout" "$BLUR render_frames=$TF checkouts=$((2*TF)) checkins=$((2*TF)) stub_calls=$TF stub_admit_refused=0 stub_admit_no_slot=$TF stub_leaves=0" -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "admission wait ran out: logged once, new sentence" "" "FMBSTUB_ADMIT=timeout" 'blur continues without a turn: waited too long; memory limit not applied to this frame' 1 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "admission wait ran out: not the pass-through sentence" "" "FMBSTUB_ADMIT=timeout" 'passing the picture through' 0 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "admission refused: pass-through sentence kept" "" "FMBSTUB_ADMIT=0" 'blur skipped: waited too long for a turn; passing the picture through' 1 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "admission accepted: no new sentence" "" "" 'blur continues without a turn' 0 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "admission accepted: not logged" "" "" 'waited too long for a turn' 0 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
# The turns by memory are logged once per process start; the neighbour counters are
# always on (counting only, nothing about the picture changes).
sgcheck "log: admission turns, stand-in default" "" "" 'admission turns 4 per frame size, chosen from 16 GB of memory' 2 -- PrMr --render --amount=1.5
sgcheck "log: admission turns, 48 GB" "" "FMBSTUB_SLOTS=16 FMBSTUB_MEM_GB=48" 'admission turns 16 per frame size, chosen from 48 GB of memory' 2 -- PrMr --render --amount=1.5
sgcheck "log: admission turns, 32 GB" "" "FMBSTUB_SLOTS=8 FMBSTUB_MEM_GB=32" 'admission turns 8 per frame size, chosen from 32 GB of memory' 2 -- PrMr --render --amount=1.5
ABS_P='neighbour absent: previous frame \(null data, PF_Err 0, data null\)'
ABS_N='neighbour absent: next frame \(null data, PF_Err 0, data null\)'
ABS_B='neighbour absent: both frames'
sgcheck "neighbours: absent previous, first logged once" "" "" "$ABS_P" 1 -- PrMr --render --amount=1.5 --null-prev --threads=$T --frames=$F
sgcheck "neighbours: absent previous, no next line" "" "" "$ABS_N|$ABS_B" 0 -- PrMr --render --amount=1.5 --null-prev --threads=$T --frames=$F
sgcheck "neighbours: absent previous, counts" "" "" "effect [0-9]+ of [1-9][0-9]*, bridge [0-9]+, neighbours absent: previous $TF, next 0, both 0;" 1 -- PrMr --render --amount=1.5 --null-prev --threads=$T --frames=$F --setdown-after
sgcheck "neighbours: absent next, first logged once" "" "" "$ABS_N" 1 -- PrMr --render --amount=1.5 --null-next --threads=$T --frames=$F
sgcheck "neighbours: absent next, no previous line" "" "" "$ABS_P|$ABS_B" 0 -- PrMr --render --amount=1.5 --null-next --threads=$T --frames=$F
sgcheck "neighbours: absent next, counts" "" "" "effect [0-9]+ of [1-9][0-9]*, bridge [0-9]+, neighbours absent: previous 0, next $TF, both 0;" 1 -- PrMr --render --amount=1.5 --null-next --threads=$T --frames=$F --setdown-after
sgcheck "neighbours: both absent, each line once" "" "" "$ABS_P|$ABS_N|$ABS_B" 3 -- PrMr --render --amount=1.5 --neighbour=null --threads=$T --frames=$F
sgcheck "neighbours: both absent, counts" "" "" "effect [0-9]+ of [1-9][0-9]*, bridge [0-9]+, neighbours absent: previous $TF, next $TF, both $TF;" 1 -- PrMr --render --amount=1.5 --neighbour=null --threads=$T --frames=$F --setdown-after
sgcheck "neighbours: error checkout, value and null data logged" "" "" 'neighbour absent: previous frame \(error, PF_Err [1-9][0-9]*, data null\)' 1 -- PrMr --render --amount=1.5 --neighbour=error --threads=$T --frames=$F
sgcheck "neighbours: error checkout, last error kept" "" "" 'last absent error: previous [1-9][0-9]*, next [1-9][0-9]*$' 1 -- PrMr --render --amount=1.5 --neighbour=error --frames=2 --setdown-after
sgcheck "neighbours: both present, nothing logged" "" "" 'neighbour absent' 0 -- PrMr --render --amount=1.5 --threads=$T --frames=$F
sgcheck "neighbours: both present, counts zero" "" "" 'effect [0-9]+ of [1-9][0-9]*, bridge [0-9]+, neighbours absent: previous 0, next 0, both 0; same picture as current: previous 0, next 0, both 0' 1 -- PrMr --render --amount=1.5 --frames=3 --setdown-after
sgcheck "neighbours: size rule is not counted" "" "" 'effect [0-9]+ of [1-9][0-9]*, bridge [0-9]+, neighbours absent: previous 0, next 0, both 0;' 1 -- PrMr --render --amount=1.5 --neighbour=smaller --frames=3 --setdown-after
sgcheck "neighbours: amount 0 is not counted" "" "" 'effect 0 of 0, bridge 0, neighbours absent: previous 0, next 0, both 0;' 2 -- PrMr --render --amount=0 --neighbour=null --frames=3 --setdown-after
sgcheck "neighbours: counts shown in the 1000 line" "" "FMBSTUB_STATUS=-3" 'blur: 1000 frames so far, 1000 passed through \(bridge counted 1000\), neighbours absent: previous 1000, next 0, both 0; same picture' 1 -- PrMr --render --amount=1.5 --frames=2000 --null-prev
sgcheck "neighbours: same-picture counts from the bridge, summary" "" "FMBSTUB_SAME=7,5,3" 'effect [0-9]+ of [1-9][0-9]*, bridge [0-9]+, neighbours absent: previous 0, next 0, both 0; same picture as current: previous 7, next 5, both 3' 1 -- PrMr --render --amount=1.5 --frames=2 --setdown-after
sgcheck "neighbours: frame line flags, none" "log=1" "" 'frame blur .* \| absent none same none$' 1 -- PrMr --render --amount=1.5
sgcheck "neighbours: frame line flags, previous absent" "log=1" "" 'frame blur .* \| absent prev same none$' 1 -- PrMr --render --amount=1.5 --null-prev
sgcheck "neighbours: frame line flags, next absent" "log=1" "" 'frame blur .* \| absent next same none$' 1 -- PrMr --render --amount=1.5 --null-next
sgcheck "neighbours: frame line flags, both absent" "log=1" "" 'frame blur .* \| absent both same none$' 1 -- PrMr --render --amount=1.5 --neighbour=null
sgcheck "neighbours: frame line flags, same picture previous" "log=1" "FMBSTUB_SAMEFLAG=1" 'frame blur .* \| absent none same prev$' 1 -- PrMr --render --amount=1.5
sgcheck "neighbours: frame line flags, same picture next" "log=1" "FMBSTUB_SAMEFLAG=2" 'frame blur .* \| absent none same next$' 1 -- PrMr --render --amount=1.5
sgcheck "neighbours: frame line flags, same picture both" "log=1" "FMBSTUB_SAMEFLAG=3" 'frame blur .* \| absent none same both$' 1 -- PrMr --render --amount=1.5
sgcheck "neighbours: nothing counted or logged with a size rule and log=0" "" "" 'frame blur|neighbour absent' 0 -- PrMr --render --amount=1.5 --neighbour=smaller
scheck "neighbours: absent neighbours still reach the bridge as NULL, picture unchanged" "" "" "$BLUR stub_calls=$TF stub_with_prev=0 stub_with_next=$TF checkouts=$((2*TF)) checkins=$((2*TF))" -- PrMr --render --amount=1.5 --null-prev --threads=$T --frames=$F
scheck "admission on the main thread is asked with 1" "" "" "$BLUR render_frames=3 stub_admits=3 stub_admit_on_main=1 stub_leaves=3" -- PrMr --render --amount=1.5 --frames=2 --main-frame
scheck "main-thread flag reaches the bridge as 1" "" "" "$BLUR render_frames=3 stub_calls=3 stub_on_main=1" -- PrMr --render --amount=1.5 --frames=2 --main-frame
scheck "worker threads pass the main-thread flag 0" "" "" "$BLUR render_frames=8 stub_calls=8 stub_on_main=0" -- PrMr --render --amount=1.5 --threads=4 --frames=2
scheck "SETDOWN reaches the bridge" "" "" "stub_shutdowns=2" -- PrMr --render --amount=1.5 --setdown-after
scheck "SETDOWN before any render" "" "" "stub_shutdowns=1 stub_calls=0" -- PrMr --render

# Real bridge: a panning textured clip. The effect's output must equal a reference that the host gets by calling
# the bridge itself (same pictures, same amount), differ from the input, and stay inside the output world.
# One frame size (448x256) in the whole process: engines of several sizes overlapping in one process hit a known
# VideoToolbox defect, which these checks stay clear of.

# The safety net (SizeRule): a clip whose neighbours have another size (Transform above the effect) stops asking for
# them after 8 frames, looks again at every 32nd, blurs again once the size is right, and warns in the Effect Controls panel.
Q=(PrMr --render --amount=1.5)
NET="$BLUR panel_errors=0 host_param_untouched=1 suites_live=0"
WARNRE='^panel_name=1:Put above Transform!$'
PLAINRE='^panel_name=1:Blur Amount$'
scheck "net: 8 looks, then none" "" "" "$NET checkouts=8 checkins=8 stub_admits=8 stub_calls=0 output_equals_input_frames=39" -- $Q --neighbour=smaller --frames=39
scheck "net: frame 40 looks again" "" "" "$NET checkouts=9 stub_admits=9" -- $Q --neighbour=smaller --frames=40
scheck "net: a 457-frame clip costs 22 checkouts, not 914" "" "" "$NET render_frames=457 output_equals_input_frames=457 checkouts=22 checkins=22" -- $Q --neighbour=larger --frames=457
scheck "net: right order again, every frame is blurred" "" "" "$NET render_frames=200 stub_calls=100 output_equals_input_frames=100" -- $Q --neighbour=larger --native-from=100 --frames=200
scheck "net: frames of the layer's own size are never skipped" "" "" "$NET checkouts=500 stub_admits=500" -- $Q --neighbour=larger --layer=48x24 --frames=500
scheck "net: layer size unknown, nothing is skipped" "" "" "$NET checkouts=100" -- $Q --neighbour=larger --layer=0x0 --frames=100
sgcheck "net: threads do not add looks" "" "" "^checkouts=[1-5][0-9]$" 1 -- $Q --neighbour=smaller --threads=8 --frames=100
ordercheck "net: the frame gives everything back" "" "" "s:admit,h:checkout,h:checkin,s:leave" 8 -- $Q --neighbour=smaller --frames=20
scheck "net: another size-changing effect: back within 32 frames" "" "" "$NET render_frames=200 stub_calls=97 output_equals_input_frames=103 checkouts=204" -- $Q --neighbour=larger --neighbour-until=100 --frames=200
scheck "net: 7 bad frames change nothing" "" "" "$NET stub_calls=93 checkouts=193" -- $Q --neighbour=smaller --neighbour-until=7 --frames=100
scheck "net: only the next frame differs" "" "" "$NET stub_calls=0 checkouts=16 checkout_next=8" -- $Q --neighbour=smaller --only-next --frames=30
scheck "net: threads" "" "" "$NET render_frames=800 output_equals_input_frames=800 stub_calls=0" -- $Q --neighbour=smaller --threads=8 --frames=100
scheck "net: a healthy clip is never touched" "" "" "$NET render_frames=500 stub_calls=500 checkouts=1000" -- $Q --frames=500
scheck "net: absent neighbours are no failure" "" "" "$NET stub_calls=100 checkouts=200" -- $Q --neighbour=null --frames=100
scheck "net: the panel cannot be changed, no crash" "" "" "$NET panel_updates=0 checkouts=8" -- $Q --neighbour=smaller --frames=20 --no-panel
scheck "net: not Premiere, the panel is left alone" "" "" "panel_errors=0 panel_updates=0 suites_live=0" -- FXTC --render --amount=1.5 --frames=2
sgcheck "net: the warning's words" "" "" "$WARNRE" 1 -- $Q --neighbour=smaller --frames=20
sgcheck "net: one bad frame is enough" "" "" "$WARNRE" 1 -- $Q --neighbour=larger --frames=1
sgcheck "net: a healthy clip keeps the slider's name" "" "" "$PLAINRE" 1 -- $Q --frames=20
sgcheck "net: the slider's name comes back" "" "" "$PLAINRE" 1 -- $Q --neighbour=smaller --neighbour-until=5 --frames=20
sgcheck "net: the name comes back after the order is fixed" "" "" "$PLAINRE" 1 -- $Q --neighbour=larger --native-from=100 --frames=101
sgcheck "net: counted in the summary" "" "" 'neighbours of another size: 8 seen, 12 skipped' 1 -- $Q --neighbour=smaller --frames=20 --setdown-after
sgcheck "net: skipped frames in the frame log" "log=1" "" 'frame skipped instance 7 ' 12 -- $Q --neighbour=smaller --frames=20
sync; (( JOBS > 3 )) && JOBS=3   # these use the media engine and the GPU
R="render_errors=0 bad_checkouts=0 outstanding=0 guard_violations=0 padding_violations=0"
for fmt in 8 32; do
  for neg in "" "--negrb"; do
    P=(PrMr --render --format=$fmt --size=448x256 --pan=6 --amount=1.5 --reference $neg)
    rcheck "real blur fmt$fmt $neg"        ""        "$R render_frames=3 blur_differs_from_input_frames=3 blur_equals_reference_frames=3 checkouts=6 checkins=6" -- $P --frames=3 --start-frame=2
    rcheck "real blur speed=2 fmt$fmt $neg" "speed=2" "$R render_frames=2 blur_differs_from_input_frames=2 blur_equals_reference_frames=2 checkout_prev=2 checkout_next=2" -- $P --frames=2 --start-frame=4 --expect-offset=2002 --ref-steps=2 --ref-amount=1.5
    rcheck "real blur speed=1.5 fmt$fmt $neg" "speed=1.5" "$R render_frames=2 blur_differs_from_input_frames=2 blur_equals_reference_frames=2" -- $P --frames=2 --start-frame=4 --expect-offset=2002 --ref-steps=2 --ref-amount=1.125
    rcheck "real blur clip speed 2 fmt$fmt $neg" "" "$R render_frames=2 blur_differs_from_input_frames=2 blur_equals_reference_frames=2" -- $P --frames=2 --start-frame=4 --expect-offset=2002 --ref-steps=2 --ref-amount=1.5 --clip-speed=2
    for nb in error null; do
      # No neighbours at all: the engine has nothing to smear; the picture must still equal the bridge's own answer.
      rcheck "real blur $nb neighbours fmt$fmt $neg" "" "$R render_frames=2 checkouts=4 checkins=4 blur_equals_reference_frames=2" -- $P --frames=2 --start-frame=3 --neighbour=$nb
    done
    for side in null-prev null-next; do
      rcheck "real blur $side fmt$fmt $neg" "" "$R render_frames=2 checkouts=4 checkins=4 blur_differs_from_input_frames=2 blur_equals_reference_frames=2" -- $P --frames=2 --start-frame=3 --$side
    done
    for nb in smaller larger; do
      rcheck "real $nb neighbours fmt$fmt $neg" "" "$R render_frames=2 output_equals_input_frames=2 checkouts=2 checkins=2" -- $P --frames=2 --start-frame=3 --neighbour=$nb
    done
    rcheck "real output smaller fmt$fmt $neg" "" "$R render_frames=2 output_equals_input_frames=2 checkouts=0" -- $P --frames=2 --out-smaller
    rcheck "real amount 0 fmt$fmt $neg"  "" "$R render_frames=2 output_equals_input_frames=2 checkouts=0 checkins=0" -- PrMr --render --format=$fmt --size=448x256 --pan=6 --amount=0 $neg --frames=2
    rcheck "real blur=0 fmt$fmt $neg"    "blur=0" "$R render_frames=2 output_equals_input_frames=2 checkouts=0 checkins=0" -- $P --frames=2
    rcheck "real abort fmt$fmt $neg"     "" "render_errors=2 first_render_err=1 bad_checkouts=0 outstanding=0 checkouts=4 checkins=4 output_untouched_frames=2 guard_violations=0 padding_violations=0" -- $P --frames=2 --abort=1
    rcheck "real no instance id fmt$fmt $neg" "" "$R render_frames=2 output_equals_input_frames=2 checkouts=0" -- $P --frames=2 --instance-fail
  done
  rcheck "real threads fmt$fmt" "" "$R render_frames=$TF blur_differs_from_input_frames=$TF blur_equals_reference_frames=$TF checkouts=$((2*TF)) checkins=$((2*TF))" -- PrMr --render --format=$fmt --size=448x256 --pan=6 --amount=1.5 --reference --negrb --threads=$T --frames=$F
done
# Eight threads, a hundred frames each (the concurrency check); no reference, only bounds, balance and a picture.
sync; JOBS=1
HT="${HEAVY_THREADS:-8}"; HF="${HEAVY_FRAMES:-100}"; HTF=$((HT*HF))
rcheck "real $HT threads x $HF frames" "" "$R render_frames=$HTF blur_differs_from_input_frames=$HTF checkouts=$((2*HTF)) checkins=$((2*HTF))" -- PrMr --render --format=32 --size=448x256 --pan=6 --amount=1.5 --negrb --threads=$HT --frames=$HF
sync
# Real-bridge pass-through counter: with no blur done, the bridge counts nothing; the effect says so in the log.
SGL="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS= "$HOST" "$BUNDLE" PrMr --render --size=448x256 --pan=6 --amount=1.5 --frames=3 --setdown-after 2>&1)" || die "fake host failed (real counter): $SGL"
print -r -- "$SGL" | grep -q 'blur frames passed through: effect 0 of 3, bridge 0' || die "real bridge: counter line missing or wrong. Got: $(print -r -- "$SGL" | grep 'passed through')"
n=$((n+1))
# The real bridge counts neighbours that carry the very same picture as the current frame (flat, so identical).
SGS="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS= "$HOST" "$BUNDLE" PrMr --render --size=448x256 --amount=1.5 --same-neighbours --frames=3 --setdown-after 2>&1)" || die "fake host failed (real same-picture): $SGS"
print -r -- "$SGS" | grep -q 'same picture as current: previous 3, next 3, both 3' || die "real bridge: same-picture counts wrong (3 identical frames). Got: $(print -r -- "$SGS" | grep 'passed through')"
SGD="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS=log=1 "$HOST" "$BUNDLE" PrMr --render --size=448x256 --amount=1.5 --same-neighbours --frames=1 2>&1)" || die "fake host failed (real same-picture flag): $SGD"
print -r -- "$SGD" | grep -Eq 'frame blur .* \| absent none same both$' || die "real bridge: frame line does not say that both neighbours had the same picture. Got: $(print -r -- "$SGD" | grep 'frame blur')"
SGO="$(OS_ACTIVITY_DT_MODE=1 FMB_SETTINGS= "$HOST" "$BUNDLE" PrMr --render --size=448x256 --amount=1.5 --frames=3 --setdown-after 2>&1)" || die "fake host failed (real different pictures): $SGO"
print -r -- "$SGO" | grep -q 'same picture as current: previous 0, next 0, both 0' || die "real bridge: same-picture counts not zero for different pictures. Got: $(print -r -- "$SGO" | grep 'passed through')"
n=$((n+3))

# Settings file next to the .plugin bundle; the variable wins, except inside Premiere hosts.
# "Inside Premiere" is simulated with --progname (setprogname in the fake host): the process itself
# never carries an Adobe name, so a crash cannot leave a report that looks like a Premiere one.
SF="$TOOLS_OUT/settings-file-test$SUFFIX"; rm -rf "$SF"; mkdir -p "$SF"
cp -R "$BUNDLE" "$SF/FastMotionBlur.plugin"
cp "$HOST" "$SF/check_bundle_host"
fileget() { local pn="$1" envv="$2" key="$3"; local o; local -a extra=()
  [[ "$pn" == "-" ]] || extra=(--progname="$pn")
  if [[ "$envv" == "-" ]]; then o="$(env -u FMB_SETTINGS "$SF/check_bundle_host" "$SF/FastMotionBlur.plugin" PrMr --render $extra 2>&1)"
  else o="$(FMB_SETTINGS="$envv" "$SF/check_bundle_host" "$SF/FastMotionBlur.plugin" PrMr --render $extra 2>&1)"; fi
  val "$key" "$o"; }
[[ "$(fileget - - checkouts)" == 0 ]] || die "no settings file: expected 0 checkouts"
print -r -- $'# comment\nfetch=1\nunknown=zzz\n' > "$SF/fmb-settings.txt"
[[ "$(fileget - - checkouts)" == 2 ]] || die "settings file fetch=1 was not read (dladdr folder)"
[[ "$(fileget - fetch=0 checkouts)" == 0 ]] || die "FMB_SETTINGS must win over the file in a test host"
for pn in PProHeadless "Adobe Premiere Pro 2026" "Adobe Media Encoder 2026"; do
  [[ "$(fileget "$pn" fetch=0 checkouts)" == 2 ]] || die "FMB_SETTINGS must be ignored when the host is $pn"
done
rm -f "$SF/fmb-settings.txt"
for pn in PProHeadless "Adobe Premiere Pro 2026" "Adobe Media Encoder 2026"; do
  [[ "$(fileget "$pn" fetch=1 checkouts)" == 0 ]] || die "FMB_SETTINGS=fetch=1 must be ignored when the host is $pn"
done
# A look-alike name is not a Premiere host: the variable still wins.
[[ "$(fileget PProHeadlessX fetch=1 checkouts)" == 2 ]] || die "FMB_SETTINGS must still win for a host named PProHeadlessX"
rm -rf "$SF"
n=$((n+10))

echo "render checks: $n passed"

echo "name:         $P_NAME   category: $P_CAT   match: $P_MATCH"
echo "version:      $P_VER   flags: $P_F1 / $P_F2   reserved: $P_RES   SDK: $P_SPEC"
echo "Premiere calls:"; calls "$OUT_PR" | sed 's/^/  /'
echo "Version 9 refused, last call:"; calls "$OUT_R9" | tail -1 | sed 's/^/  /'
echo "check_bundle: OK"
