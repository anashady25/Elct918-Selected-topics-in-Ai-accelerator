`timescale 1ns / 1ps
// =============================================================================
// control_unit.v  —  Lab 8 programmable control unit
//
// Implements the ISA defined in Task 1 as a registered-output Moore FSM.
// The datapath (BRAMs) is external; the FSM drives control signals only.
//
// ── FSM States ────────────────────────────────────────────────────────────────
//
//   S_FETCH    Wait for an opcode byte from UART.
//   S_RECV_OP  Collect N operand bytes; built-in 100 ms inactivity timeout.
//   S_EXECUTE  Decode opcode and start execution (single cycle for most).
//   S_READ_LAT Two-cycle BRAM read latency for READ instruction.
//              (cycle 1: BRAM addr wire settles; cycle 2: dout valid)
//   S_FILL_RUN Write fill_val to every BRAM address (0–4095), one per cycle.
//   S_RESPOND  Latch response byte, assert tx_start (1-cycle pulse).
//   S_TX_WAIT  Wait for UART TX to complete.
//
// ── State Diagram (simplified) ───────────────────────────────────────────────
//
//              rx_valid & known & ops>0
//   S_FETCH ──────────────────────────► S_RECV_OP ──(last op)──► S_EXECUTE
//      │                                                              │
//      │ rx_valid & known & ops=0                     NOP            │
//      └────────────────────────────────► S_EXECUTE ─────────────────┤
//      │                                     │                       │
//      │ parity_err / unknown opcode         │ READ ok               │ others
//      └──────────────────► S_RESPOND        ▼                       │
//                                        S_READ_LAT ──► S_RESPOND ◄──┘
//                                                           │
//                                           FILL            │
//                            S_EXECUTE ──► S_FILL_RUN ──────┘
//                                                           │
//                            S_RESPOND ──► S_TX_WAIT ──► S_FETCH
//
// ── Busy Rejection ────────────────────────────────────────────────────────────
// When status_reg[0] (busy) is 1, only RESET (0x02) executes.  Any other
// instruction is "consumed" (all operand bytes are received and discarded)
// and returns ERR (0x15).
//
// ── Parity Error ──────────────────────────────────────────────────────────────
// rx_parity_err fires simultaneously with rx_valid (from uart_rx STOP state).
// Detected in S_FETCH or S_RECV_OP: immediately abort to S_RESPOND with ERR.
//
// ── Operand Timeout ───────────────────────────────────────────────────────────
// 100 ms @ 50 MHz = 5 000 000 cycles. If no byte arrives within this window
// while in S_RECV_OP, the FSM aborts to S_RESPOND with ERR.
//
// ── BRAM Read Latency ─────────────────────────────────────────────────────────
// bram_addr_w / bram_addr_a are registered outputs of this module.
// Setting them in S_EXECUTE (edge N) → BRAM addr input changes after edge N →
// BRAM dout valid after edge N+1. So S_READ_LAT spends 2 cycles before reading.
// =============================================================================
module control_unit (
    input  wire        clk,
    input  wire        rst,            // synchronous, active-high

    // ── UART receive path ────────────────────────────────────────────────────
    input  wire [7:0]  rx_data,
    input  wire        rx_valid,       // 1-cycle pulse: byte received
    input  wire        rx_parity_err,  // 1-cycle pulse (same cycle): parity bad

    // ── UART transmit path ───────────────────────────────────────────────────
    output reg  [7:0]  tx_data,
    output reg         tx_start,       // 1-cycle pulse: begin TX
    input  wire        tx_busy,

    // ── Weights BRAM (buf = 0x00) ─────────────────────────────────────────
    output reg         bram_we_w,
    output reg  [11:0] bram_addr_w,
    output reg  [7:0]  bram_din_w,
    input  wire [7:0]  bram_dout_w,

    // ── Activations BRAM (buf = 0x01) ────────────────────────────────────
    output reg         bram_we_a,
    output reg  [11:0] bram_addr_a,
    output reg  [7:0]  bram_din_a,
    input  wire [7:0]  bram_dout_a,

    // ── Ethernet path interface (armed by LOAD — Task 3) ─────────────────
    output reg         load_arm,       // arm the Ethernet receiver
    output reg         load_buf,       // 0 = weights, 1 = activations
    output reg  [11:0] load_addr,      // start address for Ethernet writes
    output reg  [11:0] load_len,       // expected payload length in bytes

    input  wire        eth_load_done,      // transfer completed successfully
    input  wire        eth_pkt_received,   // ≥1 good Ethernet packet arrived
    input  wire        eth_crc_error,      // bad-CRC packet detected
    input  wire        eth_pkt_lost,       // sequence-number gap detected
    input  wire        eth_unexpected_pkt, // packet arrived while not armed

    // ── Status & debug ────────────────────────────────────────────────────
    output wire [7:0]  status_reg,     // returned by STATUS instruction
    output wire [7:0]  seg_opcode      // last opcode for 7-segment display
);

    // =========================================================================
    // FSM state encoding  (3 bits → 7 states, state 7 unused)
    // =========================================================================
    localparam [2:0]
        S_FETCH    = 3'd0,
        S_RECV_OP  = 3'd1,
        S_EXECUTE  = 3'd2,
        S_READ_LAT = 3'd3,
        S_FILL_RUN = 3'd4,
        S_RESPOND  = 3'd5,
        S_TX_WAIT  = 3'd6;

    reg [2:0] state;

    // =========================================================================
    // Instruction decode registers
    // =========================================================================
    reg [7:0]  opcode_r;      // latched opcode
    reg [2:0]  num_ops_r;     // total operands for this instruction
    reg [2:0]  op_idx_r;      // which operand we are currently receiving (0-based)
    reg        busy_rej_r;    // instruction rejected: FSM was busy

    // =========================================================================
    // Operand registers
    // =========================================================================
    reg [7:0]  op_buf_r;
    reg [15:0] op_addr_r;     // 16-bit (validated to ≤4095 in EXECUTE)
    reg [15:0] op_len_r;      // 16-bit (validated to ≤4096 in EXECUTE)
    reg [7:0]  op_val_r;

    // =========================================================================
    // Status register individual bits
    // =========================================================================
    reg  busy_r;
    reg  load_done_r;
    reg  pkt_received_r;
    reg  crc_error_r;
    reg  pkt_lost_r;
    reg  illegal_instr_r;
    reg  parity_error_r;
    reg  unexpected_pkt_r;

    // Bit layout matches Task 1 specification:
    //  [7]unexpected_pkt [6]parity_err [5]illegal_instr [4]pkt_lost
    //  [3]crc_error [2]pkt_received [1]load_done [0]busy
    assign status_reg = {unexpected_pkt_r, parity_error_r, illegal_instr_r, pkt_lost_r,
                         crc_error_r, pkt_received_r, load_done_r, busy_r};

    // =========================================================================
    // Response byte staging
    // =========================================================================
    reg [7:0]  resp_byte_r;

    // =========================================================================
    // FILL execution state
    // =========================================================================
    reg [11:0] fill_cnt_r;
    reg [7:0]  fill_val_r;
    reg        fill_buf_r;    // 0 = weights, 1 = activations

    // =========================================================================
    // READ latency tracking
    // =========================================================================
    reg        read_buf_r;      // which BRAM the READ targets
    reg        read_lat_cnt_r;  // 2-cycle latency counter (0 → 1 → sample)

    // =========================================================================
    // TX guard: prevents premature exit from S_TX_WAIT before TX starts
    // =========================================================================
    reg        tx_busy_seen_r;

    // =========================================================================
    // Operand inactivity timeout  (100 ms @ 50 MHz = 5 000 000 cycles)
    // =========================================================================
    reg  [22:0] timeout_cnt_r;
    localparam [22:0] TIMEOUT_CYCLES = 23'd5_000_000;

    // =========================================================================
    // Last opcode for 7-segment display
    // =========================================================================
    reg [7:0]  last_opcode_r;
    assign seg_opcode = last_opcode_r;

    // =========================================================================
    // Helper: 17-bit end-address for LOAD range check
    // =========================================================================
    wire [16:0] load_end_w = {1'b0, op_addr_r} + {1'b0, op_len_r};

    // =========================================================================
    // Helper functions
    // =========================================================================

    // Number of operand bytes that follow each opcode
    function [2:0] get_num_ops;
        input [7:0] opc;
        case (opc)
            8'h10:   get_num_ops = 3'd5;  // LOAD:  buf addr_hi addr_lo len_hi len_lo
            8'h11:   get_num_ops = 3'd3;  // READ:  buf addr_hi addr_lo
            8'h12:   get_num_ops = 3'd2;  // FILL:  buf value
            default: get_num_ops = 3'd0;
        endcase
    endfunction

    // Returns 1 for every defined opcode (known or reserved)
    function is_known_opcode;
        input [7:0] opc;
        case (opc)
            8'h00, 8'h01, 8'h02, 8'h03,
            8'h10, 8'h11, 8'h12,
            8'h20, 8'h21: is_known_opcode = 1'b1;
            default:       is_known_opcode = 1'b0;
        endcase
    endfunction

    // =========================================================================
    // Main synchronous FSM
    // =========================================================================
    always @(posedge clk) begin
        if (rst) begin
            state            <= S_FETCH;
            opcode_r         <= 8'h00;
            num_ops_r        <= 3'd0;
            op_idx_r         <= 3'd0;
            busy_rej_r       <= 1'b0;
            op_buf_r         <= 8'h00;
            op_addr_r        <= 16'h0000;
            op_len_r         <= 16'h0000;
            op_val_r         <= 8'h00;
            busy_r           <= 1'b0;
            load_done_r      <= 1'b0;
            pkt_received_r   <= 1'b0;
            crc_error_r      <= 1'b0;
            pkt_lost_r       <= 1'b0;
            illegal_instr_r  <= 1'b0;
            parity_error_r   <= 1'b0;
            unexpected_pkt_r <= 1'b0;
            resp_byte_r      <= 8'h00;
            fill_cnt_r       <= 12'd0;
            fill_val_r       <= 8'h00;
            fill_buf_r       <= 1'b0;
            read_buf_r       <= 1'b0;
            read_lat_cnt_r   <= 1'b0;
            tx_busy_seen_r   <= 1'b0;
            timeout_cnt_r    <= 23'd0;
            last_opcode_r    <= 8'h00;
            bram_we_w        <= 1'b0;
            bram_we_a        <= 1'b0;
            bram_addr_w      <= 12'd0;
            bram_addr_a      <= 12'd0;
            bram_din_w       <= 8'h00;
            bram_din_a       <= 8'h00;
            tx_data          <= 8'h00;
            tx_start         <= 1'b0;
            load_arm         <= 1'b0;
            load_buf         <= 1'b0;
            load_addr        <= 12'd0;
            load_len         <= 12'd0;
        end else begin

            // -----------------------------------------------------------------
            // DEFAULT signal values
            // Any state that needs to override these does so below.
            // -----------------------------------------------------------------
            bram_we_w <= 1'b0;
            bram_we_a <= 1'b0;
            tx_start  <= 1'b0;

            // -----------------------------------------------------------------
            // Ethernet status updates — asynchronous to UART FSM
            // These sticky bits accumulate regardless of the current FSM state.
            // -----------------------------------------------------------------
            if (eth_load_done && load_arm) begin
                load_done_r <= 1'b1;
                busy_r      <= 1'b0;
                load_arm    <= 1'b0;
            end
            if (eth_pkt_received)   pkt_received_r   <= 1'b1;
            if (eth_crc_error)      crc_error_r      <= 1'b1;
            if (eth_pkt_lost)       pkt_lost_r       <= 1'b1;
            if (eth_unexpected_pkt) unexpected_pkt_r <= 1'b1;

            // =================================================================
            // FSM
            // =================================================================
            case (state)

                // =============================================================
                // S_FETCH — idle, waiting for an opcode byte
                // =============================================================
                S_FETCH: begin
                    if (rx_valid) begin
                        last_opcode_r <= rx_data;

                        if (rx_parity_err) begin
                            // ── Parity error on opcode byte ─────────────────
                            parity_error_r <= 1'b1;
                            resp_byte_r    <= 8'h15;
                            state          <= S_RESPOND;

                        end else if (busy_r && rx_data != 8'h02) begin
                            // ── Busy: reject all instructions except RESET ──
                            // Consume the operand bytes, then respond ERR.
                            busy_rej_r <= 1'b1;
                            opcode_r   <= rx_data;
                            num_ops_r  <= get_num_ops(rx_data);
                            op_idx_r   <= 3'd0;
                            if (get_num_ops(rx_data) != 3'd0) begin
                                timeout_cnt_r <= 23'd0;
                                state         <= S_RECV_OP;
                            end else begin
                                resp_byte_r <= 8'h15;
                                state       <= S_RESPOND;
                            end

                        end else begin
                            // ── Normal instruction ──────────────────────────
                            busy_rej_r <= 1'b0;
                            opcode_r   <= rx_data;
                            num_ops_r  <= get_num_ops(rx_data);
                            op_idx_r   <= 3'd0;

                            if (!is_known_opcode(rx_data)) begin
                                // Unknown opcode: ERR, no operands to consume
                                illegal_instr_r <= 1'b1;
                                resp_byte_r     <= 8'h15;
                                state           <= S_RESPOND;

                            end else if (get_num_ops(rx_data) != 3'd0) begin
                                // Known, has operands
                                timeout_cnt_r <= 23'd0;
                                state         <= S_RECV_OP;

                            end else begin
                                // Known, no operands: execute immediately
                                state <= S_EXECUTE;
                            end
                        end
                    end
                end

                // =============================================================
                // S_RECV_OP — receive up to 5 operand bytes
                // =============================================================
                S_RECV_OP: begin
                    if (rx_valid) begin
                        timeout_cnt_r <= 23'd0;

                        if (rx_parity_err) begin
                            // ── Parity error mid-instruction: abort ─────────
                            parity_error_r <= 1'b1;
                            resp_byte_r    <= 8'h15;
                            state          <= S_RESPOND;

                        end else begin
                            // ── Store the operand (skip if busy-rejected) ───
                            if (!busy_rej_r) begin
                                case ({opcode_r, op_idx_r})
                                    // LOAD operands
                                    {8'h10, 3'd0}: op_buf_r        <= rx_data;
                                    {8'h10, 3'd1}: op_addr_r[15:8] <= rx_data;
                                    {8'h10, 3'd2}: op_addr_r[7:0]  <= rx_data;
                                    {8'h10, 3'd3}: op_len_r[15:8]  <= rx_data;
                                    {8'h10, 3'd4}: op_len_r[7:0]   <= rx_data;
                                    // READ operands
                                    {8'h11, 3'd0}: op_buf_r        <= rx_data;
                                    {8'h11, 3'd1}: op_addr_r[15:8] <= rx_data;
                                    {8'h11, 3'd2}: op_addr_r[7:0]  <= rx_data;
                                    // FILL operands
                                    {8'h12, 3'd0}: op_buf_r  <= rx_data;
                                    {8'h12, 3'd1}: op_val_r  <= rx_data;
                                    default: ;
                                endcase
                            end

                            // ── Check if this was the last operand ──────────
                            if (op_idx_r == num_ops_r - 3'd1) begin
                                // Last operand received
                                if (busy_rej_r) begin
                                    resp_byte_r <= 8'h15;
                                    state       <= S_RESPOND;
                                end else begin
                                    state <= S_EXECUTE;
                                end
                            end else begin
                                op_idx_r <= op_idx_r + 3'd1;
                            end
                        end

                    end else begin
                        // ── No byte arrived: increment timeout counter ──────
                        if (timeout_cnt_r == TIMEOUT_CYCLES - 23'd1) begin
                            timeout_cnt_r <= 23'd0;
                            resp_byte_r   <= 8'h15;
                            state         <= S_RESPOND;
                        end else begin
                            timeout_cnt_r <= timeout_cnt_r + 23'd1;
                        end
                    end
                end

                // =============================================================
                // S_EXECUTE — decode and begin instruction execution
                // =============================================================
                S_EXECUTE: begin
                    if (busy_rej_r) begin
                        // Instruction was consumed but rejected (busy)
                        resp_byte_r <= 8'h15;
                        state       <= S_RESPOND;

                    end else begin
                        case (opcode_r)

                            // ── NOP (0x00) ─────────────────────────────────
                            8'h00: begin
                                state <= S_FETCH;   // no response
                            end

                            // ── PING (0x01) ────────────────────────────────
                            8'h01: begin
                                resp_byte_r <= 8'h55;   // 0101_0101: test pattern
                                state       <= S_RESPOND;
                            end

                            // ── RESET (0x02) ───────────────────────────────
                            8'h02: begin
                                // Clear all sticky bits; disarm Ethernet; keep BRAMs
                                busy_r           <= 1'b0;
                                load_done_r      <= 1'b0;
                                pkt_received_r   <= 1'b0;
                                crc_error_r      <= 1'b0;
                                pkt_lost_r       <= 1'b0;
                                illegal_instr_r  <= 1'b0;
                                parity_error_r   <= 1'b0;
                                unexpected_pkt_r <= 1'b0;
                                load_arm         <= 1'b0;
                                resp_byte_r      <= 8'h06;
                                state            <= S_RESPOND;
                            end

                            // ── STATUS (0x03) ──────────────────────────────
                            8'h03: begin
                                resp_byte_r <= status_reg;  // snapshot
                                state       <= S_RESPOND;
                            end

                            // ── LOAD (0x10) ────────────────────────────────
                            8'h10: begin
                                // Range check: buf ≤ 1, len > 0, addr+len ≤ 4096
                                if (op_buf_r > 8'h01    ||
                                    op_len_r == 16'd0   ||
                                    load_end_w > 17'd4096) begin
                                    resp_byte_r <= 8'h15;   // ERR
                                end else begin
                                    load_arm    <= 1'b1;
                                    load_buf    <= op_buf_r[0];
                                    load_addr   <= op_addr_r[11:0];
                                    load_len    <= op_len_r[11:0];
                                    busy_r      <= 1'b1;
                                    load_done_r <= 1'b0;
                                    resp_byte_r <= 8'h06;   // ACK
                                end
                                state <= S_RESPOND;
                            end

                            // ── READ (0x11) ────────────────────────────────
                            8'h11: begin
                                if (op_buf_r > 8'h01 || op_addr_r > 16'd4095) begin
                                    resp_byte_r <= 8'h15;
                                    state       <= S_RESPOND;
                                end else begin
                                    // Set BRAM address (registered output).
                                    // Actual dout valid 2 cycles later (see S_READ_LAT).
                                    read_buf_r     <= op_buf_r[0];
                                    read_lat_cnt_r <= 1'b0;
                                    if (op_buf_r[0] == 1'b0)
                                        bram_addr_w <= op_addr_r[11:0];
                                    else
                                        bram_addr_a <= op_addr_r[11:0];
                                    state <= S_READ_LAT;
                                end
                            end

                            // ── FILL (0x12) ────────────────────────────────
                            8'h12: begin
                                if (op_buf_r > 8'h01) begin
                                    resp_byte_r <= 8'h15;
                                    state       <= S_RESPOND;
                                end else begin
                                    fill_val_r <= op_val_r;
                                    fill_buf_r <= op_buf_r[0];
                                    fill_cnt_r <= 12'd0;
                                    busy_r     <= 1'b1;
                                    state      <= S_FILL_RUN;
                                end
                            end

                            // ── RUN (0x20) / RESULT (0x21) — reserved ──────
                            8'h20, 8'h21: begin
                                illegal_instr_r <= 1'b1;
                                resp_byte_r     <= 8'h15;
                                state           <= S_RESPOND;
                            end

                            // ── Catch-all (should not reach here) ──────────
                            default: begin
                                resp_byte_r <= 8'h15;
                                state       <= S_RESPOND;
                            end

                        endcase
                    end
                end

                // =============================================================
                // S_READ_LAT — wait for BRAM registered read to settle
                //
                // Pipeline:
                //   Edge N   (S_EXECUTE):  bram_addr ← new_addr  (NBA)
                //   Edge N+1 (lat_cnt=0):  BRAM samples new_addr; dout will be
                //                          mem[new_addr] after this edge.
                //   Edge N+2 (lat_cnt=1):  bram_dout = mem[new_addr] ✓  read it.
                // =============================================================
                S_READ_LAT: begin
                    if (read_lat_cnt_r == 1'b0) begin
                        read_lat_cnt_r <= 1'b1;   // first cycle: wait
                    end else begin
                        read_lat_cnt_r <= 1'b0;
                        resp_byte_r    <= (read_buf_r == 1'b0) ? bram_dout_w
                                                                : bram_dout_a;
                        state          <= S_RESPOND;
                    end
                end

                // =============================================================
                // S_FILL_RUN — write fill_val to every BRAM address (0–4095)
                //
                // bram_we_{w,a} has a default of 0 at the top of this block.
                // The override here (bram_we=1) is the LAST NBA to that signal,
                // so it wins.  On the cycle we transition to S_RESPOND, default
                // bram_we=0 applies next clock — no spurious extra write.
                // =============================================================
                S_FILL_RUN: begin
                    // Override default WE=0 to write to the selected BRAM
                    if (fill_buf_r == 1'b0) begin
                        bram_we_w   <= 1'b1;
                        bram_addr_w <= fill_cnt_r;
                        bram_din_w  <= fill_val_r;
                    end else begin
                        bram_we_a   <= 1'b1;
                        bram_addr_a <= fill_cnt_r;
                        bram_din_a  <= fill_val_r;
                    end

                    if (fill_cnt_r == 12'd4095) begin
                        // The write to addr 4095 commits this clock edge (via
                        // the override above).  Next cycle (S_RESPOND) has
                        // default WE=0, so no extra writes occur.
                        busy_r      <= 1'b0;
                        resp_byte_r <= 8'h06;
                        state       <= S_RESPOND;
                    end else begin
                        fill_cnt_r <= fill_cnt_r + 12'd1;
                    end
                end

                // =============================================================
                // S_RESPOND — load response byte and trigger UART TX
                // tx_start default = 0; we override to 1 here for one cycle.
                // =============================================================
                S_RESPOND: begin
                    tx_data        <= resp_byte_r;
                    tx_start       <= 1'b1;         // 1-cycle pulse
                    tx_busy_seen_r <= 1'b0;
                    state          <= S_TX_WAIT;
                end

                // =============================================================
                // S_TX_WAIT — wait until UART TX finishes
                //
                // tx_busy goes high one cycle after tx_start (registered in
                // uart_tx).  tx_busy_seen_r guards against premature exit on
                // the first cycle when tx_busy is still 0.
                // =============================================================
                S_TX_WAIT: begin
                    // tx_start reverts to 0 via default at top of block
                    if (tx_busy)
                        tx_busy_seen_r <= 1'b1;
                    else if (tx_busy_seen_r)
                        state <= S_FETCH;
                end

                default: state <= S_FETCH;

            endcase
        end
    end

endmodule
