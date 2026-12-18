#!/usr/bin/env bash
#
# Build the Atari Lynx (Save States) Pocket core, reverse the bitstream, and assemble
# an installable SD-card package under dist/.
#
# Requires Intel Quartus Prime Lite 23.1 (target device 5CEBA4F23C8, Cyclone V) with
# `quartus_sh` on PATH, plus python3. Quartus runs on Windows or Linux x86-64 only --
# it does NOT run on macOS (use the GitHub Actions build instead).
#
# Usage:  scripts/build.sh
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/src"
PKG_NAME="openfpga-Lynx-savestates"
CORE_DIR="Cores/andrewkendall.Lynx"

echo "==> Compiling (Quartus)"
( cd "$SRC" && quartus_sh --flow compile ap_core )
python3 "$ROOT/scripts/quartus_report.py" "$SRC/output_files" ap_core --fail-on-violation

echo "==> Packaging dist/$PKG_NAME"
rm -rf "$ROOT/dist/$PKG_NAME"
mkdir -p "$ROOT/dist"
cp -R "$ROOT/pkg/lynx" "$ROOT/dist/$PKG_NAME"
python3 "$ROOT/scripts/reverse_bitstream.py" "$SRC/output_files/ap_core.rbf" \
  "$ROOT/dist/$PKG_NAME/$CORE_DIR/lynx.rbf_r"
rm -f "$ROOT/dist/$PKG_NAME.zip"
( cd "$ROOT/dist/$PKG_NAME" && zip -r -q "../$PKG_NAME.zip" Assets Cores Platforms )

echo "==> Done."
echo "    Package : dist/$PKG_NAME/  (copy Assets/ Cores/ Platforms/ to the SD card root)"
echo "    Zip     : dist/$PKG_NAME.zip  (extract onto the SD card root)"
echo "    Remember: place lynxboot.img in /Assets/lynx/common."
