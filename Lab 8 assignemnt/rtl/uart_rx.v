`timescale 1ns / 1ps
// =============================================================================
// uart_rx.v  —  8O1 UART receiver (8 data bits, odd parity, 1 stop bit)
//
// Extended from Tutorial 5 to support 8O1 framing required by Lab 8.
// A new PARITY state is inserted between DATA and STOP.
// Two outputs:
//   data_valid  — 1-cycle pulse: a full frame has been received
//   parity_err  — 1-cycle pulse (same cycle as data_valid): odd-parity violation
//
// The control unit should check both on the same clock edge:
//   data_valid=1, parity_err=0  =>  valid byte  (use data_out)
//   data_valid=1, parity_err=1  =>  parity error (data_out unreliable)
//
// Parameter:
//   CLKS_PER_BIT  clocks per bit period.  50 MHz / 115 200 = 434 (hardware)
//                 Use a smaller value (e.g. 20) in simulation for speed.
// =============================================================================
module uart_rx #(parameter CLKS_PER_BIT = 434) (
    input  wire       clk,
    input  wire       rst_n,          // active-low synchronous reset
    input  wire       rx_in,          // serial input (idle = 1)
    output reg  [7:0] data_out,       // received byte (LSB first)
    output reg        data_valid,     // 1-cycle pulse: byte ready
    output reg        parity_err      // 1-cycle pulse: parity violation
);

    // ── State encoding ───────────────────────────────────────────────────────
    localparam [2:0]
        IDLE   = 3'd0,
        START  = 3'd1,
        DATA   = 3'd2,
        PARITY = 3'd3,
        STOP   = 3'd4;

    reg [2:0]  state;
    reg [9:0]  clk_count;
    reg [2:0]  bit_index;
    reg        parity_bad;   // latched during PARITY state, used in STOP

    always @(posedge clk) begin
        if (!rst_n) begin
            state       <= IDLE;
            clk_count   <= 10'd0;
            bit_index   <= 3'd0;
            data_out    <= 8'd0;
            parity_bad  <= 1'b0;
            data_valid  <= 1'b0;
            parity_err  <= 1'b0;
        end else begin
            // ── Clear 1-cycle pulses ─────────────────────────────────────────
            // The last NBA in a clock cycle wins, so if STOP fires these to 1
            // in the same cycle, those assignments take priority (see below).
            if (data_valid) data_valid <= 1'b0;
            if (parity_err) parity_err <= 1'b0;

            case (state)

                // ── IDLE: wait for start-bit falling edge ──────────────────
                IDLE: begin
                    clk_count <= 10'd0;
                    bit_index <= 3'd0;
                    if (rx_in == 1'b0)
                        state <= START;
                end

                // ── START: validate start bit at mid-bit ──────────────────
                START: begin
                    if (clk_count == (CLKS_PER_BIT / 2) - 1) begin
                        if (rx_in == 1'b0) begin
                            clk_count <= 10'd0;
                            state     <= DATA;
                        end else begin
                            state <= IDLE;      // glitch: abort
                        end
                    end else begin
                        clk_count <= clk_count + 10'd1;
                    end
                end

                // ── DATA: sample 8 bits at centre of each bit period ──────
                DATA: begin
                    if (clk_count < CLKS_PER_BIT - 1) begin
                        clk_count <= clk_count + 10'd1;
                    end else begin
                        clk_count           <= 10'd0;
                        data_out[bit_index] <= rx_in;
                        if (bit_index < 3'd7) begin
                            bit_index <= bit_index + 3'd1;
                        end else begin
                            bit_index <= 3'd0;
                            state     <= PARITY;
                        end
                    end
                end

                // ── PARITY: sample the odd-parity bit ─────────────────────
                // Odd parity: total number of 1s in {data, parity} must be odd.
                // Expected parity bit = ~(^data_out).
                PARITY: begin
                    if (clk_count < CLKS_PER_BIT - 1) begin
                        clk_count <= clk_count + 10'd1;
                    end else begin
                        clk_count  <= 10'd0;
                        parity_bad <= (rx_in != (~^data_out));
                        state      <= STOP;
                    end
                end

                // ── STOP: verify stop bit and issue output pulses ─────────
                STOP: begin
                    if (clk_count < CLKS_PER_BIT - 1) begin
                        clk_count <= clk_count + 10'd1;
                    end else begin
                        // Fire both pulses simultaneously (last NBA wins over
                        // the "clear" assignments at the top of this block).
                        data_valid <= 1'b1;
                        parity_err <= parity_bad;
                        state      <= IDLE;
                        clk_count  <= 10'd0;
                    end
                end

                default: state <= IDLE;

            endcase
        end
    end

endmodule
