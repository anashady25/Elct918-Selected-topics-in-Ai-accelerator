`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// Module Name: RMII
// Description: RMII receiver for the LAN8720A PHY (100 Mb/s).
//   data_in : ETH_RXD, 2 bits (a dibit) per 50 MHz clock, least significant first
//   ready   : ETH_CRSDV, high while a frame is received
//   valid   : one clock per received byte, data_out holds the byte
//   success : one clock when the frame has ended (ready low twice in a row)
//   error   : not used (always 0)
//////////////////////////////////////////////////////////////////////////////////


module RMII(
input clk50,
input rst,
input [1:0]data_in,
input ready,
output reg [7:0] data_out,
output reg valid,
output reg success,
output reg error

    );
    
    
localparam integer IDLE=0,START=1,DATA=2;

reg [1:0]state;
reg [1:0]counter;
reg ready_q;
always@(posedge clk50)begin
    valid<=0;
    success<=0;
    error<=0;
    ready_q<=ready;
    if(rst)begin
        state<=0;
        data_out<=0;
        counter<=0;
        valid<=0;
        success<=0;
        error<=0;
        ready_q<=0;
     end else begin
        case(state)
        IDLE: begin
               if(data_in==2'b01 && ready ) state<=START;
              end
        START: begin 
                if(!ready)
                   state<=IDLE;
               else 
                if(data_in==2'b11)begin
                    state<=DATA; counter<=0;
               end               
               end
         DATA:begin
               if(!ready&&!ready_q)begin
                success<=1;
                state<=IDLE;
                end
                else
                    begin
                        data_out<={data_in,data_out[7:2]};
                        counter<=counter+1;
                        if(counter==2'd3)begin
                            valid<=1;
                            
                        
                        end
                        
                    end
         
              end
               
        
        
        endcase
     end
        



end    
endmodule
