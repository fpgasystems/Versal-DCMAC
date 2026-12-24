
/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

/// State machine for driving resets of the DCMAC, GT transceivers, and AXIS segmenters.
///
/// Clock domains:
///   sys_clk        - Free-running clock; also drives gtwiz_freerunning_clk
///   dcmac_core_clk - DCMAC Core Clock (780 MHz)
///   dcmac_axis_clk - DCMAC AXIS Clock (391 MHz)
///
///   tdm_clk        - s_axi_aclk of the DCMAC (PCS statistics TDM stream)
///
/// Input reset:
///   async_resetn   - Active-low reset from the shell, needs to be synchronized to sys_clk
///
module dcmac_reset_ctrl #(
    // Mask of the DCMAC serdes / channels (bit i = tx/rx_serdes_reset[i] and
    // tx/rx_chan_flush[i]) that the sequence releases; the others stay in
    // reset and flush. A 200GAUI-4 port p occupies channels p and p+1:
    //   3  (6'b000011): port 0 only, the single-QSFP default
    //   15 (6'b001111): ports 0 and 2, dual QSFP (set by tcl/dcmac.tcl when
    //                   dual_dcmac = 1)
    parameter integer ACTIVE_PORTS   = 3,
    // 0: wait for GT RX reset done forever. Otherwise give up after this many
    // sys_clk cycles: a quad without a signal may not finish its RX reset, and
    // must not keep the other port of this DCMAC down. Only the DCMAC RX waits
    // for it: the DCMAC TX is released on GT TX reset done, so the far end's
    // receiver sees a live signal while it resets and adapts (a TX held for the
    // whole wait left it dead, rx fec 0x00, until reconfiguration).
    parameter integer GT_WAIT_CYCLES = 0,
    // After gt_reset, GT reset-done is ignored for this many sys_clk cycles:
    // on a rerun it is still high from before until the GT wizard has seen the
    // reset, and the DCMAC must not be released on that stale done.
    parameter integer GT_DONE_GUARD_CYCLES = 10_000,
    // RX link recovery (after the reset sequence): a 200G port of ACTIVE_PORTS
    // whose RX is not up (stat_rx_status && stat_rx_aligned, from the PCS
    // statistics TDM stream) for RX_CHECK_CYCLES gets its GT quad's RX datapath
    // reset, with the DCMAC RX serdes of the port held, and is checked again.
    // Every RX_TX_EVERY-th attempt first resets the quad's TX datapath (DCMAC TX
    // serdes of the port held). A receiver that reset and adapted while the far
    // end was not yet sending stays dead (rx fec 0x00) until its GT RX is reset;
    // an empty cage just keeps retrying, which touches no other port.
    // After RX_FAST_TRIES failed attempts the period grows to RX_SLOW_CYCLES.
    // One GT reset at a time, as the GT wizard expects: the check period only
    // runs while the quad's TX and RX reset-done are both high (a reset from
    // anywhere else, such as a line-rate change, restarts it), and a TX reset is
    // followed by the RX reset only once TX reset-done is back (or after
    // RX_DONE_CYCLES). Overlapping datapath resets hung the GT reset sequence.
    // Nothing happens while the TDM stream is not running, nor while
    // rx_recover_off is high. 0 disables it.
    parameter integer RX_RECOVER      = 1,
    parameter integer RX_CHECK_CYCLES = 20_000_000,   // 200 ms at 100 MHz
    parameter integer RX_RST_CYCLES   = 10_000,       // GT datapath reset pulse
    parameter integer RX_HOLD_CYCLES  = 1_000_000,    // DCMAC serdes held after it
    parameter integer RX_SLOW_CYCLES  = 200_000_000,  // 2 s
    parameter integer RX_FAST_TRIES   = 40,
    parameter integer RX_TX_EVERY     = 8,
    parameter integer RX_DONE_CYCLES  = 200_000_000   // 2 s: wait for a GT reset-done
) (
    // Input clocks, reset
    input  logic        sys_clk,
    input  logic        dcmac_core_clk,
    input  logic        dcmac_axis_clk,
    input  logic        async_resetn,

    // GT transceiver reset — active-high, sys_clk domain, no CDC required
    output logic        gt_reset,
    input  logic        gt_reset_done_tx,
    input  logic        gt_reset_done_rx,

    // DCMAC TX resets, active-high
    output logic        tx_core_reset,
    output logic [5:0]  tx_chan_flush,
    output logic [5:0]  tx_serdes_reset,

    // DCMAC RX resets, active-high
    output logic        rx_core_reset,  
    output logic [5:0]  rx_serdes_reset,
    output logic [5:0]  rx_chan_flush, 

    // AXIS FIFOs & segmenters reset, active-low
    output logic        axis_resetn,

    // DCMAC PCS statistics TDM stream (s_axi_aclk of the DCMAC) for RX link recovery
    input  logic        tdm_clk,
    input  logic [43:0] rx_pcs_tdm_stats_data,
    input  logic        rx_pcs_tdm_stats_start,
    input  logic        rx_pcs_tdm_stats_valid,
    // Recovery paused while high, any clock: the ports are not 200G (dynamic_rate
    // at 100G, where the status bits decoded below do not apply). Tie to 0 otherwise.
    input  logic        rx_recover_off,

    // GT datapath resets per quad, active-high, sys_clk domain:
    // [0] the quad of port 0 (serdes lanes 0-3), [1] the quad of port 2 (lanes 4-7)
    output logic [1:0]  gt_rx_datapath_reset,
    output logic [1:0]  gt_tx_datapath_reset,
    // GT reset-done per quad (INTF0_rst_tx/rx_done_out), any clock
    input  logic [1:0]  gt_quad_tx_done,
    input  logic [1:0]  gt_quad_rx_done
);

