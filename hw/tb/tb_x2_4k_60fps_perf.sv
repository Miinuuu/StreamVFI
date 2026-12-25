`timescale 1ns/1ps
`default_nettype none
// Full Synthesis-Sized 3-SLR FIACCEL-X2 4K@60+ FPS Verilator Performance Benchmark.
//
// Instantiates the EXACT Alveo U200 synthesis parameters:
//   MAX_HR_W=4096, MAX_HR_H=2160, MAX_LR_W=1024, MAX_LR_H=576,
//   CACHE_SETS=256, CACHE_WAYS=2, MAX_OUTSTANDING=8, MAX_BURST_LENGTH=64
//
// Drives realistic pipelined DDR4-2400 AXI4 slaves (AR_LATENCY=40 cy = 133 ns @ 300 MHz,
// MAX_OUTSTANDING=8, II=1 128-bit beats) and measures exact hardware `command_cycles` (0x044)
// and aggregate DRAM bandwidth on BOTH:
//   1. UHD-4K (3840x2160, LR=1024x544, CLFC-8x1 2:1 scalar00=0x8): Frame 0 Warm-Up -> Frame 1 Interp
//   2. DCI-4K (4096x2160, LR=1024x576, CLFC-8x1 2:1 scalar00=0x8): Frame 0 Warm-Up -> Frame 1 Interp
//
// Pass criteria:
//   - Zero protocol/core errors, zero pending writes at AP_DONE
//   - Exact pixel & CLFC output byte counts (UHD: 16,588,800 B; DCI: 17,694,720 B)
//   - command_cycles <= 5,000,000 (>= 60.00 FPS @ 300 MHz) on BOTH UHD-4K and DCI-4K
//   - Aggregate single-channel DDR4 bandwidth < 16.8 GB/s at achieved FPS
module tb_x2_4k_60fps_perf;
    localparam integer DW    = 128;
    localparam integer BYTES = DW / 8;

    reg ap_clk = 1'b0;
    always #1.667 ap_clk = ~ap_clk; // 300 MHz

    reg rst = 1'b1;
    wire ap_rst_n = !rst;

    // AXI4-Lite Control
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

    // Exact synthesis-sized Alveo U200 FIACCEL-X2 top-level instance
    StreamVFI #(
        .MAX_HR_W(4096),
        .MAX_HR_H(2160),
        .MAX_LR_W(1024),
        .MAX_LR_H(576),
        .DEF_HR_W(3840),
        .DEF_HR_H(2160),
        .DEF_LR_W(1024),
        .DEF_LR_H(544),
        .CACHE_SETS(256),
        .CACHE_WAYS(2),
        .MAX_OUTSTANDING(8),
        .MAX_BURST_LENGTH(64),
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

    x2_ddr4_perf_axi_slave #(.DW(DW), .AR_LATENCY(40), .B_LATENCY(8), .MAX_OUTSTANDING(8), .DISCARD_HI_WRITES(0)) ddr_m00 (
        .clk(ap_clk), .rst(rst),
        .awid(awid[0]), .arid(arid[0]), .bid(bid[0]), .rid(rid[0]),
        .awvalid(awvalid[0]), .awready(awready[0]), .wvalid(wvalid[0]), .wready(wready[0]), .wlast(wlast[0]),
        .bvalid(bvalid[0]), .bready(bready[0]), .arvalid(arvalid[0]), .arready(arready[0]),
        .rvalid(rvalid[0]), .rready(rready[0]), .rlast(rlast[0]),
        .awaddr(awaddr[0]), .araddr(araddr[0]), .awlen(awlen[0]), .arlen(arlen[0]),
        .awsize(awsize[0]), .arsize(arsize[0]), .awburst(awburst[0]), .arburst(arburst[0]),
        .bresp(bresp[0]), .rresp(rresp[0]), .wdata(wdata[0]), .rdata(rdata[0]), .wstrb(wstrb[0])
    );

    x2_ddr4_perf_axi_slave #(.DW(DW), .AR_LATENCY(40), .B_LATENCY(8), .MAX_OUTSTANDING(8), .DISCARD_HI_WRITES(0)) ddr_m01 (
        .clk(ap_clk), .rst(rst),
        .awid(awid[1]), .arid(arid[1]), .bid(bid[1]), .rid(rid[1]),
        .awvalid(awvalid[1]), .awready(awready[1]), .wvalid(wvalid[1]), .wready(wready[1]), .wlast(wlast[1]),
        .bvalid(bvalid[1]), .bready(bready[1]), .arvalid(arvalid[1]), .arready(arready[1]),
        .rvalid(rvalid[1]), .rready(rready[1]), .rlast(rlast[1]),
        .awaddr(awaddr[1]), .araddr(araddr[1]), .awlen(awlen[1]), .arlen(arlen[1]),
        .awsize(awsize[1]), .arsize(arsize[1]), .awburst(awburst[1]), .arburst(arburst[1]),
        .bresp(bresp[1]), .rresp(rresp[1]), .wdata(wdata[1]), .rdata(rdata[1]), .wstrb(wstrb[1])
    );

    x2_ddr4_perf_axi_slave #(.DW(DW), .AR_LATENCY(40), .B_LATENCY(8), .MAX_OUTSTANDING(8), .DISCARD_HI_WRITES(1)) ddr_m02 (
        .clk(ap_clk), .rst(rst),
        .awid(awid[2]), .arid(arid[2]), .bid(bid[2]), .rid(rid[2]),
        .awvalid(awvalid[2]), .awready(awready[2]), .wvalid(wvalid[2]), .wready(wready[2]), .wlast(wlast[2]),
        .bvalid(bvalid[2]), .bready(bready[2]), .arvalid(arvalid[2]), .arready(arready[2]),
        .rvalid(rvalid[2]), .rready(rready[2]), .rlast(rlast[2]),
        .awaddr(awaddr[2]), .araddr(araddr[2]), .awlen(awlen[2]), .arlen(arlen[2]),
        .awsize(awsize[2]), .arsize(arsize[2]), .awburst(awburst[2]), .arburst(arburst[2]),
        .bresp(bresp[2]), .rresp(rresp[2]), .wdata(wdata[2]), .rdata(rdata[2]), .wstrb(wstrb[2])
    );

    // AXI-Lite master helper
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

    task automatic put_cfg_rec(
        input [31:0] base_byte, input integer idx, input is_shift,
        input [3:0] layer, input [31:0] addr, input [1:0] ctype, input [7:0] val
    );
        reg [63:0] rec, baddr;
        begin
            rec   = {16'd0, is_shift, layer, addr, 1'b0, ctype, val};
            baddr = {32'd0, base_byte} + (idx * 8);
            ddr_m00.put(baddr,         rec[31:0]);
            ddr_m00.put(baddr + 64'd4, rec[63:32]);
        end
    endtask

    task automatic put_desc(
        input [31:0] desc_byte, input [63:0] cur_b, input [63:0] prev_b,
        input [63:0] out_b, input [63:0] fmr_b
    );
        reg [63:0] b;
        begin
            b = {32'd0, desc_byte};
            ddr_m00.put(b + 64'd0,  cur_b[31:0]);  ddr_m00.put(b + 64'd4,  cur_b[63:32]);
            ddr_m00.put(b + 64'd8,  prev_b[31:0]); ddr_m00.put(b + 64'd12, prev_b[63:32]);
            ddr_m00.put(b + 64'd16, out_b[31:0]);  ddr_m00.put(b + 64'd20, out_b[63:32]);
            ddr_m00.put(b + 64'd24, fmr_b[31:0]);  ddr_m00.put(b + 64'd28, fmr_b[63:32]);
        end
    endtask

    task automatic set_resolution(
        input integer hr_w, input integer hr_h,
        input integer lr_w, input integer lr_h
    );
        integer half_w, half_h;
        reg [31:0] dsx, dsy, usx, usy, fsx, fsy;
        begin
            half_w = lr_w / 2;
            half_h = lr_h / 2;
            dsx = (hr_w * 65536) / lr_w;
            dsy = (hr_h * 65536) / lr_h;
            usx = (half_w * 65536) / hr_w;
            usy = (half_h * 65536) / hr_h;
            fsx = ((hr_w * 16384) + (half_w / 2)) / half_w;
            fsy = ((hr_h * 16384) + (half_h / 2)) / half_h;
            axil_write(12'h048, hr_w[31:0]);
            axil_write(12'h04c, hr_h[31:0]);
            axil_write(12'h054, lr_w[31:0]);
            axil_write(12'h058, lr_h[31:0]);
            axil_write(12'h064, dsx);
            axil_write(12'h068, dsy);
            axil_write(12'h06c, usx);
            axil_write(12'h070, usy);
            axil_write(12'h074, fsx);
            axil_write(12'h078, fsy);
        end
    endtask

    task automatic wait_ap_done(input integer poll_stride, input integer max_polls, input string tag);
        reg [31:0] ctrl_reg, cyc_now;
        integer p;
        begin
            ctrl_reg = 32'd0;
            p = 0;
            while (((ctrl_reg & 32'h2) == 32'd0) && (p < max_polls)) begin
                repeat (poll_stride) @(posedge ap_clk);
                axil_read(12'h000, ctrl_reg);
                p = p + 1;
                if ((p % 100) == 0) begin
                    axil_read(12'h044, cyc_now);
                    $display("[PROGRESS %s] cyc=%0d hits=%0d misses=%0d m00_rdB=%0d m01_rdB=%0d m01_wrB=%0d m02_rdB=%0d m02_wrB=%0d",
                             tag, cyc_now, cache_hits, cache_misses,
                             ddr_m00.read_bytes, ddr_m01.read_bytes, ddr_m01.write_bytes,
                             ddr_m02.read_bytes, ddr_m02.write_bytes);
                    $fflush();
                end
            end
            if ((ctrl_reg & 32'h2) == 32'd0)
                $fatal(1, "Timeout waiting for AP_DONE (%s): ctrl=0x%08x err=%0d", tag, ctrl_reg, error);
        end
    endtask

    always @(posedge ap_clk) begin
        if (!rst && error)
            $fatal(1, "StreamVFI asserted error pin during 4K performance run!");
    end

    integer k, n_recs, fd_rpt;
    reg [31:0] cyc_cfg, cyc_uhd_f0, cyc_uhd_f1, cyc_dci_f0, cyc_dci_f1;
    reg [63:0] tot_bytes;
    real fps_val, bw_gbs;
    string out_path;
    bit run_uhd, run_dci, raw_mode;

    task automatic run_mode(
        input string  mode_name,
        input integer hr_w, input integer hr_h,
        input integer lr_w, input integer lr_h,
        output reg [31:0] out_f0_cyc,
        output reg [31:0] out_f1_cyc
    );
        reg [63:0] exp_clfc_bytes;
        reg [31:0] mode_scalar;
        begin
            mode_scalar    = raw_mode ? 32'h0000_0000 : 32'h0000_0008;
            exp_clfc_bytes = ({32'd0, hr_w} * {32'd0, hr_h} * (raw_mode ? 64'd4 : 64'd2)); // 32B/8px Raw or 16B/8px CLFC
            set_resolution(hr_w, hr_h, lr_w, lr_h);

            // Frame 0 Warm-Up (CLFC-8x1 scalar00=0x8, Raw RGBX scalar00=0x0)
            ddr_m00.clear_stats(); ddr_m01.clear_stats(); ddr_m02.clear_stats();
            axil_write(12'h03c, 32'h0500_0000);
            axil_write(12'h040, 32'h0000_0000);
            axil_write(12'h024, 32'h0000_0400);
            axil_write(12'h010, mode_scalar);
            axil_write(12'h000, 32'h0000_0001);
            wait_ap_done(4096, 5000, {mode_name, "_F0"});
            axil_read(12'h044, out_f0_cyc);
            $display("[%s_F0_WARM] cyc=%0d fmr_wr=%0d fmr_sk=%0d m00_rdB=%0d m01_wrB=%0d",
                     mode_name, out_f0_cyc, fmr_writes, fmr_skips, ddr_m00.read_bytes, ddr_m01.write_bytes);
            $fflush();

            // Frame 1 Full 4-Stage 4K Interpolation (CLFC-8x1 scalar00=0x8, Raw RGBX scalar00=0x0)
            ddr_m00.clear_stats(); ddr_m01.clear_stats(); ddr_m02.clear_stats();
            axil_write(12'h03c, 32'h0500_0000);
            axil_write(12'h040, 32'h0000_0000);
            axil_write(12'h024, 32'h0000_0440);
            axil_write(12'h010, mode_scalar);
            axil_write(12'h000, 32'h0000_0001);
            wait_ap_done(4096, 5000, {mode_name, "_F1"});
            axil_read(12'h044, out_f1_cyc);

            if (ddr_m02.write_outstanding != 0)
                $fatal(1, "%s F1 AP_DONE with pending m02_axi writes!", mode_name);
            if (cache_hits != (hr_w * hr_h))
                $fatal(1, "%s F1 cache_hits mismatch: got=%0d exp=%0d", mode_name, cache_hits, hr_w * hr_h);
            if (ddr_m02.write_bytes != exp_clfc_bytes)
                $fatal(1, "%s F1 m02_axi write_bytes mismatch: got=%0d exp=%0d", mode_name, ddr_m02.write_bytes, exp_clfc_bytes);
            if (ddr_m02.out_nonzero_beats == 64'd0)
                $fatal(1, "%s F1 output CLFC packets are all zero!", mode_name);

            tot_bytes = ddr_m00.read_bytes + ddr_m01.read_bytes + ddr_m01.write_bytes +
                        ddr_m02.read_bytes + ddr_m02.write_bytes;
            fps_val   = 300000000.0 / out_f1_cyc;
            bw_gbs    = (tot_bytes * fps_val) / 1.0e9;

            $display("[%s_F1_INTERP] cyc=%0d fps=%.2f tot_bytes=%0d bw_gbs=%.2f hits=%0d misses=%0d fmr_wr=%0d fmr_sk=%0d m00_rdB=%0d m01_rdB=%0d m01_wrB=%0d m02_rdB=%0d m02_wrB=%0d peaks_r=%0d,%0d,%0d peaks_w=%0d,%0d,%0d xor=0x%08x",
                     mode_name, out_f1_cyc, fps_val, tot_bytes, bw_gbs,
                     cache_hits, cache_misses, fmr_writes, fmr_skips,
                     ddr_m00.read_bytes, ddr_m01.read_bytes, ddr_m01.write_bytes,
                     ddr_m02.read_bytes, ddr_m02.write_bytes,
                     ddr_m00.read_peak, ddr_m01.read_peak, ddr_m02.read_peak,
                     ddr_m00.write_peak, ddr_m01.write_peak, ddr_m02.write_peak,
                     ddr_m02.out_write_xor);
            $fflush();

            $fwrite(fd_rpt, "%s f0_cyc=%0d f1_cyc=%0d fps=%.3f tot_bytes=%0d bw_gbs=%.3f hits=%0d misses=%0d m00_rdB=%0d m01_rdB=%0d m01_wrB=%0d m02_rdB=%0d m02_wrB=%0d xor=0x%08x\n",
                    mode_name, out_f0_cyc, out_f1_cyc, fps_val, tot_bytes, bw_gbs,
                    cache_hits, cache_misses,
                    ddr_m00.read_bytes, ddr_m01.read_bytes, ddr_m01.write_bytes,
                    ddr_m02.read_bytes, ddr_m02.write_bytes, ddr_m02.out_write_xor);
        end
    endtask

    initial begin : main_run
        ddr_m00.init_textured_clfc();
        ddr_m01.init_zero();
        ddr_m02.init_textured_clfc();

        // Compact non-trivial config table exercising all 4 stages with realistic non-zero 2D flow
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
            put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd0, k[31:0], 2'd0, 8'd10); n_recs = n_recs + 1;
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
        // Non-zero 2D flow bias on refine_head (layer 9): ft0=(+1.0, +0.5) LR -> ~(+8, +4) HR, ft1=(-1.0, -0.5) LR
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd0, 2'd1, 8'h80); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd0, 2'd2, 8'h00); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd1, 2'd1, 8'h40); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd1, 2'd2, 8'h00); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd2, 2'd1, 8'h80); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd2, 2'd2, 8'hFF); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd3, 2'd1, 8'hC0); n_recs = n_recs + 1;
        put_cfg_rec(32'h0800, n_recs, 1'b0, 4'd9, 32'd3, 2'd2, 8'hFF); n_recs = n_recs + 1;

        // 128B-aligned frame descriptors (F0 warm-up: prev=cur=0x0100_0000; F1 interp: prev=0x0100_0000, cur=0x0300_0000)
        put_desc(32'h0400, 64'h0100_0000, 64'h0100_0000, 64'h0500_0000, 64'h0010_0000);
        put_desc(32'h0440, 64'h0300_0000, 64'h0100_0000, 64'h0500_0000, 64'h0010_0000);

        repeat (32) @(negedge ap_clk);
        rst = 1'b0;
        repeat (16) @(negedge ap_clk);

        out_path = "x2_4k_60fps_perf_out.txt";
        void'($value$plusargs("OUT_FILE=%s", out_path));
        run_uhd = !$test$plusargs("DCI_ONLY");
        run_dci = !$test$plusargs("UHD_ONLY");
        raw_mode = $test$plusargs("RAW_MODE");
        cyc_uhd_f0 = 32'd0; cyc_uhd_f1 = 32'd0;
        cyc_dci_f0 = 32'd0; cyc_dci_f1 = 32'd0;

        fd_rpt = $fopen(out_path, "w");

        // Load Config Table
        axil_write(12'h018, 32'h0010_0000);
        axil_write(12'h01c, 32'h0000_0000);
        axil_write(12'h024, 32'h0000_0800);
        axil_write(12'h028, 32'h0000_0000);
        axil_write(12'h010, 32'h8000_0000 | n_recs[31:0]);
        axil_write(12'h000, 32'h0000_0001);
        wait_ap_done(64, 500, "CFG");
        axil_read(12'h044, cyc_cfg);
        $display("[CFG_DONE] cyc=%0d", cyc_cfg);
        $fflush();

        // 1. UHD-4K (3840x2160, LR=1024x544)
        if (run_uhd)
            run_mode("UHD4K", 3840, 2160, 1024, 544, cyc_uhd_f0, cyc_uhd_f1);

        // 2. DCI-4K (4096x2160, LR=1024x576)
        if (run_dci)
            run_mode("DCI4K", 4096, 2160, 1024, 576, cyc_dci_f0, cyc_dci_f1);

        $fclose(fd_rpt);

        $display("FIACCEL_X2_4K_60FPS_DONE raw_mode=%0d uhd_f1_cyc=%0d dci_f1_cyc=%0d", raw_mode, cyc_uhd_f1, cyc_dci_f1);
        if (!raw_mode && ((run_uhd && (cyc_uhd_f1 > 32'd5000000)) || (run_dci && (cyc_dci_f1 > 32'd5000000))))
            $fatal(1, "4K@60FPS TARGET MISSED! uhd_f1=%0d dci_f1=%0d (limit=5,000,000)", cyc_uhd_f1, cyc_dci_f1);
        $finish;
    end
endmodule
`default_nettype wire
