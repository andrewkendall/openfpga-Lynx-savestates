# openfpga-Lynx-savestates

**An Atari Lynx core for the Analogue Pocket with save states (Memories) and Sleep/Wake.**

This is a fork of [budude2's openfpga-AtariLynx](https://github.com/budude2/openfpga-AtariLynx)
(itself a port of Robert Peip's [MiSTer Atari Lynx](https://github.com/MiSTer-devel/AtariLynx_MiSTer)
core) that finishes the feature the original port listed as *in progress*: **Save States and
Sleep**. The MiSTer core's save-state engine was already inside the Pocket port but was never
connected to the Pocket; this fork connects it to the Pocket's Memories system.

## Status

| Feature | Status |
|---|---|
| **Memories** — create and load save states from the Pocket menu | 🔬 Passes the full-core save-state simulation (`scripts/test.sh`); awaiting hardware test |
| **Sleep / Wake** — resume exactly where you left off | 🔬 Simulated as a cold reload of core + game followed by a load; awaiting hardware test |
| Everything else from budude2's port | Unchanged |

## How it works

- The MiSTer engine (`src/rtl/savestates.vhd`) stops the Lynx at an idle point and moves the whole
  machine — CPU, Mikey and Suzy, timers, sound, display DMA, the 512-byte register file and the
  64 KB RAM — over its save-state bus: 8,320 64-bit words, **66,560 bytes**.
- `src/core/save_state_controller.sv` (new) keeps one complete state in block RAM, addressed the
  way the engine addresses it, and answers the Pocket's save-state commands (APF `0x00A0` /
  `0x00A4`). The Pocket copies the state to or from the SD card through the bridge window at
  `0x40000000`; reads follow the APF rule that bridge reads are buffered by one word.
- Saves **and loads** happen at a clean idle point of the Lynx (`src/rtl/lynxTop.vhd`,
  `savestates.vhd`; a load waits at most 65 ms for one, so a hung game can still be loaded over):
  - a pending save or load keeps the Lynx running until it reaches that point, even while the
    Pocket menu has the game paused (otherwise a Memory created from the menu never finishes);
  - the clock enable is held the instant the point is reached (otherwise one more CPU step could
    slip through, leaving the saved program counter a byte ahead and the loaded game crashing);
  - a load no longer freezes the Lynx in the middle of a memory access — a stale access could
    otherwise derail the restored game. Resets also clear any access still in flight.
- A little more live state is kept: a timer control write still in its pipeline, a timer
  interrupt in flight, the turbo phase, and a sprite list armed but not yet started.
- Every state is stamped with a format marker. A load is refused — and the game keeps running —
  if the file was not fully uploaded, does not carry this core's marker, or is not a Lynx state.
- On the SD card the state has the byte order of a MiSTer Lynx `.ss` save state.

## Required: your own ROMs (not distributed here)

All copyrighted; supply your own dumps:

- **`lynxboot.img`** — the Atari Lynx boot ROM, 512 bytes, in `/Assets/lynx/common`.
- Your **Lynx games** — `.lnx` (with header) or `.lyx` (headerless).

## Usage (once built)

1. Copy `Assets`, `Cores` and `Platforms` from the built package to the SD-card root.
   (On macOS, Finder *replaces* folders instead of merging them — merge manually.) It installs
   as `Cores/andrewkendall.Lynx`, shown in the Pocket menu as **Atari Lynx (Save States)**.
   It can sit next to budude2's `budude2.Lynx`; choose this core for Lynx games.
2. Put `lynxboot.img` in `/Assets/lynx/common`.
3. Load a Lynx game.
   - **Save:** open the Pocket menu while the game runs and create a Memory.
   - **Load:** pick the Memory from the Pocket's Memories.
   - **Sleep:** press the power button; on wake the game continues where it was.
4. Memories are stored per core under `/Memories/.../andrewkendall.Lynx`.

### Core settings (unchanged from budude2's port)

- Fast Forward
- CPU GPU Turbo
- Orientation: rotate video by 90
- 240p mode: doubled resolution, mainly for CRT output (rotation does not work in this mode)
- Flickerblend: 2 or 3 frames blending like the real Lynx screen

### Refresh rate

The Lynx uses custom refresh rates from ~50 Hz up to ~79 Hz, and some games switch between
modes. To compensate you can:

- live with tearing,
- **Buffer video**: triple buffering for a clean image, with more lag,
- **Sync core to 60Hz**: run the core at exactly the 60 Hz output rate, whatever its internal speed.

## Building

The Pocket bitstream is **not committed** — build it with Intel Quartus Prime Lite 23.1
(target device `5CEBA4F23C8`, Cyclone V).

- Cloud: push to GitHub — [`.github/workflows/build.yml`](.github/workflows/build.yml) compiles it
  with a pinned Quartus 23.1 image, prints timing and resource use in the job summary, and uploads
  an installable package (`openfpga-Lynx-savestates`). No local toolchain needed.
- Local: `scripts/build.sh` (Quartus on Linux or Windows), which writes `dist/openfpga-Lynx-savestates/`.

Run `scripts/test.sh` for the save-state regression (requires GHDL and Verilator 5). It boots
the real `core_top.sv` with the Lynx RTL in simulation, runs a test program, and creates and loads
Memories through a model of the Pocket's bridge: save → load → save round trips must match byte for
byte (paused in the menu, after a cold reboot, in turbo mode), and a game loaded while running must
carry on exactly where its state left it; corrupted, truncated and
foreign states must be refused without disturbing the game; and saves and loads taken at many
different clock phases — while running, paused in the menu and in turbo — must leave a correctly
running program. See [`research/`](research/). These simulations do not replace a full Quartus build or a
Pocket test.

### Core icon

The AK logo is kept at [`assets/apple_touch_icon.png`](assets/apple_touch_icon.png). Run
`python3 scripts/build_icon.py` (requires ImageMagick) to regenerate the packaged `icon.bin`.

## Credits & license

- Atari Lynx core: Robert Peip and the [MiSTer AtariLynx](https://github.com/MiSTer-devel/AtariLynx_MiSTer) community.
- Analogue Pocket port: [budude2/openfpga-AtariLynx](https://github.com/budude2/openfpga-AtariLynx).
- Save-state integration informed by agg23's [openFPGA NES](https://github.com/agg23/openfpga-NES) and
  budude2's [openFPGA GBC](https://github.com/budude2/openfpga-GBC) save-state work.
- openFPGA / Analogue Pocket framework: Analogue.

Inherits the license of the upstream MiSTer Atari Lynx core / budude2's openfpga-AtariLynx (GPL).
The Lynx boot ROM and games are not included and remain the property of their respective owners.
