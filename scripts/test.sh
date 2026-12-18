#!/usr/bin/env bash
#
# Save-state regression: boots the real core_top.sv with the Lynx RTL in simulation,
# creates and loads Memories through a model of the Pocket's APF bridge, and checks
# every round trip (see research/savestate-sim/README.md).
#
# Requires GHDL (with synthesis), Verilator 5 and python3.
#
set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SIM="$REPO_DIR/research/savestate-sim"

"$SIM/run.sh" main
# wake from sleep: a fresh simulator process boots and loads a state saved by the main run
NO_BUILD=1 "$SIM/run.sh" repro "+BLOB=$SIM/build/run-main/blobA.hex"
NO_BUILD=1 "$SIM/run.sh" race "+RACE_ITERS=${RACE_ITERS:-40}"
