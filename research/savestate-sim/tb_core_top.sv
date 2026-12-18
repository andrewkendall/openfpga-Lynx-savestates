// End-to-end save-state testbench for the Pocket Lynx core.
//
// The device under test is the real src/core/core_top.sv with the real Lynx RTL (converted from
// VHDL by GHDL), the real APF command handler (core_bridge_cmd.v) and the real save-state
// controller. Only board parts and vendor IP are replaced (models/sim_stubs.sv).
//
// A model of the Pocket host drives the APF bridge the way the firmware does:
//   * commands are written to 0xF8000000 and polled for the "OK" response
//   * every bridge read follows io_bridge_peripheral.v timing: the read data is captured a few
//     cycles after the address is presented, and only afterwards is bridge_rd strobed. A core
//     that updates its read data on the strobe therefore answers one transaction late, so the
//     host model reads each address twice and keeps the second value (READ_POLICY=0), or reads
//     ahead by one transaction (READ_POLICY=1). Correct designs give the same blob either way.
//
// The test program is an original 65C02 program (make_test_bios.py), not the Lynx boot ROM.
`timescale 1ns/1ps
`default_nettype none

module tb;
  // ------------------------------------------------------------------ configuration
  localparam int SS_BYTES = 66560;
  localparam int SS_DWORDS = SS_BYTES / 4;
  int READ_POLICY;      // 0 = read every address twice, 1 = pipelined read-ahead
  int BRIDGE_GAP;       // idle clk_74a cycles between bridge transactions (SPI transfer time)
  int RUN_CYCLES;       // clk_sys cycles to run between checkpoints
  int RACE_ITERS;       // iterations of the save-point race test
  int FAST_GAP;         // bridge gap used for state transfers in the race test
  string TESTS;

  // ------------------------------------------------------------------ clocks
  reg clk_74a = 0, clk_74b = 0;
  always #6.734 clk_74a = ~clk_74a;  // 74.25 MHz
  always #6.734 clk_74b = ~clk_74b;

  // ------------------------------------------------------------------ DUT
  reg  [31:0] bridge_addr = 0;
  reg         bridge_rd = 0;
  wire [31:0] bridge_rd_data;
  reg         bridge_wr = 0;
  reg  [31:0] bridge_wr_data = 0;
  wire        bridge_endian_little;
  reg  [31:0] cont1_key = 0;

  wire [7:0] cart_tran_bank2, cart_tran_bank3, cart_tran_bank1;
  wire [7:4] cart_tran_bank0;
  wire cart_tran_pin30, cart_tran_pin31, port_tran_si, port_tran_so, port_tran_sck, port_tran_sd;
  wire [15:0] cram0_dq, cram1_dq, dram_dq, sram_dq;
  wire aux_sda;
  wire [23:0] video_rgb;

  core_top dut (
      .clk_74a(clk_74a), .clk_74b(clk_74b),
      .cart_tran_bank2(cart_tran_bank2), .cart_tran_bank2_dir(),
      .cart_tran_bank3(cart_tran_bank3), .cart_tran_bank3_dir(),
      .cart_tran_bank1(cart_tran_bank1), .cart_tran_bank1_dir(),
      .cart_tran_bank0(cart_tran_bank0), .cart_tran_bank0_dir(),
      .cart_tran_pin30(cart_tran_pin30), .cart_tran_pin30_dir(), .cart_pin30_pwroff_reset(),
      .cart_tran_pin31(cart_tran_pin31), .cart_tran_pin31_dir(),
      .port_ir_rx(1'b0), .port_ir_tx(), .port_ir_rx_disable(),
      .port_tran_si(port_tran_si), .port_tran_si_dir(),
      .port_tran_so(port_tran_so), .port_tran_so_dir(),
      .port_tran_sck(port_tran_sck), .port_tran_sck_dir(),
      .port_tran_sd(port_tran_sd), .port_tran_sd_dir(),
      .cram0_a(), .cram0_dq(cram0_dq), .cram0_wait(1'b0), .cram0_clk(), .cram0_adv_n(), .cram0_cre(),
      .cram0_ce0_n(), .cram0_ce1_n(), .cram0_oe_n(), .cram0_we_n(), .cram0_ub_n(), .cram0_lb_n(),
      .cram1_a(), .cram1_dq(cram1_dq), .cram1_wait(1'b0), .cram1_clk(), .cram1_adv_n(), .cram1_cre(),
      .cram1_ce0_n(), .cram1_ce1_n(), .cram1_oe_n(), .cram1_we_n(), .cram1_ub_n(), .cram1_lb_n(),
      .dram_a(), .dram_ba(), .dram_dq(dram_dq), .dram_dqm(), .dram_clk(), .dram_cke(),
      .dram_ras_n(), .dram_cas_n(), .dram_we_n(),
      .sram_a(), .sram_dq(sram_dq), .sram_oe_n(), .sram_we_n(), .sram_ub_n(), .sram_lb_n(),
      .vblank(1'b0), .dbg_tx(), .dbg_rx(1'b0), .user1(), .user2(1'b0), .aux_sda(aux_sda), .aux_scl(),
      .vpll_feed(),
      .video_rgb(video_rgb), .video_rgb_clock(), .video_rgb_clock_90(), .video_de(), .video_skip(),
      .video_vs(), .video_hs(),
      .audio_mclk(), .audio_adc(1'b0), .audio_dac(), .audio_lrck(),
      .bridge_endian_little(bridge_endian_little), .bridge_addr(bridge_addr), .bridge_rd(bridge_rd),
      .bridge_rd_data(bridge_rd_data), .bridge_wr(bridge_wr), .bridge_wr_data(bridge_wr_data),
      .cont1_key(cont1_key), .cont2_key(32'h0), .cont3_key(32'h0), .cont4_key(32'h0),
      .cont1_joy(32'h0), .cont2_joy(32'h0), .cont3_joy(32'h0), .cont4_joy(32'h0),
      .cont1_trig(16'h0), .cont2_trig(16'h0), .cont3_trig(16'h0), .cont4_trig(16'h0)
  );

  // ------------------------------------------------------------------ bookkeeping
  int errors = 0;
  task automatic fail(input string msg);
    errors++;
    $display("[%0t] FAIL: %s", $time, msg);
  endtask

  task automatic clk74(input int n);
    repeat (n) @(posedge clk_74a);
  endtask

  // ------------------------------------------------------------------ APF bridge model
  // One bridge write transaction (io_bridge_peripheral ST_WRITE_0..2)
  task automatic bridge_write(input logic [31:0] addr, input logic [31:0] data);
    @(posedge clk_74a);
    bridge_addr <= addr;
    bridge_wr_data <= data;
    clk74(4);
    bridge_wr <= 1;
    @(posedge clk_74a);
    bridge_wr <= 0;
    clk74(BRIDGE_GAP);
  endtask

  // One raw bridge read transaction: capture first, strobe afterwards (ST_READ_0..2)
  task automatic bridge_read_raw(input logic [31:0] addr, output logic [31:0] data);
    @(posedge clk_74a);
    bridge_addr <= addr;
    clk74(3);
    data = bridge_rd_data;  // pmp_rd_data_e sampled before the strobe
    @(posedge clk_74a);
    bridge_rd <= 1;
    @(posedge clk_74a);
    bridge_rd <= 0;
    clk74(BRIDGE_GAP);
  endtask

  // Register/command read: read twice, keep the second answer
  task automatic bridge_read(input logic [31:0] addr, output logic [31:0] data);
    logic [31:0] dummy;
    bridge_read_raw(addr, dummy);
    bridge_read_raw(addr, data);
  endtask

  // Bulk read of the save-state window into blob[]
  task automatic bridge_read_block(input logic [31:0] base, input int dwords, ref logic [31:0] blob[]);
    logic [31:0] d;
    blob = new[dwords];
    if (READ_POLICY == 0) begin
      for (int i = 0; i < dwords; i++) bridge_read(base + 4 * i, blob[i]);
    end else begin
      bridge_read_raw(base, d);  // prime
      for (int i = 1; i < dwords; i++) begin
        bridge_read_raw(base + 4 * i, d);
        blob[i-1] = d;
      end
      bridge_read_raw(base + 4 * (dwords - 1), d);
      blob[dwords-1] = d;
    end
  endtask

  task automatic bridge_write_block(input logic [31:0] base, ref logic [31:0] blob[]);
    for (int i = 0; i < blob.size(); i++) bridge_write(base + 4 * i, blob[i]);
  endtask

  // Host -> target command (core_bridge_cmd host region at 0xF8000000)
  task automatic host_cmd(input logic [15:0] cmd, input logic [31:0] p20, input logic [31:0] p24,
                          output logic [15:0] result, output logic [31:0] r40, output logic [31:0] r44,
                          output logic [31:0] r48);
    logic [31:0] v;
    int polls = 0;
    bridge_write(32'hF8000020, p20);
    bridge_write(32'hF8000024, p24);
    bridge_write(32'hF8000000, {16'h434D, cmd});
    do begin
      bridge_read(32'hF8000000, v);
      polls++;
      if (polls > 2000) begin
        fail($sformatf("command %04h never completed (status %08h)", cmd, v));
        break;
      end
    end while (v[31:16] != 16'h4F4B);
    result = v[15:0];
    bridge_read(32'hF8000040, r40);
    bridge_read(32'hF8000044, r44);
    bridge_read(32'hF8000048, r48);
  endtask

  task automatic host_cmd0(input logic [15:0] cmd, input logic [31:0] p20, input logic [31:0] p24,
                           output logic [15:0] result);
    logic [31:0] a, b, c;
    host_cmd(cmd, p20, p24, result, a, b, c);
  endtask

  // ------------------------------------------------------------------ assets
  logic [7:0] bios_image[0:511];
  logic [31:0] cart_words[];

  task automatic load_slot(input int id, input int bytes, input bit is_bios);
    logic [15:0] r;
    logic [31:0] w;
    host_cmd0(16'h0082, id, bytes, r);  // data slot request write
    if (r != 0) fail($sformatf("slot %0d request write result %0d", id, r));
    for (int i = 0; i < bytes / 4; i++) begin
      if (is_bios)
        // the bridge is big endian: the first byte of the file is bits 31:24
        w = {bios_image[4*i], bios_image[4*i+1], bios_image[4*i+2], bios_image[4*i+3]};
      else
        w = cart_words[i];
      bridge_write(32'h10000000 + 4 * i, w);
    end
  endtask

  // Test cartridge: a .lnx file with a 64-byte header (page size 256) followed by 1 KB whose
  // byte at cart address a is (7a + 3) mod 256. The test program reads it through RCART0.
  function automatic logic [7:0] cart_byte(input int a);
    return 8'((7 * a + 3) & 8'hFF);
  endfunction

  task automatic make_cart();
    logic [7:0] f[0:64 + 1024 - 1];
    foreach (f[i]) f[i] = 8'h00;
    f[0] = "L"; f[1] = "Y"; f[2] = "N"; f[3] = "X";
    f[4] = 8'h00; f[5] = 8'h01;   // bank 0 page size 0x0100
    f[8] = 8'h01;                 // version
    for (int a = 0; a < 1024; a++) f[64 + a] = cart_byte(a);
    cart_words = new[(64 + 1024) / 4];
    // the bridge is big endian: the first byte of the file is bits 31:24
    foreach (cart_words[i]) cart_words[i] = {f[4*i], f[4*i+1], f[4*i+2], f[4*i+3]};
  endtask

  task automatic boot_core();
    logic [15:0] r;
    host_cmd0(16'h0010, 0, 0, r);  // reset enter
    load_slot(1, cart_words.size() * 4, 0);  // data.json order: Cartridge, then BIOS
    load_slot(2, 512, 1);  // BIOS slot id 2
    host_cmd0(16'h008F, 0, 0, r);  // all data slots complete
    host_cmd0(16'h0011, 0, 0, r);  // reset exit
  endtask

  task automatic set_menu(input bit inmenu);
    logic [15:0] r;
    host_cmd0(16'h00B0, inmenu, 0, r);
  endtask

  task automatic run_sys(input int cycles);
    repeat (cycles) @(posedge dut.clk_sys);
  endtask

  // ------------------------------------------------------------------ save / load via APF
  // Returns 1 on success. Mirrors the documented firmware sequence: query, start, poll, copy out.
  task automatic apf_save(ref logic [31:0] blob[], output bit ok);
    logic [15:0] r;
    logic [31:0] supported, addr, size;
    int polls = 0;
    ok = 0;
    host_cmd(16'h00A0, 0, 0, r, supported, addr, size);
    if (!supported[0]) begin fail("core reports save states unsupported"); return; end
    if (size != SS_BYTES) fail($sformatf("savestate_size %0d, expected %0d", size, SS_BYTES));
    host_cmd(16'h00A0, 1, 0, r, supported, addr, size);  // start
    do begin
      clk74(2000);
      host_cmd(16'h00A0, 0, 0, r, supported, addr, size);
      polls++;
    end while (r == 1 && polls < 400);
    if (r != 2) begin fail($sformatf("save finished with result %0d after %0d polls", r, polls)); return; end
    bridge_read_block(addr, size / 4, blob);
    ok = 1;
  endtask

  int upload_dwords = -1;  // >= 0: upload only this many words of the next state (truncated file)

  task automatic apf_load(ref logic [31:0] blob[], output logic [15:0] result);
    logic [15:0] r;
    logic [31:0] supported, addr, maxsize;
    int polls = 0;
    host_cmd(16'h00A4, 0, 0, r, supported, addr, maxsize);
    if (maxsize < blob.size() * 4) fail($sformatf("maxloadsize %0d too small", maxsize));
    if (upload_dwords >= 0) begin
      for (int i = 0; i < upload_dwords; i++) bridge_write(addr + 4 * i, blob[i]);
      upload_dwords = -1;
    end else bridge_write_block(addr, blob);
    host_cmd(16'h00A4, 1, 0, r, supported, addr, maxsize);  // request load
    do begin
      clk74(2000);
      host_cmd(16'h00A4, 0, 0, r, supported, addr, maxsize);
      polls++;
    end while (r == 1 && polls < 400);
    result = r;
  endtask

  // ------------------------------------------------------------------ comparison helpers
  function automatic string region_of(input int byte_ofs);
    if (byte_ofs < 8) return "header";
    if (byte_ofs < 512) return "internals";
    if (byte_ofs < 1024) return "registers";
    return "RAM";
  endfunction

  // Compares two blobs ignoring the header counter dword. Returns the number of differing bytes.
  function automatic int compare_blobs(input string what, ref logic [31:0] a[], ref logic [31:0] b[],
                                       input int max_print);
    int diffs = 0, printed = 0;
    if (a.size() != b.size()) begin
      $display("  %s: size mismatch %0d vs %0d", what, a.size(), b.size());
      return 1 << 30;
    end
    for (int i = 0; i < a.size(); i++) begin
      if (i == 0) continue;  // header_amount (save counter) lives in dword 0
      for (int k = 0; k < 4; k++) begin
        if (a[i][8*k +: 8] !== b[i][8*k +: 8]) begin
          diffs++;
          if (printed < max_print) begin
            $display("  %s: byte %05h (%s) %02h vs %02h", what, 4 * i + (3 - k), region_of(4 * i),
                     a[i][8*k +: 8], b[i][8*k +: 8]);
            printed++;
          end
        end
      end
    end
    return diffs;
  endfunction

  // Best byte shift between two blobs over the RAM region (detects off-by-one transport bugs)
  function automatic int best_shift(ref logic [31:0] a[], ref logic [31:0] b[]);
    int best = 0, best_match = -1;
    for (int s = -8; s <= 8; s++) begin
      int match = 0;
      for (int i = 1024; i < SS_BYTES - 16; i += 7) begin
        int j = i + s;
        if (a[i/4][8*(3-(i%4)) +: 8] === b[j/4][8*(3-(j%4)) +: 8]) match++;
      end
      if (match > best_match) begin best_match = match; best = s; end
    end
    return best;
  endfunction

  task automatic dump_blob(input string name, ref logic [31:0] blob[]);
    int fd = $fopen(name, "w");
    for (int i = 0; i < blob.size(); i++) $fwrite(fd, "%08h\n", blob[i]);
    $fclose(fd);
  endtask

  // ------------------------------------------------------------------ state decoding
  // byte n of a blob as stored on the SD card (bridge words are big endian)
  function automatic logic [7:0] blob_byte(ref logic [31:0] blob[], input int n);
    return blob[n / 4][8 * (3 - (n % 4)) +: 8];
  endfunction

  task automatic set_blob_byte(ref logic [31:0] blob[], input int n, input logic [7:0] v);
    blob[n / 4][8 * (3 - (n % 4)) +: 8] = v;
  endtask

  function automatic logic [7:0] ram_byte(ref logic [31:0] blob[], input int addr);
    return blob_byte(blob, 1024 + addr);
  endfunction

  function automatic logic [15:0] cpu_pc(ref logic [31:0] blob[]);
    return {blob_byte(blob, 9), blob_byte(blob, 8)};
  endfunction

  function automatic logic [15:0] frames(ref logic [31:0] blob[]);
    return {ram_byte(blob, 16'h11), ram_byte(blob, 16'h10)};
  endfunction

  task automatic describe(input string name, ref logic [31:0] blob[]);
    $display("  %s: header %02h%02h%02h%02h %02h%02h%02h%02h, PC %04h, frames %0d, loops %0d",
             name, blob_byte(blob, 0), blob_byte(blob, 1), blob_byte(blob, 2), blob_byte(blob, 3),
             blob_byte(blob, 4), blob_byte(blob, 5), blob_byte(blob, 6), blob_byte(blob, 7),
             cpu_pc(blob), frames(blob), iterations(blob));
  endtask

  // The test program keeps two rings and a counter (see make_test_bios.py):
  //   $1000-$5FFF  successive low bytes of a 16-bit Galois LFSR (seed $ACE1, taps $B400)
  //   $6000-$AFFF  successive cartridge bytes read through RCART0 (cart address 1, 2, 3 ...)
  //   $0A-$0C      completed loop iterations
  // A restored state that is off by even one opcode byte, or a stale cartridge byte, breaks
  // the rings. Returns the number of LFSR bytes written (a progress measure), or -1.
  localparam int RING = 16'h5000;

  function automatic int iterations(ref logic [31:0] blob[]);
    return {ram_byte(blob, 16'h0C), ram_byte(blob, 16'h0B), ram_byte(blob, 16'h0A)};
  endfunction

  function automatic int check_program(input string name, ref logic [31:0] blob[]);
    int n = iterations(blob);
    int p = {ram_byte(blob, 3), ram_byte(blob, 2)} - 16'h1000;
    int q = {ram_byte(blob, 9), ram_byte(blob, 8)} - 16'h6000;
    int nl, nc;
    logic [15:0] lfsr = 16'hACE1;
    if (p < 0 || p >= RING || q < 0 || q >= RING) begin
      $display("  %s: ring pointers out of range (%04h, %04h)", name, p, q);
      return -1;
    end
    // a save can fall between a store and the counter increment: counts are n or n + 1
    nl = (n % RING == p) ? n : (((n + 1) % RING == p) ? n + 1 : -1);
    nc = (n % RING == q) ? n : (((n + 1) % RING == q) ? n + 1 : -1);
    if (nl < 0 || nc < 0 || nc > nl) begin
      $display("  %s: counter %0d does not match the ring positions %0d / %0d", name, n, p, q);
      return -1;
    end
    for (int k = 1; k <= nl; k++) begin
      logic lsb = lfsr[0];
      lfsr = lfsr >> 1;
      if (lsb) lfsr = lfsr ^ 16'hB400;
      if (k > nl - RING && ram_byte(blob, 16'h1000 + (k - 1) % RING) !== lfsr[7:0]) begin
        $display("  %s: LFSR ring entry %0d = %02h, expected %02h", name, k,
                 ram_byte(blob, 16'h1000 + (k - 1) % RING), lfsr[7:0]);
        return -1;
      end
    end
    for (int j = (nc > RING ? nc - RING + 1 : 1); j <= nc; j++) begin
      if (ram_byte(blob, 16'h6000 + (j - 1) % RING) !== cart_byte(j % 256)) begin
        $display("  %s: cartridge read %0d = %02h, expected %02h", name, j,
                 ram_byte(blob, 16'h6000 + (j - 1) % RING), cart_byte(j % 256));
        return -1;
      end
    end
    return nl;
  endfunction

  // run_settings register (core_top 0xF2000000): bit 0 = CPU/GPU turbo
  task automatic set_turbo(input bit on);
    bridge_write(32'hF2000000, {31'h0, on});
  endtask

  // ------------------------------------------------------------------ the tests
  logic [31:0] blobA[], blobB[], blobC[], blobD[], blobE[], blobF[], blobG[], blobH[], blobI[], bad[];
  bit ok;
  logic [15:0] res;
  int d;

  initial begin
    if (!$value$plusargs("READ_POLICY=%d", READ_POLICY)) READ_POLICY = 1;
    if (!$value$plusargs("BRIDGE_GAP=%d", BRIDGE_GAP)) BRIDGE_GAP = 80;
    if (!$value$plusargs("RUN_CYCLES=%d", RUN_CYCLES)) RUN_CYCLES = 400000;
    if (!$value$plusargs("TESTS=%s", TESTS)) TESTS = "main";
    if (!$value$plusargs("RACE_ITERS=%d", RACE_ITERS)) RACE_ITERS = 24;
    if (!$value$plusargs("FAST_GAP=%d", FAST_GAP)) FAST_GAP = 12;
    $display("config: TESTS=%s READ_POLICY=%0d BRIDGE_GAP=%0d RUN_CYCLES=%0d", TESTS, READ_POLICY, BRIDGE_GAP, RUN_CYCLES);

    $readmemh("test_bios.hex", bios_image);
    make_cart();

    clk74(200);
    boot_core();
    run_sys(RUN_CYCLES);

    if (TESTS == "repro") begin
      // load a saved state from a file into a freshly booted core (a separate simulator
      // process, like a Pocket waking from sleep), run on, check the program
      string blobfile;
      int fd, n;
      logic [31:0] w;
      if (!$value$plusargs("BLOB=%s", blobfile)) blobfile = "race_fail_X.hex";
      blobA = new[SS_DWORDS];
      fd = $fopen(blobfile, "r");
      for (int i = 0; i < SS_DWORDS; i++) n = $fscanf(fd, "%h\n", blobA[i]);
      $fclose(fd);
      describe("file", blobA);
      if ($test$plusargs("MENU")) set_menu(1);
      apf_load(blobA, res);
      $display("  load result %0d", res);
      if ($test$plusargs("MENU")) set_menu(0);
      if (res != 2) fail($sformatf("load into a freshly booted core: result %0d", res));
      for (int k = 0; k < 6; k++) begin
        run_sys(RUN_CYCLES / 8);
        apf_save(blobB, ok);
        describe($sformatf("after %0d x %0d cycles", k + 1, RUN_CYCLES / 8), blobB);
      end
      if (check_program("file", blobA) < 0 || check_program("after", blobB) <= check_program("file", blobA))
        fail("the loaded state did not continue correctly in a freshly booted core");
      $display("==== %s: %0d failure(s) ====", errors == 0 ? "PASS" : "FAIL", errors);
      $finish;
    end

    if (TESTS == "race") begin
      // Save at many different clock phases while the game runs, load each state straight
      // back, run on, save again and check the program is intact. A clock enable that slips
      // through when the engine stops the Lynx would leave the saved PC one byte too far.
      int good = 0;
      int good_mode[4] = '{0, 0, 0, 0};
      BRIDGE_GAP = FAST_GAP;  // the state window has no pacing limit; boot used the slow gap
      for (int it = 0; it < RACE_ITERS; it++) begin
        int n;
        int mode;
        mode = it % 4;  // 0 running, 1 save+load in the menu, 2 load in the menu, 3 turbo
        if (mode == 3) set_turbo(1);
        run_sys(1000 + 37 * it + (it % 4));
        if (mode == 1) set_menu(1);  // the menu freezes the Lynx wherever it is
        apf_save(blobA, ok);
        if (!ok) begin fail($sformatf("race %0d (mode %0d): save failed", it, mode)); break; end
        n = check_program($sformatf("race %0d X", it), blobA);
        if (mode == 2 || mode == 3) set_menu(1);
        apf_load(blobA, res);
        if (res != 2) begin fail($sformatf("race %0d (mode %0d): load result %0d", it, mode, res)); break; end
        set_menu(0);
        set_turbo(0);
        run_sys(RUN_CYCLES / 8);
        apf_save(blobB, ok);
        if (check_program($sformatf("race %0d Y", it), blobB) <= n || n < 0) begin
          fail($sformatf("race %0d (mode %0d): program did not continue correctly after the load (PC was %04h)", it, mode, cpu_pc(blobA)));
          describe("X (saved, then loaded)", blobA);
          describe("Y (after load + run)", blobB);
          dump_blob("race_fail_X.hex", blobA);
          dump_blob("race_fail_Y.hex", blobB);
          // the run is cumulative: stop at the first failure so it is not hidden by later ones
          break;
        end else begin
          good++;
          good_mode[mode]++;
        end
      end
      $display("  race test: %0d of %0d save/load cycles continued correctly", good, RACE_ITERS);
      $display("  by mode: running %0d, menu save+load %0d, menu load %0d, turbo %0d",
               good_mode[0], good_mode[1], good_mode[2], good_mode[3]);
      for (int m = 0; m < 4; m++)
        if (good_mode[m] != (RACE_ITERS + 3 - m) / 4) fail($sformatf("race mode %0d did not pass every time", m));
      $display("==== %s: %0d failure(s) ====", errors == 0 ? "PASS" : "FAIL", errors);
      $finish;
    end

    // 1. Save while running, keep running, save again
    apf_save(blobA, ok);
    if (!ok) begin $display("==== FAIL: first save failed ===="); $finish; end
    $display("[%0t] saved A", $time);
    describe("A", blobA);
    dump_blob("blobA.hex", blobA);
    if (blob_byte(blobA, 4) != 8'h00 || blob_byte(blobA, 5) != 8'h41) fail("header does not hold the state size 0x4100");
    if (cpu_pc(blobA) < 16'hFE00 || cpu_pc(blobA) >= 16'hFF00) fail("test program is not running (PC outside it)");
    if (iterations(blobA) < 10) fail("test program has barely run");
    $display("  A: %0d loops; LFSR and cartridge rings consistent: %0d", iterations(blobA), check_program("A", blobA));
    if (check_program("A", blobA) < 0) fail("saved RAM does not match the test program");
    run_sys(RUN_CYCLES);
    apf_save(blobB, ok);
    $display("[%0t] saved B", $time);
    describe("B", blobB);
    d = compare_blobs("A vs B", blobA, blobB, 0);
    $display("  A vs B differ in %0d bytes (the machine kept running)", d);
    if (d < 100) fail("state barely changed between two saves");

    // 2. Load A while running, run the same time, save C: C should continue like B
    apf_load(blobA, res);
    if (res != 2) fail($sformatf("load A result %0d", res));
    $display("[%0t] loaded A", $time);
    run_sys(RUN_CYCLES);
    apf_save(blobC, ok);
    describe("C", blobC);
    if (check_program("C", blobC) <= check_program("A", blobA)) fail("program did not continue correctly after loading A");
    d = compare_blobs("B vs C", blobB, blobC, 16);
    $display("  continuation B vs C: %0d differing bytes (shift estimate %0d)", d, best_shift(blobB, blobC));

    // 3. Paused in the menu: load A, save D. D must equal A exactly.
    set_menu(1);
    run_sys(20000);
    apf_load(blobA, res);
    if (res != 2) fail($sformatf("menu load A result %0d", res));
    apf_save(blobD, ok);
    if (!ok) fail("save while in menu failed");
    d = compare_blobs("A vs D", blobA, blobD, 12);
    $display("  round trip A -> load -> save D (paused in menu): %0d differing bytes (shift %0d)", d, best_shift(blobA, blobD));
    if (d != 0) fail("save -> load -> save round trip is not exact");

    // 4. Cold load, like wake from sleep: reboot, reload assets, load A straight away
    boot_core();
    apf_load(blobA, res);
    if (res != 2) fail($sformatf("cold load A result %0d", res));
    apf_save(blobE, ok);
    d = compare_blobs("A vs E", blobA, blobE, 12);
    $display("  cold load round trip (menu open): %0d differing bytes", d);
    if (d != 0) fail("cold load did not restore A exactly");
    set_menu(0);
    run_sys(RUN_CYCLES / 4);
    apf_save(blobF, ok);
    describe("F (after cold load + run)", blobF);
    if (check_program("F", blobF) <= check_program("A", blobA)) fail("program did not continue correctly after the cold load");

    // 5. Reboot after saves, without loading: the game must start from scratch
    boot_core();
    run_sys(RUN_CYCLES / 4);
    apf_save(blobG, ok);
    describe("G (fresh boot after saves)", blobG);
    if (iterations(blobG) >= iterations(blobA))
      fail("a reboot after saving did not start the program from scratch");
    if (check_program("G", blobG) < 0) fail("program not intact after reboot");
    if (cpu_pc(blobG) < 16'hFE00 || cpu_pc(blobG) >= 16'hFF00) fail("program not running after reboot");

    // 6. Turbo (the CPU clock enable runs every cycle): save and reload
    set_turbo(1);
    run_sys(RUN_CYCLES / 4);
    apf_save(blobH, ok);
    if (!ok) fail("save in turbo mode failed");
    set_menu(1);
    apf_load(blobH, res);
    if (res != 2) fail($sformatf("turbo load result %0d", res));
    apf_save(blobI, ok);
    d = compare_blobs("H vs I", blobH, blobI, 12);
    $display("  turbo round trip: %0d differing bytes", d);
    if (d != 0) fail("turbo round trip is not exact");
    set_menu(0);
    set_turbo(0);

    // 7. A corrupted state (wrong header) must be refused, and the game keeps going
    bad = new[blobA.size()];
    foreach (bad[i]) bad[i] = blobA[i];
    bad[1] = ~bad[1];
    bad[0] = ~bad[0];
    apf_load(bad, res);
    $display("  corrupted state load result %0d (3 = error expected)", res);
    if (res != 3) fail("corrupted state was not rejected");
    run_sys(RUN_CYCLES / 4);
    apf_save(blobF, ok);
    if (!ok) fail("save after a rejected load failed");
    describe("after rejected load", blobF);
    if (check_program("after rejected load", blobF) <= check_program("I", blobI))
      fail("game did not keep running after a rejected load");

    // 8. A truncated upload (only the start of a state) must be refused without touching
    //    the game, even though the staging RAM still holds a complete older state
    upload_dwords = 4096;
    apf_load(blobA, res);
    $display("  truncated upload load result %0d (3 = error expected)", res);
    if (res != 3) fail("truncated upload was not rejected");
    run_sys(RUN_CYCLES / 4);
    apf_save(blobG, ok);
    describe("after truncated upload", blobG);
    if (check_program("after truncated upload", blobG) <= check_program("F", blobF))
      fail("game did not keep running after a refused truncated load");
    // a state without this core's format stamp (another core, or another build) is refused
    // before the engine sees it
    bad = new[blobA.size()];
    foreach (bad[i]) bad[i] = blobA[i];
    bad[127] = bad[127] ^ 32'h01000000;   // format number (dword 127) changed
    apf_load(bad, res);
    $display("  state with a foreign format stamp: load result %0d (3 = error expected)", res);
    if (res != 3) fail("state with a wrong format stamp was not rejected");
    $display("  A: format stamp %08h %08h", blobA[126], blobA[127]);
    if (blobA[126] !== 32'h4C594E58 || blobA[127] !== 32'h01000000) fail("saved state does not carry the format stamp");

    // and a normal load works again afterwards
    set_menu(1);
    apf_load(blobA, res);
    if (res != 2) fail($sformatf("load after a refused one: result %0d", res));
    apf_save(blobH, ok);
    d = compare_blobs("A vs H", blobA, blobH, 8);
    $display("  load after a refused load: %0d differing bytes", d);
    if (d != 0) fail("load after a refused load is not exact");
    set_menu(0);

    // 9. The first cartridge read after a load must return the byte at the restored cart
    //    position. A synthetic state resumes at a small RAM program that reads RCART0 at
    //    cart address 0 and loops at $3007 unless it gets $03 (the test cartridge's byte 0);
    //    otherwise it returns to the main loop through the trampoline at $FFF0.
    begin
      logic [7:0] prog[13] = '{8'hAD, 8'hB2, 8'hFC, 8'hC9, 8'h03, 8'hF0, 8'h03,
                                8'h4C, 8'h07, 8'h30, 8'h4C, 8'hF0, 8'hFF};
      bad = new[blobA.size()];
      foreach (bad[i]) bad[i] = blobA[i];
      for (int k = 0; k < 13; k++) set_blob_byte(bad, 1024 + 16'h3000 + k, prog[k]);
      set_blob_byte(bad, 8, 8'h00);   // PC low
      set_blob_byte(bad, 9, 8'h30);   // PC high: $3000
      // cart word (internal slot 2, bytes 24-31): position 0 with its prefetched byte $03,
      // marked as a saved state (bit 47): the first read must come from the restored byte
      for (int k = 0; k < 8; k++) set_blob_byte(bad, 24 + k, 8'(64'h0000800000300000 >> (8 * k)));
      set_menu(1);
      apf_load(bad, res);
      if (res != 2) fail($sformatf("cart test load result %0d", res));
      set_menu(0);
      run_sys(RUN_CYCLES / 8);
      apf_save(blobB, ok);
      describe("after the cart read", blobB);
      if (cpu_pc(blobB) == 16'h3007 || cpu_pc(blobB) == 16'h300A)
        fail("the first cartridge read after a load returned a stale byte");
      // (the extra RCART0 read moved the cartridge one position on, so only check progress)
      if (iterations(blobB) <= iterations(blobA))
        fail("program did not continue after the cartridge check");
    end

    $display("==== %s: %0d failure(s) ====", errors == 0 ? "PASS" : "FAIL", errors);
    $finish;
  end

  // global watchdog
  initial begin
    #2_000_000_000;
    $display("FAIL: global timeout");
    $finish;
  end
endmodule
