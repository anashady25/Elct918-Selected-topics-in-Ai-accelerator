`timescale 1ns / 1ps
// =============================================================================
// lab8_top.v  —  Lab 8 top-level wrapper  (Tasks 2 + 3, full design)
// Board: Nexys 4 DDR (xc7a100tcsg324-1)
//
// Architecture:
//   100 MHz → MMCM → 50 MHz (clk50) for all logic
//                  → 50 MHz phase-shifted (clk50_phy) → ETH_REFCLK via ODDR
//
//   UART_TXD_IN  (C4) ─► uart_rx ─► control_unit ─► uart_tx ─► UART_RXD_OUT (D4)
//   ETH pins         ─► eth_rx_path
//
//   BRAM write mux:
//     load_arm = 0  → control_unit drives BRAMs  (FILL / READ-setup)
//     load_arm = 1  → eth_rx_path  drives BRAMs  (LOAD / Ethernet transfer)
//
//   7-segment: last opcode received (hex, rightmost 2 digits)
//   LED[7:0]:  status register  |  LED[14:15]: clock locked
// =============================================================================
module lab8_top (
    input  wire        CLK100MHZ,

    // Reset
    input  wire        BTNC,          // centre button, active-high

    // UART
    input  wire        UART_TXD_IN,   // PC → FPGA RX
    output wire        UART_RXD_OUT,  // FPGA TX → PC

    // 7-segment display
    output wire [7:0]  AN,
    output wire        CA, CB, CC, CD, CE, CF, CG,
    output wire        DP,

    // Status LEDs
    output wire [15:0] LED,

    // Ethernet PHY (LAN8720A, RMII)
    output wire        ETH_REFCLK,
    output wire        ETH_RSTN,
    input  wire        ETH_CRSDV,
    input  wire [1:0]  ETH_RXD,
    input  wire        ETH_RXERR,
    output wire        ETH_TXEN,
    output wire [1:0]  ETH_TXD,
    output wire        ETH_MDC,
    inout  wire        ETH_MDIO
);

    // =========================================================================
    // Clock generation: 100 MHz → 50 MHz (logic) + 50 MHz shifted (PHY ref)
    // =========================================================================
    wire clk_fb, clk50_unbuf, clk50_phy_unbuf, clk50, clk50_phy, locked;

    MMCME2_BASE #(
        .CLKIN1_PERIOD   (10.0),
        .CLKFBOUT_MULT_F (10.0),
        .DIVCLK_DIVIDE   (1),
        .CLKOUT0_DIVIDE_F(20.0),
        .CLKOUT1_DIVIDE  (20),
        .CLKOUT1_PHASE   (288.0)
    ) u_mmcm (
        .CLKIN1(CLK100MHZ), .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb),
        .CLKOUT0(clk50_unbuf), .CLKOUT1(clk50_phy_unbuf),
        .LOCKED(locked), .RST(1'b0), .PWRDWN(1'b0),
        .CLKOUT0B(), .CLKOUT1B(), .CLKOUT2(), .CLKOUT2B(),
        .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6(),
        .CLKFBOUTB()
    );
    BUFG u_bufg     (.I(clk50_unbuf),     .O(clk50));
    BUFG u_bufg_phy (.I(clk50_phy_unbuf), .O(clk50_phy));

    ODDR #(.DDR_CLK_EDGE("OPPOSITE_EDGE"), .INIT(1'b0), .SRTYPE("SYNC"))
        u_refclk (.Q(ETH_REFCLK), .C(clk50_phy), .CE(1'b1),
                  .D1(1'b1), .D2(1'b0), .R(1'b0), .S(1'b0));

    // =========================================================================
    // Reset synchronisation
    // =========================================================================
    reg [2:0] rst_sync = 3'b111;
    always @(posedge clk50)
        rst_sync <= {rst_sync[1:0], BTNC | ~locked};
    wire rst = rst_sync[2];

    // =========================================================================
    // Ethernet PHY IOB input registers are inside eth_rx_path (marked with
    // (* IOB = "TRUE" *) there).  Pass raw FPGA pad signals directly.
    // =========================================================================

    // =========================================================================
    // PHY reset: hold low for 20 ms after clock locks
    // =========================================================================
    reg [20:0] phy_rst_cnt = 21'd0;
    reg        eth_rstn_r  = 1'b0;
    always @(posedge clk50) begin
        if (!locked) begin
            phy_rst_cnt <= 21'd0;
            eth_rstn_r  <= 1'b0;
        end else if (phy_rst_cnt != 21'd1_000_000) begin
            phy_rst_cnt <= phy_rst_cnt + 21'd1;
            eth_rstn_r  <= 1'b0;
        end else
            eth_rstn_r <= 1'b1;
    end
    assign ETH_RSTN = eth_rstn_r;

    // =========================================================================
    // UART receive path
    // =========================================================================
    wire [7:0] rx_data;
    wire       rx_valid, rx_parity_err;

    uart_rx #(.CLKS_PER_BIT(434)) u_rx (
        .clk(clk50), .rst_n(~rst),
        .rx_in(UART_TXD_IN),
        .data_out(rx_data), .data_valid(rx_valid), .parity_err(rx_parity_err)
    );

    // =========================================================================
    // UART transmit path
    // =========================================================================
    wire [7:0] tx_data;
    wire       tx_start, tx_busy;

    uart_tx #(.CLKS_PER_BIT(434)) u_tx (
        .clk(clk50), .rst_n(~rst),
        .data_in(tx_data), .tx_start(tx_start),
        .tx_out(UART_RXD_OUT), .tx_busy(tx_busy)
    );

    // =========================================================================
    // Control unit
    // =========================================================================
    wire        load_arm_w, load_buf_w;
    wire [11:0] load_addr_w, load_len_w;

    wire        eth_load_done_w, eth_pkt_received_w;
    wire        eth_crc_error_w, eth_pkt_lost_w, eth_unexpected_pkt_w;

    wire [7:0]  status_bus;
    wire [7:0]  seg_opcode;

    // BRAM ports driven by control_unit (FILL writes, READ address setup)
    wire        cu_we_w,   cu_we_a;
    wire [11:0] cu_addr_w, cu_addr_a;
    wire [7:0]  cu_din_w,  cu_din_a;
    wire [7:0]  bram_dout_w, bram_dout_a;

    control_unit u_cu (
        .clk(clk50), .rst(rst),
        .rx_data(rx_data), .rx_valid(rx_valid), .rx_parity_err(rx_parity_err),
        .tx_data(tx_data), .tx_start(tx_start), .tx_busy(tx_busy),
        .bram_we_w(cu_we_w),   .bram_addr_w(cu_addr_w),
        .bram_din_w(cu_din_w), .bram_dout_w(bram_dout_w),
        .bram_we_a(cu_we_a),   .bram_addr_a(cu_addr_a),
        .bram_din_a(cu_din_a), .bram_dout_a(bram_dout_a),
        .load_arm(load_arm_w), .load_buf(load_buf_w),
        .load_addr(load_addr_w), .load_len(load_len_w),
        .eth_load_done(eth_load_done_w),
        .eth_pkt_received(eth_pkt_received_w),
        .eth_crc_error(eth_crc_error_w),
        .eth_pkt_lost(eth_pkt_lost_w),
        .eth_unexpected_pkt(eth_unexpected_pkt_w),
        .status_reg(status_bus), .seg_opcode(seg_opcode)
    );

    // =========================================================================
    // Ethernet receive path
    // =========================================================================
    wire        eth_we_w,   eth_we_a;
    wire [11:0] eth_addr_w, eth_addr_a;
    wire [7:0]  eth_din_w,  eth_din_a;

    eth_rx_path #(.MY_MAC(48'h02_00_00_00_09_18), .UDP_PORT(16'd5005)) u_eth (
        .clk(clk50), .rst(rst),
        // Raw PHY pads — IOB flip-flops are inside eth_rx_path
        .eth_crsdv(ETH_CRSDV), .eth_rxd(ETH_RXD),
        // ETH_RXERR: not connected (CRC catches errors)
        .load_arm(load_arm_w), .load_buf(load_buf_w),
        .load_addr(load_addr_w), .load_len(load_len_w),
        .bram_we_w(eth_we_w),   .bram_addr_w(eth_addr_w), .bram_din_w(eth_din_w),
        .bram_we_a(eth_we_a),   .bram_addr_a(eth_addr_a), .bram_din_a(eth_din_a),
        .eth_load_done(eth_load_done_w),
        .eth_pkt_received(eth_pkt_received_w),
        .eth_crc_error(eth_crc_error_w),
        .eth_pkt_lost(eth_pkt_lost_w),
        .eth_unexpected_pkt(eth_unexpected_pkt_w)
    );

    // =========================================================================
    // BRAM write mux
    //   load_arm = 0 → control_unit drives BRAMs (FILL, READ address setup)
    //   load_arm = 1 → eth_rx_path  drives BRAMs (LOAD / Ethernet writes)
    //
    // This is safe because LOAD sets busy=1; control_unit FSM is in S_FETCH
    // while Ethernet runs — it won't initiate FILL or READ while busy.
    // =========================================================================
    wire        bram_we_w_mux   = load_arm_w ? eth_we_w    : cu_we_w;
    wire [11:0] bram_addr_w_mux = load_arm_w ? eth_addr_w  : cu_addr_w;
    wire [7:0]  bram_din_w_mux  = load_arm_w ? eth_din_w   : cu_din_w;

    wire        bram_we_a_mux   = load_arm_w ? eth_we_a    : cu_we_a;
    wire [11:0] bram_addr_a_mux = load_arm_w ? eth_addr_a  : cu_addr_a;
    wire [7:0]  bram_din_a_mux  = load_arm_w ? eth_din_a   : cu_din_a;

    // READ: when not armed, control_unit drives bram_addr for reads.
    // The mux passes cu_addr during read (load_arm=0 since READ gets ERR if busy).
    wire [11:0] bram_raddr_w = load_arm_w ? eth_addr_w : cu_addr_w;
    wire [11:0] bram_raddr_a = load_arm_w ? eth_addr_a : cu_addr_a;

    // =========================================================================
    // Block RAM buffers (4096 × 8 bit each)
    // =========================================================================
    bram #(.DATA_W(8), .DEPTH(4096), .INIT_FILE("")) u_bram_w (
        .clk (clk50), .en(1'b1),
        .we  (bram_we_w_mux),
        .addr(bram_we_w_mux ? bram_addr_w_mux : bram_raddr_w),
        .din (bram_din_w_mux),
        .dout(bram_dout_w)
    );

    bram #(.DATA_W(8), .DEPTH(4096), .INIT_FILE("")) u_bram_a (
        .clk (clk50), .en(1'b1),
        .we  (bram_we_a_mux),
        .addr(bram_we_a_mux ? bram_addr_a_mux : bram_raddr_a),
        .din (bram_din_a_mux),
        .dout(bram_dout_a)
    );

    // =========================================================================
    // 7-segment display: last opcode in hex (rightmost 2 digits)
    // =========================================================================
    wire [6:0] seg_out;
    sevenseg8 u_seg (
        .clk(clk50), .value({24'h000000, seg_opcode}),
        .an(AN), .seg(seg_out), .dp(DP)
    );
    assign {CG, CF, CE, CD, CC, CB, CA} = seg_out;

    // =========================================================================
    // Status LEDs
    // =========================================================================
    assign LED[7:0]  = status_bus;
    assign LED[13:8] = 6'b0;
    assign LED[14]   = locked;
    assign LED[15]   = locked;

    // =========================================================================
    // Unused Ethernet TX / management pins
    // =========================================================================
    assign ETH_TXEN = 1'b0;
    assign ETH_TXD  = 2'b00;
    assign ETH_MDC  = 1'b0;
    assign ETH_MDIO = 1'bz;

endmodule