localparam integer LONG_WAIT_CYCLES = 6_000_000;
// Held in reset and flush for good: the ports not in use
localparam logic [5:0] IDLE_PORTS = ~6'(ACTIVE_PORTS);

// FSM
typedef enum logic [4:0] {
    ST_INIT,
    ST_RESET_GT_AND_AXIS,
    ST_WAIT_GT_RST,
    ST_WAIT_INT_1,
    ST_RST_DCMAC_TX,
    ST_RST_DCMAC_TX_WAIT_1,
    ST_RST_DCMAC_TX_WAIT_2,
    ST_RST_DCMAC_TX_WAIT_3,
    ST_WAIT_INT_2,
    ST_RST_DCMAC_RX,
    ST_RST_DCMAC_RX_WAIT_1,
    ST_RST_DCMAC_RX_WAIT_2,
    ST_RST_DCMAC_RX_WAIT_3,
    ST_DONE
} state_t;

state_t      rst_state;
logic [31:0] clk_cnt;

// Pre-CDC signals; in sys_clk domain
logic        gt_reset_src;
logic [5:0]  tx_serdes_reset_src;
logic [5:0]  rx_serdes_reset_src;
logic        tx_core_reset_src;
logic [5:0]  tx_chan_flush_src;
logic        rx_core_reset_src;
logic [5:0]  rx_chan_flush_src;
logic        axis_resetn_src;

// Register GT reset done signals, in case they are not aligned in the same clock cycle.
// Only past the guard time after gt_reset: a done from before the GT reset (a rerun)
// must not count.
logic gt_reset_done_tx_r;
logic gt_reset_done_rx_r;
logic gt_done_valid;
// Set once the guard time after gt_reset has passed, cleared by the next gt_reset
logic gt_guard_ok;
// sys_clk cycles since gt_reset was released, saturating; for the RX wait
logic [31:0] gt_wait_cnt;
assign gt_done_valid = gt_guard_ok;

// Synchronize async_resetn to sys_clk domain
logic sys_resetn;
xpm_cdc_async_rst #(
    .DEST_SYNC_FF    (4),
    .INIT_SYNC_FF    (0),
    .RST_ACTIVE_HIGH (0)
) u_cdc_sys_resetn (
    .src_arst  (async_resetn),
    .dest_clk  (sys_clk),
    .dest_arst (sys_resetn)
);

