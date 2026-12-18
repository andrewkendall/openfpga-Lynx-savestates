//------------------------------------------------------------------------------
// Save states ("Memories") and Sleep/Wake for the Pocket Lynx core
//
// The Lynx save-state engine (rtl/savestates.vhd, from the MiSTer core) moves the
// whole machine state over its SAVE_out bus as 8,320 64-bit words: a 1-word header,
// 63 words of internal registers, the 512-byte register file and the 64 KB RAM.
// It writes the header last when saving and reads it first when loading.
//
// This controller keeps one complete state in block RAM (16,640 x 32 bits, 66,560
// bytes), addressed exactly the way the engine addresses it. The engine can then
// access the state in any order, and the Pocket copies the finished state in or out
// at its own pace through the bridge window at 0x40000000.
//
//   APF side (clk_74a)
//     The window 0x40000000-0x400103FF maps 1:1 onto the RAM. Writes are immediate.
//     Reads follow the APF bridge rule that reads are buffered by one word: the data
//     for the address of a read is latched when that read is strobed and is returned
//     by the following read (as core_bridge_cmd and data_unloader do).
//     Each 32-bit word is byte-swapped in both directions, so the copy on the SD card
//     has the byte order of a MiSTer .ss file.
//
//   Lynx side (clk_sys)
//     Each 64-bit engine access is two 32-bit RAM accesses (low word at the even
//     address). Read data is held until the next read completes, because the engine
//     takes the bytes of a word over the following cycles. Every request is
//     acknowledged, even outside an operation, so the engine can never wait forever.
//
//   Control (clk_sys)
//     Start (0x00A0) and load (0x00A4) requests from core_bridge_cmd are synchronised
//     into clk_sys; busy/ok/err and the acknowledges go back through synch_3. Every
//     request is acknowledged. A save succeeds when the engine has written all 8,320
//     words. A load is refused unless the Pocket uploaded the whole state since the
//     previous load (its last word was written), and succeeds only when the engine
//     reports state_loaded after reading all 8,320 words (a state with a wrong header
//     is refused by the engine and reported as an error, and the game keeps running).
//     Each saved state is stamped with a format marker ("LYNX", format 1) in an unused
//     internal register slot, and a load is refused unless the staged state carries it,
//     so a file from another core or an incompatible build never reaches the engine.
//     The engine is only triggered once the Lynx is out of reset. On completion ok/err
//     is raised before busy falls, so a status poll never sees neither. Watchdogs turn
//     a stuck operation into an error instead of a hang.
//
//   The engine itself waits for an idle point of the Lynx before it saves, and keeps
//   the Lynx running for that even while the Pocket menu has it paused (lynxTop.vhd).
//------------------------------------------------------------------------------

