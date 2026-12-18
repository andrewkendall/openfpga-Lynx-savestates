# Research — openfpga-Lynx-savestates

Design notes and the verification harness for connecting the MiSTer Atari Lynx save-state
engine to the Analogue Pocket's Memories and Sleep/Wake.

## Starting point

- budude2's port already compiles the MiSTer engine (`src/rtl/savestates.vhd`,
  `statemanager.vhd`, `bus_savestates.vhd`, `reg_savestates.vhd`), but `core_top.sv` tied it off:
  `savestate_supported = 0`, `.save_state(0)`, `.load_state(0)`, `SAVE_out_*` unconnected, and the
  `0x4xxxxxxx` bridge read commented out. Quartus therefore removed the whole engine.
- The engine moves the state as 8,320 64-bit words over its `SAVE_out` bus — a header word
  (`STATESIZE` = 16640 in bits 63:32, a save counter in bits 31:0), 63 words of internal registers,
  the 512-byte register file and the 64 KB RAM. Addresses are 32-bit word addresses and step by 2.
- It writes the header **last** on a save and reads it **first** on a load.

## Design choices

| Question | Choice | Why |
|---|---|---|
| Transport | Whole state staged in block RAM (16,640 × 32), addressed like the engine addresses it | The engine's order no longer matters (no header reordering), the Pocket can copy at its own pace, bridge re-reads are harmless, nothing can overflow. The FIFO streaming controllers used by the NES/GBC ports need the header moved to the front and depend on the host's read timing. |
| Size | 66,560 bytes for both `savestate_size` and `savestate_maxloadsize` | Exactly the engine's 8,320 words. |
| Bridge reads | Data for an address is latched on that read's strobe and returned by the next read | Analogue's `io_bridge_peripheral.v`: "reads are buffered by 1 word … reads should always return the current bus value, and kickstart into the next read immediately"; `core_bridge_cmd.v` and `data_unloader` work the same way. |
| Byte order | Each 32-bit word byte-swapped in both directions | The SD-card file then has the byte order of a MiSTer `.ss` state. |
| Load success | Only when the engine pulses `state_loaded` after reading all 8,320 words | A state with a wrong header makes the engine return to idle without loading; that must be an error, not "ok". |
| Load acceptance | The last word of the state must have been uploaded since the previous load, and the state must carry the format stamp | A truncated upload would otherwise load stale data left in the RAM; a file from another core or an incompatible build would load into the wrong layout. Both are refused before the engine touches the game. |
| Format stamp | "LYNX" + format number in internal register slot 62 (dwords 126/127), written by the controller after each save | No part of the Lynx uses slot 62: the engine saves it as zero and ignores it when loading. |
| Status | ok/err raised before busy falls | Status bits cross into `clk_74a` through separate synchronisers; a poll must never see neither busy nor a result. |
| Busy | `savestate_busy` exported from `LynxTop` | Covers the wait for an idle point as well as the transfer. |
| Handshakes | Requests synchronised into `clk_sys`; status bits and acknowledges back through `synch_3`; each acknowledge held until the request drops and delayed two cycles behind the status | `core_bridge_cmd` samples the status in the cycle it sees the acknowledge. |
| Watchdogs | 6 s for the engine to accept a request, 3 s for it to finish | A stuck operation becomes an error instead of a hang. A transfer takes about 2 ms. |
| Engine accesses outside an operation | Still acknowledged | The engine can never wait forever. |

## The save point and the load point (engine changes)

The engine only saves at an idle point (`SAVE_WAITIDLE`: `system_idle = '1'` and `ce = '0'`). Two
problems in the clock-enable process, both inherited from upstream:

1. **Saving from the menu.** budude2's port pauses the Lynx while the Pocket menu is open. A paused
   core gets no clock enable, so it never reaches an idle point and a Memory created from the menu
   never finishes. No other Pocket port with this engine pauses in the menu, which is why none hit it.
2. **One step too far.** In the cycle the engine accepts the idle point, the clock-enable process
   could still issue one more enable, because it only sees `sleep_savestate` a cycle later. That
   enable starts the next opcode fetch (`PC <= PC + 1`) after the CPU registers have been captured,
   so the loaded game resumes one byte off and crashes.

The fix (`lynxTop.vhd`): while the engine waits for an idle point, keep the clock enable running even
when paused, and hold it the instant the system is idle. Outside a pending save or load nothing
changes. Turbo and fast-forward are covered by the engine's existing `savestate_slow`.

3. **Loads froze the Lynx anywhere.** Upstream, a load stops the Lynx immediately, possibly in the
   middle of a memory access. The final reset restores every saved register but not the handshake
   strobes of that access (`cpu.vhd` `bus_request`, `memorymux.vhd` `bus_done`/`RAM_WE`/…), so the
   restored CPU could pick up a stale bus answer and derail. The race test found this as an
   interrupt storm after roughly one load in fifteen. Now a load waits for an idle point too
   (`LOAD_WAITIDLE`, with a 65 ms fallback so a hung game can still be loaded over), and resets clear
   any access still in flight (CPU, memory mux, GPU write strobes).

Smaller additions to the saved state, all in unused bits or slots (the state size is unchanged):

- timer modules: a CTLA write still in its 3-step pipeline, an interrupt pulse in flight, and the turbo
  phase (`timer_module.vhd`, timer word bits 27–32);
- GPU: a sprite list armed with SPRGO but not started yet (`gpu.vhd`, internal slot 26).

The engine's waits can give up: a save that finds no idle point within ~262 ms, or a reset, ends
it without saving anything (reported as an error); a reset cancels a pending load.

## Verification — `savestate-sim/`

An end-to-end simulation of the real `src/core/core_top.sv`:

- the Lynx RTL is converted from VHDL to Verilog with GHDL and simulated with Verilator together with
  the real `core_bridge_cmd.v`, `data_loader.sv`, `common.v` and the new controller; only vendor IP
  and board parts are replaced (`savestate-sim/models/`);
- a model of the Pocket host drives the APF bridge with `io_bridge_peripheral.v` timing: commands
  through `0xF8000000`, data slots for the boot program and a cartridge, and the save-state
  commands, with bridge reads buffered by one word;
- the boot ROM is an original 65C02 test program (`make_test_bios.py`), not the Lynx boot ROM:
  timers with a frame interrupt, display DMA, the Suzy multiplier, palette writes, and a main loop
  that fills RAM with an LFSR sequence. Any restore that is off by an opcode byte breaks that
  sequence.

`scripts/test.sh` runs two tests:

| Test | Checks |
|---|---|
| `main` | save while running; load and continue; save → load → save round trip **byte-identical** while paused in the menu; cold reboot + reload + load (Sleep/Wake) byte-identical; reboot after saving starts fresh; turbo save → load → save byte-identical; a corrupted state is refused and the game keeps running |
| `race` | saves and loads taken at many different clock phases — while running, paused in the menu, and in turbo — each loaded straight back; the program must continue correctly every time |
| `main`, continued | a truncated upload, a corrupted header and a foreign format stamp are refused, the game keeps running, and the next normal load is exact |

Before the load fix the `race` test failed at iteration 14 (an interrupt storm after a load while
running); loading the very same state into a freshly booted core worked, which pointed at live state
leaking through the load rather than at the saved data.
