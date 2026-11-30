`timescale 1ns / 1ps
// =============================================================================
// eth_rx_path.v  —  Lab 8 Ethernet receive path
//
// Wraps RMII → udp_rx and adds:
//   • UDP payload header parsing (4-byte: seq_hi, seq_lo, len_hi, len_lo)
//   • BRAM write state machine controlled by LOAD instruction parameters
//   • Sequence-number–based lost-packet detection
//   • Write-pointer rollback on CRC error (preserves committed data)
//   • Status signals (1-cycle pulses) fed back to the control unit
//
// ── Packet format (inside UDP payload) ──────────────────────────────────────
//   Byte 0 : seq[15:8]       16-bit sequence number, MSB first (starts at 0)
//   Byte 1 : seq[7:0]
//   Byte 2 : data_len[15:8]  number of data bytes in this packet, MSB first
//   Byte 3 : data_len[7:0]
//   Bytes 4+: data bytes → written to the BRAM at the current write pointer
//
// ── CRC error handling (write-pointer rollback) ───────────────────────────
//   Data bytes are written to BRAM as they arrive (before CRC is known).
//   A snapshot `wr_committed_r` holds the write pointer at the START of each
//   packet.  On pkt_bad:  wr_ptr_r ← wr_committed_r  (rollback; buffer
//   retains its pre-packet contents in the rolled-back range once the next
//   good write overwrites those locations).
//   The control_unit sees eth_crc_error; the PC must RESET + re-LOAD.
//
// ── Lost-packet handling ───────────────────────────────────────────────────
//   expected_seq_r starts at 0 on each new LOAD arm.  At pkt_good, if
//   rx_seq ≠ expected_seq: eth_pkt_lost fires, wr_ptr rolls back, and
//   xfer_bad_r is set.  Subsequent packets with xfer_bad set fire
//   eth_unexpected_pkt (not pkt_lost again) until RESET + new LOAD.
//
// ── Transfer complete ──────────────────────────────────────────────────────
//   When wr_ptr_r reaches load_addr_r + load_len_r on a successful pkt_good,
//   eth_load_done fires for 1 cycle.  The control_unit then clears load_arm.
//
// ── BRAM write mux (in lab8_top) ──────────────────────────────────────────
//   This module drives BRAM write ports ONLY when load_arm is high.
//   lab8_top muxes between this module (load_arm=1) and control_unit (load_arm=0).
// =============================================================================
module eth_rx_path #(
    parameter [47:0] MY_MAC   = 48'h02_00_00_00_09_18,
    parameter [15:0] UDP_PORT = 16'd5005
)(
    input  wire        clk,
    input  wire        rst,

    // ── PHY receive pins (drive from IOB flip-flops in lab8_top) ──────────
    input  wire        eth_crsdv,       // from IOB-registered input in top
    input  wire [1:0]  eth_rxd,         // from IOB-registered input in top
    // (eth_rxerr not used: CRC catches bad frames)

    // ── Load interface from control_unit ─────────────────────────────────
    input  wire        load_arm,        // high while Ethernet transfer is armed
    input  wire        load_buf,        // 0 = weights, 1 = activations
    input  wire [11:0] load_addr,       // start address in BRAM
    input  wire [11:0] load_len,        // number of bytes expected

    // ── BRAM write ports (muxed in lab8_top with control_unit) ───────────
    output reg         bram_we_w,
    output reg  [11:0] bram_addr_w,
    output reg  [7:0]  bram_din_w,
    output reg         bram_we_a,
    output reg  [11:0] bram_addr_a,
    output reg  [7:0]  bram_din_a,

    // ── Status signals → control_unit (all 1-cycle pulses) ───────────────
    output reg         eth_load_done,
    output reg         eth_pkt_received,
    output reg         eth_crc_error,
    output reg         eth_pkt_lost,
    output reg         eth_unexpected_pkt
);

    // =========================================================================
    // IOB input registers — place inside the I/O blocks for clean RMII timing
    // =========================================================================
    (* IOB = "TRUE" *) reg       crsdv_r;
    (* IOB = "TRUE" *) reg [1:0] rxd_r;
    always @(posedge clk) begin
        crsdv_r <= eth_crsdv;
        rxd_r   <= eth_rxd;
    end

    // =========================================================================
    // RMII receiver
    // =========================================================================
    wire [7:0] rx_data;
    wire       rx_valid, rm_success;

    RMII u_rmii (
        .clk50  (clk),
        .rst    (rst),
        .data_in(rxd_r),
        .ready  (crsdv_r),
        .data_out(rx_data),
        .valid  (rx_valid),
        .success(rm_success),
        .error  ()
    );

    // =========================================================================
    // Start-of-frame / end-of-frame detection (same as eth_demo_core.v)
    // =========================================================================
    reg in_frame;
    always @(posedge clk)
        if (rst | rm_success) in_frame <= 1'b0;
        else if (rx_valid)    in_frame <= 1'b1;

    wire rx_sof = rx_valid & ~in_frame;
    wire rx_eof = rm_success;

    // =========================================================================
    // UDP receive
    // =========================================================================
    wire [7:0]  pl_data;
    wire        pl_valid;
    wire [10:0] pl_addr;
    wire        pkt_good, pkt_bad, pkt_other;
    wire [10:0] pkt_len;

    udp_rx #(.MY_MAC(MY_MAC), .UDP_PORT(UDP_PORT)) u_udp (
        .clk     (clk),
        .rst     (rst),
        .rx_data (rx_data),
        .rx_valid(rx_valid),
        .rx_sof  (rx_sof),
        .rx_eof  (rx_eof),
        .rx_err  (1'b0),
        .pl_data (pl_data),
        .pl_valid(pl_valid),
        .pl_addr (pl_addr),
        .pkt_good(pkt_good),
        .pkt_bad (pkt_bad),
        .pkt_other(pkt_other),
        .pkt_len (pkt_len)
    );

    // =========================================================================
    // Transfer state registers
    // =========================================================================
    reg        load_arm_prev_r;     // for rising/falling-edge detection
    reg        load_buf_r;
    reg [11:0] load_addr_r;
    reg [11:0] load_len_r;

    reg [11:0] wr_ptr_r;            // current BRAM write address
    reg [11:0] wr_committed_r;      // committed (last pkt_good) write address
    reg [15:0] expected_seq_r;      // next expected sequence number

    reg [15:0] rx_seq_r;            // sequence number from current packet header
    reg [15:0] rx_hdr_len_r;        // data_len from current packet header

    reg        xfer_bad_r;          // set on pkt_lost; cleared on new LOAD arm

    // =========================================================================
    // load_arm edge detection
    // =========================================================================
    wire load_arm_rise = load_arm  && !load_arm_prev_r;
    wire load_arm_fall = !load_arm && load_arm_prev_r;

    // =========================================================================
    // Transfer end address (13-bit to avoid overflow)
    // =========================================================================
    wire [12:0] load_end_w = {1'b0, load_addr_r} + {1'b0, load_len_r};

    // =========================================================================
    // Payload header decode
    // Header bytes are at pl_addr 0,1,2,3 within the UDP payload.
    // =========================================================================
    wire is_header = (pl_addr <= 11'd3);
    wire is_data   = (pl_addr >= 11'd4);

    // =========================================================================
    // Main synchronous logic
    // =========================================================================
    always @(posedge clk) begin
        if (rst) begin
            load_arm_prev_r  <= 1'b0;
            load_buf_r       <= 1'b0;
            load_addr_r      <= 12'd0;
            load_len_r       <= 12'd0;
            wr_ptr_r         <= 12'd0;
            wr_committed_r   <= 12'd0;
            expected_seq_r   <= 16'd0;
            rx_seq_r         <= 16'd0;
            rx_hdr_len_r     <= 16'd0;
            xfer_bad_r       <= 1'b0;
            bram_we_w        <= 1'b0;
            bram_we_a        <= 1'b0;
            bram_addr_w      <= 12'd0;
            bram_addr_a      <= 12'd0;
            bram_din_w       <= 8'h00;
            bram_din_a       <= 8'h00;
            eth_load_done    <= 1'b0;
            eth_pkt_received <= 1'b0;
            eth_crc_error    <= 1'b0;
            eth_pkt_lost     <= 1'b0;
            eth_unexpected_pkt <= 1'b0;
        end else begin
            // ── Default: deassert all 1-cycle signals ─────────────────────
            bram_we_w          <= 1'b0;
            bram_we_a          <= 1'b0;
            eth_load_done      <= 1'b0;
            eth_pkt_received   <= 1'b0;
            eth_crc_error      <= 1'b0;
            eth_pkt_lost       <= 1'b0;
            eth_unexpected_pkt <= 1'b0;

            // ── Track load_arm edge ───────────────────────────────────────
            load_arm_prev_r <= load_arm;

            // ── Rising edge of load_arm: latch transfer parameters ────────
            if (load_arm_rise) begin
                load_buf_r     <= load_buf;
                load_addr_r    <= load_addr;
                load_len_r     <= load_len;
                wr_ptr_r       <= load_addr;
                wr_committed_r <= load_addr;
                expected_seq_r <= 16'd0;
                xfer_bad_r     <= 1'b0;
            end

            // ── Falling edge of load_arm: clean up (RESET / transfer done) ─
            if (load_arm_fall) begin
                xfer_bad_r     <= 1'b0;
                expected_seq_r <= 16'd0;
            end

            // ── Payload byte arrives ───────────────────────────────────────
            if (pl_valid) begin
                if (is_header) begin
                    // Parse 4-byte header
                    case (pl_addr[1:0])
                        2'd0: rx_seq_r[15:8]      <= pl_data;
                        2'd1: rx_seq_r[7:0]        <= pl_data;
                        2'd2: rx_hdr_len_r[15:8]   <= pl_data;
                        2'd3: rx_hdr_len_r[7:0]    <= pl_data;
                    endcase

                end else if (is_data && load_arm && !xfer_bad_r) begin
                    // Data byte: write to selected BRAM if within transfer range
                    if ({1'b0, wr_ptr_r} < load_end_w) begin
                        if (load_buf_r == 1'b0) begin
                            bram_we_w   <= 1'b1;   // override default
                            bram_addr_w <= wr_ptr_r;
                            bram_din_w  <= pl_data;
                        end else begin
                            bram_we_a   <= 1'b1;   // override default
                            bram_addr_a <= wr_ptr_r;
                            bram_din_a  <= pl_data;
                        end
                        wr_ptr_r <= wr_ptr_r + 12'd1;
                    end
                end
                // If not armed or xfer_bad, data bytes are silently dropped.
                // pkt_good will fire soon and set unexpected_pkt if not armed.
            end

            // ── End of packet: pkt_good ────────────────────────────────────
            if (pkt_good) begin
                if (!load_arm) begin
                    // A complete, valid packet arrived while nothing was armed
                    eth_unexpected_pkt <= 1'b1;

                end else if (xfer_bad_r) begin
                    // Transfer is already failed (previous pkt_lost)
                    // Treat this as unexpected; don't fire pkt_lost again
                    eth_unexpected_pkt <= 1'b1;

                end else begin
                    eth_pkt_received <= 1'b1;

                    if (rx_seq_r != expected_seq_r) begin
                        // ── Sequence mismatch: packet(s) lost ─────────────
                        eth_pkt_lost   <= 1'b1;
                        wr_ptr_r       <= wr_committed_r;  // rollback
                        xfer_bad_r     <= 1'b1;

                    end else begin
                        // ── Sequence OK: commit this packet's writes ───────
                        wr_committed_r <= wr_ptr_r;
                        expected_seq_r <= expected_seq_r + 16'd1;

                        // Check if transfer is complete
                        if ({1'b0, wr_ptr_r} >= load_end_w) begin
                            eth_load_done <= 1'b1;
                            // load_arm will be cleared by control_unit
                        end
                    end
                end
            end

            // ── End of packet: pkt_bad (CRC error) ────────────────────────
            if (pkt_bad) begin
                if (load_arm && !xfer_bad_r) begin
                    // CRC error on our packet: rollback writes
                    eth_crc_error  <= 1'b1;
                    wr_ptr_r       <= wr_committed_r;
                    // Note: xfer_bad_r NOT set for CRC error; the PC may RESET
                    // and retry the transfer.  Lost packets (not CRC errors)
                    // set xfer_bad_r because we can't know which data is missing.
                end
                // pkt_other: not our packet → ignore (no status update)
            end

            // ── pkt_other: not ours → silently ignore ─────────────────────

        end // else rst
    end // always

endmodule
