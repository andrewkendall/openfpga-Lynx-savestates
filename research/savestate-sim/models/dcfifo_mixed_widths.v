// Simulation-only behavioural model of Intel's dcfifo_mixed_widths, covering what the Pocket
// save-state controller uses:
//   * write width lpm_width, read width lpm_width_r (one must be a multiple of the other)
//   * wide write / narrow read: the least significant part of a written word is read first
//   * narrow write / wide read: the first written word lands in the least significant part
//   * lpm_showahead = "OFF": q changes only on a read (rdreq while not empty)
//   * rdempty / wrempty are each side's view of the other pointer through a short synchroniser,
//     so they lag the opposite clock domain by a few cycles, like the real FIFO
//   * aclr clears both sides
// Overflow and underflow are reported with $error and counted, because in the real part
// (overflow_checking = "OFF") they silently corrupt data.
`timescale 1ns/1ps
module dcfifo_mixed_widths #(
    parameter intended_device_family = "Cyclone V",
    parameter lpm_numwords = 4,
    parameter lpm_showahead = "OFF",
    parameter lpm_type = "dcfifo_mixed_widths",
    parameter lpm_width = 32,
    parameter lpm_widthu = 2,
    parameter lpm_widthu_r = 2,
    parameter lpm_width_r = 32,
    parameter overflow_checking = "ON",
    parameter rdsync_delaypipe = 5,
    parameter underflow_checking = "ON",
    parameter use_eab = "ON",
    parameter wrsync_delaypipe = 5,
    parameter write_aclr_synch = "OFF",
    parameter clocks_are_synchronized = "FALSE"
) (
    input  wire [lpm_width-1:0]   data,
    input  wire                   rdclk,
    input  wire                   rdreq,
    input  wire                   wrclk,
    input  wire                   wrreq,
    input  wire                   aclr,
    output reg  [lpm_width_r-1:0] q = 0,
    output wire                   rdempty,
    output wire                   wrempty,
    output wire                   rdfull,
    output wire                   wrfull,
    output wire [lpm_widthu_r-1:0] rdusedw,
    output wire [lpm_widthu-1:0]  wrusedw,
    output wire                   eccstatus
);
  // storage in units of the narrower width
  localparam UNIT = (lpm_width < lpm_width_r) ? lpm_width : lpm_width_r;
  localparam WR_UNITS = lpm_width / UNIT;
  localparam RD_UNITS = lpm_width_r / UNIT;
  localparam DEPTH_UNITS = lpm_numwords * WR_UNITS;  // lpm_numwords counts write-side words

  reg [UNIT-1:0] mem [0:DEPTH_UNITS-1];

  // free-running unit counters (never wrap in practice for a test)
  integer wr_units = 0;       // units written (write domain)
  integer rd_units = 0;       // units read    (read domain)
  integer wr_units_s1 = 0, wr_units_s2 = 0, wr_units_s3 = 0;  // write ptr seen by read side
  integer rd_units_s1 = 0, rd_units_s2 = 0, rd_units_s3 = 0;  // read ptr seen by write side

  integer overflow_count = 0;
  integer underflow_count = 0;

  // read side
  wire [31:0] rd_avail = wr_units_s3 - rd_units;
  assign rdempty = rd_avail < RD_UNITS;
  assign rdfull = rd_avail >= DEPTH_UNITS;
  assign rdusedw = rd_avail / RD_UNITS;

  // write side
  wire [31:0] wr_used = wr_units - rd_units_s3;
  assign wrempty = wr_used == 0;
  assign wrfull = wr_used + WR_UNITS > DEPTH_UNITS;
  assign wrusedw = wr_used / WR_UNITS;
  assign eccstatus = 1'b0;

  integer i;
  reg [lpm_width_r-1:0] rd_word;

  always @(posedge wrclk or posedge aclr) begin
    if (aclr) begin
      wr_units <= 0;
      rd_units_s1 <= 0; rd_units_s2 <= 0; rd_units_s3 <= 0;
    end else begin
      rd_units_s1 <= rd_units; rd_units_s2 <= rd_units_s1; rd_units_s3 <= rd_units_s2;
      if (wrreq) begin
        if (wr_units - rd_units + WR_UNITS > DEPTH_UNITS) begin
          overflow_count = overflow_count + 1;
          $error("%m: OVERFLOW at t=%0t (write while full; real FIFO would corrupt data)", $time);
        end
        for (i = 0; i < WR_UNITS; i = i + 1)
          mem[(wr_units + i) % DEPTH_UNITS] <= data[i*UNIT +: UNIT];
        wr_units <= wr_units + WR_UNITS;
      end
    end
  end

  always @(posedge rdclk or posedge aclr) begin
    if (aclr) begin
      rd_units <= 0;
      wr_units_s1 <= 0; wr_units_s2 <= 0; wr_units_s3 <= 0;
    end else begin
      wr_units_s1 <= wr_units; wr_units_s2 <= wr_units_s1; wr_units_s3 <= wr_units_s2;
      if (rdreq) begin
        if (rdempty) begin
          underflow_count = underflow_count + 1;
          if (underflow_checking == "OFF")
            $error("%m: UNDERFLOW at t=%0t (read while empty, no underflow protection)", $time);
          // underflow_checking ON: the read is ignored
        end else begin
          for (i = 0; i < RD_UNITS; i = i + 1)
            rd_word[i*UNIT +: UNIT] = mem[(rd_units + i) % DEPTH_UNITS];
          q <= rd_word;
          rd_units <= rd_units + RD_UNITS;
        end
      end
    end
  end
endmodule
