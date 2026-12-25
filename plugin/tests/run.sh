#!/bin/zsh
# Host-free tests: compiles the tests with PixelCopy.cpp, Settings.cpp, Neighbours.cpp and SizeRule.cpp under ASan + UBSan and runs them.
# Output goes under out/ (git-ignored). No SDK needed.
set -euo pipefail
HERE="${0:A:h}"
ROOT="${HERE:h:h}"
OUT="$ROOT/out/plugin-tests"
mkdir -p "$OUT"
CXX=(xcrun clang++ -std=c++17 -O1 -g -arch arm64 -fsanitize=address,undefined -fno-sanitize-recover=undefined
  -fno-omit-frame-pointer -Wall -Wextra -I"$ROOT/plugin/src")
"${CXX[@]}" "$HERE/pixelcopy_tests.cpp" "$ROOT/plugin/src/PixelCopy.cpp" -o "$OUT/pixelcopy_tests"
"${CXX[@]}" "$HERE/settings_tests.cpp" "$ROOT/plugin/src/Settings.cpp" "$ROOT/plugin/src/PixelCopy.cpp" -o "$OUT/settings_tests"
"${CXX[@]}" "$HERE/neighbours_tests.cpp" "$ROOT/plugin/src/Neighbours.cpp" -o "$OUT/neighbours_tests"
"${CXX[@]}" "$HERE/sizerule_tests.cpp" "$ROOT/plugin/src/SizeRule.cpp" -o "$OUT/sizerule_tests"
"$OUT/pixelcopy_tests"
"$OUT/settings_tests"
"$OUT/neighbours_tests"
"$OUT/sizerule_tests"
