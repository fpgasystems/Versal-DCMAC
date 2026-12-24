
/**
 * This file is part of Coyote <https://github.com/fpgasystems/Coyote>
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

// Simple Verilog wrapper for the DCMAC reset controller, allowing it to be included in the block diagram
module dcmac_reset_ctrl_wrapper #(
    parameter integer ACTIVE_PORTS   = 3,
    parameter integer GT_WAIT_CYCLES = 0,
    parameter integer GT_DONE_GUARD_CYCLES = 10000,
    parameter integer RX_RECOVER      = 1,
    parameter integer RX_CHECK_CYCLES = 20000000,
    parameter integer RX_RST_CYCLES   = 10000,
    parameter integer RX_HOLD_CYCLES  = 1000000,
    parameter integer RX_SLOW_CYCLES  = 200000000,
    parameter integer RX_FAST_TRIES   = 40,
    parameter integer RX_TX_EVERY     = 8,
    parameter integer RX_DONE_CYCLES  = 200000000
) (
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 sys_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_RESET gt_reset:tx_serdes_reset:rx_serdes_reset" *)
    input  wire        sys_clk,

    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 dcmac_core_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_RESET tx_core_reset:rx_core_reset" *)
    input  wire        dcmac_core_clk,

    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 dcmac_axis_clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_RESET axis_resetn:tx_chan_flush:rx_chan_flush" *)
    input  wire        dcmac_axis_clk,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 async_resetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire        async_resetn,

    input  wire        gt_reset_done_tx,
    input  wire        gt_reset_done_rx,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 gt_reset RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire        gt_reset,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 tx_core_reset RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire        tx_core_reset,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 tx_chan_flush RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire [5:0]  tx_chan_flush,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 tx_serdes_reset RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire [5:0]  tx_serdes_reset,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rx_core_reset RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire        rx_core_reset,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rx_serdes_reset RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire [5:0]  rx_serdes_reset,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rx_chan_flush RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_HIGH" *)
    output wire [5:0]  rx_chan_flush,

    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 axis_resetn RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    output wire        axis_resetn,

    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 tdm_clk CLK" *)
    input  wire        tdm_clk,
    input  wire [43:0] rx_pcs_tdm_stats_data,
    input  wire        rx_pcs_tdm_stats_start,
    input  wire        rx_pcs_tdm_stats_valid,
    input  wire        rx_recover_off,

    output wire        gt_rx_datapath_reset_0,
    output wire        gt_rx_datapath_reset_1,
    output wire        gt_tx_datapath_reset_0,
    output wire        gt_tx_datapath_reset_1,

    input  wire        gt_quad_tx_done_0,
    input  wire        gt_quad_tx_done_1,
    input  wire        gt_quad_rx_done_0,
    input  wire        gt_quad_rx_done_1
);

    dcmac_reset_ctrl #(
        .ACTIVE_PORTS   (ACTIVE_PORTS),
        .GT_WAIT_CYCLES (GT_WAIT_CYCLES),
        .GT_DONE_GUARD_CYCLES (GT_DONE_GUARD_CYCLES),
        .RX_RECOVER      (RX_RECOVER),
        .RX_CHECK_CYCLES (RX_CHECK_CYCLES),
        .RX_RST_CYCLES   (RX_RST_CYCLES),
        .RX_HOLD_CYCLES  (RX_HOLD_CYCLES),
        .RX_SLOW_CYCLES  (RX_SLOW_CYCLES),
        .RX_FAST_TRIES   (RX_FAST_TRIES),
        .RX_TX_EVERY     (RX_TX_EVERY),
        .RX_DONE_CYCLES  (RX_DONE_CYCLES)
    ) inst_dcmac_reset_ctrl (
        .sys_clk          (sys_clk),
        .dcmac_core_clk   (dcmac_core_clk),
        .dcmac_axis_clk   (dcmac_axis_clk),
        .async_resetn     (async_resetn),
        .gt_reset         (gt_reset),
        .gt_reset_done_tx (gt_reset_done_tx),
        .gt_reset_done_rx (gt_reset_done_rx),
        .tx_core_reset    (tx_core_reset),
        .tx_chan_flush    (tx_chan_flush),
        .tx_serdes_reset  (tx_serdes_reset),
        .rx_core_reset    (rx_core_reset),
        .rx_serdes_reset  (rx_serdes_reset),
        .rx_chan_flush    (rx_chan_flush),
        .axis_resetn      (axis_resetn),
        .tdm_clk                (tdm_clk),
        .rx_pcs_tdm_stats_data  (rx_pcs_tdm_stats_data),
        .rx_pcs_tdm_stats_start (rx_pcs_tdm_stats_start),
        .rx_pcs_tdm_stats_valid (rx_pcs_tdm_stats_valid),
        .rx_recover_off         (rx_recover_off),
        .gt_rx_datapath_reset   ({gt_rx_datapath_reset_1, gt_rx_datapath_reset_0}),
        .gt_tx_datapath_reset   ({gt_tx_datapath_reset_1, gt_tx_datapath_reset_0}),
        .gt_quad_tx_done        ({gt_quad_tx_done_1, gt_quad_tx_done_0}),
        .gt_quad_rx_done        ({gt_quad_rx_done_1, gt_quad_rx_done_0})
    );

endmodule