always_ff @(posedge sys_clk) begin
    if (sys_resetn == 1'b0 || !gt_done_valid) begin
        gt_reset_done_tx_r <= 1'b0;
        gt_reset_done_rx_r <= 1'b0;
    end else begin
        if (gt_reset_done_tx) gt_reset_done_tx_r <= 1'b1;
        if (gt_reset_done_rx) gt_reset_done_rx_r <= 1'b1;
    end
end

always_ff @(posedge sys_clk) begin
    if (sys_resetn == 1'b0 || rst_state == ST_INIT || rst_state == ST_RESET_GT_AND_AXIS) begin
        gt_guard_ok <= 1'b0;
        gt_wait_cnt <= 32'b0;
    end else begin
        if (gt_wait_cnt >= GT_DONE_GUARD_CYCLES) gt_guard_ok <= 1'b1;
        if (gt_wait_cnt != 32'hFFFF_FFFF) gt_wait_cnt <= gt_wait_cnt + 1;
    end
end

// Reset FSM
// AXIS reset is kept in reset until entire reset sequence is complete preventing any packets in either direction
always_ff @(posedge sys_clk) begin
    if (sys_resetn == 1'b0) begin
        rst_state <= ST_INIT;

        // DCMAC held in reset (PG369: TX/RX core and serdes resets asserted
        // until the GT clocks are stable), released in order below
        gt_reset_src <= 1'b0;
        tx_core_reset_src <= 1'b1;
        tx_chan_flush_src <= 6'b111111;
        tx_serdes_reset_src <= 6'b111111;
        rx_core_reset_src <= 1'b1;
        rx_serdes_reset_src <= 6'b111111;
        rx_chan_flush_src <= 6'b111111;
        axis_resetn_src <= 1'b0;
        
        clk_cnt <= 32'b0;
    end else begin
        case (rst_state)
            // Short wait before kicking off reset sequence
            ST_INIT: begin
                if (clk_cnt == 32'd127) begin
                    clk_cnt <= 32'b0;
                    gt_reset_src <= 1'b1;
                    axis_resetn_src <= 1'b0;
                    tx_core_reset_src <= 1'b1;
                    tx_chan_flush_src <= 6'b111111;
                    tx_serdes_reset_src <= 6'b111111;
                    rx_core_reset_src <= 1'b1;
                    rx_serdes_reset_src <= 6'b111111;
                    rx_chan_flush_src <= 6'b111111;
                    rst_state <= ST_RESET_GT_AND_AXIS;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Hold GT reset for 8 cycles (though 1 cc should be sufficient)
            ST_RESET_GT_AND_AXIS: begin
                if (clk_cnt == 32'd7) begin
                    clk_cnt <= 32'b0;
                    gt_reset_src <= 1'b0;
                    rst_state <= ST_WAIT_GT_RST;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Wait for the GT TX reset to complete (does not depend on a far-end signal)
            ST_WAIT_GT_RST: begin
                if (gt_reset_done_tx_r ||
                    (GT_WAIT_CYCLES != 0 && clk_cnt == GT_WAIT_CYCLES)) begin
                    clk_cnt <= 32'b0;
                    rst_state <= ST_WAIT_INT_1;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Brief wait before reseting DCMAC
            ST_WAIT_INT_1: begin
                if (clk_cnt == 32'd127) begin
                    clk_cnt <= 32'b0;
                    rst_state <= ST_RST_DCMAC_TX;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Assert all DCMAC TX resets simultaneously
            ST_RST_DCMAC_TX: begin
                tx_core_reset_src <= 1'b1;
                tx_chan_flush_src <= 6'b111111;
                tx_serdes_reset_src <= 6'b111111;
                clk_cnt <= 32'b0;
                rst_state <= ST_RST_DCMAC_TX_WAIT_1;
            end

            // Per DCMAC specification, wait before releasing TX serdes reset first
            ST_RST_DCMAC_TX_WAIT_1: begin
                if (clk_cnt == 32'd63) begin
                    clk_cnt <= 32'b0;
                    tx_serdes_reset_src <= IDLE_PORTS;
                    rst_state <= ST_RST_DCMAC_TX_WAIT_2;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Per DCMAC specification, release core reset after
            ST_RST_DCMAC_TX_WAIT_2: begin
                if (clk_cnt == 32'd63) begin
                    clk_cnt <= 32'b0;
                    tx_core_reset_src <= 1'b0;
                    rst_state <= ST_RST_DCMAC_TX_WAIT_3;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // No stat_tx_local_fault port (only register), but we add a longer wait for reset to complete correctly before de-asserting
            ST_RST_DCMAC_TX_WAIT_3: begin
                if (clk_cnt == LONG_WAIT_CYCLES) begin
                    clk_cnt <= 32'b0;
                    tx_chan_flush_src <= IDLE_PORTS;
                    rst_state <= ST_WAIT_INT_2;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Short wait, then wait for the GT RX reset (or give up after GT_WAIT_CYCLES
            // since gt_reset) before releasing the DCMAC RX
            ST_WAIT_INT_2: begin
                if (clk_cnt >= 32'd63 &&
                    (gt_reset_done_rx_r || (GT_WAIT_CYCLES != 0 && gt_wait_cnt >= GT_WAIT_CYCLES))) begin
                    clk_cnt <= 32'b0;
                    rst_state <= ST_RST_DCMAC_RX;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Assert all DCMAC RX resets simultaneously
            ST_RST_DCMAC_RX: begin
                rx_core_reset_src <= 1'b1;
                rx_chan_flush_src <= 6'b111111;
                rx_serdes_reset_src <= 6'b111111;
                clk_cnt <= 32'b0;
                rst_state <= ST_RST_DCMAC_RX_WAIT_1;
            end

            // Wait 64cc before releasing RX core reset first (per DCMAC specification)
            ST_RST_DCMAC_RX_WAIT_1: begin
                if (clk_cnt == 32'd63) begin
                    clk_cnt <= 32'b0;
                    rx_core_reset_src <= 1'b0;
                    rst_state <= ST_RST_DCMAC_RX_WAIT_2;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Wait 64cc before releasing RX chan flush for active ports only
            ST_RST_DCMAC_RX_WAIT_2: begin
                if (clk_cnt == 32'd63) begin
                    clk_cnt <= 32'b0;
                    rx_chan_flush_src <= IDLE_PORTS;
                    rst_state <= ST_RST_DCMAC_RX_WAIT_3;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            // Finally, release RX serdes for active ports only
            // Also, deassert AXIS reset
            ST_RST_DCMAC_RX_WAIT_3: begin
                if (clk_cnt == 32'd63) begin
                    clk_cnt <= 32'b0;
                    rx_serdes_reset_src <= IDLE_PORTS;
                    axis_resetn_src <= 1'b1;
                    rst_state <= ST_DONE;
                end else begin
                    clk_cnt <= clk_cnt + 1;
                end
            end

            ST_DONE: begin
                // Steady-state, stay here
            end

            default: begin
                gt_reset_src  <= 1'b0;
                tx_core_reset_src <= 1'b0;
                tx_chan_flush_src <= IDLE_PORTS;
                tx_serdes_reset_src <= IDLE_PORTS;
                rx_core_reset_src <= 1'b0;
                rx_chan_flush_src <= IDLE_PORTS;
                rx_serdes_reset_src <= IDLE_PORTS;
                axis_resetn_src <= 1'b1;
                clk_cnt <= 32'b0;
                rst_state <= ST_DONE;
            end
        endcase
    end
end

// No clock synchronization required for these signals
assign gt_reset        = gt_reset_src;

//------------------------------------------------------------------------------
// RX link recovery
//------------------------------------------------------------------------------
// PCS statistics TDM (PG369 register map, "Description (PCS TDM Stats)"): a loop
// of 44 valid cycles, cycle 0 flagged by start. 200G port 0 reports on channel 0,
// port 2 on channel 2:
//   c0_stat_rx_status  cycle 4  bit 15     c0_stat_rx_aligned cycle 5  bit 30
//   c2_stat_rx_status  cycle 19 bit 31     c2_stat_rx_aligned cycle 19 bit 2
// A loop is used only when complete, and not the first one after reset.
localparam integer TDM_LOOP = 44;

logic tdm_resetn;
xpm_cdc_async_rst #(
    .DEST_SYNC_FF    (4),
    .INIT_SYNC_FF    (0),
    .RST_ACTIVE_HIGH (0)
) u_cdc_tdm_resetn (
    .src_arst  (async_resetn),
    .dest_clk  (tdm_clk),
    .dest_arst (tdm_resetn)
);

logic [5:0] tdm_cyc;
logic [1:0] tdm_loops;
logic       tdm_st0, tdm_al0, tdm_st2, tdm_al2;
logic [1:0] tdm_up;      // port 0, port 2 RX up, from the last complete loop
logic       tdm_tick;    // toggles on every complete loop
always_ff @(posedge tdm_clk) begin
    if (!tdm_resetn) begin
        tdm_cyc   <= 6'd63;
        tdm_loops <= 2'd0;
        tdm_up    <= 2'b00;
        tdm_tick  <= 1'b0;
        {tdm_st0, tdm_al0, tdm_st2, tdm_al2} <= 4'b0;
    end else if (rx_pcs_tdm_stats_valid) begin
        if (rx_pcs_tdm_stats_start) begin
            if (tdm_cyc == 6'(TDM_LOOP)) begin
                if (tdm_loops != 2'd0) begin
                    tdm_up   <= {tdm_st2 & tdm_al2, tdm_st0 & tdm_al0};
                    tdm_tick <= ~tdm_tick;
                end
                if (tdm_loops != 2'd3) tdm_loops <= tdm_loops + 2'd1;
            end
            tdm_cyc <= 6'd1;
        end else if (tdm_cyc != 6'd63) begin
            case (tdm_cyc)
                6'd4:  tdm_st0 <= rx_pcs_tdm_stats_data[15];
                6'd5:  tdm_al0 <= rx_pcs_tdm_stats_data[30];
                6'd19: begin
                    tdm_st2 <= rx_pcs_tdm_stats_data[31];
                    tdm_al2 <= rx_pcs_tdm_stats_data[2];
                end
                default: ;
            endcase
            tdm_cyc <= tdm_cyc + 6'd1;
        end
    end
end

logic [1:0] rx_up;
logic       rx_tick, rx_tick_d;
xpm_cdc_array_single #(
    .DEST_SYNC_FF   (4),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (0),
    .SRC_INPUT_REG  (1),
    .WIDTH          (3)
) u_cdc_rx_up (
    .src_clk  (tdm_clk),
    .src_in   ({tdm_tick, tdm_up}),
    .dest_clk (sys_clk),
    .dest_out ({rx_tick, rx_up})
);

// TDM stream alive: a complete loop within the last ~1 ms
logic [19:0] tdm_age;
logic        tdm_alive;
always_ff @(posedge sys_clk) begin
    rx_tick_d <= rx_tick;
    if (sys_resetn == 1'b0) begin
        tdm_age   <= '1;
        tdm_alive <= 1'b0;
    end else if (rx_tick != rx_tick_d) begin
        tdm_age   <= '0;
        tdm_alive <= 1'b1;
    end else if (tdm_age != '1) begin
        tdm_age   <= tdm_age + 1;
    end else begin
        tdm_alive <= 1'b0;
    end
end

logic rec_off;
xpm_cdc_single #(
    .DEST_SYNC_FF   (4),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (0),
    .SRC_INPUT_REG  (0)
) u_cdc_rec_off (
    .src_clk  (1'b0),
    .src_in   (rx_recover_off),
    .dest_clk (sys_clk),
    .dest_out (rec_off)
);

logic [1:0] q_tx_done, q_rx_done;
xpm_cdc_array_single #(
    .DEST_SYNC_FF   (4),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (0),
    .SRC_INPUT_REG  (0),
    .WIDTH          (4)
) u_cdc_quad_done (
    .src_clk  (1'b0),
    .src_in   ({gt_quad_rx_done, gt_quad_tx_done}),
    .dest_clk (sys_clk),
    .dest_out ({q_rx_done, q_tx_done})
);

typedef enum logic [2:0] { RS_WATCH, RS_TX, RS_TX_DONE, RS_RX, RS_RX_DONE, RS_HOLD } rec_state_t;
rec_state_t  rec_state [2];
logic [31:0] rec_cnt   [2];
logic [15:0] rec_tries [2];
logic [1:0]  rec_with_tx;
logic [1:0]  rec_seen_low;   // reset-done seen low since the pulse
logic [5:0]  rec_rx_serdes_hold;
logic [5:0]  rec_tx_serdes_hold;

localparam logic [5:0] PORT_CHANS [2] = '{6'b000011, 6'b001100};
localparam integer REC_LEAD = 64;   // serdes held this long before a GT reset pulse

always_comb begin
    rec_rx_serdes_hold = 6'b0;
    rec_tx_serdes_hold = 6'b0;
    for (int q = 0; q < 2; q++) begin
        if (rec_state[q] != RS_WATCH) begin
            rec_rx_serdes_hold |= PORT_CHANS[q];
            if (rec_with_tx[q]) rec_tx_serdes_hold |= PORT_CHANS[q];
        end
    end
end

for (genvar q = 0; q < 2; q++) begin : g_rec
    localparam bit ACTIVE = RX_RECOVER != 0 && (ACTIVE_PORTS & (1 << (2 * q))) != 0;
    wire quad_idle = q_tx_done[q] && q_rx_done[q];
    always_ff @(posedge sys_clk) begin
        if (sys_resetn == 1'b0 || rst_state != ST_DONE || !ACTIVE || rec_off) begin
            rec_state[q]            <= RS_WATCH;
            rec_cnt[q]              <= 32'b0;
            rec_tries[q]            <= 16'b0;
            rec_with_tx[q]          <= 1'b0;
            rec_seen_low[q]         <= 1'b0;
            gt_rx_datapath_reset[q] <= 1'b0;
            gt_tx_datapath_reset[q] <= 1'b0;
        end else begin
            case (rec_state[q])
                // Up, no status, or the quad in a reset: wait. Down for the
                // check time with the quad idle: reset it.
                RS_WATCH: begin
                    if (rx_up[q] || !tdm_alive || !quad_idle) begin
                        rec_cnt[q] <= 32'b0;
                        if (rx_up[q]) rec_tries[q] <= 16'b0;
                    end else if (rec_cnt[q] >= ((rec_tries[q] >= RX_FAST_TRIES) ? RX_SLOW_CYCLES : RX_CHECK_CYCLES)) begin
                        rec_cnt[q]     <= 32'b0;
                        rec_with_tx[q] <= RX_TX_EVERY != 0 && (rec_tries[q] % RX_TX_EVERY) == RX_TX_EVERY - 1;
                        if (rec_tries[q] != 16'hFFFF) rec_tries[q] <= rec_tries[q] + 16'd1;
                        rec_state[q]   <= (RX_TX_EVERY != 0 && (rec_tries[q] % RX_TX_EVERY) == RX_TX_EVERY - 1)
                                          ? RS_TX : RS_RX;
                    end else begin
                        rec_cnt[q] <= rec_cnt[q] + 32'd1;
                    end
                end
                // DCMAC serdes of the port held from here (always_comb above).
                // A pulse on one datapath reset, then its reset-done back.
                RS_TX, RS_RX: begin
                    if (rec_cnt[q] < 32'(REC_LEAD - 1)) begin
                        if (!quad_idle) begin
                            // the quad went into a reset from elsewhere: back off
                            rec_cnt[q]     <= 32'b0;
                            rec_with_tx[q] <= 1'b0;
                            rec_state[q]   <= RS_WATCH;
                        end else begin
                            rec_cnt[q] <= rec_cnt[q] + 32'd1;
                        end
                    end else if (rec_cnt[q] == 32'(REC_LEAD - 1)) begin
                        if (rec_state[q] == RS_TX) gt_tx_datapath_reset[q] <= 1'b1;
                        else                       gt_rx_datapath_reset[q] <= 1'b1;
                        rec_cnt[q] <= rec_cnt[q] + 32'd1;
                    end else if (rec_cnt[q] >= 32'(REC_LEAD - 1 + RX_RST_CYCLES)) begin
                        gt_tx_datapath_reset[q] <= 1'b0;
                        gt_rx_datapath_reset[q] <= 1'b0;
                        rec_cnt[q]              <= 32'b0;
                        rec_seen_low[q]         <= 1'b0;
                        rec_state[q]            <= (rec_state[q] == RS_TX) ? RS_TX_DONE : RS_RX_DONE;
                    end else begin
                        rec_cnt[q] <= rec_cnt[q] + 32'd1;
                    end
                end
                RS_TX_DONE, RS_RX_DONE: begin
                    if (!((rec_state[q] == RS_TX_DONE) ? q_tx_done[q] : q_rx_done[q]))
                        rec_seen_low[q] <= 1'b1;
                    if (rec_seen_low[q] && ((rec_state[q] == RS_TX_DONE) ? q_tx_done[q] : q_rx_done[q])) begin
                        rec_cnt[q]   <= 32'b0;
                        rec_state[q] <= (rec_state[q] == RS_TX_DONE) ? RS_RX : RS_HOLD;
                    end else if (rec_cnt[q] >= 32'(RX_DONE_CYCLES)) begin
                        // no reset-done: no further pulse into this quad; WATCH waits
                        // until it is idle again
                        rec_cnt[q]   <= 32'b0;
                        rec_state[q] <= RS_HOLD;
                    end else begin
                        rec_cnt[q] <= rec_cnt[q] + 32'd1;
                    end
                end
                // Serdes held a little longer, then watch again with a full period
                RS_HOLD: begin
                    if (rec_cnt[q] == RX_HOLD_CYCLES) begin
                        rec_cnt[q]     <= 32'b0;
                        rec_with_tx[q] <= 1'b0;
                        rec_state[q]   <= RS_WATCH;
                    end else begin
                        rec_cnt[q] <= rec_cnt[q] + 32'd1;
                    end
                end
                default: rec_state[q] <= RS_WATCH;
            endcase
        end
    end
end

assign tx_serdes_reset = tx_serdes_reset_src | rec_tx_serdes_hold;
assign rx_serdes_reset = rx_serdes_reset_src | rec_rx_serdes_hold;

// Signals requiring synchronization
xpm_cdc_async_rst #(
    .DEST_SYNC_FF    (4),
    .INIT_SYNC_FF    (0),
    .RST_ACTIVE_HIGH (1)
) u_cdc_tx_core_reset (
    .src_arst  (tx_core_reset_src),
    .dest_clk  (dcmac_core_clk),
    .dest_arst (tx_core_reset)
);

xpm_cdc_async_rst #(
    .DEST_SYNC_FF    (4),
    .INIT_SYNC_FF    (0),
    .RST_ACTIVE_HIGH (1)
) u_cdc_rx_core_reset (
    .src_arst  (rx_core_reset_src),
    .dest_clk  (dcmac_core_clk),
    .dest_arst (rx_core_reset)
);

xpm_cdc_array_single #(
    .DEST_SYNC_FF   (4),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (1),
    .SRC_INPUT_REG  (1),
    .WIDTH          (6)
) u_cdc_tx_chan_flush (
    .src_clk  (sys_clk),
    .src_in   (tx_chan_flush_src),
    .dest_clk (dcmac_axis_clk),
    .dest_out (tx_chan_flush)
);

xpm_cdc_array_single #(
    .DEST_SYNC_FF   (4),
    .INIT_SYNC_FF   (0),
    .SIM_ASSERT_CHK (1),
    .SRC_INPUT_REG  (1),
    .WIDTH          (6)
) u_cdc_rx_chan_flush (
    .src_clk  (sys_clk),
    .src_in   (rx_chan_flush_src),
    .dest_clk (dcmac_axis_clk),
    .dest_out (rx_chan_flush)
);

xpm_cdc_async_rst #(
    .DEST_SYNC_FF    (4),
    .INIT_SYNC_FF    (0),
    .RST_ACTIVE_HIGH (0) 
) u_cdc_axis_resetn (
    .src_arst  (axis_resetn_src),
    .dest_clk  (dcmac_axis_clk),
    .dest_arst (axis_resetn)
);

endmodule