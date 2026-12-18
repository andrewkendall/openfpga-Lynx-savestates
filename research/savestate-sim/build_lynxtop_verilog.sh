#!/bin/bash
# Converts the Lynx core (LynxTop, VHDL) into a single Verilog netlist with GHDL so it can be
# simulated in Verilator alongside the SystemVerilog Pocket glue. Simulation-only:
#  - dpram.vhd (Altera altsyncram) is replaced by dpram_sim.vhd (same ports and read timing)
#  - two integer port-range mismatches Quartus tolerates but GHDL synthesis rejects are widened
#    in the throwaway copies (fpsoverlay/overlay pixel coordinates, statemanager savestate_number)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RTL="$HERE/../../src/rtl"
OUT="${1:-$HERE/build}"
rm -rf "$OUT/vhdl" && mkdir -p "$OUT/vhdl"
cp "$RTL"/*.vhd "$OUT/vhdl/"
rm "$OUT/vhdl/dpram.vhd"
cp "$HERE/dpram_sim.vhd" "$OUT/vhdl/dpram.vhd"
sed -i.bak -e 's/integer range 0 to 2047;/integer range 0 to 159;/' -e 's/integer range 0 to 1023;/integer range 0 to 101;/' "$OUT/vhdl/overlay.vhd"
sed -i.bak -E 's/(savestate_number[[:space:]]*:[[:space:]]*in[[:space:]]+integer)[[:space:]]*;/\1 range 0 to 3;/' "$OUT/vhdl/statemanager.vhd"
cd "$OUT/vhdl"
FILES=(registerpackage.vhd bus_savestates.vhd reg_savestates.vhd export.vhd reg_mikey.vhd reg_suzy.vhd SyncRamDual.vhd SyncFifoFallThrough.vhd dummyregs.vhd cart.vhd timer_module.vhd timer.vhd display_dma.vhd lynx_cheats.vhd lynxboot.vhd dpram.vhd memorymux.vhd cpu.vhd math.vhd joypad.vhd serial.vhd gpu.vhd sound_module.vhd sound.vhd overlay.vhd fpsoverlay.vhd header.vhd savestates.vhd statemanager.vhd lynxTop.vhd)
GHDLFLAGS=(--std=08 -frelaxed -Wno-shared -Wno-hide -Wno-others -Wno-binding)
for f in "${FILES[@]}"; do ghdl -a "${GHDLFLAGS[@]}" "$f"; done
ghdl --synth "${GHDLFLAGS[@]}" --out=verilog LynxTop > "$OUT/lynxtop.v"
echo "wrote $OUT/lynxtop.v ($(wc -l < "$OUT/lynxtop.v") lines)"
