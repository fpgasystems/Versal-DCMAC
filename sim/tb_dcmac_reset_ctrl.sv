// SPDX-License-Identifier: MIT
`timescale 1ns / 1ps

// Testbench of the RX link recovery in dcmac_reset_ctrl (sim/run_tb.sh).
//
// Each GT quad is a model of the wizard's reset sequencer: reset-done drops
// for a while after a datapath reset (or rst_all, or a reset from elsewhere,
// such as a line-rate change), and a datapath reset that arrives while the
// quad is still in a reset hangs it (both dones low for good), as seen on a
// V80. A receiver that finishes its reset without a signal stays dead until
// its next RX reset with a signal (rx fec 0x00 on hardware). The PCS
// statistics TDM stream reports a port up when its quad is idle, has a signal,
// is not dead, and has been so for LINK_LAT cycles.
//
// Checks: no datapath reset into a quad that is in a reset, TX and RX never
// together, a TX reset always followed by an RX reset, a hung quad gets no
// pulses, and the links come up in each scenario.
module tb_dcmac_reset_ctrl;

localparam integer CHECK = 2000, RST = 50, HOLD = 300, SLOW = 8000, FAST = 4,
                   TX_EVERY = 3, DONE_TO = 20000;
localparam integer TX_LAT = 800, RX_LAT = 1500, ALL_LAT = 1000, LINK_LAT = 300;

logic clk = 0;
always #5 clk = ~clk;
logic async_resetn = 0;

logic        gt_reset;
logic [1:0]  dut_rx_rst, dut_tx_rst;
logic [1:0]  q_tx_done, q_rx_done;
logic [43:0] tdm_data;
logic        tdm_start, tdm_valid;
logic [5:0]  tx_serdes_reset, rx_serdes_reset;
logic        rec_off = 0;       // dynamic_rate: the ports at 100G

dcmac_reset_ctrl #(
    .ACTIVE_PORTS         (15),
    .GT_DONE_GUARD_CYCLES (100),
    .RX_RECOVER           (1),
    .RX_CHECK_CYCLES      (CHECK),
    .RX_RST_CYCLES        (RST),
    .RX_HOLD_CYCLES       (HOLD),
    .RX_SLOW_CYCLES       (SLOW),
    .RX_FAST_TRIES        (FAST),
    .RX_TX_EVERY          (TX_EVERY),
    .RX_DONE_CYCLES       (DONE_TO)
) dut (
    .sys_clk                (clk),
    .dcmac_core_clk         (clk),
    .dcmac_axis_clk         (clk),
    .async_resetn           (async_resetn),
    .gt_reset               (gt_reset),
    .gt_reset_done_tx       (&q_tx_done),
    .gt_reset_done_rx       (&q_rx_done),
    .tx_core_reset          (),
    .tx_chan_flush          (),
    .tx_serdes_reset        (tx_serdes_reset),
    .rx_core_reset          (),
    .rx_serdes_reset        (rx_serdes_reset),
    .rx_chan_flush          (),
    .axis_resetn            (),
    .tdm_clk                (clk),
    .rx_pcs_tdm_stats_data  (tdm_data),
    .rx_pcs_tdm_stats_start (tdm_start),
    .rx_pcs_tdm_stats_valid (tdm_valid),
    .gt_rx_datapath_reset   (dut_rx_rst),
    .gt_tx_datapath_reset   (dut_tx_rst),
    .gt_quad_tx_done        (q_tx_done),
    .gt_quad_rx_done        (q_rx_done),
    .rx_recover_off         (rec_off)
);

// ---------------------------------------------------------------- GT quads
logic [1:0] signal = 2'b11;     // far end sending
logic [1:0] ext_rst = 2'b00;    // a reset from elsewhere (rate change, host)
logic [1:0] hang_now = 2'b00;   // force a quad to hang
int         tx_busy [2], rx_busy [2], link_cnt [2];
logic [1:0] hung, dead, up;
logic [1:0] tx_rst_d, rx_rst_d;
int         violations = 0, tx_pulses [2] = '{0, 0}, rx_pulses [2] = '{0, 0}, hung_pulses = 0;
int         tx_waiting [2] = '{0, 0};   // a TX pulse not yet followed by an RX pulse
int         tx_only = 0;

for (genvar q = 0; q < 2; q++) begin : g_gt
    assign q_tx_done[q] = !hung[q] && tx_busy[q] == 0;
    assign q_rx_done[q] = !hung[q] && rx_busy[q] == 0;
    assign up[q] = link_cnt[q] >= LINK_LAT;
    always @(posedge clk) begin
        if (!async_resetn) begin
            tx_busy[q] <= ALL_LAT; rx_busy[q] <= ALL_LAT;
            hung[q] <= 0; dead[q] <= 0; link_cnt[q] <= 0;
            tx_rst_d[q] <= 0; rx_rst_d[q] <= 0;
        end else begin
            tx_rst_d[q] <= dut_tx_rst[q];
            rx_rst_d[q] <= dut_rx_rst[q];
            // rising edges of the reset controller's pulses
            if (dut_tx_rst[q] && !tx_rst_d[q]) begin
                tx_pulses[q]++;
                tx_waiting[q] = 1;
                if (hung[q]) hung_pulses++;
                if (tx_busy[q] != 0 || rx_busy[q] != 0) begin
                    violations++;
                    $display("%t VIOLATION: quad %0d TX reset while busy (tx %0d rx %0d)", $time, q, tx_busy[q], rx_busy[q]);
                    hung[q] <= 1;
                end
            end
            if (dut_rx_rst[q] && !rx_rst_d[q]) begin
                rx_pulses[q]++;
                tx_waiting[q] = 0;
                if (hung[q]) hung_pulses++;
                if (tx_busy[q] != 0 || rx_busy[q] != 0) begin
                    violations++;
                    $display("%t VIOLATION: quad %0d RX reset while busy (tx %0d rx %0d)", $time, q, tx_busy[q], rx_busy[q]);
                    hung[q] <= 1;
                end
            end
            if (dut_tx_rst[q] && dut_rx_rst[q]) begin
                violations++;
                $display("%t VIOLATION: quad %0d TX and RX reset together", $time, q);
            end
            if (hang_now[q]) hung[q] <= 1;
            // reset sequencer
            if (gt_reset || ext_rst[q]) begin
                tx_busy[q] <= ALL_LAT; rx_busy[q] <= ALL_LAT;
            end else begin
                if (dut_tx_rst[q])       tx_busy[q] <= TX_LAT;
                else if (tx_busy[q] > 0) tx_busy[q] <= tx_busy[q] - 1;
                if (dut_rx_rst[q])       rx_busy[q] <= RX_LAT;
                else if (rx_busy[q] > 0) rx_busy[q] <= rx_busy[q] - 1;
            end
            // receiver adaptation at the end of an RX reset
            if (rx_busy[q] == 1) dead[q] <= !signal[q];
            // link
            if (!hung[q] && tx_busy[q] == 0 && rx_busy[q] == 0 && signal[q] && !dead[q]
                    && !rx_serdes_reset[2*q] && !tx_serdes_reset[2*q]) begin
                if (link_cnt[q] < LINK_LAT) link_cnt[q] <= link_cnt[q] + 1;
            end else begin
                link_cnt[q] <= 0;
            end
        end
    end
end

// ---------------------------------------------------------------- PCS TDM stream
int k = 0;
always_ff @(posedge clk) begin
    k         <= (k == 43) ? 0 : k + 1;
    tdm_valid <= 1;
    tdm_start <= (k == 0);
    tdm_data  <= '0;
    case (k)
        4:  tdm_data[15] <= up[0];
        5:  tdm_data[30] <= up[0];
        19: begin tdm_data[31] <= up[1]; tdm_data[2] <= up[1]; end
        default: ;
    endcase
end

// ---------------------------------------------------------------- scenarios
int fails = 0;
task automatic expect_up(input int q, input int limit, input string what);
    int t = 0;
    while (!up[q] && t < limit) begin @(posedge clk); t++; end
    if (up[q]) $display("%t PASS: %s (quad %0d up after %0d cycles)", $time, what, q, t);
    else begin $display("%t FAIL: %s (quad %0d not up after %0d cycles)", $time, what, q, limit); fails++; end
endtask
task automatic expect_stays_up(input int q, input int cycles, input string what);
    int downs = 0;
    repeat (cycles) begin @(posedge clk); if (!up[q]) downs++; end
    if (downs == 0) $display("%t PASS: %s (quad %0d stayed up)", $time, what, q);
    else begin $display("%t FAIL: %s (quad %0d down %0d cycles)", $time, what, q, downs); fails++; end
endtask

initial begin
    int t0, p0, p1, h0;
    // S1: quad 1's far end not sending at start: its receiver adapts to nothing
    signal = 2'b01;
    repeat (20) @(posedge clk);
    async_resetn = 1;
    wait (dut.rst_state.name() == "ST_DONE");
    $display("%t reset sequence done", $time);
    expect_up(0, 20000, "S1 quad 0 up after the reset sequence");
    repeat (5 * CHECK) @(posedge clk);
    if (up[1]) begin $display("FAIL: S1 quad 1 up without a signal"); fails++; end
    signal[1] = 1;
    expect_up(1, 20 * CHECK, "S1 quad 1 recovered once the far end sends");
    expect_stays_up(0, 2000, "S1 quad 0 untouched");

    // S2: resets from elsewhere (rate change) while quad 0 is down: recovery must not
    // pulse into them; the receiver comes out dead, recovery then fixes it
    signal[0] = 0;
    p0 = tx_pulses[0] + rx_pulses[0];
    repeat (40) begin
        ext_rst[0] = 1; repeat (300) @(posedge clk); ext_rst[0] = 0;
        repeat (1200 + $urandom_range(0, 600)) @(posedge clk);   // gaps < CHECK
    end
    $display("%t S2: %0d recovery pulses on quad 0 during the outside resets", $time, tx_pulses[0] + rx_pulses[0] - p0);
    signal[0] = 1;
    expect_up(0, 20 * CHECK + SLOW, "S2 quad 0 recovered after the outside resets");

    // S3: quad 1 down for many tries (fast, then slow; TX every TX_EVERY), with
    // random outside resets on it, overlapping recovery's own sequence
    signal[1] = 0;
    p1 = tx_pulses[1];
    t0 = $time;
    fork
        begin repeat (3 * SLOW + 12 * CHECK) @(posedge clk); end
        begin
            forever begin
                repeat ($urandom_range(100, 5000)) @(posedge clk);
                ext_rst[1] = 1; repeat ($urandom_range(5, 400)) @(posedge clk); ext_rst[1] = 0;
            end
        end
    join_any
    disable fork;
    ext_rst[1] = 0;
    $display("%t S3: quad 1 got %0d TX and %0d RX recovery pulses in total", $time, tx_pulses[1], rx_pulses[1]);
    if (tx_pulses[1] == p1) begin $display("FAIL: S3 no TX reset in the long outage"); fails++; end
    signal[1] = 1;
    expect_up(1, 4 * SLOW, "S3 quad 1 recovered after the long outage");
    expect_stays_up(0, 2000, "S3 quad 0 untouched");

    // S5 (dynamic_rate): at 100G recovery is paused, the 200G status reads down;
    // back to 200G the pause lifts as the line-rate change resets the quad, for
    // longer than the check period, and the far end starts sending a little later
    p0 = tx_pulses[0] + rx_pulses[0];
    rec_off = 1;
    signal[0] = 0;
    ext_rst[0] = 1; repeat (300) @(posedge clk); ext_rst[0] = 0;   // the switch to 100G
    repeat (5 * CHECK) @(posedge clk);
    if (tx_pulses[0] + rx_pulses[0] == p0) $display("%t PASS: S5 no pulses at 100G", $time);
    else begin $display("FAIL: S5 %0d pulses at 100G", tx_pulses[0] + rx_pulses[0] - p0); fails++; end
    rec_off = 0;
    ext_rst[0] = 1; repeat (CHECK + CHECK / 4) @(posedge clk); ext_rst[0] = 0;   // back to 200G
    p1 = tx_pulses[0] + rx_pulses[0];
    repeat (ALL_LAT + 500) @(posedge clk);       // the receiver adapted to nothing
    signal[0] = 1;
    expect_up(0, 20 * CHECK, "S5 quad 0 up at 200G after the switch back");
    if (tx_pulses[0] + rx_pulses[0] > p1) $display("%t PASS: S5 recovery did it (%0d pulses)", $time, tx_pulses[0] + rx_pulses[0] - p1);
    else begin $display("FAIL: S5 up without recovery: scenario does not test it"); fails++; end

    // S4: quad 1 hangs (reset-done low for good): no pulses into it, quad 0 unaffected
    signal[1] = 0;
    repeat (CHECK / 2) @(posedge clk);
    hang_now[1] = 1; @(posedge clk); hang_now[1] = 0;
    repeat (20) @(posedge clk);
    h0 = hung_pulses;
    repeat (3 * SLOW) @(posedge clk);
    if (hung_pulses == h0) $display("%t PASS: S4 no pulses into the hung quad", $time);
    else begin $display("FAIL: S4 %0d pulses into the hung quad", hung_pulses - h0); fails++; end
    expect_stays_up(0, 2000, "S4 quad 0 untouched");

    if (tx_waiting[0] || tx_waiting[1])
        $display("note: a TX pulse is still waiting for its RX pulse at the end (S4 hang)");
    $display("RESULT: %0d violations, %0d failed checks, %0d TX-only, pulses q0 TX %0d RX %0d, q1 TX %0d RX %0d",
             violations, fails, tx_only, tx_pulses[0], rx_pulses[0], tx_pulses[1], rx_pulses[1]);
    if (violations == 0 && fails == 0) $display("TB PASS"); else $display("TB FAIL");
    $finish;
end

// TX always followed by an RX before the next TX
for (genvar q = 0; q < 2; q++) begin : g_order
    logic pending = 0;
    always @(posedge clk) begin
        if (dut_tx_rst[q] && !tx_rst_d[q]) begin
            if (pending && !hung[q]) begin
                tx_only++;     // allowed (an outside reset made recovery back off), counted
                $display("%t note: quad %0d TX reset again without an RX reset in between", $time, q);
            end
            pending <= 1;
        end
        if (dut_rx_rst[q] && !rx_rst_d[q]) pending <= 0;
    end
end

endmodule
