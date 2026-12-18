// Simulation-only stand-ins for vendor IP and board parts used by core_top.sv.
// None of these are used by the Quartus build.
`timescale 1ns/1ps

// PLL: clk_sys / clk_ram = 64 MHz, clk_vid = 7.11 MHz (see mf_pllbase_0002.v)
module mf_pllbase (
    input  wire refclk,
    input  wire rst,
    output reg  outclk_0 = 0,
    output reg  outclk_1 = 0,
    output reg  outclk_2 = 0,
    output reg  outclk_3 = 0,
    output reg  locked = 0
);
  initial begin
    #200 locked = 1;
  end
  always #7.8125 outclk_0 = ~outclk_0;           // 64 MHz
  always #7.8125 outclk_1 = ~outclk_1;           // 64 MHz
  always #70.3125 outclk_2 = ~outclk_2;          // 7.11 MHz
  initial begin
    #35.15625;
    forever #70.3125 outclk_3 = ~outclk_3;       // 7.11 MHz, 90 degrees
  end
endmodule

// SDRAM controller replacement: same channel interface as rtl/sdram.sv, backed by an array.
// Requests are latched like the real controller (req pulses OR into a pending flag) and
// served one at a time; ready pulses for one cycle when the access completes.
module sdram (
    input  wire        init,
    input  wire        clk,
    inout  wire [15:0] SDRAM_DQ,
    output wire [12:0] SDRAM_A,
    output wire        SDRAM_DQML,
    output wire        SDRAM_DQMH,
    output wire [1:0]  SDRAM_BA,
    output wire        SDRAM_nCS,
    output wire        SDRAM_nWE,
    output wire        SDRAM_nRAS,
    output wire        SDRAM_nCAS,
    output wire        SDRAM_CKE,
    output wire        SDRAM_CLK,
    input  wire [26:1] ch1_addr,
    output reg  [15:0] ch1_dout = 0,
    input  wire [15:0] ch1_din,
    input  wire        ch1_req,
    input  wire        ch1_rnw,
    output reg         ch1_ready = 0,
    input  wire [26:1] ch2_addr,
    output reg  [31:0] ch2_dout = 0,
    input  wire [31:0] ch2_din,
    input  wire        ch2_req,
    input  wire        ch2_rnw,
    output reg         ch2_ready = 0,
    input  wire [26:1] ch3_addr,
    output reg  [15:0] ch3_dout = 0,
    input  wire [15:0] ch3_din,
    input  wire        ch3_req,
    input  wire        ch3_rnw,
    output reg         ch3_ready = 0
);
  assign SDRAM_DQ = 16'hzzzz;
  assign SDRAM_A = 0; assign SDRAM_DQML = 0; assign SDRAM_DQMH = 0; assign SDRAM_BA = 0;
  assign SDRAM_nCS = 1; assign SDRAM_nWE = 1; assign SDRAM_nRAS = 1; assign SDRAM_nCAS = 1;
  assign SDRAM_CKE = 1; assign SDRAM_CLK = 0;

  reg [15:0] mem [0:(1<<20)-1];  // 2 MiB
  integer k;
  initial for (k = 0; k < (1<<20); k = k + 1) mem[k] = 16'h0000;

  reg rq1 = 0, rq2 = 0, rq3 = 0;
  reg [3:0] busy = 0;
  reg [1:0] cur = 0;
  always @(posedge clk) begin
    ch1_ready <= 0; ch2_ready <= 0; ch3_ready <= 0;
    rq1 <= rq1 | ch1_req;
    rq2 <= rq2 | ch2_req;
    rq3 <= rq3 | ch3_req;
    if (busy != 0) begin
      busy <= busy - 1;
      if (busy == 1) begin
        case (cur)
          1: begin
            if (ch1_rnw) ch1_dout <= mem[ch1_addr[20:1]];
            else mem[ch1_addr[20:1]] <= ch1_din;
            ch1_ready <= 1; rq1 <= ch1_req;
          end
          2: begin
            if (ch2_rnw) ch2_dout <= {mem[{ch2_addr[20:2], 1'b1}], mem[{ch2_addr[20:2], 1'b0}]};
            else begin mem[{ch2_addr[20:2], 1'b0}] <= ch2_din[15:0]; mem[{ch2_addr[20:2], 1'b1}] <= ch2_din[31:16]; end
            ch2_ready <= 1; rq2 <= ch2_req;
          end
          3: begin
            if (ch3_rnw) ch3_dout <= mem[ch3_addr[20:1]];
            else mem[ch3_addr[20:1]] <= ch3_din;
            ch3_ready <= 1; rq3 <= ch3_req;
          end
        endcase
      end
    end else if (!init) begin
      if (rq1 | ch1_req) begin cur <= 1; busy <= 8; end
      else if (rq2 | ch2_req) begin cur <= 2; busy <= 8; end
      else if (rq3 | ch3_req) begin cur <= 3; busy <= 8; end
    end
  end
endmodule

// Altera DDIO clock output buffer
module pin_ddio_clk (
    input  wire datain_h,
    input  wire datain_l,
    input  wire outclock,
    output wire dataout
);
  assign dataout = outclock;
endmodule

// APF data slot table (altsyncram, one registered read port, one write port per clock)
module mf_datatable (
    input  wire [7:0]  address_a,
    input  wire [7:0]  address_b,
    input  wire        clock_a,
    input  wire        clock_b,
    input  wire [31:0] data_a,
    input  wire [31:0] data_b,
    input  wire        wren_a,
    input  wire        wren_b,
    output reg  [31:0] q_a = 0,
    output reg  [31:0] q_b = 0
);
  reg [31:0] mem [0:255];
  integer k;
  initial for (k = 0; k < 256; k = k + 1) mem[k] = 0;
  always @(posedge clock_a) begin
    if (wren_a) mem[address_a] <= data_a;
    q_a <= mem[address_a];
  end
  always @(posedge clock_b) begin
    if (wren_b) mem[address_b] <= data_b;
    q_b <= mem[address_b];
  end
endmodule

// Plain dual-clock FIFO: same model as dcfifo_mixed_widths with equal widths
module dcfifo #(
    parameter intended_device_family = "Cyclone V",
    parameter lpm_numwords = 4,
    parameter lpm_showahead = "OFF",
    parameter lpm_type = "dcfifo",
    parameter lpm_width = 8,
    parameter lpm_widthu = 2,
    parameter overflow_checking = "ON",
    parameter rdsync_delaypipe = 5,
    parameter underflow_checking = "ON",
    parameter use_eab = "ON",
    parameter wrsync_delaypipe = 5,
    parameter clocks_are_synchronized = "FALSE",
    parameter write_aclr_synch = "OFF",
    parameter read_aclr_synch = "OFF"
) (
    input  wire [lpm_width-1:0] data,
    input  wire                 rdclk,
    input  wire                 rdreq,
    input  wire                 wrclk,
    input  wire                 wrreq,
    input  wire                 aclr,
    output wire [lpm_width-1:0] q,
    output wire                 rdempty,
    output wire                 wrempty,
    output wire                 rdfull,
    output wire                 wrfull,
    output wire [lpm_widthu-1:0] rdusedw,
    output wire [lpm_widthu-1:0] wrusedw,
    output wire                 eccstatus
);
  dcfifo_mixed_widths #(
      .lpm_numwords(lpm_numwords), .lpm_showahead(lpm_showahead), .lpm_width(lpm_width),
      .lpm_widthu(lpm_widthu), .lpm_widthu_r(lpm_widthu), .lpm_width_r(lpm_width),
      .overflow_checking(overflow_checking), .underflow_checking(underflow_checking)
  ) f (
      .data(data), .rdclk(rdclk), .rdreq(rdreq), .wrclk(wrclk), .wrreq(wrreq), .aclr(aclr),
      .q(q), .rdempty(rdempty), .wrempty(wrempty), .rdfull(rdfull), .wrfull(wrfull),
      .rdusedw(rdusedw), .wrusedw(wrusedw), .eccstatus(eccstatus)
  );
endmodule

// Audio is irrelevant to save states; the real mixer needs an Altera audio PLL
module audio_mixer #(
    parameter DW = 16,
    parameter STEREO = 1
) (
    input  wire          clk_74b,
    input  wire          clk_audio,
    input  wire          reset,
    input  wire [3:0]    vol_att,
    input  wire [1:0]    mix,
    input  wire          is_signed,
    input  wire [DW-1:0] core_l,
    input  wire [DW-1:0] core_r,
    output wire          audio_mclk,
    output wire          audio_lrck,
    output wire          audio_dac
);
  assign audio_mclk = 0;
  assign audio_lrck = 0;
  assign audio_dac = 0;
endmodule
