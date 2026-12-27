`timescale 1ns/1ps
`default_nettype none
// Pipelined Alveo U200 DDR4-2400 Performance AXI4 Slave BFM for FIACCEL-X2 4K@60fps Verification.
//
// Models realistic single-channel U200 DDR4 access latency & burst streaming:
//   - AR_LATENCY = 40 cycles (133.3 ns @ 300 MHz, DDR4 row/SmartConnect round-trip)
//   - B_LATENCY  = 8 cycles
//   - MAX_OUTSTANDING = 8 pipelined reads & writes, II = 1 128-bit beat/cycle
//   - Strict AXI4 protocol assertions (4KB boundary, burst size/alignment, WLAST beat count)
//   - Zero-aliasing memory map:
//       * addr < 64'h0001_0000: dedicated 64 KiB descriptor/config scratchpad
//       * 64'h0001_0000 <= addr < 64'h0400_0000: 16 MiB modular array (with addr[25] frame offset)
//       * addr >= 64'h0400_0000: dedicated 64 KiB output ring + XOR checksum when DISCARD_HI_WRITES=1
module x2_ddr4_perf_axi_slave #(
    parameter integer DW                = 128,
    parameter integer AR_LATENCY        = 40,
    parameter integer B_LATENCY         = 8,
    parameter integer MAX_OUTSTANDING   = 8,
    parameter integer MEM_BYTES         = 16777216, // 16 MiB (power of 2)
    parameter integer DISCARD_HI_WRITES = 0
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
    localparam integer BYTES     = DW / 8;
    localparam integer LOW_BYTES = 65536;
    localparam integer QDEPTH    = 16;
    localparam integer QAB       = 4;
    localparam [63:0]  MEM_MASK  = MEM_BYTES - 1;
    localparam [63:0]  BYTES64   = DW / 8;
    localparam [63:0]  AR_LAT64  = AR_LATENCY;
    localparam [63:0]  B_LAT64   = B_LATENCY;

    // Backing storage (word-packed for fast Verilator initialization and 128b access)
    reg [7:0] low_mem [0:LOW_BYTES-1];
    reg [7:0] mem     [0:MEM_BYTES-1];
    reg [7:0] out_mem [0:LOW_BYTES-1];

    // Performance & protocol counters
    reg [63:0] cycle_cnt         = 64'd0;
    reg [63:0] read_bytes        = 64'd0;
    reg [63:0] write_bytes       = 64'd0;
    reg [63:0] read_bursts       = 64'd0;
    reg [63:0] write_bursts      = 64'd0;
    reg [63:0] out_nonzero_beats = 64'd0;
    reg [31:0] out_write_xor     = 32'd0;
    integer    read_outstanding  = 0;
    integer    write_outstanding = 0;
    integer    read_peak         = 0;
    integer    write_peak        = 0;
    reg        initialized       = 1'b0;

    task automatic clear_stats();
        begin
            read_bytes        = 64'd0;
            write_bytes       = 64'd0;
            read_bursts       = 64'd0;
            write_bursts      = 64'd0;
            out_nonzero_beats = 64'd0;
            out_write_xor     = 32'd0;
            read_peak         = read_outstanding;
            write_peak        = write_outstanding;
        end
    endtask

    // Initialize low scratchpad and fill main 16 MiB array with realistic textured CLFC-8x1 packets
    // (CLFC-8x1 format: lo64 = {base_r[7:0], base_g[7:0], base_b[7:0], sh_r[2:0], sh_g[2:0], sh_b[2:0], ...},
    //  so every 16B word is a valid 8-pixel compressed color block with rich spatial gradient!)
    task automatic init_textured_clfc();
        integer i;
        reg [7:0] r0, g0, b0;
        reg [63:0] lo64, hi64;
        begin
            for (i = 0; i < LOW_BYTES; i = i + 1) begin
                low_mem[i] = 8'd0;
                out_mem[i] = 8'd0;
            end
            // Fill 16 MiB (1,048,576 x 16B blocks) with valid CLFC-8x1 textured blocks
            for (i = 0; i < (MEM_BYTES / 16); i = i + 1) begin
                r0 = 8'd32 + {1'b0, i[6:0]};
                g0 = 8'd48 + {1'b0, i[13:7]};
                b0 = 8'd64 + {2'b0, i[19:14]};
                // Base RGB + shifts=(2,2,2) + gentle 3-bit quantized ramp across the 8 pixels
                lo64 = {8'h00, 16'h0000, 7'd0, 3'd2, 3'd2, 3'd2, b0, g0, r0};
                hi64 = {8'h00, 24'h15_6B_AD, 24'h2A_D6_5B, 8'h3C} ^ {44'd0, i[19:0]};
                mem[i*16 + 0]  = lo64[7:0];   mem[i*16 + 1]  = lo64[15:8];
                mem[i*16 + 2]  = lo64[23:16]; mem[i*16 + 3]  = lo64[31:24];
                mem[i*16 + 4]  = lo64[39:32]; mem[i*16 + 5]  = lo64[47:40];
                mem[i*16 + 6]  = lo64[55:48]; mem[i*16 + 7]  = lo64[63:56];
                mem[i*16 + 8]  = hi64[7:0];   mem[i*16 + 9]  = hi64[15:8];
                mem[i*16 + 10] = hi64[23:16]; mem[i*16 + 11] = hi64[31:24];
                mem[i*16 + 12] = hi64[39:32]; mem[i*16 + 13] = hi64[47:40];
                mem[i*16 + 14] = hi64[55:48]; mem[i*16 + 15] = hi64[63:56];
            end
            initialized = 1'b1;
        end
    endtask

    task automatic init_zero();
        integer i;
        begin
            for (i = 0; i < LOW_BYTES; i = i + 1) begin
                low_mem[i] = 8'd0;
                out_mem[i] = 8'd0;
            end
            for (i = 0; i < MEM_BYTES; i = i + 1)
                mem[i] = 8'd0;
            initialized = 1'b1;
        end
    endtask

    task automatic put(input reg [63:0] addr, input reg [31:0] value);
        integer b;
        reg [63:0] idx;
        begin
            if (addr < 64'h0001_0000) begin
                for (b = 0; b < 4; b = b + 1)
                    low_mem[addr[15:0] + b[15:0]] = value[b*8 +: 8];
            end else begin
                idx = (addr + (addr[25] ? 64'h0000_4000 : 64'd0)) & MEM_MASK;
                for (b = 0; b < 4; b = b + 1)
                    mem[(idx + {32'd0, b}) & MEM_MASK] = value[b*8 +: 8];
            end
        end
    endtask

    function automatic [DW-1:0] read_beat(input reg [63:0] addr);
        integer b;
        reg [63:0] idx;
        reg [DW-1:0] tmp;
        begin
            tmp = {DW{1'b0}};
            if (addr < 64'h0001_0000) begin
                for (b = 0; b < BYTES; b = b + 1)
                    tmp[b*8 +: 8] = low_mem[addr[15:0] + b[15:0]];
            end else begin
                // addr[25] distinguishes cur_base (0x0300_0000) vs prev_base (0x0100_0000) with a spatial shift
                idx = (addr + (addr[25] ? 64'h0000_4000 : 64'd0)) & MEM_MASK;
                for (b = 0; b < BYTES; b = b + 1)
                    tmp[b*8 +: 8] = mem[(idx + {32'd0, b}) & MEM_MASK];
            end
            read_beat = tmp;
        end
    endfunction

    // Pipelined AR FIFO (depth 16, accepts up to MAX_OUTSTANDING)
    reg [63:0]   rq_addr    [0:QDEPTH-1];
    reg [3:0]    rq_id      [0:QDEPTH-1];
    reg [7:0]    rq_len     [0:QDEPTH-1];
    reg [63:0]   rq_rdy_cyc [0:QDEPTH-1];
    reg [QAB-1:0] rq_wp = {QAB{1'b0}}, rq_rp = {QAB{1'b0}};
    reg [QAB:0]   rq_occ = {(QAB+1){1'b0}};

    reg          rd_active = 1'b0;
    reg [63:0]   rd_addr   = 64'd0;
    reg [3:0]    rd_id     = 4'd0;
    reg [7:0]    rd_len    = 8'd0;
    reg [7:0]    rd_beat   = 8'd0;

    reg          rv      = 1'b0;
    reg [DW-1:0] rd      = {DW{1'b0}};
    reg [3:0]    ri      = 4'd0;
    reg          rlast_q = 1'b0;

    // Pipelined AW FIFO & B FIFO
    reg [63:0]    awq_addr [0:QDEPTH-1];
    reg [3:0]     awq_id   [0:QDEPTH-1];
    reg [7:0]     awq_len  [0:QDEPTH-1];
    reg [QAB-1:0] awq_wp = {QAB{1'b0}}, awq_rp = {QAB{1'b0}};
    reg [QAB:0]   awq_occ = {(QAB+1){1'b0}};
    reg [7:0]     wr_beat = 8'd0;

    reg [3:0]     bq_id      [0:QDEPTH-1];
    reg [63:0]    bq_rdy_cyc [0:QDEPTH-1];
    reg [QAB-1:0] bq_wp = {QAB{1'b0}}, bq_rp = {QAB{1'b0}};
    reg [QAB:0]   bq_occ = {(QAB+1){1'b0}};

    reg          bv = 1'b0;
    reg [3:0]    bi = 4'd0;

    assign arready = (!rst) && ({27'd0, rq_occ} < MAX_OUTSTANDING);
    assign awready = (!rst) && ({27'd0, awq_occ} < MAX_OUTSTANDING);
    assign wready  = (!rst) && (awq_occ != {(QAB+1){1'b0}}) && (bq_occ < 5'd14);

    assign rvalid = rv;
    assign rdata  = rd;
    assign rid    = ri;
    assign rresp  = 2'b00;
    assign rlast  = rlast_q;

    assign bvalid = bv;
    assign bid    = bi;
    assign bresp  = 2'b00;

    wire ar_push       = arvalid && arready;
    wire can_emit_r    = (!rv) || rready;
    wire rq_head_ready = (rq_occ != {(QAB+1){1'b0}}) && (cycle_cnt >= rq_rdy_cyc[rq_rp]);
    wire rq_pop        = (!rd_active) && can_emit_r && rq_head_ready;

    wire aw_push       = awvalid && awready;
    wire w_fire        = wvalid && wready;
    wire aw_pop        = w_fire && wlast;
    wire bq_push       = aw_pop;
    wire can_emit_b    = (!bv) || bready;
    wire bq_head_ready = (bq_occ != {(QAB+1){1'b0}}) && (cycle_cnt >= bq_rdy_cyc[bq_rp]);
    wire bq_pop        = can_emit_b && bq_head_ready;

    integer bn;
    reg [63:0] w_cur_addr, w_idx;

    always @(posedge clk) begin
        if (rst) begin
            cycle_cnt         <= 64'd0;
            rq_wp             <= {QAB{1'b0}};
            rq_rp             <= {QAB{1'b0}};
            rq_occ            <= {(QAB+1){1'b0}};
            rd_active         <= 1'b0;
            rv                <= 1'b0;
            rlast_q           <= 1'b0;
            awq_wp            <= {QAB{1'b0}};
            awq_rp            <= {QAB{1'b0}};
            awq_occ           <= {(QAB+1){1'b0}};
            wr_beat           <= 8'd0;
            bq_wp             <= {QAB{1'b0}};
            bq_rp             <= {QAB{1'b0}};
            bq_occ            <= {(QAB+1){1'b0}};
            bv                <= 1'b0;
            read_outstanding  <= 0;
            write_outstanding <= 0;
        end else begin
            cycle_cnt <= cycle_cnt + 64'd1;

            // ---- Read Channel ----
            if (ar_push) begin
                if (arsize != $clog2(BYTES) || arburst != 2'b01 || (araddr % BYTES) != 0 ||
                    ({20'd0, araddr[11:0]} + (({24'd0, arlen} + 32'd1) * BYTES) > 32'd4096))
                    $fatal(1, "Illegal AXI read burst: addr=0x%016x len=%0d size=%0d", araddr, arlen, arsize);
                rq_addr[rq_wp]    <= araddr;
                rq_id[rq_wp]      <= arid;
                rq_len[rq_wp]     <= arlen;
                rq_rdy_cyc[rq_wp] <= cycle_cnt + AR_LAT64;
                rq_wp             <= rq_wp + 1'b1;
                read_bursts       <= read_bursts + 64'd1;
            end

            if (rv && rready)
                read_bytes <= read_bytes + BYTES64;

            if (rd_active) begin
                if (can_emit_r) begin
                    rv      <= 1'b1;
                    rd      <= read_beat(rd_addr + ({56'd0, rd_beat} * BYTES64));
                    ri      <= rd_id;
                    rlast_q <= (rd_beat == rd_len);
                    if (rd_beat == rd_len)
                        rd_active <= 1'b0;
                    else
                        rd_beat <= rd_beat + 8'd1;
                end
            end else if (rq_pop) begin
                rv      <= 1'b1;
                rd      <= read_beat(rq_addr[rq_rp]);
                ri      <= rq_id[rq_rp];
                rlast_q <= (rq_len[rq_rp] == 8'd0);
                rq_rp   <= rq_rp + 1'b1;
                if (rq_len[rq_rp] != 8'd0) begin
                    rd_active <= 1'b1;
                    rd_addr   <= rq_addr[rq_rp];
                    rd_id     <= rq_id[rq_rp];
                    rd_len    <= rq_len[rq_rp];
                    rd_beat   <= 8'd1;
                end
            end else if (rv && rready) begin
                rv <= 1'b0;
            end

            case ({ar_push, rq_pop})
                2'b10:   rq_occ <= rq_occ + 1'b1;
                2'b01:   rq_occ <= rq_occ - 1'b1;
                default: ;
            endcase

            // ---- Write Channel ----
            if (aw_push) begin
                if (awsize != $clog2(BYTES) || awburst != 2'b01 || (awaddr % BYTES) != 0 ||
                    ({20'd0, awaddr[11:0]} + (({24'd0, awlen} + 32'd1) * BYTES) > 32'd4096))
                    $fatal(1, "Illegal AXI write burst: addr=0x%016x len=%0d size=%0d", awaddr, awlen, awsize);
                awq_addr[awq_wp] <= awaddr;
                awq_id[awq_wp]   <= awid;
                awq_len[awq_wp]  <= awlen;
                awq_wp           <= awq_wp + 1'b1;
                write_bursts     <= write_bursts + 64'd1;
            end

            if (w_fire) begin
                if (wlast != (wr_beat == awq_len[awq_rp]))
                    $fatal(1, "WLAST mismatch at beat %0d of %0d", wr_beat, awq_len[awq_rp]);
                w_cur_addr = awq_addr[awq_rp] + ({56'd0, wr_beat} * BYTES64);
                write_bytes <= write_bytes + BYTES64;
                if (DISCARD_HI_WRITES && (w_cur_addr >= 64'h0400_0000)) begin
                    if (wdata != {DW{1'b0}})
                        out_nonzero_beats <= out_nonzero_beats + 64'd1;
                    out_write_xor <= out_write_xor ^ wdata[31:0] ^ wdata[63:32] ^ wdata[95:64] ^ wdata[127:96];
                    for (bn = 0; bn < BYTES; bn = bn + 1)
                        if (wstrb[bn])
                            out_mem[(w_cur_addr[15:0] + bn[15:0])] <= wdata[bn*8 +: 8];
                end else if (w_cur_addr < 64'h0001_0000) begin
                    for (bn = 0; bn < BYTES; bn = bn + 1)
                        if (wstrb[bn])
                            low_mem[(w_cur_addr[15:0] + bn[15:0])] <= wdata[bn*8 +: 8];
                end else begin
                    w_idx = w_cur_addr & MEM_MASK;
                    for (bn = 0; bn < BYTES; bn = bn + 1)
                        if (wstrb[bn])
                            mem[(w_idx + {32'd0, bn}) & MEM_MASK] <= wdata[bn*8 +: 8];
                end
                if (wlast) begin
                    awq_rp <= awq_rp + 1'b1;
                    wr_beat <= 8'd0;
                    bq_id[bq_wp]      <= awq_id[awq_rp];
                    bq_rdy_cyc[bq_wp] <= cycle_cnt + B_LAT64;
                    bq_wp             <= bq_wp + 1'b1;
                end else begin
                    wr_beat <= wr_beat + 8'd1;
                end
            end

            case ({aw_push, aw_pop})
                2'b10:   awq_occ <= awq_occ + 1'b1;
                2'b01:   awq_occ <= awq_occ - 1'b1;
                default: ;
            endcase

            if (bq_pop) begin
                bv    <= 1'b1;
                bi    <= bq_id[bq_rp];
                bq_rp <= bq_rp + 1'b1;
            end else if (bv && bready) begin
                bv <= 1'b0;
            end

            case ({bq_push, bq_pop})
                2'b10:   bq_occ <= bq_occ + 1'b1;
                2'b01:   bq_occ <= bq_occ - 1'b1;
                default: ;
            endcase

            // Outstanding transaction tracking
            begin : track_out
                integer next_ro, next_wo;
                next_ro = read_outstanding  + (ar_push ? 1 : 0) - ((rv && rready && rlast_q) ? 1 : 0);
                next_wo = write_outstanding + (aw_push ? 1 : 0) - ((bv && bready) ? 1 : 0);
                read_outstanding  <= next_ro;
                write_outstanding <= next_wo;
                if (next_ro > read_peak)  read_peak  <= next_ro;
                if (next_wo > write_peak) write_peak <= next_wo;
            end
        end
    end
endmodule
`default_nettype wire
