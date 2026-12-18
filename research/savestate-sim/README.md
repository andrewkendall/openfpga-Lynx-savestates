# savestate-sim

End-to-end save-state simulation of the Pocket Lynx core. See `../README.md` for what it checks.

```sh
./run.sh               # build, then run the main test sequence
./run.sh race          # build, then run the save-point race test (+RACE_ITERS=n)
NO_BUILD=1 ./run.sh race +RACE_ITERS=40   # reuse the last build
```

Options (plusargs): `+READ_POLICY=0|1` (host reads every word twice, or reads ahead by one word),
`+BRIDGE_GAP=n` (idle `clk_74a` cycles between bridge transactions; the APF worst case is one
transaction every 88 cycles), `+RUN_CYCLES=n`, `+FAST_GAP=n`.

| File | Purpose |
|---|---|
| `build_lynxtop_verilog.sh` | Converts `LynxTop` (VHDL) to one Verilog netlist with GHDL. Simulation-only edits on throwaway copies: `dpram.vhd` (Altera `altsyncram`) is replaced by `dpram_sim.vhd`, and two integer port ranges that Quartus accepts but GHDL synthesis rejects are widened. |
| `dpram_sim.vhd` | Behavioural `dpram`: registered address, unregistered output, as the Altera configuration. |
| `models/sim_stubs.sv` | PLL, SDRAM, DDIO, APF data table, dual-clock FIFO and audio mixer stand-ins. |
| `models/dcfifo_mixed_widths.v` | Dual-clock FIFO model used by `data_loader.sv`; reports any overflow. |
| `make_test_bios.py` | Assembles the 512-byte original 65C02 test program loaded through the BIOS slot. |
| `tb_core_top.sv` | Testbench: the Pocket host model and the tests. |

Requires GHDL with synthesis (6.0 used here), Verilator 5 and python3. Each test writes to
`build/run-<test>/`; the saved states are dumped there as hex for inspection.
