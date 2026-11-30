`timescale 1ns / 1ps
// =============================================================================
// uart_tx.v  —  8O1 UART transmitter (8 data bits, odd parity, 1 stop bit)
//
// Interface:
//   tx_start  — assert for exactly 1 clock cycle while tx_busy = 0 to send
//               a byte.  data_in is latched on that cycle.
//   tx_busy   — high from the cycle after tx_start until the stop bit ends.
//   tx_out    — serial output (idle = 1).
//
// Frame on the wire (LSB first): START | D0 D1 D2 D3 D4 D5 D6 D7 | P | STOP
//   P (odd parity) = ~(D0^D1^D2^D3^D4^D5^D6^D7)  so total 1s is odd.
//
// Parameter:
//   CLKS_PER_BIT  clocks per bit.  50 MHz / 115 200 = 434 (hardware).
// =============================================================================
module uart_tx #(parameter CLKS_PER_BIT = 434) (
    input  wire       clk,
    input  wire       rst_n,          // active-low synchronous reset
    input  wire [7:0] data_in,        // byte to transmit
    input  wire       tx_start,       // 1-cycle strobe: begin transmission
    output reg        tx_out,         // serial output (idle high)
    output reg        tx_busy         // high while transmitting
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
    reg [7:0]  tx_data_r;    // latched copy of data_in
    reg        par_bit;      // pre-computed odd parity bit

    always @(posedge clk) begin
        if (!rst_n) begin
            state     <= IDLE;
            tx_out    <= 1'b1;   // idle high
            tx_busy   <= 1'b0;
            clk_count <= 10'd0;
            bit_index <= 3'd0;
            tx_data_r <= 8'd0;
            par_bit   <= 1'b0;
        end else begin
            case (state)

                // ── IDLE: wait for start strobe ───────────────────────────
                IDLE: begin
                    tx_out    <= 1'b1;
                    tx_busy   <= 1'b0;
                    clk_count <= 10'd0;
                    bit_index <= 3'd0;
                    if (tx_start) begin
                        tx_data_r <= data_in;
                        par_bit   <= ~(^data_in);  // odd parity
                        tx_busy   <= 1'b1;
                        state     <= START;
                    end
                end

                // ── START: drive line low for one bit period ──────────────
                START: begin
                    tx_out <= 1'b0;
                    if (clk_count < CLKS_PER_BIT - 1)
                        clk_count <= clk_count + 10'd1;
                    else begin
                        clk_count <= 10'd0;
                        state     <= DATA;
                    end
                end

                // ── DATA: send 8 bits LSB first ───────────────────────────
                DATA: begin
                    tx_out <= tx_data_r[bit_index];
                    if (clk_count < CLKS_PER_BIT - 1)
                        clk_count <= clk_count + 10'd1;
                    else begin
                        clk_count <= 10'd0;
                        if (bit_index < 3'd7)
                            bit_index <= bit_index + 3'd1;
                        else begin
                            bit_index <= 3'd0;
                            state     <= PARITY;
                        end
                    end
                end

                // ── PARITY: send odd-parity bit ───────────────────────────
                PARITY: begin
                    tx_out <= par_bit;
                    if (clk_count < CLKS_PER_BIT - 1)
                        clk_count <= clk_count + 10'd1;
                    else begin
                        clk_count <= 10'd0;
                        state     <= STOP;
                    end
                end

                // ── STOP: drive line high for one bit period ──────────────
                STOP: begin
                    tx_out <= 1'b1;
                    if (clk_count < CLKS_PER_BIT - 1)
                        clk_count <= clk_count + 10'd1;
                    else begin
                        clk_count <= 10'd0;
                        tx_busy   <= 1'b0;
                        state     <= IDLE;
                    end
                end

                default: begin
                    state  <= IDLE;
                    tx_out <= 1'b1;
                end

            endcase
        end
    end

endmodule
