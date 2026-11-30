`timescale 1ns / 1ps
// =============================================================================
// tb_control_unit.v — Self-checking testbench for the Lab 8 control unit
//
// Architecture:
//   PC-side uart_tx ──serial──► uart_rx ──► control_unit ──► uart_tx ──serial──► PC-side uart_rx
//                                                   ▲▼
//                                           bram_w, bram_a
//
// Tests (all self-checking, prints PASS / FAIL):
//   1.  NOP       — no response
//   2.  PING      — response 0x55
//   3.  STATUS    — response 0x00  (all clear)
//   4.  FILL      — weights buffer ← 0xAB, response 0x06 (ACK)
//   5.  READ      — weights[0]   → expect 0xAB
//   6.  READ      — weights[256] → expect 0xAB
//   7.  FILL      — activations  ← 0xCD, response 0x06
//   8.  READ      — activations[0] → expect 0xCD
//   9.  STATUS    — still 0x00
//  10.  RESET     — response 0x06
//  11.  Unknown opcode (0xFF)  — response 0x15; STATUS shows bit5
//  12.  RESET
//  13.  Reserved opcode (0x20) — response 0x15; STATUS shows bit5
//  14.  RESET
//  15.  Parity error           — response 0x15; STATUS shows bit6
//  16.  RESET
//  17.  LOAD valid params      — response 0x06; STATUS shows busy=1
//  18.  PING while busy        — response 0x15
//  19.  Ethernet done signal   — STATUS shows load_done=1, busy=0
//  20.  LOAD range error       — response 0x15 (addr+len > 4096)
//  21.  RESET (final cleanup)
//
// CLKS_PER_BIT = 20 for simulation speed  (hardware: 434)
// =============================================================================
module tb_control_unit;

    // ── Simulation parameters ────────────────────────────────────────────────
    localparam CLK_PERIOD    = 20;    // ns  (50 MHz)
    localparam CLKS_PER_BIT  = 20;    // sim speed; hardware = 434
    localparam BIT_PERIOD_NS = CLK_PERIOD * CLKS_PER_BIT;
    // Max cycles to wait for a response (FILL takes ~4096 + TX overhead)
    localparam RESP_TIMEOUT  = 20_000;

    // ── Global signals ───────────────────────────────────────────────────────
    reg clk   = 0;
    reg rst   = 1;

    // ── PC-side UART TX (sends instructions to control_unit) ─────────────────
    reg  [7:0] pc_tx_data  = 8'h00;
    reg        pc_tx_start = 1'b0;
    wire       pc_tx_out;
    wire       pc_tx_busy;

    // ── Bad-parity injection mux ──────────────────────────────────────────────
    reg  bad_par_mode = 1'b0;
    reg  bad_par_line = 1'b1;
    wire cu_rx_in = bad_par_mode ? bad_par_line : pc_tx_out;

    // ── UART_RX feeding the control_unit ─────────────────────────────────────
    wire [7:0] cu_rx_data;
    wire       cu_rx_valid, cu_rx_parity_err;

    // ── Control unit signals ──────────────────────────────────────────────────
    wire [7:0] cu_tx_data;
    wire       cu_tx_start, cu_tx_busy;
    wire       bram_we_w,   bram_we_a;
    wire [11:0] bram_addr_w, bram_addr_a;
    wire [7:0]  bram_din_w,  bram_din_a;
    wire [7:0]  bram_dout_w, bram_dout_a;

    // Ethernet path stubs (manually driven in test)
    reg  eth_load_done      = 1'b0;
    reg  eth_pkt_received   = 1'b0;
    reg  eth_crc_error      = 1'b0;
    reg  eth_pkt_lost       = 1'b0;
    reg  eth_unexpected_pkt = 1'b0;

    wire [7:0] status_bus;
    wire [7:0] seg_opcode;

    // ── PC-side UART RX (receives responses from control_unit) ───────────────
    wire       cu_tx_out;
    wire [7:0] pc_rx_data;
    wire       pc_rx_valid, pc_rx_parity_err;

    // ── Counters ──────────────────────────────────────────────────────────────
    integer pass_count = 0;
    integer fail_count = 0;

    // =========================================================================
    // Module instantiation
    // =========================================================================

    // PC side: UART TX
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_pc_tx (
        .clk(clk), .rst_n(!rst),
        .data_in(pc_tx_data), .tx_start(pc_tx_start),
        .tx_out(pc_tx_out), .tx_busy(pc_tx_busy)
    );

    // UART RX feeding control_unit
    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_cu_rx (
        .clk(clk), .rst_n(!rst),
        .rx_in(cu_rx_in),
        .data_out(cu_rx_data), .data_valid(cu_rx_valid), .parity_err(cu_rx_parity_err)
    );

    // Control unit
    control_unit u_cu (
        .clk(clk), .rst(rst),
        .rx_data(cu_rx_data), .rx_valid(cu_rx_valid), .rx_parity_err(cu_rx_parity_err),
        .tx_data(cu_tx_data), .tx_start(cu_tx_start), .tx_busy(cu_tx_busy),
        .bram_we_w(bram_we_w), .bram_addr_w(bram_addr_w),
        .bram_din_w(bram_din_w), .bram_dout_w(bram_dout_w),
        .bram_we_a(bram_we_a), .bram_addr_a(bram_addr_a),
        .bram_din_a(bram_din_a), .bram_dout_a(bram_dout_a),
        .load_arm(), .load_buf(), .load_addr(), .load_len(),
        .eth_load_done(eth_load_done),
        .eth_pkt_received(eth_pkt_received),
        .eth_crc_error(eth_crc_error),
        .eth_pkt_lost(eth_pkt_lost),
        .eth_unexpected_pkt(eth_unexpected_pkt),
        .status_reg(status_bus), .seg_opcode(seg_opcode)
    );

    // Control unit UART TX
    uart_tx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_cu_tx (
        .clk(clk), .rst_n(!rst),
        .data_in(cu_tx_data), .tx_start(cu_tx_start),
        .tx_out(cu_tx_out), .tx_busy(cu_tx_busy)
    );

    // PC side: UART RX (receives responses)
    uart_rx #(.CLKS_PER_BIT(CLKS_PER_BIT)) u_pc_rx (
        .clk(clk), .rst_n(!rst),
        .rx_in(cu_tx_out),
        .data_out(pc_rx_data), .data_valid(pc_rx_valid), .parity_err(pc_rx_parity_err)
    );

    // Block RAMs
    bram #(.DATA_W(8), .DEPTH(4096), .INIT_FILE("")) u_bram_w (
        .clk(clk), .en(1'b1), .we(bram_we_w),
        .addr(bram_addr_w), .din(bram_din_w), .dout(bram_dout_w)
    );
    bram #(.DATA_W(8), .DEPTH(4096), .INIT_FILE("")) u_bram_a (
        .clk(clk), .en(1'b1), .we(bram_we_a),
        .addr(bram_addr_a), .din(bram_din_a), .dout(bram_dout_a)
    );

    // ── Clock ────────────────────────────────────────────────────────────────
    always #(CLK_PERIOD/2) clk = ~clk;

    // =========================================================================
    // Tasks
    // =========================================================================

    // Send one UART byte from PC side
    task send_byte;
        input [7:0] data;
        begin
            @(posedge clk);
            while (pc_tx_busy) @(posedge clk);
            pc_tx_data  = data;
            pc_tx_start = 1'b1;
            @(posedge clk);
            pc_tx_start = 1'b0;
            @(posedge clk);
            while (pc_tx_busy) @(posedge clk);
        end
    endtask

    // Wait for a response byte from control_unit (via PC-side uart_rx)
    task recv_resp;
        output [7:0] got_data;
        output       timed_out;
        integer cnt;
        begin
            cnt = 0; timed_out = 0;
            while (!pc_rx_valid && cnt < RESP_TIMEOUT) begin
                @(posedge clk);
                cnt = cnt + 1;
            end
            if (!pc_rx_valid) begin
                timed_out = 1;
                got_data  = 8'hXX;
                $display("  *** recv_resp TIMEOUT after %0d cycles", cnt);
            end else begin
                timed_out = 0;
                got_data  = pc_rx_data;
            end
        end
    endtask

    // Verify no response arrives within N cycles
    task check_no_resp;
        input integer wait_cycles;
        output got_resp;
        integer i;
        begin
            got_resp = 0;
            for (i = 0; i < wait_cycles; i = i + 1) begin
                @(posedge clk);
                if (pc_rx_valid) begin
                    got_resp = 1;
                    i = wait_cycles; // break
                end
            end
        end
    endtask

    // Inject a UART frame with a flipped parity bit (causes parity_err)
    task send_bad_parity_byte;
        input [7:0] data;
        integer i;
        reg correct_par;
        begin
            correct_par    = ~(^data);
            bad_par_mode   = 1'b1;
            bad_par_line   = 1'b1;    // ensure idle before start
            #(BIT_PERIOD_NS / 2);

            bad_par_line = 1'b0;      // start bit
            #(BIT_PERIOD_NS);
            for (i = 0; i < 8; i = i + 1) begin
                bad_par_line = data[i];
                #(BIT_PERIOD_NS);
            end
            bad_par_line = ~correct_par;  // wrong parity bit
            #(BIT_PERIOD_NS);
            bad_par_line = 1'b1;          // stop bit
            #(BIT_PERIOD_NS);

            bad_par_mode = 1'b0;
            @(posedge clk);
        end
    endtask

    // Helper: check and print result
    task check;
        input       cond;
        input [255:0] name;
        begin
            if (cond) begin
                $display("  PASS : %s", name);
                pass_count = pass_count + 1;
            end else begin
                $display("  FAIL : %s", name);
                fail_count = fail_count + 1;
            end
        end
    endtask

    // =========================================================================
    // Test sequence
    // =========================================================================
    reg [7:0]  resp;
    reg        tout, got_r;

    initial begin
        $display("=== tb_control_unit: full instruction sequence test ===");
        $display("    CLKS_PER_BIT = %0d  (hardware: 434)", CLKS_PER_BIT);

        rst = 1;
        repeat (10) @(posedge clk);
        rst = 0;
        repeat (5) @(posedge clk);

        // ──────────────────────────────────────────────────────────────────
        // TEST 1: NOP (0x00) — no response expected
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 1] NOP (0x00) — no response");
        send_byte(8'h00);
        // NOP goes straight back to S_FETCH; wait 500 cycles for no response
        check_no_resp(500, got_r);
        check(!got_r, "NOP: no response byte");

        // ──────────────────────────────────────────────────────────────────
        // TEST 2: PING (0x01) — expect 0x55
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 2] PING (0x01) — expect 0x55");
        send_byte(8'h01);
        recv_resp(resp, tout);
        check(!tout,         "PING: no timeout");
        check(resp == 8'h55, "PING: response = 0x55");

        // ──────────────────────────────────────────────────────────────────
        // TEST 3: STATUS (0x03) — expect 0x00
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 3] STATUS (0x03) — expect 0x00");
        send_byte(8'h03);
        recv_resp(resp, tout);
        check(!tout,         "STATUS: no timeout");
        check(resp == 8'h00, "STATUS: = 0x00 (all clear)");

        // ──────────────────────────────────────────────────────────────────
        // TEST 4: FILL weights buffer (buf=0x00) with 0xAB — expect ACK
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 4] FILL weights ← 0xAB");
        send_byte(8'h12); send_byte(8'h00); send_byte(8'hAB);
        recv_resp(resp, tout);
        check(!tout,         "FILL weights: no timeout");
        check(resp == 8'h06, "FILL weights: ACK (0x06)");

        // ──────────────────────────────────────────────────────────────────
        // TEST 5: READ weights[0] — expect 0xAB
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 5] READ weights[0x0000] — expect 0xAB");
        send_byte(8'h11); send_byte(8'h00); send_byte(8'h00); send_byte(8'h00);
        recv_resp(resp, tout);
        check(!tout,          "READ weights[0]: no timeout");
        check(resp == 8'hAB,  "READ weights[0]: = 0xAB");

        // ──────────────────────────────────────────────────────────────────
        // TEST 6: READ weights[256] — expect 0xAB
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 6] READ weights[0x0100] — expect 0xAB");
        send_byte(8'h11); send_byte(8'h00); send_byte(8'h01); send_byte(8'h00);
        recv_resp(resp, tout);
        check(!tout,         "READ weights[256]: no timeout");
        check(resp == 8'hAB, "READ weights[256]: = 0xAB");

        // ──────────────────────────────────────────────────────────────────
        // TEST 7: FILL activations buffer (buf=0x01) with 0xCD — expect ACK
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 7] FILL activations ← 0xCD");
        send_byte(8'h12); send_byte(8'h01); send_byte(8'hCD);
        recv_resp(resp, tout);
        check(!tout,         "FILL activations: no timeout");
        check(resp == 8'h06, "FILL activations: ACK (0x06)");

        // ──────────────────────────────────────────────────────────────────
        // TEST 8: READ activations[0] — expect 0xCD
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 8] READ activations[0x0000] — expect 0xCD");
        send_byte(8'h11); send_byte(8'h01); send_byte(8'h00); send_byte(8'h00);
        recv_resp(resp, tout);
        check(!tout,         "READ activations[0]: no timeout");
        check(resp == 8'hCD, "READ activations[0]: = 0xCD");

        // ──────────────────────────────────────────────────────────────────
        // TEST 9: STATUS — expect 0x00 (no sticky bits from FILL/READ)
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 9] STATUS after FILL/READ — expect 0x00");
        send_byte(8'h03);
        recv_resp(resp, tout);
        check(!tout,         "STATUS: no timeout");
        check(resp == 8'h00, "STATUS: = 0x00 (FILL/READ leave no sticky bits)");

        // ──────────────────────────────────────────────────────────────────
        // TEST 10: RESET — expect ACK
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 10] RESET (0x02)");
        send_byte(8'h02);
        recv_resp(resp, tout);
        check(!tout,         "RESET: no timeout");
        check(resp == 8'h06, "RESET: ACK (0x06)");

        // ──────────────────────────────────────────────────────────────────
        // TEST 11: Unknown opcode 0xFF — expect ERR, status bit 5 set
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 11] Unknown opcode 0xFF — expect ERR (0x15)");
        send_byte(8'hFF);
        recv_resp(resp, tout);
        check(!tout,         "Unknown opcode: no timeout");
        check(resp == 8'h15, "Unknown opcode: ERR (0x15)");
        // Check status: bit 5 (illegal_instr)
        send_byte(8'h03);
        recv_resp(resp, tout);
        check(!tout,              "Unknown opcode STATUS: no timeout");
        check(resp[5] == 1'b1,    "Unknown opcode: status bit 5 (illegal_instr) set");
        // RESET
        send_byte(8'h02); recv_resp(resp, tout);

        // ──────────────────────────────────────────────────────────────────
        // TEST 12: Reserved opcode 0x20 — expect ERR, status bit 5 set
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 12] Reserved opcode 0x20 (RUN) — expect ERR (0x15)");
        send_byte(8'h20);
        recv_resp(resp, tout);
        check(!tout,         "Reserved opcode: no timeout");
        check(resp == 8'h15, "Reserved opcode: ERR (0x15)");
        send_byte(8'h03); recv_resp(resp, tout);
        check(resp[5] == 1'b1, "Reserved opcode: status bit 5 (illegal_instr) set");
        send_byte(8'h02); recv_resp(resp, tout);

        // ──────────────────────────────────────────────────────────────────
        // TEST 13: Parity error — expect ERR, status bit 6 set
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 13] Parity error injection — expect ERR (0x15)");
        send_bad_parity_byte(8'hA5);
        recv_resp(resp, tout);
        check(!tout,         "Parity error: no timeout");
        check(resp == 8'h15, "Parity error: ERR (0x15)");
        send_byte(8'h03); recv_resp(resp, tout);
        check(resp[6] == 1'b1, "Parity error: status bit 6 (parity_error) set");
        send_byte(8'h02); recv_resp(resp, tout);

        // ──────────────────────────────────────────────────────────────────
        // TEST 14: LOAD valid — expect ACK, STATUS shows busy=1
        // ──────────────────────────────────────────────────────────────────
        // Load 300 (0x012C) bytes into activations (buf=0x01) at addr 256 (0x0100)
        $display("\n[Test 14] LOAD valid: buf=0x01 addr=0x0100 len=0x012C");
        send_byte(8'h10); send_byte(8'h01);
        send_byte(8'h01); send_byte(8'h00);   // addr = 0x0100
        send_byte(8'h01); send_byte(8'h2C);   // len  = 0x012C
        recv_resp(resp, tout);
        check(!tout,         "LOAD: no timeout");
        check(resp == 8'h06, "LOAD: ACK (0x06)");
        // STATUS should show busy=1
        send_byte(8'h03); recv_resp(resp, tout);
        check(resp[0] == 1'b1, "LOAD: STATUS bit 0 (busy) = 1");

        // ──────────────────────────────────────────────────────────────────
        // TEST 15: PING while busy — expect ERR (0x15)
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 15] PING while busy — expect ERR (0x15)");
        send_byte(8'h01);
        recv_resp(resp, tout);
        check(!tout,         "PING while busy: no timeout");
        check(resp == 8'h15, "PING while busy: ERR (0x15)");

        // ──────────────────────────────────────────────────────────────────
        // TEST 16: Ethernet done signal clears busy
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 16] Ethernet done signal");
        @(posedge clk);
        eth_load_done = 1'b1;
        @(posedge clk);
        eth_load_done = 1'b0;
        repeat (5) @(posedge clk);
        // STATUS should show load_done=1, busy=0
        send_byte(8'h03); recv_resp(resp, tout);
        check(resp[0] == 1'b0, "After eth_done: STATUS bit 0 (busy) = 0");
        check(resp[1] == 1'b1, "After eth_done: STATUS bit 1 (load_done) = 1");
        send_byte(8'h02); recv_resp(resp, tout);

        // ──────────────────────────────────────────────────────────────────
        // TEST 17: LOAD range error (addr 0x0F00 + len 0x0200 = 4352 > 4096)
        // ──────────────────────────────────────────────────────────────────
        $display("\n[Test 17] LOAD range error: addr=0x0F00 len=0x0200");
        send_byte(8'h10); send_byte(8'h00);
        send_byte(8'h0F); send_byte(8'h00);   // addr = 0x0F00 = 3840
        send_byte(8'h02); send_byte(8'h00);   // len  = 0x0200 = 512 → end = 4352 > 4096
        recv_resp(resp, tout);
        check(!tout,         "LOAD range err: no timeout");
        check(resp == 8'h15, "LOAD range err: ERR (0x15)");

        // ── Final RESET ──────────────────────────────────────────────────────
        send_byte(8'h02); recv_resp(resp, tout);
        check(resp == 8'h06, "Final RESET: ACK");
        send_byte(8'h03); recv_resp(resp, tout);
        check(resp == 8'h00, "Final STATUS: = 0x00 (fully cleared)");

        // ── Summary ──────────────────────────────────────────────────────────
        $display("\n=====================================================");
        $display("Results: %0d PASS, %0d FAIL", pass_count, fail_count);
        if (fail_count == 0)
            $display("ALL TESTS PASSED");
        else
            $display("*** FAILURES DETECTED — see FAIL lines above ***");
        $display("=====================================================");
        $finish;
    end

endmodule
