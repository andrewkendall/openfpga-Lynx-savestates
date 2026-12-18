#!/bin/bash
# End-to-end save-state simulation of the Pocket Lynx core (see README.md here).
#   ./run.sh                     build, then run the main test sequence
#   ./run.sh race +RACE_ITERS=40 build, then run the save-point race test
#   NO_BUILD=1 ./run.sh race     reuse the last build (BUILD_ONLY=1 ./run.sh: build only)
# Each test runs in its own folder under build/, so several can run at once.
# Needs ghdl (with synthesis), verilator 5 and python3.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/../../src"
B="$HERE/build"
TEST="${1:-main}"
[ $# -gt 0 ] && shift
mkdir -p "$B"
if [ -z "${NO_BUILD:-}" ]; then
  "$HERE/build_lynxtop_verilog.sh" "$B" > "$B/ghdl.log" 2>&1 || { tail -30 "$B/ghdl.log"; exit 1; }
  python3 -I "$HERE/make_test_bios.py" "$B/test_bios.hex" > /dev/null
  SOURCES=(
    "$B/lynxtop.v"
    "$HERE/models/sim_stubs.sv"
    "$HERE/models/dcfifo_mixed_widths.v"
    "$SRC/apf/common.v"
    "$SRC/core/core_bridge_cmd.v"
    "$SRC/rtl/data_loader.sv"
    "$SRC/core/rgb2grayscale.sv"
    "$SRC/core/video_mixer.sv"
    "$SRC/core/save_state_controller.sv"
    "$SRC/core/core_top.sv"
    "$HERE/tb_core_top.sv"
  )
  verilator --binary --timing -j 0 -O2 --top-module tb -Mdir "$B/obj" -o tb_sim \
    -Wno-fatal -Wno-lint -Wno-style -Wno-MULTIDRIVEN -Wno-UNOPTFLAT -Wno-TIMESCALEMOD \
    --x-assign 0 --x-initial 0 \
    "${SOURCES[@]}" > "$B/verilator.log" 2>&1 || { grep -E '%Error' "$B/verilator.log" | head -40; exit 1; }
fi
[ -n "${BUILD_ONLY:-}" ] && exit 0
RUN="$B/run-$TEST${RUN_TAG:-}"
mkdir -p "$RUN"
cp "$B/test_bios.hex" "$RUN/"
cd "$RUN"
"$B/obj/tb_sim" "+TESTS=$TEST" "$@" | tee log.txt | grep -v '^- '
grep -q '==== PASS' log.txt
