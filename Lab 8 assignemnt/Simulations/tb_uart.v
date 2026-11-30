`timescale 1ns / 1ps
// =============================================================================
// tb_uart.v  —  Self-checking loopback testbench for uart_tx + uart_rx (8O1)
//
// Tests:
//   1. Single-byte loopback — verify correct data, no parity error
//   2. Multi-byte loopback — several bytes back-to-back
//   3. Bad-parity injection — manually drive a frame with wrong parity bit
//      and verify parity_err fires while data_valid also fires
//
// CLKS_PER_BIT is set to 20 for simulation speed.
// Hardware uses CLKS_PER_BIT = 434 (50 MHz / 115 200 baud).
// =============================================================================
module tb_uart;

    // ── Simulation parameters ────────────────────────────────────────────────
    localparam CLK_PERIOD     = 20;    // ns  (50 MHz)
    localparam CLKS_PER_BIT   = 20;    // simulation speed; hardware = 434
    localparam BIT_PERIOD_NS  = CLK_PERIOD * CLKS_PER_BIT;

    // ── DUT signals ──────────────────────────────────────────────────────────
    reg  clk   = 0;
    reg  rst_n = 0;

    // PC-side transmitter → FPGA receiver (loopback)
    reg  [7:0] pc_tx_data  = 8'h00;
    reg        pc_tx_start = 1'b0;
    wire       pc_tx_out;
    wire       pc_tx_busy;

    // Bad-parity mux
    reg        bad_parity_mode = 1'b0;
    reg        bad_parity_line = 1'b1;    // idle high

    wire uart_rx_in = bad_parity_mode ? bad_parity_line : pc_tx_out;

    // FPGA receiver
    wire [7:0] fpga_rx_data;
    wire       fpga_rx_valid;
    wire       fpga_rx_parity_err;

    integer pass_count = 0;
    integer fail_count = 0;

    // ── DUT instantiation ────────────────────────────────────────────────────
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_tx (
        .clk      (clk),
        .rst_n    (rst_n),
        .data_in  (pc_tx_data),
        .tx_start (pc_tx_start),
        .tx_out   (pc_tx_out),
        .tx_busy  (pc_tx_busy)
    );

    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_rx (
        .clk        (clk),
        .rst_n      (rst_n),
        .rx_in      (uart_rx_in),
        .data_out   (fpga_rx_data),
        .data_valid (fpga_rx_valid),
        .parity_err (fpga_rx_parity_err)
    );

    // ── Clock ────────────────────────────────────────────────────────────────
    always #(CLK_PERIOD/2) clk = ~clk;

    // ── Send one byte via uart_tx ─────────────────────────────────────────────
    task send_byte;
        input [7:0] data;
        begin
            @(posedge clk);
            while (pc_tx_busy) @(posedge clk);
            pc_tx_data  <= data;
            pc_tx_start <= 1'b1;
            @(posedge clk);
            pc_tx_start <= 1'b0;
            // Wait for transmission to finish
            @(posedge clk);
            while (pc_tx_busy) @(posedge clk);
        end
    endtask

    // ── Wait for uart_rx to report a byte (timeout = 100 × frame) ────────────
    task recv_byte;
        output [7:0] got_data;
        output       got_parity_err;
        output       timed_out;
        integer cnt;
        begin
            cnt = 0;
            timed_out = 0;
            while (!fpga_rx_valid && cnt < 100 * 11 * CLKS_PER_BIT) begin
                @(posedge clk);
                cnt = cnt + 1;
            end
            if (!fpga_rx_valid) begin
                timed_out      = 1;
                got_data       = 8'hXX;
                got_parity_err = 1'bx;
            end else begin
                timed_out      = 0;
                got_data       = fpga_rx_data;
                got_parity_err = fpga_rx_parity_err;
            end
        end
    endtask

    // ── Manually drive a UART frame with a deliberately wrong parity bit ─────
    task send_bad_parity_byte;
        input [7:0] data;
        integer i;
        reg correct_parity;
        begin
            correct_parity   = ~(^data);     // odd parity (correct)
            bad_parity_mode  = 1'b1;

            // Start bit (low)
            bad_parity_line = 1'b0;
            #(BIT_PERIOD_NS);

            // 8 data bits LSB first
            for (i = 0; i < 8; i = i + 1) begin
                bad_parity_line = data[i];
                #(BIT_PERIOD_NS);
            end

            // Wrong parity bit (flipped)
            bad_parity_line = ~correct_parity;
            #(BIT_PERIOD_NS);

            // Stop bit (high)
            bad_parity_line = 1'b1;
            #(BIT_PERIOD_NS);

            bad_parity_mode = 1'b0;
        end
    endtask

    // ── Utility ──────────────────────────────────────────────────────────────
    task check;
        input       condition;
        input [127:0] test_name;
        begin
            if (condition) begin
                $display("  PASS: %s", test_name);
                pass_count = pass_count + 1;
            end else begin
                $display("  FAIL: %s", test_name);
                fail_count = fail_count + 1;
            end
        end
    endtask

    // =========================================================================
    // Test sequence
    // =========================================================================
    reg  [7:0] got;
    reg        perr, tout;

    initial begin
        $display("=== tb_uart: 8O1 UART TX/RX loopback test ===");
        $display("    CLKS_PER_BIT = %0d  (hardware: 434)", CLKS_PER_BIT);

        rst_n = 0;
        repeat (5) @(posedge clk);
        rst_n = 1;
        repeat (3) @(posedge clk);

        // ── Test 1: single byte loopback ────────────────────────────────────
        $display("\n[Test 1] Single byte loopback: 0xA5");
        send_byte(8'hA5);
        recv_byte(got, perr, tout);
        check(!tout,         "no timeout");
        check(got == 8'hA5,  "data = 0xA5");
        check(!perr,         "no parity error");

        // ── Test 2: multi-byte loopback ─────────────────────────────────────
        $display("\n[Test 2] Multi-byte loopback: 0x00, 0xFF, 0x55, 0xAA");
        send_byte(8'h00);
        recv_byte(got, perr, tout);
        check(!tout && got == 8'h00 && !perr, "0x00 loopback OK");

        send_byte(8'hFF);
        recv_byte(got, perr, tout);
        check(!tout && got == 8'hFF && !perr, "0xFF loopback OK");

        send_byte(8'h55);
        recv_byte(got, perr, tout);
        check(!tout && got == 8'h55 && !perr, "0x55 loopback OK");

        send_byte(8'hAA);
        recv_byte(got, perr, tout);
        check(!tout && got == 8'hAA && !perr, "0xAA loopback OK");

        // ── Test 3: bad-parity injection ─────────────────────────────────────
        // Odd parity for 0xA5 (1010_0101, 4 ones) → correct parity bit = 1.
        // We flip it to 0 → parity_err should fire.
        $display("\n[Test 3] Bad parity injection: 0xA5 with flipped parity");
        send_bad_parity_byte(8'hA5);
        recv_byte(got, perr, tout);
        check(!tout,  "no timeout on bad-parity frame");
        check(perr,   "parity_err asserted");
        // data_valid fires together with parity_err
        // (data content is unreliable but data_valid must have fired)

        // ── Test 4: correct parity after bad frame ───────────────────────────
        $display("\n[Test 4] Recovery: clean byte after bad-parity frame");
        repeat (3) @(posedge clk);
        send_byte(8'h7E);
        recv_byte(got, perr, tout);
        check(!tout && got == 8'h7E && !perr, "0x7E recovered OK");

        // ── Summary ──────────────────────────────────────────────────────────
        $display("\n=================================================");
        $display("Results: %0d PASS, %0d FAIL", pass_count, fail_count);
        if (fail_count == 0)
            $display("ALL TESTS PASSED");
        else
            $display("*** FAILURES DETECTED ***");
        $display("=================================================");
        $finish;
    end

endmodule