`default_nettype none

module save_state_controller #(
    // engine dword address of the state: Softmap_SaveState_ADDR in lynxTop.vhd
    parameter [25:0] ENGINE_BASE = 26'd58720256,
    // watchdogs in clk_sys cycles (64 MHz)
    parameter [28:0] TIMEOUT_START = 29'd384_000_000,  // 6 s: engine accepts the request
    parameter [28:0] TIMEOUT_RUN   = 29'd192_000_000   // 3 s: safe point + transfer (about 2 ms)
) (
    input  wire        clk_74a,
    input  wire        clk_sys,

    // APF bridge (clk_74a)
    input  wire        bridge_wr,
    input  wire        bridge_rd,
    input  wire [31:0] bridge_addr,
    input  wire [31:0] bridge_wr_data,
    output reg  [31:0] save_state_bridge_read_data = 32'h0,

    // core_bridge_cmd handshakes (clk_74a)
    input  wire        savestate_start,
    output wire        savestate_start_ack,
    output wire        savestate_start_busy,
    output wire        savestate_start_ok,
    output wire        savestate_start_err,

    input  wire        savestate_load,
    output wire        savestate_load_ack,
    output wire        savestate_load_busy,
    output wire        savestate_load_ok,
    output wire        savestate_load_err,

    // Lynx save-state engine (clk_sys)
    output reg         ss_save = 1'b0,
    output reg         ss_load = 1'b0,
    input  wire [63:0] ss_din,        // SAVE_out_Din: data being saved
    output reg  [63:0] ss_dout = 64'h0, // SAVE_out_Dout: data being loaded
    input  wire [25:0] ss_addr,       // dword address
    input  wire        ss_rnw,        // 1 = read (load), 0 = write (save)
    input  wire        ss_req,        // one cycle per access
    output reg         ss_ack = 1'b0, // one cycle when the access is done
    input  wire        ss_busy,       // engine not idle (savestate_busy)
    input  wire        ss_loaded,     // engine finished a load (load_done)

    input  wire        core_reset     // Lynx held in reset (any clock domain)
);

  localparam integer STATE_DWORDS = 16640;  // 66,560 bytes
  localparam integer STATE_QWORDS = 8320;
  localparam [14:0]  LAST_DWORD   = 15'd16639;

  // Format marker in internal register slot 62 (dwords 126/127), which no part of the
  // Lynx uses: the engine saves it as zero and ignores it when loading. Bump
  // STAMP_FORMAT whenever the layout of the saved state changes.
  localparam [14:0]  STAMP_DWORD  = 15'd126;
  localparam [31:0]  STAMP_MAGIC  = 32'h584E594C;  // "LYNX" in the file
  localparam [31:0]  STAMP_FORMAT = 32'd1;

  //--------------------------------------------------------------------------
  // State RAM: port A = APF bridge (clk_74a), port B = engine (clk_sys)
  //--------------------------------------------------------------------------
  reg  [14:0] ram_a_addr = 15'd0;
  reg         ram_a_wr = 1'b0;
  reg  [31:0] ram_a_din = 32'h0;
  wire [31:0] ram_a_dout;

  reg  [14:0] ram_b_addr;
  reg         ram_b_wr;
  reg  [31:0] ram_b_din;
  wire [31:0] ram_b_dout;

  bram_block_dp_nonstd #(
      .DATA (32),
      .ADDR (15),
      .DEPTH(STATE_DWORDS)
  ) state_ram (
      .a_clk (clk_74a),
      .a_wr  (ram_a_wr),
      .a_addr(ram_a_addr),
      .a_din (ram_a_din),
      .a_dout(ram_a_dout),

      .b_clk (clk_sys),
      .b_wr  (ram_b_wr),
      .b_addr(ram_b_addr),
      .b_din (ram_b_din),
      .b_dout(ram_b_dout)
  );

  function automatic [31:0] swap32(input [31:0] x);
    swap32 = {x[7:0], x[15:8], x[23:16], x[31:24]};
  endfunction

  //--------------------------------------------------------------------------
  // APF side
  //--------------------------------------------------------------------------
  wire        in_window   = bridge_addr[31:28] == 4'h4;
  wire [14:0] bridge_word = bridge_addr[16:2];
  wire        bridge_hit  = in_window && bridge_addr[27:17] == 11'd0 && bridge_word <= LAST_DWORD;

  // RAM inputs are registered (one cycle of latency) to keep the wide RAM off the
  // bridge decode path; the bridge holds the address for several cycles anyway
  always @(posedge clk_74a) begin
    ram_a_addr <= bridge_hit ? bridge_word : 15'd0;
    ram_a_wr   <= bridge_wr && bridge_hit;
    ram_a_din  <= swap32(bridge_wr_data);
  end

  always @(posedge clk_74a) begin
    // the address has been stable for several cycles when the read is strobed,
    // so ram_a_dout already holds the word at that address
    if (bridge_rd && in_window) begin
      save_state_bridge_read_data <= bridge_hit ? swap32(ram_a_dout) : 32'h0;
    end
  end

  // A complete upload ends with the last word of the state. The flag is cleared each
  // time a load consumes the staged state (upload_clear toggles in clk_sys).
  reg  upload_done = 1'b0;
  reg  upload_clear = 1'b0;
  wire upload_clear_74;
  reg  upload_clear_74_prev = 1'b0;

  synch_3 upload_clear_sync (upload_clear, upload_clear_74, clk_74a);

  always @(posedge clk_74a) begin
    upload_clear_74_prev <= upload_clear_74;
    if (upload_clear_74 != upload_clear_74_prev) upload_done <= 1'b0;
    else if (ram_a_wr && ram_a_addr == LAST_DWORD) upload_done <= 1'b1;
  end

  //--------------------------------------------------------------------------
  // Command handshakes (clock domain crossing)
  //--------------------------------------------------------------------------
  wire start_s;
  wire load_s;
  wire upload_done_s;
  wire core_reset_s;

  synch_3 #(
      .WIDTH(4)
  ) cmd_sync (
      {savestate_start, savestate_load, upload_done, core_reset},
      {start_s, load_s, upload_done_s, core_reset_s},
      clk_sys
  );

  reg start_ack = 1'b0, start_busy = 1'b0, start_ok = 1'b0, start_err = 1'b0;
  reg load_ack  = 1'b0, load_busy  = 1'b0, load_ok  = 1'b0, load_err  = 1'b0;

  // the acknowledge is delayed so the status bits always reach clk_74a first:
  // core_bridge_cmd samples the status in the same cycle it sees the acknowledge
  reg [1:0] start_ack_dly = 2'b00;
  reg [1:0] load_ack_dly  = 2'b00;

  synch_3 #(
      .WIDTH(8)
  ) status_sync (
      {start_ack_dly[1], start_busy, start_ok, start_err, load_ack_dly[1], load_busy, load_ok, load_err},
      {
        savestate_start_ack,
        savestate_start_busy,
        savestate_start_ok,
        savestate_start_err,
        savestate_load_ack,
        savestate_load_busy,
        savestate_load_ok,
        savestate_load_err
      },
      clk_74a
  );

  //--------------------------------------------------------------------------
  // Engine accesses (always served)
  //--------------------------------------------------------------------------
  localparam [2:0] ACC_IDLE = 3'd0;
  localparam [2:0] ACC_W_LO = 3'd1;
  localparam [2:0] ACC_W_HI = 3'd2;
  localparam [2:0] ACC_R_LO = 3'd3;
  localparam [2:0] ACC_R_HI = 3'd4;
  localparam [2:0] ACC_R_DONE = 3'd5;

  reg [2:0]  acc_state = ACC_IDLE;
  reg [14:0] acc_word = 15'd0;
  reg [63:0] acc_data = 64'h0;
  reg [31:0] read_lo = 32'h0;

  // valid accesses address an even dword of this state
  wire        req_in_state = ss_addr[25:15] == ENGINE_BASE[25:15] && ss_addr[0] == 1'b0 &&
                             ss_addr[14:0] < LAST_DWORD;

  // sequencer states (the port B mux below uses them too)
  localparam [3:0] OP_IDLE      = 4'd0;
  localparam [3:0] OP_TRIGGER   = 4'd1;
  localparam [3:0] OP_WAIT_BUSY = 4'd2;
  localparam [3:0] OP_RUN       = 4'd3;
  localparam [3:0] OP_FINISH    = 4'd4;
  localparam [3:0] OP_STAMP_LO  = 4'd5;
  localparam [3:0] OP_STAMP_HI  = 4'd6;
  localparam [3:0] OP_CHECK_LO  = 4'd7;
  localparam [3:0] OP_CHECK_HI  = 4'd8;
  localparam [3:0] OP_CHECK     = 4'd9;

  reg [3:0]  op_state = OP_IDLE;
  reg [1:0]  finish_wait = 2'd0;
  reg [31:0] stamp_lo = 32'h0;

  always @* begin
    ram_b_wr   = 1'b0;
    ram_b_addr = acc_word;
    ram_b_din  = acc_data[31:0];
    case (acc_state)
      ACC_W_LO: begin
        ram_b_wr   = 1'b1;
        ram_b_addr = acc_word;
        ram_b_din  = acc_data[31:0];
      end
      ACC_W_HI: begin
        ram_b_wr   = 1'b1;
        ram_b_addr = acc_word | 15'd1;
        ram_b_din  = acc_data[63:32];
      end
      ACC_R_LO: ram_b_addr = acc_word;
      ACC_R_HI: ram_b_addr = acc_word | 15'd1;
      default:  ram_b_addr = acc_word;
    endcase
    // the engine is idle while the sequencer stamps or checks the state
    case (op_state)
      OP_STAMP_LO: begin
        ram_b_wr   = 1'b1;
        ram_b_addr = STAMP_DWORD;
        ram_b_din  = STAMP_MAGIC;
      end
      OP_STAMP_HI: begin
        ram_b_wr   = 1'b1;
        ram_b_addr = STAMP_DWORD | 15'd1;
        ram_b_din  = STAMP_FORMAT;
      end
      OP_CHECK_LO: ram_b_addr = STAMP_DWORD;
      OP_CHECK_HI: ram_b_addr = STAMP_DWORD | 15'd1;
      default: ;
    endcase
  end

  // access bookkeeping for the operation in progress
  reg        op_active = 1'b0;  // an APF operation owns the engine
  reg        op_load = 1'b0;
  reg [13:0] op_accesses = 14'd0;
  reg        op_bad_access = 1'b0;

  always @(posedge clk_sys) begin
    ss_ack <= 1'b0;

    case (acc_state)
      ACC_IDLE: begin
        if (ss_req) begin
          acc_data <= ss_din;
          if (req_in_state) begin
            acc_word  <= ss_addr[14:0];
            acc_state <= ss_rnw ? ACC_R_LO : ACC_W_LO;
          end else begin
            // outside the state: answer at once so the engine moves on
            ss_dout   <= 64'h0;
            ss_ack    <= 1'b1;
          end
        end
      end
      ACC_W_LO: acc_state <= ACC_W_HI;
      ACC_W_HI: begin
        ss_ack    <= 1'b1;
        acc_state <= ACC_IDLE;
      end
      ACC_R_LO: acc_state <= ACC_R_HI;
      ACC_R_HI: begin
        read_lo   <= ram_b_dout;  // word at acc_word
        acc_state <= ACC_R_DONE;
      end
      ACC_R_DONE: begin
        ss_dout   <= {ram_b_dout, read_lo};  // held until the next read completes
        ss_ack    <= 1'b1;
        acc_state <= ACC_IDLE;
      end
      default: acc_state <= ACC_IDLE;
    endcase
  end

  //--------------------------------------------------------------------------
  // Operation sequencer
  //--------------------------------------------------------------------------
  reg        prev_start = 1'b0;
  reg        prev_load = 1'b0;
  reg        prev_busy = 1'b0;
  reg        loaded_seen = 1'b0;
  reg [28:0] timeout = 29'd0;

  wire start_rise = start_s && !prev_start;
  wire load_rise  = load_s && !prev_load;

  // raise the result now; busy falls in OP_FINISH, after the result has crossed to clk_74a
  task automatic finish(input ok);
    begin
      if (op_load) begin
        load_ok   <= ok;
        load_err  <= !ok;
      end else begin
        start_ok   <= ok;
        start_err  <= !ok;
      end
      op_active   <= 1'b0;
      finish_wait <= 2'd3;
      op_state    <= OP_FINISH;
    end
  endtask

  always @(posedge clk_sys) begin
    prev_start <= start_s;
    prev_load  <= load_s;
    prev_busy  <= ss_busy;

    ss_save <= 1'b0;
    ss_load <= 1'b0;

    // acknowledges: raised two cycles after the status changes, held until the
    // request is released
    start_ack_dly <= {start_ack_dly[0], start_ack};
    load_ack_dly  <= {load_ack_dly[0], load_ack};
    if (!start_s) start_ack <= 1'b0;
    if (!load_s)  load_ack  <= 1'b0;

    if (timeout != 29'h1FFF_FFFF) timeout <= timeout + 29'd1;

    if (op_active) begin
      if (ss_req) begin
        if (op_accesses != 14'h3FFF) op_accesses <= op_accesses + 14'd1;
        if (!req_in_state || ss_rnw != op_load) op_bad_access <= 1'b1;
      end
      if (ss_loaded) loaded_seen <= 1'b1;
    end

    case (op_state)
      OP_IDLE: begin
        if (start_rise) begin
          start_ack  <= 1'b1;
          start_busy <= 1'b1;
          start_ok   <= 1'b0;
          start_err  <= 1'b0;
          load_ok    <= 1'b0;
          load_err   <= 1'b0;
          op_load    <= 1'b0;
          timeout    <= 29'd0;
          if (upload_done_s) upload_clear <= !upload_clear;  // staged RAM gets overwritten
          op_state   <= OP_TRIGGER;
        end else if (load_rise) begin
          load_ack   <= 1'b1;
          load_busy  <= 1'b1;
          load_ok    <= 1'b0;
          load_err   <= 1'b0;
          start_ok   <= 1'b0;
          start_err  <= 1'b0;
          op_load    <= 1'b1;
          timeout    <= 29'd0;
          if (upload_done_s) begin
            upload_clear <= !upload_clear;  // this upload is now used up
            op_state     <= OP_CHECK_LO;
          end else begin
            // the whole state was not uploaded: do not touch the running game
            load_err    <= 1'b1;
            finish_wait <= 2'd3;
            op_state    <= OP_FINISH;
          end
        end
      end

      OP_TRIGGER: begin
        // the engine must not be busy with anything else, and the Lynx must be out of
        // reset (a request made during reset would be held back by the statemanager)
        if (!ss_busy && !core_reset_s && acc_state == ACC_IDLE) begin
          if (op_load) ss_load <= 1'b1;
          else         ss_save <= 1'b1;
          op_active     <= 1'b1;
          op_accesses   <= 14'd0;
          op_bad_access <= 1'b0;
          loaded_seen   <= 1'b0;
          timeout       <= 29'd0;
          op_state      <= OP_WAIT_BUSY;
        end else if (timeout >= TIMEOUT_START) begin
          finish(1'b0);
        end
      end

      OP_WAIT_BUSY: begin
        // the engine takes the request once the Lynx is out of reset
        if (ss_busy) begin
          timeout  <= 29'd0;
          op_state <= OP_RUN;
        end else if (timeout >= TIMEOUT_START) begin
          finish(1'b0);
        end
      end

      OP_RUN: begin
        if (prev_busy && !ss_busy) begin
          if (op_load)
            finish(!op_bad_access && op_accesses == STATE_QWORDS && (loaded_seen || ss_loaded));
          else if (!op_bad_access && op_accesses == STATE_QWORDS)
            op_state <= OP_STAMP_LO;   // then ok
          else
            finish(1'b0);
        end else if (timeout >= TIMEOUT_RUN) begin
          finish(1'b0);
        end
      end

      OP_STAMP_LO: op_state <= OP_STAMP_HI;
      OP_STAMP_HI: finish(1'b1);

      OP_CHECK_LO: op_state <= OP_CHECK_HI;
      OP_CHECK_HI: begin
        stamp_lo <= ram_b_dout;  // dword 126
        op_state <= OP_CHECK;
      end
      OP_CHECK: begin
        if (stamp_lo == STAMP_MAGIC && ram_b_dout == STAMP_FORMAT) begin
          op_state <= OP_TRIGGER;
        end else begin
          // not a Lynx state from this core: do not touch the running game
          load_err    <= 1'b1;
          finish_wait <= 2'd3;
          op_state    <= OP_FINISH;
        end
      end

      OP_FINISH: begin
        if (finish_wait != 2'd0) begin
          finish_wait <= finish_wait - 2'd1;
        end else begin
          start_busy <= 1'b0;
          load_busy  <= 1'b0;
          op_state   <= OP_IDLE;
        end
      end

      default: op_state <= OP_IDLE;
    endcase

    // a second request while an operation runs is acknowledged and otherwise ignored;
    // the host keeps polling the operation that is running
    if (op_state != OP_IDLE) begin
      if (start_rise) start_ack <= 1'b1;
      if (load_rise)  load_ack  <= 1'b1;
    end
  end

endmodule

`default_nettype wire
