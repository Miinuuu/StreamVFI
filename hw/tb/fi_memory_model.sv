`timescale 1ns/1ps
`default_nettype none
`ifdef XILINX_VIP
import axi_vip_pkg::*;
import fi_mem_vip_pkg::*;
`endif

// Dual-mode AXI4 64-bit Slave Memory Model for StreamVFI Verification:
//   - Under `XILINX_VIP` (Vivado XSim): wraps AMD/Xilinx `axi_vip` v1.1 (`fi_mem_vip`) with full
//     protocol assertions, randomized `wready` stalls (0..7 cy), and randomized read gaps (0..6 cy).
//   - Under Verilator / Icarus: runs a randomized-backpressure LFSR AXI4 slave BFM with strict
//     4KB boundary, burst size/alignment, and WLAST protocol checks.
module fi_memory_model #(
    parameter integer DW           = 32,
    parameter integer MEMORY_BYTES = 524288
) (
    input  wire            clk,
    input  wire            rst,
    input  wire [3:0]      awid,
    input  wire [3:0]      arid,
    output wire [3:0]      bid,
    output wire [3:0]      rid,
    input  wire            awvalid,
    output wire            awready,
    input  wire            wvalid,
    output wire            wready,
    input  wire            wlast,
    output wire            bvalid,
    input  wire            bready,
    input  wire            arvalid,
    output wire            arready,
    output wire            rvalid,
    input  wire            rready,
    output wire            rlast,
    input  wire [63:0]     awaddr,
    input  wire [63:0]     araddr,
    input  wire [7:0]      awlen,
    input  wire [7:0]      arlen,
    input  wire [2:0]      awsize,
    input  wire [2:0]      arsize,
    input  wire [1:0]      awburst,
    input  wire [1:0]      arburst,
    output wire [1:0]      bresp,
    output wire [1:0]      rresp,
    input  wire [DW-1:0]   wdata,
    output wire [DW-1:0]   rdata,
    input  wire [DW/8-1:0] wstrb
);
    localparam integer BYTES = DW / 8;

    integer read_bursts       = 0;
    integer write_bursts      = 0;
    integer read_outstanding  = 0;
    integer write_outstanding = 0;
    integer read_peak         = 0;
    integer write_peak        = 0;
    reg     initialized       = 1'b0;

    always @(posedge clk) begin
        if (!rst) begin
            if (arvalid && arready) begin
                read_bursts      = read_bursts + 1;
                read_outstanding = read_outstanding + 1;
            end
            if (rvalid && rready && rlast)
                read_outstanding = read_outstanding - 1;
            if (awvalid && awready) begin
                write_bursts      = write_bursts + 1;
                write_outstanding = write_outstanding + 1;
            end
            if (bvalid && bready)
                write_outstanding = write_outstanding - 1;
            if (read_outstanding > read_peak)
                read_peak = read_outstanding;
            if (write_outstanding > write_peak)
                write_peak = write_outstanding;
        end
    end

