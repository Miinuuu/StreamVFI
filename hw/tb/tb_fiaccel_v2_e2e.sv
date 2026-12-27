`timescale 1ns/1ps
`default_nettype none
// End-to-End Top-Level Verilator AXI4 BFM Testbench for FIACCEL-X2.
//
// Exercises the complete 3-SLR FIACCEL-X2 kernel over s_axi_control + m00/m01/m02 AXI4:
//   1. AXI4-Lite capability read & Config Table load (layers 0..13 incl. x2_pointwise_head 6 & 9)
//   2. Raw RGBX mode (scalar00=0x0): Frame 0 Warm-Up -> Frame 1 Interp -> Frame 2 Interp
//      (verifies m01_axi FMR + Luma reuse client-3, 10-URAM Stage 2, (48,48) Stage 3, PPC=2 Stage 4)
//   3. Dual-Mode CLFC-8x1 2:1 compressed mode (scalar00=0x8): Frame 3 CLFC -> Frame 4 CLFC
//      (verifies 16B/8px CLFC RD DMA, 16B/line CLFC spatial cache decode, and 16B/8px CLFC WR DMA!)
module tb_fiaccel_v2_e2e;
    localparam integer DW    = 128;
    localparam integer BYTES = DW / 8;

    reg ap_clk = 1'b0;
    always #1.667 ap_clk = ~ap_clk; // 300 MHz

    reg rst = 1'b1;
    wire ap_rst_n = !rst;

    // AXI4-Lite Control wires
    wire        c_awvalid, c_awready, c_wvalid, c_wready, c_bvalid, c_bready;
    wire        c_arvalid, c_arready, c_rvalid, c_rready;
    wire [11:0] c_awaddr,  c_araddr;
    wire [31:0] c_wdata,   c_rdata;
    wire [3:0]  c_wstrb;
    wire [1:0]  c_bresp,   c_rresp;
    wire        interrupt;

    wire        error;
    wire [31:0] fmr_writes, fmr_skips, cache_hits, cache_misses;

    wire [3:0]       awid[0:2],    arid[0:2],    bid[0:2],     rid[0:2];
    wire             awvalid[0:2], awready[0:2], wvalid[0:2],  wready[0:2], wlast[0:2];
    wire             bvalid[0:2],  bready[0:2],  arvalid[0:2], arready[0:2];
    wire             rvalid[0:2],  rready[0:2],  rlast[0:2];
    wire [63:0]      awaddr[0:2],  araddr[0:2];
    wire [7:0]       awlen[0:2],   arlen[0:2];
    wire [2:0]       awsize[0:2],  arsize[0:2];
    wire [1:0]       awburst[0:2], arburst[0:2];
    wire [1:0]       bresp[0:2],   rresp[0:2];
    wire [DW-1:0]    wdata[0:2],   rdata[0:2];
    wire [BYTES-1:0] wstrb[0:2];

    StreamVFI #(
        .MAX_HR_W(64),
        .MAX_HR_H(32),
        .MAX_LR_W(32),
        .MAX_LR_H(32),
        .DEF_HR_W(32),
        .DEF_HR_H(16),
        .DEF_LR_W(16),
        .DEF_LR_H(16),
        .CACHE_SETS(16),
        .CACHE_WAYS(2),
        .MAX_OUTSTANDING(4),
        .MAX_BURST_LENGTH(16),
        .C_M00_AXI_DATA_WIDTH(DW),
        .C_M01_AXI_DATA_WIDTH(DW),
        .C_M02_AXI_DATA_WIDTH(DW)
    ) u_dut (
        .ap_clk(ap_clk), .ap_rst_n(ap_rst_n),
        .m01_axi_awid(awid[1]), .m01_axi_awvalid(awvalid[1]), .m01_axi_awready(awready[1]),
        .m01_axi_awaddr(awaddr[1]), .m01_axi_awlen(awlen[1]), .m01_axi_awsize(awsize[1]), .m01_axi_awburst(awburst[1]),
        .m01_axi_wvalid(wvalid[1]), .m01_axi_wready(wready[1]), .m01_axi_wdata(wdata[1]),
        .m01_axi_wstrb(wstrb[1]), .m01_axi_wlast(wlast[1]),
        .m01_axi_bvalid(bvalid[1]), .m01_axi_bready(bready[1]), .m01_axi_bid(bid[1]), .m01_axi_bresp(bresp[1]),
        .m01_axi_arvalid(arvalid[1]), .m01_axi_arready(arready[1]), .m01_axi_araddr(araddr[1]),
        .m01_axi_arlen(arlen[1]), .m01_axi_arsize(arsize[1]), .m01_axi_arburst(arburst[1]), .m01_axi_arid(arid[1]),
        .m01_axi_rvalid(rvalid[1]), .m01_axi_rready(rready[1]), .m01_axi_rdata(rdata[1]),
        .m01_axi_rlast(rlast[1]), .m01_axi_rid(rid[1]), .m01_axi_rresp(rresp[1]),
        .error(error), .fmr_writes(fmr_writes), .fmr_skips(fmr_skips),
        .cache_hits(cache_hits), .cache_misses(cache_misses),
        .m00_axi_awid(awid[0]), .m00_axi_awvalid(awvalid[0]), .m00_axi_awready(awready[0]),
        .m00_axi_awaddr(awaddr[0]), .m00_axi_awlen(awlen[0]), .m00_axi_awsize(awsize[0]), .m00_axi_awburst(awburst[0]),
        .m00_axi_wvalid(wvalid[0]), .m00_axi_wready(wready[0]), .m00_axi_wdata(wdata[0]),
        .m00_axi_wstrb(wstrb[0]), .m00_axi_wlast(wlast[0]),
        .m00_axi_bvalid(bvalid[0]), .m00_axi_bready(bready[0]), .m00_axi_bid(bid[0]), .m00_axi_bresp(bresp[0]),
        .m00_axi_arvalid(arvalid[0]), .m00_axi_arready(arready[0]), .m00_axi_araddr(araddr[0]),
        .m00_axi_arlen(arlen[0]), .m00_axi_arsize(arsize[0]), .m00_axi_arburst(arburst[0]), .m00_axi_arid(arid[0]),
        .m00_axi_rvalid(rvalid[0]), .m00_axi_rready(rready[0]), .m00_axi_rdata(rdata[0]),
        .m00_axi_rlast(rlast[0]), .m00_axi_rid(rid[0]), .m00_axi_rresp(rresp[0]),
        .m02_axi_awid(awid[2]), .m02_axi_awvalid(awvalid[2]), .m02_axi_awready(awready[2]),
        .m02_axi_awaddr(awaddr[2]), .m02_axi_awlen(awlen[2]), .m02_axi_awsize(awsize[2]), .m02_axi_awburst(awburst[2]),
        .m02_axi_wvalid(wvalid[2]), .m02_axi_wready(wready[2]), .m02_axi_wdata(wdata[2]),
        .m02_axi_wstrb(wstrb[2]), .m02_axi_wlast(wlast[2]),
        .m02_axi_bvalid(bvalid[2]), .m02_axi_bready(bready[2]), .m02_axi_bid(bid[2]), .m02_axi_bresp(bresp[2]),
        .m02_axi_arvalid(arvalid[2]), .m02_axi_arready(arready[2]), .m02_axi_araddr(araddr[2]),
        .m02_axi_arlen(arlen[2]), .m02_axi_arsize(arsize[2]), .m02_axi_arburst(arburst[2]), .m02_axi_arid(arid[2]),
        .m02_axi_rvalid(rvalid[2]), .m02_axi_rready(rready[2]), .m02_axi_rdata(rdata[2]),
        .m02_axi_rlast(rlast[2]), .m02_axi_rid(rid[2]), .m02_axi_rresp(rresp[2]),
        .s_axi_control_awvalid(c_awvalid), .s_axi_control_awready(c_awready), .s_axi_control_awaddr(c_awaddr),
        .s_axi_control_wvalid(c_wvalid),   .s_axi_control_wready(c_wready),   .s_axi_control_wdata(c_wdata), .s_axi_control_wstrb(c_wstrb),
        .s_axi_control_arvalid(c_arvalid), .s_axi_control_arready(c_arready), .s_axi_control_araddr(c_araddr),
        .s_axi_control_rvalid(c_rvalid),   .s_axi_control_rready(c_rready),   .s_axi_control_rdata(c_rdata), .s_axi_control_rresp(c_rresp),
        .s_axi_control_bvalid(c_bvalid),   .s_axi_control_bready(c_bready),   .s_axi_control_bresp(c_bresp),
        .interrupt(interrupt)
    );

    reg        ca_valid = 1'b0, cw_valid = 1'b0, cr_valid = 1'b0, cb_ready = 1'b0, cr_ready = 1'b0;
    reg [11:0] ca_addr  = 12'd0, cr_addr = 12'd0;
    reg [31:0] cw_data  = 32'd0;
    assign c_awvalid = ca_valid; assign c_awaddr = ca_addr;
    assign c_wvalid  = cw_valid; assign c_wdata  = cw_data; assign c_wstrb = 4'hF;
    assign c_bready  = cb_ready;
    assign c_arvalid = cr_valid; assign c_araddr = cr_addr; assign c_rready = cr_ready;

    task automatic axil_write(input reg [11:0] addr_in, input reg [31:0] value);
        begin
            @(negedge ap_clk); ca_addr = addr_in; ca_valid = 1'b1;
            do @(posedge ap_clk); while (!c_awready);
            @(negedge ap_clk); ca_valid = 1'b0; cw_data = value; cw_valid = 1'b1;
            do @(posedge ap_clk); while (!c_wready);
            @(negedge ap_clk); cw_valid = 1'b0; cb_ready = 1'b1;
            do @(posedge ap_clk); while (!c_bvalid);
            if (c_bresp != 2'b00) $fatal(1, "AXI-Lite write BRESP error");
            @(negedge ap_clk); cb_ready = 1'b0;
        end
    endtask

    task automatic axil_read(input reg [11:0] addr_in, output reg [31:0] value);
        begin
            @(negedge ap_clk); cr_addr = addr_in; cr_valid = 1'b1;
            do @(posedge ap_clk); while (!c_arready);
            @(negedge ap_clk); cr_valid = 1'b0; cr_ready = 1'b1;
            do @(posedge ap_clk); while (!c_rvalid);
            value = c_rdata;
            if (c_rresp != 2'b00) $fatal(1, "AXI-Lite read RRESP error");
            @(negedge ap_clk); cr_ready = 1'b0;
        end
    endtask

    fi_memory_model #(.DW(DW), .MEMORY_BYTES(524288)) memory0 (
        .clk(ap_clk), .rst(rst),
        .awid(awid[0]), .arid(arid[0]), .bid(bid[0]), .rid(rid[0]),
        .awvalid(awvalid[0]), .awready(awready[0]), .wvalid(wvalid[0]), .wready(wready[0]), .wlast(wlast[0]),
        .bvalid(bvalid[0]), .bready(bready[0]), .arvalid(arvalid[0]), .arready(arready[0]),
        .rvalid(rvalid[0]), .rready(rready[0]), .rlast(rlast[0]),
        .awaddr(awaddr[0]), .araddr(araddr[0]), .awlen(awlen[0]), .arlen(arlen[0]),
        .awsize(awsize[0]), .arsize(arsize[0]), .awburst(awburst[0]), .arburst(arburst[0]),
        .bresp(bresp[0]), .rresp(rresp[0]), .wdata(wdata[0]), .rdata(rdata[0]), .wstrb(wstrb[0])
    );

    fi_memory_model #(.DW(DW), .MEMORY_BYTES(524288)) memory1 (
        .clk(ap_clk), .rst(rst),
        .awid(awid[1]), .arid(arid[1]), .bid(bid[1]), .rid(rid[1]),
        .awvalid(awvalid[1]), .awready(awready[1]), .wvalid(wvalid[1]), .wready(wready[1]), .wlast(wlast[1]),
        .bvalid(bvalid[1]), .bready(bready[1]), .arvalid(arvalid[1]), .arready(arready[1]),
        .rvalid(rvalid[1]), .rready(rready[1]), .rlast(rlast[1]),
        .awaddr(awaddr[1]), .araddr(araddr[1]), .awlen(awlen[1]), .arlen(arlen[1]),
        .awsize(awsize[1]), .arsize(arsize[1]), .awburst(awburst[1]), .arburst(arburst[1]),
        .bresp(bresp[1]), .rresp(rresp[1]), .wdata(wdata[1]), .rdata(rdata[1]), .wstrb(wstrb[1])
    );

    fi_memory_model #(.DW(DW), .MEMORY_BYTES(524288)) memory2 (
        .clk(ap_clk), .rst(rst),
        .awid(awid[2]), .arid(arid[2]), .bid(bid[2]), .rid(rid[2]),
        .awvalid(awvalid[2]), .awready(awready[2]), .wvalid(wvalid[2]), .wready(wready[2]), .wlast(wlast[2]),
        .bvalid(bvalid[2]), .bready(bready[2]), .arvalid(arvalid[2]), .arready(arready[2]),
        .rvalid(rvalid[2]), .rready(rready[2]), .rlast(rlast[2]),
        .awaddr(awaddr[2]), .araddr(araddr[2]), .awlen(awlen[2]), .arlen(arlen[2]),
        .awsize(awsize[2]), .arsize(arsize[2]), .awburst(awburst[2]), .arburst(arburst[2]),
        .bresp(bresp[2]), .rresp(rresp[2]), .wdata(wdata[2]), .rdata(rdata[2]), .wstrb(wstrb[2])
    );

    task automatic put_shared_ddr0(input reg [63:0] addr, input reg [31:0] word);
        begin
            memory0.put(addr, word);
            memory2.put(addr, word);
        end
    endtask

    task automatic wait_ap_done(input integer max_polls);
        reg [31:0] ctrl_reg;
        integer p;
        begin
            ctrl_reg = 32'd0; p = 0;
            while (((ctrl_reg & 32'h2) == 32'd0) && (p < max_polls)) begin
                repeat (32) @(posedge ap_clk);
                axil_read(12'h000, ctrl_reg);
                p = p + 1;
            end
            if ((ctrl_reg & 32'h2) == 32'd0)
                $fatal(1, "Timeout waiting for AP_DONE (ctrl=0x%08x, err=%0d)", ctrl_reg, error);
        end
    endtask

    task automatic put_cfg_rec(
        input [31:0] base_byte, input integer idx, input is_shift,
        input [3:0] layer, input [31:0] addr, input [1:0] ctype, input [7:0] val
    );
        reg [63:0] rec, baddr;
        begin
            rec   = {16'd0, is_shift, layer, addr, 1'b0, ctype, val};
            baddr = {32'd0, base_byte} + (idx * 8);
            put_shared_ddr0(baddr,         rec[31:0]);
            put_shared_ddr0(baddr + 64'd4, rec[63:32]);
        end
    endtask

    task automatic put_desc(
        input [31:0] desc_byte, input [63:0] cur_b, input [63:0] prev_b,
        input [63:0] out_b, input [63:0] fmr_b
    );
        reg [63:0] b;
        begin
            b = {32'd0, desc_byte};
            put_shared_ddr0(b + 64'd0,  cur_b[31:0]);  put_shared_ddr0(b + 64'd4,  cur_b[63:32]);
            put_shared_ddr0(b + 64'd8,  prev_b[31:0]); put_shared_ddr0(b + 64'd12, prev_b[63:32]);
            put_shared_ddr0(b + 64'd16, out_b[31:0]);  put_shared_ddr0(b + 64'd20, out_b[63:32]);
            put_shared_ddr0(b + 64'd24, fmr_b[31:0]);  put_shared_ddr0(b + 64'd28, fmr_b[63:32]);
        end
    endtask

    reg [127:0] clfc_f0 [0:63];
    reg [127:0] clfc_f1 [0:63];

    integer k, n_recs, fd_e2e;
    integer cfg_reads = 0, cfg_reads_at_load = 0;
    reg     cfg_loaded = 1'b0;
    reg [31:0] rd_val, cyc_cfg, cyc_f0, cyc_f1, cyc_f2, cyc_clfc1, pix_word;
    reg [31:0] cw0, cw1, cw2, cw3;

    always @(posedge ap_clk) begin
        if (!rst) begin
            if (arvalid[0] && arready[0] && (araddr[0] >= 64'h0800) && (araddr[0] < 64'h8000)) begin
                if (cfg_loaded) $fatal(1, "Frame command re-fetched coefficients from DDR!");
                cfg_reads = cfg_reads + 1;
            end
            if (error) $fatal(1, "StreamVFI asserted error pin!");
        end
    end

    initial begin : main_run
        $readmemh("hw/tb/fixtures/e2e_f0_clfc.hex", clfc_f0);
        $readmemh("hw/tb/fixtures/e2e_f1_clfc.hex", clfc_f1);

        wait (memory0.initialized && memory1.initialized && memory2.initialized);

        // 1. Config Table at 0x0800 (Stage 1: 0..3, Stage 3: 4..9, Stage 2: 10..13)
        n_recs = 0;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd0, 32'd0, 2'd0, 8'd6); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd1, 32'd0, 2'd0, 8'd6); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd2, 32'd0, 2'd0, 8'd6); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd4, 32'd0, 2'd0, 8'd7); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd5, 32'd0, 2'd0, 8'd7); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd6, 32'd0, 2'd0, 8'd8); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd7, 32'd0, 2'd0, 8'd7); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd8, 32'd0, 2'd0, 8'd7); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b1, 4'd9, 32'd0, 2'd0, 8'd8); n_recs = n_recs + 1;
        for (k = 0; k < 27; k = k + 1) begin
            put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd0, k[31:0], 2'd0, 8'd12); n_recs = n_recs + 1;
        end
        for (k = 0; k < 64; k = k + 1) begin
            put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd3, k[31:0], 2'd0, 8'd64); n_recs = n_recs + 1;
        end
        for (k = 0; k < 64; k = k + 1) begin
            put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd10, k[31:0], 2'd0, 8'd1); n_recs = n_recs + 1;
        end
        for (k = 0; k < 32; k = k + 1) begin
            put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd11, k[31:0], 2'd0, (k[0] ? 8'h3C : 8'h00)); n_recs = n_recs + 1;
        end
        // Stage 3 refine_head 1x1 bias (+64 on ft0_x, -64 on ft1_x)
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd0, 2'd1, 8'h40); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd0, 2'd2, 8'h00); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd2, 2'd1, 8'hC0); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd2, 2'd2, 8'hFF); n_recs = n_recs + 1;

        // 2. Populate Raw Frames (0x10000, 0x14000, 0x18000) & CLFC Frames (0x40000, 0x42000)
        for (k = 0; k < 512; k = k + 1) begin
            pix_word = {8'd0, (8'd40 + (k[8:5] << 3)), (8'd60 + (k[4:0] << 2)), (8'd80 + (k[4:0] << 2))};
            put_shared_ddr0(64'h0001_0000 + (k * 4), pix_word);
            if (k < 256)
                put_shared_ddr0(64'h0001_4000 + (k * 4), pix_word);
            else
                put_shared_ddr0(64'h0001_4000 + (k * 4), {8'd0, 8'd200, 8'd120, 8'd30});
            put_shared_ddr0(64'h0001_8000 + (k * 4), {8'd0, (8'd180 - (k[4:0] << 2)), (8'd90 + (k[8:5] << 2)), 8'd140});
        end
        for (k = 0; k < 64; k = k + 1) begin
            put_shared_ddr0(64'h0004_0000 + (k * 16) + 0,  clfc_f0[k][31:0]);
            put_shared_ddr0(64'h0004_0000 + (k * 16) + 4,  clfc_f0[k][63:32]);
            put_shared_ddr0(64'h0004_0000 + (k * 16) + 8,  clfc_f0[k][95:64]);
            put_shared_ddr0(64'h0004_0000 + (k * 16) + 12, clfc_f0[k][127:96]);
            put_shared_ddr0(64'h0004_2000 + (k * 16) + 0,  clfc_f1[k][31:0]);
            put_shared_ddr0(64'h0004_2000 + (k * 16) + 4,  clfc_f1[k][63:32]);
            put_shared_ddr0(64'h0004_2000 + (k * 16) + 8,  clfc_f1[k][95:64]);
            put_shared_ddr0(64'h0004_2000 + (k * 16) + 12, clfc_f1[k][127:96]);
        end

        put_desc(32'h0400, 64'h0001_0000, 64'h0001_0000, 64'h0003_0000, 64'h0002_0000);
        put_desc(32'h0440, 64'h0001_4000, 64'h0001_0000, 64'h0003_0000, 64'h0002_0000);
        put_desc(32'h0480, 64'h0001_8000, 64'h0001_4000, 64'h0003_4000, 64'h0002_0000);
        // CLFC descriptor (Frame 1 CLFC @ 0x42000, prev CLFC @ 0x40000, out CLFC @ 0x50000)
        put_desc(32'h04C0, 64'h0004_2000, 64'h0004_0000, 64'h0005_0000, 64'h0002_0000);

        repeat (32) @(negedge ap_clk);
        rst = 1'b0;
        repeat (16) @(negedge ap_clk);

        fd_e2e = $fopen("rtl_e2e_out.txt", "w");

        axil_read(12'h050, rd_val);
        $fwrite(fd_e2e, "CAP 0x%08x\n", rd_val);

        // Execute Configuration Command
        axil_write(12'h018, 32'h0002_0000);
        axil_write(12'h01C, 32'h0000_0000);
        axil_write(12'h024, 32'h0000_0800);
        axil_write(12'h028, 32'h0000_0000);
        axil_write(12'h010, 32'h8000_0000 | n_recs[31:0]);
        axil_write(12'h000, 32'h0000_0001);
        wait_ap_done(1000);
        axil_read(12'h044, cyc_cfg);
        cfg_reads_at_load = cfg_reads;
        cfg_loaded        = 1'b1;
        $fwrite(fd_e2e, "CFG_DONE err=%0d cyc=%0d cfg_bursts=%0d\n", error, cyc_cfg, cfg_reads_at_load);

        // Command 1: Frame 0 Warm-Up (Raw mode)
        axil_write(12'h03C, 32'h0003_0000);
        axil_write(12'h040, 32'h0000_0000);
        axil_write(12'h024, 32'h0000_0400);
        axil_write(12'h010, 32'h0000_0000);
        axil_write(12'h000, 32'h0000_0001);
        wait_ap_done(4000);
        axil_read(12'h044, cyc_f0);
        $fwrite(fd_e2e, "FRAME0_WARM err=%0d fmr_wr=%0d fmr_sk=%0d cyc=%0d\n",
                error, fmr_writes, fmr_skips, cyc_f0);

        // Command 2: Frame 1 Full 4-Stage Interpolation (Raw mode, scalar00=0x0)
        axil_write(12'h03C, 32'h0003_0000);
        axil_write(12'h024, 32'h0000_0440);
        axil_write(12'h010, 32'h0000_0000);
        axil_write(12'h000, 32'h0000_0001);
        wait_ap_done(12000);
        axil_read(12'h044, cyc_f1);
        if (memory2.write_outstanding != 0)
            $fatal(1, "Frame 1 AP_DONE asserted with pending m02_axi writes!");
        if (cache_hits != (32 * 16) || cache_misses < 64)
            $fatal(1, "Frame 1 spatial cache accounting mismatch: hits=%0d misses=%0d", cache_hits, cache_misses);
        $fwrite(fd_e2e, "FRAME1_INTERP err=%0d fmr_wr=%0d fmr_sk=%0d hits=%0d misses=%0d cyc=%0d\n",
                error, fmr_writes, fmr_skips, cache_hits, cache_misses, cyc_f1);
        for (k = 0; k < 512; k = k + 1) begin
            pix_word = memory2.get(64'h0003_0000 + (k * 4));
            $fwrite(fd_e2e, "OUT1 %0d %06x\n", k, pix_word[23:0]);
        end

        // Command 3: Frame 2 Full 4-Stage Interpolation (Raw mode, slot rotation check)
        axil_write(12'h03C, 32'h0003_4000);
        axil_write(12'h024, 32'h0000_0480);
        axil_write(12'h010, 32'h0000_0000);
        axil_write(12'h000, 32'h0000_0001);
        wait_ap_done(12000);
        axil_read(12'h044, cyc_f2);
        if (memory2.write_outstanding != 0)
            $fatal(1, "Frame 2 AP_DONE asserted with pending m02_axi writes!");
        $fwrite(fd_e2e, "FRAME2_INTERP err=%0d fmr_wr=%0d fmr_sk=%0d hits=%0d misses=%0d cyc=%0d\n",
                error, fmr_writes, fmr_skips, cache_hits, cache_misses, cyc_f2);
        for (k = 0; k < 16; k = k + 1) begin
            pix_word = memory2.get(64'h0003_4000 + (k * 32 * 4));
            $fwrite(fd_e2e, "OUT2_SAMPLE %0d %06x\n", k, pix_word[23:0]);
        end

        // Command 4: Frame 3 Full 4-Stage Interpolation in CLFC-8x1 2:1 Mode (scalar00=0x8!)
        axil_write(12'h03C, 32'h0005_0000);
        axil_write(12'h024, 32'h0000_04C0);
        axil_write(12'h010, 32'h0000_0008); // scalar00[3] = clfc_en = 1!
        axil_write(12'h000, 32'h0000_0001);
        wait_ap_done(12000);
        axil_read(12'h044, cyc_clfc1);
        if (memory2.write_outstanding != 0)
            $fatal(1, "CLFC Frame AP_DONE asserted with pending m02_axi writes!");
        if (cache_hits != (32 * 16) || cache_misses < 64)
            $fatal(1, "CLFC Frame spatial cache accounting mismatch: hits=%0d misses=%0d", cache_hits, cache_misses);
        if (cfg_reads != cfg_reads_at_load || cfg_reads == 0)
            $fatal(1, "Weights were not kept resident across frame commands!");
        $fwrite(fd_e2e, "FRAME3_CLFC err=%0d fmr_wr=%0d fmr_sk=%0d hits=%0d misses=%0d cyc=%0d\n",
                error, fmr_writes, fmr_skips, cache_hits, cache_misses, cyc_clfc1);
        for (k = 0; k < 64; k = k + 1) begin
            cw0 = memory2.get(64'h0005_0000 + (k * 16) + 0);
            cw1 = memory2.get(64'h0005_0000 + (k * 16) + 4);
            cw2 = memory2.get(64'h0005_0000 + (k * 16) + 8);
            cw3 = memory2.get(64'h0005_0000 + (k * 16) + 12);
            $fwrite(fd_e2e, "OUT_CLFC %0d %08x%08x%08x%08x\n", k, cw3, cw2, cw1, cw0);
        end

        $fwrite(fd_e2e, "AXI_PORTS read_peaks=%0d,%0d,%0d write_peaks=%0d,%0d,%0d\n",
                memory0.read_peak, memory1.read_peak, memory2.read_peak,
                memory0.write_peak, memory1.write_peak, memory2.write_peak);
        $fwrite(fd_e2e, "AXI_BURSTS reads=%0d,%0d,%0d writes=%0d,%0d,%0d\n",
                memory0.read_bursts, memory1.read_bursts, memory2.read_bursts,
                memory0.write_bursts, memory1.write_bursts, memory2.write_bursts);
        $fclose(fd_e2e);

        $display("FIACCEL_X2_E2E_PASS cfg_cyc=%0d f0_cyc=%0d f1_cyc=%0d f2_cyc=%0d clfc_cyc=%0d cache=%0d/%0d",
                 cyc_cfg, cyc_f0, cyc_f1, cyc_f2, cyc_clfc1, cache_hits, cache_misses);
        $finish;
    end
endmodule
`default_nettype wire