`ifdef XILINX_VIP
    fi_mem_vip vip (
        .aclk(clk),
        .aresetn(!rst),
        .s_axi_awid(awid),
        .s_axi_awaddr(awaddr),
        .s_axi_awlen(awlen),
        .s_axi_awsize(awsize),
        .s_axi_awburst(awburst),
        .s_axi_awvalid(awvalid),
        .s_axi_awready(awready),
        .s_axi_wdata(wdata),
        .s_axi_wstrb(wstrb),
        .s_axi_wlast(wlast),
        .s_axi_wvalid(wvalid),
        .s_axi_wready(wready),
        .s_axi_bid(bid),
        .s_axi_bresp(bresp),
        .s_axi_bvalid(bvalid),
        .s_axi_bready(bready),
        .s_axi_arid(arid),
        .s_axi_araddr(araddr),
        .s_axi_arlen(arlen),
        .s_axi_arsize(arsize),
        .s_axi_arburst(arburst),
        .s_axi_arvalid(arvalid),
        .s_axi_arready(arready),
        .s_axi_rid(rid),
        .s_axi_rdata(rdata),
        .s_axi_rresp(rresp),
        .s_axi_rlast(rlast),
        .s_axi_rvalid(rvalid),
        .s_axi_rready(rready)
    );

    fi_mem_vip_slv_mem_t agent;
    initial begin
        axi_ready_gen ready_gen;
        agent = new("dram", vip.inst.IF);
        agent.start_slave();
        agent.mem_model.set_memory_fill_policy(XIL_AXI_MEMORY_FILL_FIXED);
        agent.mem_model.set_default_memory_value(8'h00);
        ready_gen = new("random_wready");
        ready_gen.set_ready_policy(XIL_AXI_READY_GEN_RANDOM);
        ready_gen.set_low_time_range(0, 5);
        ready_gen.set_high_time_range(1, 8);
        agent.wr_driver.set_wready_gen(ready_gen);
        agent.mem_model.set_inter_beat_gap_delay_policy(XIL_AXI_MEMORY_DELAY_RANDOM);
        agent.mem_model.set_inter_beat_gap_range(0, 4);
        initialized = 1'b1;
    end

    task automatic put(input reg [63:0] addr, input reg [31:0] value);
        agent.mem_model.backdoor_memory_write_4byte(addr, value);
    endtask

    function automatic [31:0] get(input reg [63:0] addr);
        return agent.mem_model.backdoor_memory_read_4byte(addr);
    endfunction
`else
    reg [7:0]    mem [0:MEMORY_BYTES-1];
    reg [31:0]   random_state = 32'habc12345;
    reg          read_busy    = 1'b0;
    reg          write_busy   = 1'b0;
    reg          rv           = 1'b0;
    reg          bv           = 1'b0;
    reg [63:0]   ra           = 64'd0;
    reg [63:0]   wa           = 64'd0;
    reg [3:0]    ri           = 4'd0;
    reg [3:0]    wi           = 4'd0;
    integer      rn           = 0;
    integer      rb           = 0;
    integer      wn           = 0;
    integer      wb           = 0;
    reg [DW-1:0] rd           = {DW{1'b0}};
    reg          last_read    = 1'b0;

    integer mi;
    initial begin
        for (mi = 0; mi < MEMORY_BYTES; mi = mi + 1)
            mem[mi] = 8'd0;
        initialized = 1'b1;
    end

    assign arready = !rst && !read_busy  && !rv && random_state[0];
    assign awready = !rst && !write_busy && !bv && random_state[1];
    assign wready  = !rst &&  write_busy && random_state[2];
    assign rvalid  = rv;
    assign rdata   = rd;
    assign rid     = ri;
    assign rresp   = 2'b00;
    assign rlast   = last_read;
    assign bvalid  = bv;
    assign bid     = wi;
    assign bresp   = 2'b00;

    task automatic put(input reg [63:0] addr, input reg [31:0] value);
        integer b;
        begin
            for (b = 0; b < 4; b = b + 1)
                mem[addr[18:0] + b[18:0]] = value[b*8 +: 8];
        end
    endtask

    function automatic [31:0] get(input reg [63:0] addr);
        get = {mem[addr[18:0] + 19'd3], mem[addr[18:0] + 19'd2], mem[addr[18:0] + 19'd1], mem[addr[18:0]]};
    endfunction

    integer bn;
    always @(posedge clk) begin
        random_state <= ((random_state << 1) ^ (random_state[31] ? 32'h04c11db7 : 32'd0));
        if (rst) begin
            read_busy  <= 1'b0;
            write_busy <= 1'b0;
            rv         <= 1'b0;
            bv         <= 1'b0;
        end else begin
            if (arvalid && arready) begin
                if (arsize != $clog2(BYTES) || arburst != 2'b01 || (araddr % BYTES) != 0 ||
                    ({20'd0, araddr[11:0]} + (({24'd0, arlen} + 32'd1) * BYTES) > 32'd4096))
                    $fatal(1, "Illegal AXI read burst: addr=0x%016x len=%0d size=%0d", araddr, arlen, arsize);
                ra        <= araddr;
                ri        <= arid;
                rn        <= {24'd0, arlen} + 32'd1;
                rb        <= 0;
                read_busy <= 1'b1;
            end
            if (rv && rready) begin
                rv <= 1'b0;
                rb <= rb + 1;
                if (last_read)
                    read_busy <= 1'b0;
            end
            if (read_busy && !rv && random_state[3]) begin
                for (bn = 0; bn < BYTES; bn = bn + 1)
                    rd[bn*8 +: 8] <= mem[ra[18:0] + ((rb * BYTES) + bn)];
                last_read <= (rb == (rn - 1));
                rv        <= 1'b1;
            end
            if (awvalid && awready) begin
                if (awsize != $clog2(BYTES) || awburst != 2'b01 || (awaddr % BYTES) != 0 ||
                    ({20'd0, awaddr[11:0]} + (({24'd0, awlen} + 32'd1) * BYTES) > 32'd4096))
                    $fatal(1, "Illegal AXI write burst: addr=0x%016x len=%0d size=%0d", awaddr, awlen, awsize);
                wa         <= awaddr;
                wi         <= awid;
                wn         <= {24'd0, awlen} + 32'd1;
                wb         <= 0;
                write_busy <= 1'b1;
            end
            if (wvalid && wready) begin
                if (wlast != (wb == (wn - 1)))
                    $fatal(1, "WLAST mismatch at beat %0d of %0d", wb, wn);
                for (bn = 0; bn < BYTES; bn = bn + 1)
                    if (wstrb[bn])
                        mem[wa[18:0] + ((wb * BYTES) + bn)] <= wdata[bn*8 +: 8];
                if (wlast) begin
                    write_busy <= 1'b0;
                    bv         <= 1'b1;
                end else begin
                    wb <= wb + 1;
                end
            end
            if (bv && bready)
                bv <= 1'b0;
        end
    end
`endif
endmodule
`default_nettype wire
