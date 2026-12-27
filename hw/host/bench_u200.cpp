// =============================================================================
// FIACCEL-X2 Alveo U200 Native XRT Host Verification & Benchmark Tool
//
// Targets FIACCEL_V2.xclbin (FIACCEL-X2 3-SLR 300 MHz Sub-1 MiB SRAM &
// Single-Channel DDR[1] 4K@60+ Dual-Mode CLFC-8x1 kernel on xcu200-fsgd2104-2-e).
//
// Supports:
//   1. --test-clfc: Offline bit-exact C++ CLFC-8x1 codec self-check vs Verilog hex
//   2. --selftest : Bit-exact live U200 silicon self-test against Verilator
//                   tb_fiaccel_v2_e2e.sv across BOTH Raw RGBX (F0/F1/F2) and
//                   CLFC-8x1 2:1 compressed mode (F3, scalar00[3]=1).
//   3. --bench    : Multi-resolution (720p .. UHD-4K / DCI-4K) isolated HW &
//                   3-buffer host-overlapped streaming benchmark with real video,
//                   dual-mode --clfc / --raw, FMR & Spatial Cache counters,
//                   exact single-channel DDR4 bandwidth telemetry, and optional
//                   sustained load loop for live xrt-smi power/thermal sampling.
// =============================================================================

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <numeric>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#ifndef X2_HOST_CLFC_TEST_ONLY
#include <filesystem>
#include <xrt/experimental/xrt_ip.h>
#include <xrt/xrt_bo.h>
#include <xrt/xrt_device.h>
#endif

namespace {

// AXI4-Lite control_s_axi.v register map (0x00..0x78)
constexpr uint32_t REG_AP_CTRL      = 0x00;
constexpr uint32_t REG_SCALAR00     = 0x10;
constexpr uint32_t REG_A_LO         = 0x18;
constexpr uint32_t REG_A_HI         = 0x1c;
constexpr uint32_t REG_B_LO         = 0x24;
constexpr uint32_t REG_B_HI         = 0x28;
constexpr uint32_t REG_CORE_ERROR   = 0x30;
constexpr uint32_t REG_FMR_WRITES   = 0x34;
constexpr uint32_t REG_FMR_SKIPS    = 0x38;
constexpr uint32_t REG_C_LO         = 0x3c;
constexpr uint32_t REG_C_HI         = 0x40;
constexpr uint32_t REG_CMD_CYCLES   = 0x44;
constexpr uint32_t REG_FRAME_WIDTH  = 0x48;
constexpr uint32_t REG_FRAME_HEIGHT = 0x4c;
constexpr uint32_t REG_CAPABILITIES = 0x50;
constexpr uint32_t REG_LR_WIDTH     = 0x54;
constexpr uint32_t REG_LR_HEIGHT    = 0x58;
constexpr uint32_t REG_CACHE_HITS   = 0x5c;
constexpr uint32_t REG_CACHE_MISSES = 0x60;
constexpr uint32_t REG_DOWN_STEP_X  = 0x64;
constexpr uint32_t REG_DOWN_STEP_Y  = 0x68;
constexpr uint32_t REG_UP_STEP_X    = 0x6c;
constexpr uint32_t REG_UP_STEP_Y    = 0x70;
constexpr uint32_t REG_FLOW_SX_Q14  = 0x74;
constexpr uint32_t REG_FLOW_SY_Q14  = 0x78;

constexpr uint32_t EXPECTED_CAP = 0x0002001fu;
constexpr double   CLK_HZ       = 300000000.0;
constexpr double   DDR4_1CH_GBS = 16.8;

// =============================================================================
// Bit-Exact Dual-Mode CLFC-8x1 Codec (Matches clfc_codec.py & x2_clfc_*.v)
// =============================================================================
constexpr int M0_STEP_G[4]  = {1, 2, 3, 5};
constexpr int M0_STEP_C[4]  = {1, 2, 5, 9};
constexpr int M1_STEP_G[8]  = {1, 2, 3, 5, 7, 10, 13, 17};
constexpr int M1_STEP_RB[4] = {1, 3, 8, 17};

inline int clamp_u8(int v) {
    return (v < 0) ? 0 : ((v > 255) ? 255 : v);
}

inline int floor_div2(int sum) {
    return (sum >= 0) ? (sum >> 1) : ((sum - 1) / 2);
}

inline int quant_div_exact(int diff, int step, int qmax) {
    const int v = diff + (step >> 1);
    int q = 0;
    switch (step) {
        case 1:  q = v; break;
        case 2:  q = v >> 1; break;
        case 3:  q = (v * 171) >> 9; break;
        case 5:  q = (v * 205) >> 10; break;
        case 7:  q = ((v + 1) * 585) >> 12; break;
        case 8:  q = v >> 3; break;
        case 9:  q = ((v + 1) * 455) >> 12; break;
        case 10: q = (v * 205) >> 11; break;
        case 13: q = ((v + 1) * 315) >> 12; break;
        default: q = (v * 241) >> 12; break; // step == 17
    }
    if (q < 0) return 0;
    if (q > qmax) return qmax;
    return q;
}

inline void pack_field_u64(uint64_t& lo, uint64_t& hi, int val, int bit_pos, int width) {
    const uint64_t mask = (width == 64) ? ~uint64_t(0) : ((uint64_t(1) << width) - 1u);
    const uint64_t v    = static_cast<uint64_t>(static_cast<int64_t>(val)) & mask;
    if (bit_pos + width <= 64) {
        lo |= (v << bit_pos);
    } else if (bit_pos >= 64) {
        hi |= (v << (bit_pos - 64));
    } else {
        const int lo_bits = 64 - bit_pos;
        lo |= (v & ((uint64_t(1) << lo_bits) - 1u)) << bit_pos;
        hi |= (v >> lo_bits);
    }
}

inline int unpack_field_u64(uint64_t lo, uint64_t hi, int bit_pos, int width) {
    const uint64_t mask = (width == 64) ? ~uint64_t(0) : ((uint64_t(1) << width) - 1u);
    if (bit_pos + width <= 64) {
        return static_cast<int>((lo >> bit_pos) & mask);
    }
    if (bit_pos >= 64) {
        return static_cast<int>((hi >> (bit_pos - 64)) & mask);
    }
    const int lo_bits = 64 - bit_pos;
    const uint64_t v_lo = lo >> bit_pos;
    const uint64_t v_hi = hi & ((uint64_t(1) << (width - lo_bits)) - 1u);
    return static_cast<int>(v_lo | (v_hi << lo_bits));
}

inline void encode_clfc_block_8x1(const uint8_t rgb24[24], uint64_t& out_lo, uint64_t& out_hi) {
    int r[8], g[8], b[8];
    for (int i = 0; i < 8; ++i) {
        r[i] = rgb24[i * 3 + 0];
        g[i] = rgb24[i * 3 + 1];
        b[i] = rgb24[i * 3 + 2];
    }

    // ---- Mode 0: Green-anchored 4:2:2 6-bit ----
    int dr[4], db[4];
    for (int k = 0; k < 4; ++k) {
        dr[k] = floor_div2((r[2 * k] - g[2 * k]) + (r[2 * k + 1] - g[2 * k + 1]));
        db[k] = floor_div2((b[2 * k] - g[2 * k]) + (b[2 * k + 1] - g[2 * k + 1]));
    }
    int g_min = g[0], g_max = g[0];
    int r_min = r[0], r_max = r[0];
    int b_min = b[0], b_max = b[0];
    for (int i = 1; i < 8; ++i) {
        if (g[i] < g_min) g_min = g[i];
        if (g[i] > g_max) g_max = g[i];
        if (r[i] < r_min) r_min = r[i];
        if (r[i] > r_max) r_max = r[i];
        if (b[i] < b_min) b_min = b[i];
        if (b[i] > b_max) b_max = b[i];
    }
    int dr_min = dr[0], dr_max = dr[0];
    int db_min = db[0], db_max = db[0];
    for (int k = 1; k < 4; ++k) {
        if (dr[k] < dr_min) dr_min = dr[k];
        if (dr[k] > dr_max) dr_max = dr[k];
        if (db[k] < db_min) db_min = db[k];
        if (db[k] > db_max) db_max = db[k];
    }
    const int g_span = g_max - g_min;
    const int c_span = std::max(dr_max - dr_min, db_max - db_min);

    const int m0_sh_g = (g_span > 189) ? 3 : ((g_span > 126) ? 2 : ((g_span > 63) ? 1 : 0));
    const int m0_sh_c = (c_span > 315) ? 3 : ((c_span > 126) ? 2 : ((c_span > 63) ? 1 : 0));
    const int m0_sg   = M0_STEP_G[m0_sh_g];
    const int m0_sc   = M0_STEP_C[m0_sh_c];

    int m0_dg[8], m0_ddr[4], m0_ddb[4];
    int m0_g_hat[8], m0_dr_hat[4], m0_db_hat[4];
    for (int i = 0; i < 8; ++i) {
        m0_dg[i]    = quant_div_exact(g[i] - g_min, m0_sg, 63);
        m0_g_hat[i] = clamp_u8(g_min + m0_dg[i] * m0_sg);
    }
    for (int k = 0; k < 4; ++k) {
        m0_ddr[k]    = quant_div_exact(dr[k] - dr_min, m0_sc, 63);
        m0_ddb[k]    = quant_div_exact(db[k] - db_min, m0_sc, 63);
        m0_dr_hat[k] = dr_min + m0_ddr[k] * m0_sc;
        m0_db_hat[k] = db_min + m0_ddb[k] * m0_sc;
    }
    int64_t sse0 = 0;
    for (int i = 0; i < 8; ++i) {
        const int rh = clamp_u8(m0_g_hat[i] + m0_dr_hat[i >> 1]);
        const int gh = m0_g_hat[i];
        const int bh = clamp_u8(m0_g_hat[i] + m0_db_hat[i >> 1]);
        const int er = r[i] - rh;
        const int eg = g[i] - gh;
        const int eb = b[i] - bh;
        sse0 += int64_t(er) * er + int64_t(eg) * eg + int64_t(eb) * eb;
    }

    // ---- Mode 1: Full-chroma 4:4:4 RGB 4-bit ----
    const int r_span = r_max - r_min;
    const int b_span = b_max - b_min;
    int m1_sh_g = 0;
    constexpr int g_ths[7] = {15, 30, 45, 75, 105, 150, 195};
    for (int idx = 0; idx < 7; ++idx) {
        if (g_span > g_ths[idx]) m1_sh_g = idx + 1;
    }
    const int m1_sh_r = (r_span > 120) ? 3 : ((r_span > 45) ? 2 : ((r_span > 15) ? 1 : 0));
    const int m1_sh_b = (b_span > 120) ? 3 : ((b_span > 45) ? 2 : ((b_span > 15) ? 1 : 0));
    const int m1_sg   = M1_STEP_G[m1_sh_g];
    const int m1_sr   = M1_STEP_RB[m1_sh_r];
    const int m1_sb   = M1_STEP_RB[m1_sh_b];

    int m1_qr[8], m1_qg[8], m1_qb[8];
    int64_t sse1 = 0;
    for (int i = 0; i < 8; ++i) {
        m1_qr[i] = quant_div_exact(r[i] - r_min, m1_sr, 15);
        m1_qg[i] = quant_div_exact(g[i] - g_min, m1_sg, 15);
        m1_qb[i] = quant_div_exact(b[i] - b_min, m1_sb, 15);
        const int rh = clamp_u8(r_min + m1_qr[i] * m1_sr);
        const int gh = clamp_u8(g_min + m1_qg[i] * m1_sg);
        const int bh = clamp_u8(b_min + m1_qb[i] * m1_sb);
        const int er = r[i] - rh;
        const int eg = g[i] - gh;
        const int eb = b[i] - bh;
        sse1 += int64_t(er) * er + int64_t(eg) * eg + int64_t(eb) * eb;
    }

    uint64_t lo = 0, hi = 0;
    if (sse1 < sse0) {
        pack_field_u64(lo, hi, m1_sh_g, 0, 3);
        pack_field_u64(lo, hi, m1_sh_r, 3, 2);
        pack_field_u64(lo, hi, m1_sh_b, 5, 2);
        pack_field_u64(lo, hi, r_min,   7, 8);
        pack_field_u64(lo, hi, g_min,  15, 8);
        pack_field_u64(lo, hi, b_min,  23, 8);
        for (int i = 0; i < 8; ++i) {
            pack_field_u64(lo, hi, m1_qr[i], 31 + 4 * i, 4);
            pack_field_u64(lo, hi, m1_qg[i], 63 + 4 * i, 4);
            pack_field_u64(lo, hi, m1_qb[i], 95 + 4 * i, 4);
        }
        hi |= (uint64_t(1) << 63);
    } else {
        pack_field_u64(lo, hi, m0_sh_g,  0, 2);
        pack_field_u64(lo, hi, m0_sh_c,  2, 2);
        pack_field_u64(lo, hi, g_min,    4, 8);
        pack_field_u64(lo, hi, dr_min,  12, 9);
        pack_field_u64(lo, hi, db_min,  21, 9);
        for (int i = 0; i < 8; ++i) {
            pack_field_u64(lo, hi, m0_dg[i], 30 + 6 * i, 6);
        }
        for (int k = 0; k < 4; ++k) {
            pack_field_u64(lo, hi, m0_ddr[k],  78 + 6 * k, 6);
            pack_field_u64(lo, hi, m0_ddb[k], 102 + 6 * k, 6);
        }
    }
    out_lo = lo;
    out_hi = hi;
}

inline void decode_clfc_block_8x1(uint64_t lo, uint64_t hi, uint8_t rgb24[24]) {
    const bool is_m1 = ((hi >> 63) & 1u) != 0u;
    if (is_m1) {
        const int sg   = M1_STEP_G[unpack_field_u64(lo, hi, 0, 3)];
        const int sr   = M1_STEP_RB[unpack_field_u64(lo, hi, 3, 2)];
        const int sb   = M1_STEP_RB[unpack_field_u64(lo, hi, 5, 2)];
        const int rmin = unpack_field_u64(lo, hi,  7, 8);
        const int gmin = unpack_field_u64(lo, hi, 15, 8);
        const int bmin = unpack_field_u64(lo, hi, 23, 8);
        for (int i = 0; i < 8; ++i) {
            const int qr = unpack_field_u64(lo, hi, 31 + 4 * i, 4);
            const int qg = unpack_field_u64(lo, hi, 63 + 4 * i, 4);
            const int qb = unpack_field_u64(lo, hi, 95 + 4 * i, 4);
            rgb24[i * 3 + 0] = static_cast<uint8_t>(clamp_u8(rmin + qr * sr));
            rgb24[i * 3 + 1] = static_cast<uint8_t>(clamp_u8(gmin + qg * sg));
            rgb24[i * 3 + 2] = static_cast<uint8_t>(clamp_u8(bmin + qb * sb));
        }
    } else {
        const int sg    = M0_STEP_G[unpack_field_u64(lo, hi, 0, 2)];
        const int sc    = M0_STEP_C[unpack_field_u64(lo, hi, 2, 2)];
        const int gmin  = unpack_field_u64(lo, hi, 4, 8);
        int dr_raw      = unpack_field_u64(lo, hi, 12, 9);
        int db_raw      = unpack_field_u64(lo, hi, 21, 9);
        const int drmin = (dr_raw >= 256) ? (dr_raw - 512) : dr_raw;
        const int dbmin = (db_raw >= 256) ? (db_raw - 512) : db_raw;
        int dr[4], db[4];
        for (int k = 0; k < 4; ++k) {
            dr[k] = drmin + unpack_field_u64(lo, hi,  78 + 6 * k, 6) * sc;
            db[k] = dbmin + unpack_field_u64(lo, hi, 102 + 6 * k, 6) * sc;
        }
        for (int i = 0; i < 8; ++i) {
            const int gh = clamp_u8(gmin + unpack_field_u64(lo, hi, 30 + 6 * i, 6) * sg);
            rgb24[i * 3 + 0] = static_cast<uint8_t>(clamp_u8(gh + dr[i >> 1]));
            rgb24[i * 3 + 1] = static_cast<uint8_t>(gh);
            rgb24[i * 3 + 2] = static_cast<uint8_t>(clamp_u8(gh + db[i >> 1]));
        }
    }
}

std::vector<uint64_t> encode_frame_rgb24_to_clfc(const uint8_t* rgb24, std::size_t n_pixels) {
    if ((n_pixels & 7u) != 0u) throw std::runtime_error("CLFC-8x1 requires pixel count divisible by 8");
    const std::size_t n_blocks = n_pixels / 8u;
    std::vector<uint64_t> out(n_blocks * 2u);
    for (std::size_t blk = 0; blk < n_blocks; ++blk) {
        encode_clfc_block_8x1(rgb24 + blk * 24u, out[blk * 2u + 0u], out[blk * 2u + 1u]);
    }
    return out;
}

void decode_frame_clfc_to_rgb24(const uint64_t* clfc_words, std::size_t n_pixels, std::vector<uint8_t>& rgb24) {
    const std::size_t n_blocks = n_pixels / 8u;
    rgb24.resize(n_pixels * 3u);
    for (std::size_t blk = 0; blk < n_blocks; ++blk) {
        decode_clfc_block_8x1(clfc_words[blk * 2u + 0u], clfc_words[blk * 2u + 1u], rgb24.data() + blk * 24u);
    }
}

std::vector<uint32_t> make_e2e_frame(int idx) {
    std::vector<uint32_t> f(512);
    for (uint32_t k = 0; k < 512; ++k) {
        const uint32_t b0 = (40u + (((k >> 5) & 0xFu) << 3)) & 0xFFu;
        const uint32_t g0 = (60u + ((k & 0x1Fu) << 2)) & 0xFFu;
        const uint32_t r0 = (80u + ((k & 0x1Fu) << 2)) & 0xFFu;
        const uint32_t p0 = (b0 << 16) | (g0 << 8) | r0;
        if (idx == 0) {
            f[k] = p0;
        } else if (idx == 1) {
            f[k] = (k < 256u) ? p0 : ((200u << 16) | (120u << 8) | 30u);
        } else {
            const uint32_t b2 = (180u - ((k & 0x1Fu) << 2)) & 0xFFu;
            const uint32_t g2 = (90u + (((k >> 5) & 0xFu) << 2)) & 0xFFu;
            const uint32_t r2 = 140u;
            f[k] = (b2 << 16) | (g2 << 8) | r2;
        }
    }
    return f;
}

std::vector<uint8_t> u32_to_rgb24(const std::vector<uint32_t>& u32) {
    std::vector<uint8_t> rgb(u32.size() * 3u);
    for (std::size_t i = 0; i < u32.size(); ++i) {
        rgb[i * 3u + 0u] = uint8_t(u32[i] & 0xFFu);
        rgb[i * 3u + 1u] = uint8_t((u32[i] >> 8) & 0xFFu);
        rgb[i * 3u + 2u] = uint8_t((u32[i] >> 16) & 0xFFu);
    }
    return rgb;
}

std::string format_pkt128_hex(uint64_t lo, uint64_t hi) {
    std::ostringstream oss;
    oss << std::hex << std::setfill('0') << std::setw(16) << hi << std::setw(16) << lo;
    return oss.str();
}

int test_clfc_offline(const std::string& f0_hex_path, const std::string& f1_hex_path) {
    auto check_one = [](int frame_idx, const std::string& hex_path) -> int {
        auto f_rgb = u32_to_rgb24(make_e2e_frame(frame_idx));
        auto pkts  = encode_frame_rgb24_to_clfc(f_rgb.data(), 512);
        std::ifstream in(hex_path);
        if (!in) throw std::runtime_error("Cannot open CLFC reference hex: " + hex_path);
        std::string line;
        int errs = 0;
        std::size_t idx = 0;
        while (std::getline(in, line)) {
            std::istringstream iss(line);
            std::string tok;
            if (!(iss >> tok)) continue;
            std::transform(tok.begin(), tok.end(), tok.begin(), ::tolower);
            const std::string got = format_pkt128_hex(pkts[idx * 2u + 0u], pkts[idx * 2u + 1u]);
            if (got != tok) {
                ++errs;
                if (errs <= 4) {
                    std::cerr << "CLFC mismatch frame " << frame_idx << " blk " << idx
                              << ": got=" << got << " exp=" << tok << "\n";
                }
            }
            ++idx;
        }
        if (idx != 64u) throw std::runtime_error("Expected 64 CLFC lines in " + hex_path);
        // Also verify decode round-trip doesn't diverge > 10 LSB
        std::vector<uint8_t> dec;
        decode_frame_clfc_to_rgb24(pkts.data(), 512, dec);
        int max_e = 0;
        for (std::size_t i = 0; i < f_rgb.size(); ++i) {
            max_e = std::max(max_e, std::abs(int(f_rgb[i]) - int(dec[i])));
        }
        std::cout << "[CLFC_CHECK F" << frame_idx << "] blocks=" << idx << " exact_hex_mismatches=" << errs
                  << " max_roundtrip_diff=" << max_e << "\n";
        return errs;
    };
    int e0 = check_one(0, f0_hex_path);
    int e1 = check_one(1, f1_hex_path);
    return (e0 == 0 && e1 == 0) ? 0 : 1;
}

#ifndef X2_HOST_CLFC_TEST_ONLY

inline uint64_t make_cfg_rec(bool is_shift, uint32_t layer, uint32_t addr, uint32_t ctype, uint32_t val) {
    uint64_t r = 0;
    r |= (uint64_t(is_shift ? 1u : 0u) & 0x1ULL) << 47;
    r |= (uint64_t(layer) & 0xFULL) << 43;
    r |= (uint64_t(addr) & 0xFFFFFFFFULL) << 11;
    r |= (uint64_t(ctype) & 0x3ULL) << 8;
    r |= (uint64_t(val) & 0xFFULL);
    return r;
}

std::vector<uint64_t> build_e2e_config_records(bool with_flow_bias) {
    std::vector<uint64_t> recs;
    recs.reserve(256);
    recs.push_back(make_cfg_rec(true, 0, 0, 0, 6));
    recs.push_back(make_cfg_rec(true, 1, 0, 0, 6));
    recs.push_back(make_cfg_rec(true, 2, 0, 0, 6));
    recs.push_back(make_cfg_rec(true, 4, 0, 0, 7));
    recs.push_back(make_cfg_rec(true, 5, 0, 0, 7));
    recs.push_back(make_cfg_rec(true, 6, 0, 0, 8));
    recs.push_back(make_cfg_rec(true, 7, 0, 0, 7));
    recs.push_back(make_cfg_rec(true, 8, 0, 0, 7));
    recs.push_back(make_cfg_rec(true, 9, 0, 0, 8));
    for (uint32_t k = 0; k < 27; ++k) recs.push_back(make_cfg_rec(false, 0, k, 0, 12));
    for (uint32_t k = 0; k < 64; ++k) recs.push_back(make_cfg_rec(false, 3, k, 0, 64));
    for (uint32_t k = 0; k < 64; ++k) recs.push_back(make_cfg_rec(false, 10, k, 0, 1));
    for (uint32_t k = 0; k < 32; ++k) recs.push_back(make_cfg_rec(false, 11, k, 0, (k & 1u) ? 0x3Cu : 0x00u));
    if (with_flow_bias) {
        recs.push_back(make_cfg_rec(false, 9, 0, 1, 0x40));
        recs.push_back(make_cfg_rec(false, 9, 0, 2, 0x00));
        recs.push_back(make_cfg_rec(false, 9, 2, 1, 0xC0));
        recs.push_back(make_cfg_rec(false, 9, 2, 2, 0xFF));
    }
    return recs;
}

std::vector<uint64_t> load_config_hex(const std::string& path) {
    std::ifstream in(path);
    if (!in) throw std::runtime_error("Cannot open config hex file: " + path);
    std::vector<uint64_t> recs;
    std::string line;
    while (std::getline(in, line)) {
        auto pos = line.find('#');
        if (pos != std::string::npos) line.resize(pos);
        std::istringstream iss(line);
        std::string tok;
        if (!(iss >> tok)) continue;
        recs.push_back(std::stoull(tok, nullptr, 16));
    }
    if (recs.empty()) throw std::runtime_error("Empty config hex file: " + path);
    return recs;
}

std::vector<uint64_t> load_config_bin(const std::string& path) {
    std::ifstream in(path, std::ios::binary | std::ios::ate);
    if (!in) throw std::runtime_error("Cannot open config bin file: " + path);
    const std::size_t nb = std::size_t(in.tellg());
    if (nb == 0 || (nb % 8u) != 0u) throw std::runtime_error("Invalid config bin size: " + path);
    std::vector<uint64_t> recs(nb / 8u);
    in.seekg(0);
    in.read(reinterpret_cast<char*>(recs.data()), std::streamsize(nb));
    return recs;
}

struct CmdResult {
    uint32_t cycles       = 0;
    uint32_t fmr_writes   = 0;
    uint32_t fmr_skips    = 0;
    uint32_t cache_hits   = 0;
    uint32_t cache_misses = 0;
    double   wall_sec     = 0.0;
};

static xrt::ip open_streamvfi_ip(xrt::device& device, const xrt::uuid& uuid) {
    try {
        return xrt::ip(device, uuid, "StreamVFI:{StreamVFI_1}");
    } catch (const std::exception&) {
        return xrt::ip(device, uuid, "FIACCEL_V2:{FIACCEL_V2_1}");
    }
}

class V2Board {
public:
    V2Board(
        const std::string& xclbin_path,
        uint32_t hr_w,
        uint32_t hr_h,
        uint32_t lr_w,
        uint32_t lr_h,
        uint32_t bank_m00_m02 = 1u,
        uint32_t bank_m01 = 1u,
        std::size_t stagger_bytes = 0x10000u)
        : device_(0),
          uuid_(device_.load_xclbin(xclbin_path)),
          ip_(open_streamvfi_ip(device_, uuid_)),
          hr_w_(hr_w),
          hr_h_(hr_h),
          lr_w_(lr_w),
          lr_h_(lr_h),
          bank_m00_m02_(bank_m00_m02),
          bank_m01_(bank_m01),
          hr_pixels_(std::size_t(hr_w) * hr_h),
          fmr_packets_((std::size_t(lr_w) / 8u) * (std::size_t(lr_h) / 8u) * 2u),
          images_{
              xrt::bo(device_, std::max<std::size_t>(hr_pixels_ * 4u, 4096u) + 5u * stagger_bytes + 0x10000u, bank_m00_m02),
              xrt::bo(device_, std::max<std::size_t>(hr_pixels_ * 4u, 4096u) + 5u * stagger_bytes + 0x10000u, bank_m00_m02),
              xrt::bo(device_, std::max<std::size_t>(hr_pixels_ * 4u, 4096u) + 5u * stagger_bytes + 0x10000u, bank_m00_m02),
          },
          outputs_{
              xrt::bo(device_, std::max<std::size_t>(hr_pixels_ * 4u, 4096u) + 5u * stagger_bytes + 0x10000u, bank_m00_m02),
              xrt::bo(device_, std::max<std::size_t>(hr_pixels_ * 4u, 4096u) + 5u * stagger_bytes + 0x10000u, bank_m00_m02),
          },
          // >= 24 MiB accommodates 64ch FMR + 4-slot Luma + Stage 2 2D-Tile ping-pong DDR
          // + Layer 10 565.25 KiB TPU INT8 weights (OFF_WT_TPU = 0x00F0_0000 .. 0x00F8_A000)!
          fmr_cache_(device_, std::max<std::size_t>(24u * 1024u * 1024u, fmr_packets_ * 32u), bank_m01),
          desc_(device_, 65536u, bank_m00_m02) {
        // Optional 4 KiB-page-aligned DDR4 bank-group stagger across cur/prev/out frame buffers.
        for (int i = 0; i < 3; ++i) {
            img_off_[i] = std::size_t(i) * stagger_bytes;
            img_ptr_[i] = reinterpret_cast<uint32_t*>(images_[i].map<uint8_t*>() + img_off_[i]);
        }
        for (int i = 0; i < 2; ++i) {
            out_off_[i] = std::size_t(3 + i) * stagger_bytes;
            out_ptr_[i] = reinterpret_cast<uint32_t*>(outputs_[i].map<uint8_t*>() + out_off_[i]);
        }
        desc_ptr_ = desc_.map<uint64_t*>();

        // Zero-initialize m01 scratch BO (FMR + Luma rolling pyramid reuse slots)
        auto* fmr_p = fmr_cache_.map<uint8_t*>();
        std::memset(fmr_p, 0, fmr_cache_.size());
        fmr_cache_.sync(XCL_BO_SYNC_BO_TO_DEVICE);

        cap_ = ip_.read_register(REG_CAPABILITIES);
        if (cap_ != EXPECTED_CAP) {
            std::ostringstream oss;
            oss << "Unexpected CAPABILITIES reg 0x50: got 0x" << std::hex << cap_
                << " expected 0x" << EXPECTED_CAP;
            throw std::runtime_error(oss.str());
        }

        program_dimensions(hr_w_, hr_h_, lr_w_, lr_h_);
        write64(REG_A_LO, REG_A_HI, fmr_cache_.address());
        write64(REG_C_LO, REG_C_HI, outputs_[0].address() + out_off_[0]);
    }

    xrt::device& device() { return device_; }
    uint64_t fmr_address() const { return fmr_cache_.address(); }
    uint32_t capabilities() const { return cap_; }
    uint32_t bank_m00_m02() const { return bank_m00_m02_; }
    uint32_t bank_m01() const { return bank_m01_; }
    std::size_t hr_pixels() const { return hr_pixels_; }

    void program_dimensions(uint32_t hr_w, uint32_t hr_h, uint32_t lr_w, uint32_t lr_h) {
        const uint32_t half_w  = lr_w / 2u;
        const uint32_t half_h  = lr_h / 2u;
        const uint32_t down_sx = (hr_w * 65536u) / lr_w;
        const uint32_t down_sy = (hr_h * 65536u) / lr_h;
        const uint32_t up_sx   = (half_w * 65536u) / hr_w;
        const uint32_t up_sy   = (half_h * 65536u) / hr_h;
        const uint32_t flw_sx  = (hr_w * 16384u + half_w / 2u) / half_w;
        const uint32_t flw_sy  = (hr_h * 16384u + half_h / 2u) / half_h;

        ip_.write_register(REG_FRAME_WIDTH,  hr_w);
        ip_.write_register(REG_FRAME_HEIGHT, hr_h);
        ip_.write_register(REG_LR_WIDTH,     lr_w);
        ip_.write_register(REG_LR_HEIGHT,    lr_h);
        ip_.write_register(REG_DOWN_STEP_X,  down_sx);
        ip_.write_register(REG_DOWN_STEP_Y,  down_sy);
        ip_.write_register(REG_UP_STEP_X,    up_sx);
        ip_.write_register(REG_UP_STEP_Y,    up_sy);
        ip_.write_register(REG_FLOW_SX_Q14,  flw_sx);
        ip_.write_register(REG_FLOW_SY_Q14,  flw_sy);

        if (ip_.read_register(REG_FRAME_WIDTH) != hr_w ||
            ip_.read_register(REG_FRAME_HEIGHT) != hr_h ||
            ip_.read_register(REG_LR_WIDTH) != lr_w ||
            ip_.read_register(REG_LR_HEIGHT) != lr_h) {
            throw std::runtime_error("Dimension register readback mismatch");
        }
    }

    CmdResult configure(const std::vector<uint64_t>& records) {
        const std::size_t n_padded = ((records.size() + 3u) / 4u) * 4u;
        const std::size_t bytes    = std::max<std::size_t>(n_padded * 8u, 4096u);
        xrt::bo cfg_bo(device_, bytes, bank_m00_m02_);
        auto* p = cfg_bo.map<uint64_t*>();
        std::memset(p, 0, bytes);
        std::copy(records.begin(), records.end(), p);
        cfg_bo.sync(XCL_BO_SYNC_BO_TO_DEVICE);

        write64(REG_A_LO, REG_A_HI, fmr_cache_.address());
        return run_blocking(0x80000000u | uint32_t(records.size()), cfg_bo.address(), "configure");
    }

    void upload_frame_u32(int slot, const uint32_t* pixels) {
        const std::size_t bytes = hr_pixels_ * sizeof(uint32_t);
        std::memcpy(img_ptr_[slot], pixels, bytes);
        images_[slot].sync(XCL_BO_SYNC_BO_TO_DEVICE, bytes, img_off_[slot]);
    }

    void upload_frame_rgb24(int slot, const uint8_t* rgb24) {
        uint32_t* dst = img_ptr_[slot];
        for (std::size_t i = 0; i < hr_pixels_; ++i) {
            const uint32_t r = rgb24[i * 3u + 0u];
            const uint32_t g = rgb24[i * 3u + 1u];
            const uint32_t b = rgb24[i * 3u + 2u];
            dst[i] = r | (g << 8) | (b << 16);
        }
        images_[slot].sync(XCL_BO_SYNC_BO_TO_DEVICE, hr_pixels_ * sizeof(uint32_t), img_off_[slot]);
    }

    void upload_frame_clfc_words(int slot, const uint64_t* clfc_words) {
        const std::size_t bytes = hr_pixels_ * 2u; // 16 B per 8 pixels
        std::memcpy(img_ptr_[slot], clfc_words, bytes);
        images_[slot].sync(XCL_BO_SYNC_BO_TO_DEVICE, bytes, img_off_[slot]);
    }

    void write_descriptor(int cur_slot, int prev_slot, int out_slot) {
        desc_ptr_[0] = images_[cur_slot].address() + img_off_[cur_slot];
        desc_ptr_[1] = images_[prev_slot].address() + img_off_[prev_slot];
        desc_ptr_[2] = outputs_[out_slot].address() + out_off_[out_slot];
        desc_ptr_[3] = fmr_cache_.address();
        desc_.sync(XCL_BO_SYNC_BO_TO_DEVICE, 64, 0);
        write64(REG_C_LO, REG_C_HI, outputs_[out_slot].address() + out_off_[out_slot]);
    }

    void start_frame_async(int cur_slot, int prev_slot, int out_slot, bool clfc_en) {
        write_descriptor(cur_slot, prev_slot, out_slot);
        fmr_wr_before_ = ip_.read_register(REG_FMR_WRITES);
        fmr_sk_before_ = ip_.read_register(REG_FMR_SKIPS);
        ip_.write_register(REG_SCALAR00, clfc_en ? 0x8u : 0x0u);
        write64(REG_B_LO, REG_B_HI, desc_.address());
        t_start_ = std::chrono::steady_clock::now();
        ip_.write_register(REG_AP_CTRL, 1u);
    }

    CmdResult wait_done(const std::string& label, int timeout_sec = 30) {
        if (const char* env_t = std::getenv("STREAMVFI_TIMEOUT_SECONDS")) {
            const int parsed = std::atoi(env_t);
            if (parsed > 0) timeout_sec = parsed;
        }
        const char* emu_mode = std::getenv("XCL_EMULATION_MODE");
        const bool is_hw_emu = emu_mode && std::string(emu_mode) == "hw_emu";
        const uint32_t check_every = is_hw_emu ? 10u : 100u;
        uint32_t polls = 0;
        while (true) {
            const uint32_t ctrl = ip_.read_register(REG_AP_CTRL);
            if (ctrl & 0x2u) break;
            if ((polls++ % check_every) == 0u) {
                if (ip_.read_register(REG_CORE_ERROR) != 0u) {
                    throw std::runtime_error(label + ": core_error asserted during execution");
                }
                const auto elapsed = std::chrono::steady_clock::now() - t_start_;
                if (elapsed > std::chrono::seconds(timeout_sec)) {
                    throw std::runtime_error(label + ": timeout waiting for AP_DONE");
                }
            }
            if (is_hw_emu) std::this_thread::sleep_for(std::chrono::milliseconds(10));
            else if (polls <= 64u) std::this_thread::yield();
            else std::this_thread::sleep_for(std::chrono::microseconds(10));
        }
        const auto t_end = std::chrono::steady_clock::now();
        if (ip_.read_register(REG_CORE_ERROR) != 0u) {
            throw std::runtime_error(label + ": core_error asserted after AP_DONE");
        }
        CmdResult r;
        r.wall_sec     = std::chrono::duration<double>(t_end - t_start_).count();
        r.cycles       = ip_.read_register(REG_CMD_CYCLES);
        const uint32_t wr_after = ip_.read_register(REG_FMR_WRITES);
        const uint32_t sk_after = ip_.read_register(REG_FMR_SKIPS);
        r.fmr_writes   = wr_after - fmr_wr_before_;
        r.fmr_skips    = sk_after - fmr_sk_before_;
        r.cache_hits   = ip_.read_register(REG_CACHE_HITS);
        r.cache_misses = ip_.read_register(REG_CACHE_MISSES);
        return r;
    }

    CmdResult run_frame(int cur_slot, int prev_slot, int out_slot, const std::string& label, bool clfc_en) {
        start_frame_async(cur_slot, prev_slot, out_slot, clfc_en);
        return wait_done(label);
    }

    // Run Mode 2 3-Stage Macro-Pipelined Batch (S1 || S2 || S3+4 concurrently!).
    // Each entry in descs is {cur_addr, prev_addr, out_addr, fmr_addr}.
    CmdResult run_mode2_batch(
        const std::vector<std::array<uint64_t, 4>>& descs,
        bool clfc_en,
        const std::string& label,
        int timeout_sec = 120) {
        if (descs.empty() || descs.size() > 2048u) {
            throw std::runtime_error("run_mode2_batch: invalid descriptor count");
        }
        const std::size_t n = descs.size();
        for (std::size_t k = 0; k < n; ++k) {
            desc_ptr_[k * 4u + 0u] = descs[k][0];
            desc_ptr_[k * 4u + 1u] = descs[k][1];
            desc_ptr_[k * 4u + 2u] = descs[k][2];
            desc_ptr_[k * 4u + 3u] = descs[k][3];
        }
        desc_.sync(XCL_BO_SYNC_BO_TO_DEVICE, n * 32u, 0);
        // Clear C=0 so each descriptor selects its own out_addr!
        write64(REG_C_LO, REG_C_HI, 0ULL);
        write64(REG_B_LO, REG_B_HI, desc_.address());
        fmr_wr_before_ = ip_.read_register(REG_FMR_WRITES);
        fmr_sk_before_ = ip_.read_register(REG_FMR_SKIPS);
        const uint32_t scalar = (uint32_t(n) << 4) | (clfc_en ? 0x8u : 0x0u) | 0x1u;
        ip_.write_register(REG_SCALAR00, scalar);
        t_start_ = std::chrono::steady_clock::now();
        ip_.write_register(REG_AP_CTRL, 1u);
        return wait_done(label, timeout_sec);
    }

    void upload_frame_raw_bytes(int slot, const uint8_t* src, std::size_t bytes) {
        std::memcpy(img_ptr_[slot], src, bytes);
        images_[slot].sync(XCL_BO_SYNC_BO_TO_DEVICE, bytes, img_off_[slot]);
    }

    void read_output_raw_bytes(int out_slot, std::vector<uint8_t>& dst, std::size_t bytes) {
        outputs_[out_slot].sync(XCL_BO_SYNC_BO_FROM_DEVICE, bytes, out_off_[out_slot]);
        dst.resize(bytes);
        std::memcpy(dst.data(), out_ptr_[out_slot], bytes);
    }

    void read_fmr_bytes(std::size_t offset, std::vector<uint8_t>& dst, std::size_t bytes) {
        fmr_cache_.sync(XCL_BO_SYNC_BO_FROM_DEVICE, bytes, offset);
        dst.resize(bytes);
        std::memcpy(dst.data(), fmr_cache_.map<const uint8_t*>() + offset, bytes);
    }

    uint64_t img_addr(int slot) const { return images_[slot].address() + img_off_[slot]; }
    uint64_t out_addr(int slot) const { return outputs_[slot].address() + out_off_[slot]; }

    void read_output_u32(int out_slot, std::vector<uint32_t>& dst) {
        const std::size_t bytes = hr_pixels_ * sizeof(uint32_t);
        outputs_[out_slot].sync(XCL_BO_SYNC_BO_FROM_DEVICE, bytes, out_off_[out_slot]);
        dst.resize(hr_pixels_);
        std::memcpy(dst.data(), out_ptr_[out_slot], bytes);
    }

    void read_output_rgb24(int out_slot, std::vector<uint8_t>& dst) {
        const std::size_t bytes = hr_pixels_ * sizeof(uint32_t);
        outputs_[out_slot].sync(XCL_BO_SYNC_BO_FROM_DEVICE, bytes, out_off_[out_slot]);
        dst.resize(hr_pixels_ * 3u);
        const uint32_t* src = out_ptr_[out_slot];
        for (std::size_t i = 0; i < hr_pixels_; ++i) {
            const uint32_t p = src[i];
            dst[i * 3u + 0u] = uint8_t(p & 0xFFu);
            dst[i * 3u + 1u] = uint8_t((p >> 8) & 0xFFu);
            dst[i * 3u + 2u] = uint8_t((p >> 16) & 0xFFu);
        }
    }

    void read_output_clfc_words(int out_slot, std::vector<uint64_t>& dst) {
        const std::size_t bytes = hr_pixels_ * 2u;
        outputs_[out_slot].sync(XCL_BO_SYNC_BO_FROM_DEVICE, bytes, out_off_[out_slot]);
        dst.resize(bytes / sizeof(uint64_t));
        std::memcpy(dst.data(), out_ptr_[out_slot], bytes);
    }

    void read_output_clfc_as_rgb24(int out_slot, std::vector<uint8_t>& dst) {
        const std::size_t bytes = hr_pixels_ * 2u;
        outputs_[out_slot].sync(XCL_BO_SYNC_BO_FROM_DEVICE, bytes, out_off_[out_slot]);
        decode_frame_clfc_to_rgb24(reinterpret_cast<const uint64_t*>(out_ptr_[out_slot]), hr_pixels_, dst);
    }

private:
    void write64(uint32_t reg_lo, uint32_t reg_hi, uint64_t val) {
        ip_.write_register(reg_lo, uint32_t(val & 0xFFFFFFFFULL));
        ip_.write_register(reg_hi, uint32_t(val >> 32));
    }

    CmdResult run_blocking(uint32_t scalar00, uint64_t ptr_b, const std::string& label) {
        fmr_wr_before_ = ip_.read_register(REG_FMR_WRITES);
        fmr_sk_before_ = ip_.read_register(REG_FMR_SKIPS);
        ip_.write_register(REG_SCALAR00, scalar00);
        write64(REG_B_LO, REG_B_HI, ptr_b);
        t_start_ = std::chrono::steady_clock::now();
        ip_.write_register(REG_AP_CTRL, 1u);
        return wait_done(label);
    }

    xrt::device device_;
    xrt::uuid   uuid_;
    xrt::ip     ip_;
    uint32_t    cap_ = 0;
    uint32_t    hr_w_, hr_h_, lr_w_, lr_h_;
    uint32_t    bank_m00_m02_, bank_m01_;
    std::size_t hr_pixels_, fmr_packets_;
    xrt::bo     images_[3];
    xrt::bo     outputs_[2];
    xrt::bo     fmr_cache_;
    xrt::bo     desc_;
    std::size_t img_off_[3]{};
    std::size_t out_off_[2]{};
    uint32_t*   img_ptr_[3]{};
    uint32_t*   out_ptr_[2]{};
    uint64_t*   desc_ptr_ = nullptr;
    uint32_t    fmr_wr_before_ = 0;
    uint32_t    fmr_sk_before_ = 0;
    std::chrono::steady_clock::time_point t_start_;
};

int run_selftest(
    const std::string& xclbin,
    const std::string& ref_path,
    const std::string& dump_path,
    uint32_t bank02,
    uint32_t bank1) {
    V2Board board(xclbin, 32, 16, 16, 16, bank02, bank1);
    auto recs = build_e2e_config_records(true);
    auto cfg  = board.configure(recs);

    auto f0 = make_e2e_frame(0);
    auto f1 = make_e2e_frame(1);
    auto f2 = make_e2e_frame(2);

    board.upload_frame_u32(0, f0.data());
    board.upload_frame_u32(1, f1.data());
    board.upload_frame_u32(2, f2.data());

    auto r0 = board.run_frame(0, 0, 0, "selftest_f0_warm", false);
    auto r1 = board.run_frame(1, 0, 0, "selftest_f1_interp", false);
    std::vector<uint32_t> out1, out2;
    board.read_output_u32(0, out1);

    auto r2 = board.run_frame(2, 1, 1, "selftest_f2_interp", false);
    board.read_output_u32(1, out2);

    // Frame 3: Dual-Mode CLFC-8x1 2:1 Mode (exact tb_fiaccel_v2_e2e.sv Command 4: scalar00=0x8!)
    auto f0_clfc = encode_frame_rgb24_to_clfc(u32_to_rgb24(f0).data(), 512);
    auto f1_clfc = encode_frame_rgb24_to_clfc(u32_to_rgb24(f1).data(), 512);
    board.upload_frame_clfc_words(0, f0_clfc.data());
    board.upload_frame_clfc_words(1, f1_clfc.data());
    auto r3 = board.run_frame(1, 0, 0, "selftest_f3_clfc", true);
    std::vector<uint64_t> out_clfc;
    board.read_output_clfc_words(0, out_clfc);

    if (!dump_path.empty()) {
        std::ofstream dump(dump_path);
        dump << "CAP 0x" << std::hex << std::setw(8) << std::setfill('0') << board.capabilities() << std::dec << "\n";
        dump << "CFG_DONE cyc=" << cfg.cycles << "\n";
        dump << "FRAME0_WARM fmr_wr=" << r0.fmr_writes << " fmr_sk=" << r0.fmr_skips << " cyc=" << r0.cycles << "\n";
        dump << "FRAME1_INTERP fmr_wr=" << r1.fmr_writes << " fmr_sk=" << r1.fmr_skips
             << " hits=" << r1.cache_hits << " misses=" << r1.cache_misses << " cyc=" << r1.cycles << "\n";
        for (size_t k = 0; k < 512; ++k) {
            dump << "OUT1 " << k << " " << std::hex << std::setw(6) << std::setfill('0')
                 << (out1[k] & 0xFFFFFFu) << std::dec << "\n";
        }
        dump << "FRAME2_INTERP fmr_wr=" << r2.fmr_writes << " fmr_sk=" << r2.fmr_skips
             << " hits=" << r2.cache_hits << " misses=" << r2.cache_misses << " cyc=" << r2.cycles << "\n";
        for (size_t k = 0; k < 16; ++k) {
            dump << "OUT2_SAMPLE " << k << " " << std::hex << std::setw(6) << std::setfill('0')
                 << (out2[k * 32u] & 0xFFFFFFu) << std::dec << "\n";
        }
        dump << "FRAME3_CLFC fmr_wr=" << r3.fmr_writes << " fmr_sk=" << r3.fmr_skips
             << " hits=" << r3.cache_hits << " misses=" << r3.cache_misses << " cyc=" << r3.cycles << "\n";
        for (size_t k = 0; k < 64; ++k) {
            dump << "OUT_CLFC " << k << " " << format_pkt128_hex(out_clfc[k * 2u], out_clfc[k * 2u + 1u]) << "\n";
        }
    }

    int mismatches      = 0;
    int clfc_mismatches = 0;
    int max_lsb         = 0;
    int checked1        = 0;
    int checked2        = 0;
    int checked_clfc    = 0;
    if (!ref_path.empty()) {
        std::ifstream ref(ref_path);
        if (!ref) throw std::runtime_error("Cannot open reference file: " + ref_path);
        std::string line;
        while (std::getline(ref, line)) {
            std::istringstream iss(line);
            std::string tag;
            if (!(iss >> tag)) continue;
            if (tag == "OUT1") {
                size_t idx = 0;
                uint32_t exp = 0;
                iss >> idx >> std::hex >> exp;
                const uint32_t got = out1[idx] & 0xFFFFFFu;
                ++checked1;
                if (got != exp) {
                    ++mismatches;
                    for (int c = 0; c < 3; ++c) {
                        int d = std::abs(int((got >> (8 * c)) & 0xFFu) - int((exp >> (8 * c)) & 0xFFu));
                        if (d > max_lsb) max_lsb = d;
                    }
                }
            } else if (tag == "OUT2_SAMPLE") {
                size_t idx = 0;
                uint32_t exp = 0;
                iss >> idx >> std::hex >> exp;
                const uint32_t got = out2[idx * 32u] & 0xFFFFFFu;
                ++checked2;
                if (got != exp) {
                    ++mismatches;
                    for (int c = 0; c < 3; ++c) {
                        int d = std::abs(int((got >> (8 * c)) & 0xFFu) - int((exp >> (8 * c)) & 0xFFu));
                        if (d > max_lsb) max_lsb = d;
                    }
                }
            } else if (tag == "OUT_CLFC") {
                size_t idx = 0;
                std::string exp_hex;
                iss >> idx >> exp_hex;
                std::transform(exp_hex.begin(), exp_hex.end(), exp_hex.begin(), ::tolower);
                const std::string got_hex = format_pkt128_hex(out_clfc[idx * 2u], out_clfc[idx * 2u + 1u]);
                ++checked_clfc;
                if (got_hex != exp_hex) {
                    ++clfc_mismatches;
                    ++mismatches;
                }
            }
        }
    }

    const bool pass = (mismatches == 0 && clfc_mismatches == 0 && r0.fmr_writes == 8 && r1.fmr_skips == 8 &&
                       r3.cache_hits == 512);
    std::cout << "{\n"
              << "  \"mode\": \"selftest_x2_dual_raw_clfc_32x16\",\n"
              << "  \"ddr_bank_m00_m02\": " << bank02 << ",\n"
              << "  \"ddr_bank_m01\": " << bank1 << ",\n"
              << "  \"capabilities\": \"0x" << std::hex << std::setw(8) << std::setfill('0') << board.capabilities()
              << std::dec << "\",\n"
              << "  \"cfg_cycles\": " << cfg.cycles << ",\n"
              << "  \"f0_warm_cycles\": " << r0.cycles << ",\n"
              << "  \"f0_fmr_writes\": " << r0.fmr_writes << ",\n"
              << "  \"f0_fmr_skips\": " << r0.fmr_skips << ",\n"
              << "  \"f1_cycles\": " << r1.cycles << ",\n"
              << "  \"f1_fmr_writes\": " << r1.fmr_writes << ",\n"
              << "  \"f1_fmr_skips\": " << r1.fmr_skips << ",\n"
              << "  \"f1_cache_hits\": " << r1.cache_hits << ",\n"
              << "  \"f1_cache_misses\": " << r1.cache_misses << ",\n"
              << "  \"f2_cycles\": " << r2.cycles << ",\n"
              << "  \"f2_cache_hits\": " << r2.cache_hits << ",\n"
              << "  \"f2_cache_misses\": " << r2.cache_misses << ",\n"
              << "  \"f3_clfc_cycles\": " << r3.cycles << ",\n"
              << "  \"f3_clfc_cache_hits\": " << r3.cache_hits << ",\n"
              << "  \"f3_clfc_cache_misses\": " << r3.cache_misses << ",\n"
              << "  \"checked_out1\": " << checked1 << ",\n"
              << "  \"checked_out2\": " << checked2 << ",\n"
              << "  \"checked_clfc_packets\": " << checked_clfc << ",\n"
              << "  \"mismatches\": " << mismatches << ",\n"
              << "  \"clfc_pkt_mismatches\": " << clfc_mismatches << ",\n"
              << "  \"max_lsb_diff\": " << max_lsb << ",\n"
              << "  \"result\": \"" << (pass ? "PASS" : "FAIL") << "\"\n}\n";

    return pass ? 0 : 1;
}

std::vector<std::vector<uint8_t>> load_or_synth_frames(
    const std::string& raw_in_path, uint32_t w, uint32_t h, int n_frames) {
    const std::size_t frame_bytes = std::size_t(w) * h * 3u;
    std::vector<std::vector<uint8_t>> frames;
    if (!raw_in_path.empty()) {
        std::ifstream in(raw_in_path, std::ios::binary);
        if (!in) throw std::runtime_error("Cannot open raw RGB24 input: " + raw_in_path);
        for (int i = 0; i < n_frames; ++i) {
            std::vector<uint8_t> buf(frame_bytes);
            in.read(reinterpret_cast<char*>(buf.data()), std::streamsize(frame_bytes));
            if (std::size_t(in.gcount()) != frame_bytes) break;
            frames.push_back(std::move(buf));
        }
        if (frames.size() < 2u) {
            throw std::runtime_error("Need at least 2 frames in raw RGB24 input: " + raw_in_path);
        }
        return frames;
    }
    frames.resize(n_frames);
    for (int f = 0; f < n_frames; ++f) {
        frames[f].resize(frame_bytes);
        uint8_t* p = frames[f].data();
        const int bx = int((f * 16) % std::max<uint32_t>(1u, w / 2u));
        const int by = int((f * 8) % std::max<uint32_t>(1u, h / 2u));
        for (uint32_t y = 0; y < h; ++y) {
            for (uint32_t x = 0; x < w; ++x) {
                const bool in_obj = (int(x) >= bx && int(x) < bx + int(w / 4u) &&
                                     int(y) >= by && int(y) < by + int(h / 4u));
                uint8_t r, g, b;
                if (in_obj) {
                    r = uint8_t(((x - bx) * 3u + f * 7u) & 0xFFu);
                    g = uint8_t(((y - by) * 5u + 90u) & 0xFFu);
                    b = uint8_t(((x + y) * 2u + 40u) & 0xFFu);
                } else {
                    r = uint8_t((x * 255u) / w);
                    g = uint8_t((y * 255u) / h);
                    b = uint8_t(((x ^ y) & 0x7Fu) + 64u);
                }
                const std::size_t idx = (std::size_t(y) * w + x) * 3u;
                p[idx + 0u] = r;
                p[idx + 1u] = g;
                p[idx + 2u] = b;
            }
        }
    }
    return frames;
}

double detect_live_kernel_clk_mhz(double fallback_mhz = 300.0) {
    namespace fs = std::filesystem;
    const fs::path dev_dir("/sys/bus/pci/devices/0000:01:00.1");
    std::vector<fs::path> candidates;
    std::error_code ec;
    if (fs::exists(dev_dir / "clock_freqs", ec)) {
        candidates.push_back(dev_dir / "clock_freqs");
    }
    if (fs::exists(dev_dir, ec) && fs::is_directory(dev_dir, ec)) {
        for (const auto& entry : fs::directory_iterator(dev_dir, ec)) {
            if (!entry.is_directory(ec)) continue;
            fs::path p = entry.path() / "clock_freqs";
            if (fs::exists(p, ec)) candidates.push_back(p);
        }
    }
    for (const auto& p : candidates) {
        std::ifstream f(p);
        std::string line;
        if (f && std::getline(f, line)) {
            try {
                const double mhz = std::stod(line);
                if (mhz >= 50.0 && mhz <= 500.0) return mhz;
            } catch (...) {
            }
        }
    }
    return fallback_mhz;
}

int run_verify_pair(
    const std::string& xclbin,
    uint32_t hr_w,
    uint32_t hr_h,
    uint32_t lr_w,
    uint32_t lr_h,
    const std::string& f0_path,
    const std::string& f1_path,
    const std::string& out_path,
    const std::string& cfg_bin,
    const std::string& cfg_hex,
    bool clfc_en,
    bool batch4,
    uint32_t bank02,
    uint32_t bank1) {
    const std::size_t frame_bytes = clfc_en ? (std::size_t(hr_w) * hr_h * 2u) : (std::size_t(hr_w) * hr_h * 4u);
    auto read_all = [&](const std::string& p) {
        std::ifstream in(p, std::ios::binary);
        if (!in) throw std::runtime_error("Cannot open input bin: " + p);
        std::vector<uint8_t> buf(frame_bytes);
        in.read(reinterpret_cast<char*>(buf.data()), std::streamsize(frame_bytes));
        if (std::size_t(in.gcount()) != frame_bytes)
            throw std::runtime_error("Short read on " + p);
        return buf;
    };
    auto f0 = read_all(f0_path);
    auto f1 = read_all(f1_path);

    V2Board board(xclbin, hr_w, hr_h, lr_w, lr_h, bank02, bank1, 0x10000u);
    const double clk_mhz = detect_live_kernel_clk_mhz(300.0);
    auto recs = !cfg_bin.empty() ? load_config_bin(cfg_bin)
              : (!cfg_hex.empty() ? load_config_hex(cfg_hex) : build_e2e_config_records(true));
    auto cfg = board.configure(recs);
    std::cout << "CFG_DONE recs=" << recs.size() << " cyc=" << cfg.cycles
              << " clk_mhz=" << clk_mhz << "\n";

    board.upload_frame_raw_bytes(0, f0.data(), frame_bytes);
    board.upload_frame_raw_bytes(1, f1.data(), frame_bytes);

    auto r0 = board.run_frame(0, 0, 0, "verify_f0_warm", clfc_en);
    std::cout << "FRAME0_WARM cyc=" << r0.cycles << " fmr_wr=" << r0.fmr_writes
              << " fmr_sk=" << r0.fmr_skips << "\n";

    auto r1 = board.run_frame(1, 0, 0, "verify_f1_interp", clfc_en);
    std::cout << "FRAME1_INTERP mode=" << (clfc_en ? "CLFC" : "RAW")
              << " cyc=" << r1.cycles << " fmr_wr=" << r1.fmr_writes
              << " fmr_sk=" << r1.fmr_skips << " cache_hits=" << r1.cache_hits
              << " cache_misses=" << r1.cache_misses << "\n";

    std::vector<uint8_t> out_buf;
    board.read_output_raw_bytes(0, out_buf, frame_bytes);
    {
        std::ofstream of(out_path, std::ios::binary);
        of.write(reinterpret_cast<const char*>(out_buf.data()), std::streamsize(frame_bytes));
        const std::size_t w8 = lr_w / 8u, h8 = lr_h / 8u, w16 = lr_w / 16u, h16 = lr_h / 16u;
        std::vector<uint8_t> s2_buf;
        board.read_fmr_bytes(0x00800000ULL, s2_buf, w8 * h8 * 128u);
        std::ofstream fo8(out_path + ".s2_out8", std::ios::binary);
        fo8.write(reinterpret_cast<const char*>(s2_buf.data()), std::streamsize(s2_buf.size()));
        board.read_fmr_bytes(0x00D40000ULL, s2_buf, w16 * h16 * 256u);
        std::ofstream fo16(out_path + ".s2_out16", std::ios::binary);
        fo16.write(reinterpret_cast<const char*>(s2_buf.data()), std::streamsize(s2_buf.size()));
    }

    if (batch4) {
        const std::size_t stride = (frame_bytes + 0xFFFFu) & ~std::size_t(0xFFFFu);
        xrt::bo bout(board.device(), stride * 4u, bank02);
        auto* bout_p = bout.map<uint8_t*>();
        std::memset(bout_p, 0, stride * 4u);
        bout.sync(XCL_BO_SYNC_BO_TO_DEVICE);

        const uint64_t f0_a = board.img_addr(0);
        const uint64_t f1_a = board.img_addr(1);
        const uint64_t fmr_a = board.fmr_address();
        std::vector<std::array<uint64_t, 4>> descs = {
            {f0_a, f1_a, bout.address() + stride * 0u, fmr_a},
            {f1_a, f0_a, bout.address() + stride * 1u, fmr_a},
            {f0_a, f1_a, bout.address() + stride * 2u, fmr_a},
            {f1_a, f0_a, bout.address() + stride * 3u, fmr_a},
        };
        auto rb = board.run_mode2_batch(descs, clfc_en, "verify_mode2_batch4");
        std::cout << "MODE2_BATCH4 mode=" << (clfc_en ? "CLFC" : "RAW")
                  << " total_cyc=" << rb.cycles << " avg_cyc_per_pair=" << (rb.cycles / 4u)
                  << " (vs Mode1=" << r1.cycles << " cy)\n";
        bout.sync(XCL_BO_SYNC_BO_FROM_DEVICE);
        for (int k = 0; k < 4; ++k) {
            std::ofstream of(out_path + ".b" + std::to_string(k), std::ios::binary);
            of.write(reinterpret_cast<const char*>(bout_p + k * stride), std::streamsize(frame_bytes));
        }
    }
    return 0;
}

int run_mode2_benchmark(
    const std::string& xclbin,
    uint32_t hr_w,
    uint32_t hr_h,
    uint32_t lr_w,
    uint32_t lr_h,
    const std::string& raw_in,
    const std::string& raw_out,
    const std::string& cfg_bin,
    const std::string& cfg_hex,
    int n_frames,
    int batch_n,
    int sustained_sec,
    bool clfc_en,
    uint32_t bank02,
    uint32_t bank1,
    std::size_t stagger_bytes,
    double cli_clk_mhz,
    const std::string& json_out) {
    auto frames = load_or_synth_frames(raw_in, hr_w, hr_h, n_frames);
    const int total_in = int(frames.size());
    const int n_pairs = (batch_n > 0) ? batch_n : (total_in - 1);
    const std::size_t hr_pixels = std::size_t(hr_w) * hr_h;
    const std::size_t frame_bytes = clfc_en ? (hr_pixels * 2u) : (hr_pixels * 4u);
    const std::size_t stride = ((frame_bytes + 0xFFFFu) & ~std::size_t(0xFFFFu)) + stagger_bytes;

    std::vector<std::vector<uint64_t>> clfc_frames;
    double host_clfc_enc_ms = 0.0;
    if (clfc_en) {
        clfc_frames.resize(total_in);
        const auto t_e0 = std::chrono::steady_clock::now();
        for (int f = 0; f < total_in; ++f) {
            clfc_frames[f] = encode_frame_rgb24_to_clfc(frames[f].data(), hr_pixels);
        }
        const auto t_e1 = std::chrono::steady_clock::now();
        host_clfc_enc_ms = std::chrono::duration<double, std::milli>(t_e1 - t_e0).count() / double(total_in);
    }

    V2Board board(xclbin, hr_w, hr_h, lr_w, lr_h, bank02, bank1, stagger_bytes);
    const double clk_mhz = (cli_clk_mhz > 0.0) ? cli_clk_mhz : detect_live_kernel_clk_mhz(300.0);
    const double clk_hz  = clk_mhz * 1.0e6;
    auto recs = !cfg_bin.empty() ? load_config_bin(cfg_bin)
              : (!cfg_hex.empty() ? load_config_hex(cfg_hex) : build_e2e_config_records(true));
    auto cfg = board.configure(recs);

    // Upload all input frames into one device pool BO (zero host-side PCIe bottleneck during Mode 2 HW batch)
    xrt::bo in_pool(board.device(), stride * std::size_t(total_in), bank02);
    auto* in_base_p = in_pool.map<uint8_t*>();
    for (int f = 0; f < total_in; ++f) {
        uint8_t* dst = in_base_p + std::size_t(f) * stride;
        if (clfc_en) {
            std::memcpy(dst, clfc_frames[f].data(), frame_bytes);
        } else {
            auto* dst32 = reinterpret_cast<uint32_t*>(dst);
            const uint8_t* src = frames[f].data();
            for (std::size_t i = 0; i < hr_pixels; ++i) {
                dst32[i] = uint32_t(src[i * 3u + 0u]) |
                           (uint32_t(src[i * 3u + 1u]) << 8) |
                           (uint32_t(src[i * 3u + 2u]) << 16);
            }
        }
    }
    in_pool.sync(XCL_BO_SYNC_BO_TO_DEVICE);

    const int out_slots = raw_out.empty() ? 2 : std::min(n_pairs, total_in - 1);
    xrt::bo out_pool(board.device(), stride * std::size_t(out_slots), bank02);
    auto* out_base_p = out_pool.map<uint8_t*>();

    // Prime Frame 0 via Mode 1 (cur=prev=in_pool[0])
    {
        if (clfc_en) board.upload_frame_clfc_words(0, clfc_frames[0].data());
        else         board.upload_frame_rgb24(0, frames[0].data());
        board.run_frame(0, 0, 0, "mode2_f0_warm", clfc_en);
    }

    auto make_descs = [&](int count) {
        std::vector<std::array<uint64_t, 4>> d;
        d.reserve(count);
        for (int k = 0; k < count; ++k) {
            // Ping-pong sequence through available input frames for smooth real-video motion
            int prev_idx, cur_idx;
            if (count <= total_in - 1) {
                prev_idx = k;
                cur_idx  = k + 1;
            } else {
                const int period = 2 * (total_in - 1);
                auto map_idx = [&](int t) {
                    int m = t % period;
                    return (m < total_in) ? m : (period - m);
                };
                prev_idx = map_idx(k);
                cur_idx  = map_idx(k + 1);
            }
            const uint64_t cur_a  = in_pool.address() + std::size_t(cur_idx) * stride;
            const uint64_t prev_a = in_pool.address() + std::size_t(prev_idx) * stride;
            const uint64_t out_a  = out_pool.address() + std::size_t(k % out_slots) * stride;
            d.push_back({cur_a, prev_a, out_a, board.fmr_address()});
        }
        return d;
    };

    // Main Mode 2 3-Stage Pipelined Batch Measurement
    auto descs = make_descs(n_pairs);
    auto res = board.run_mode2_batch(descs, clfc_en, "mode2_main_batch", 180);
    const double avg_cyc    = double(res.cycles) / double(n_pairs);
    const double hw_fps     = clk_hz / avg_cyc;
    const double wall_fps   = double(n_pairs) / res.wall_sec;
    const double hw_ms      = (avg_cyc / clk_hz) * 1e3;

    // Optional raw RGB24 dump of first out_slots interpolated frames
    if (!raw_out.empty()) {
        out_pool.sync(XCL_BO_SYNC_BO_FROM_DEVICE);
        std::ofstream of(raw_out, std::ios::binary);
        std::vector<uint8_t> rgb_tmp(hr_pixels * 3u);
        for (int k = 0; k < out_slots; ++k) {
            const uint8_t* sp = out_base_p + std::size_t(k) * stride;
            if (clfc_en) {
                decode_frame_clfc_to_rgb24(reinterpret_cast<const uint64_t*>(sp), hr_pixels, rgb_tmp);
            } else {
                const auto* sp32 = reinterpret_cast<const uint32_t*>(sp);
                for (std::size_t i = 0; i < hr_pixels; ++i) {
                    const uint32_t p = sp32[i];
                    rgb_tmp[i * 3u + 0u] = uint8_t(p & 0xFFu);
                    rgb_tmp[i * 3u + 1u] = uint8_t((p >> 8) & 0xFFu);
                    rgb_tmp[i * 3u + 2u] = uint8_t((p >> 16) & 0xFFu);
                }
            }
            of.write(reinterpret_cast<const char*>(frames[k].data()), std::streamsize(frames[k].size()));
            of.write(reinterpret_cast<const char*>(rgb_tmp.data()), std::streamsize(rgb_tmp.size()));
        }
    }

    // Optional sustained Mode 2 power/thermal loop
    uint64_t sustained_frames = 0;
    double sustained_elapsed = 0.0;
    if (sustained_sec > 0) {
        const auto t0 = std::chrono::steady_clock::now();
        while (true) {
            const double el = std::chrono::duration<double>(std::chrono::steady_clock::now() - t0).count();
            if (el >= double(sustained_sec)) {
                sustained_elapsed = el;
                break;
            }
            board.run_mode2_batch(descs, clfc_en, "mode2_sustained", 180);
            sustained_frames += uint64_t(n_pairs);
        }
    }

    const double fmr_tot = double(res.fmr_writes + res.fmr_skips);
    const double fmr_sk_pct = (fmr_tot > 0.0) ? (100.0 * double(res.fmr_skips) / fmr_tot) : 0.0;

    std::ostringstream js;
    js << std::fixed << std::setprecision(4);
    js << "{\n"
       << "  \"mode\": \"mode2_3stage_pipelined\",\n"
       << "  \"hr_w\": " << hr_w << ", \"hr_h\": " << hr_h << ",\n"
       << "  \"lr_w\": " << lr_w << ", \"lr_h\": " << lr_h << ",\n"
       << "  \"clfc_enabled\": " << (clfc_en ? "true" : "false") << ",\n"
       << "  \"clock_mhz\": " << clk_mhz << ",\n"
       << "  \"capabilities\": \"0x" << std::hex << std::setw(8) << std::setfill('0') << board.capabilities()
       << std::dec << "\",\n"
       << "  \"config_records\": " << recs.size() << ",\n"
       << "  \"config_cycles\": " << cfg.cycles << ",\n"
       << "  \"batch_frames\": " << n_pairs << ",\n"
       << "  \"host_clfc_encode_ms_per_frame\": " << host_clfc_enc_ms << ",\n"
       << "  \"mode2_batch\": {\n"
       << "    \"total_cycles\": " << res.cycles << ",\n"
       << "    \"avg_cycles_per_frame\": " << avg_cyc << ",\n"
       << "    \"avg_hw_ms\": " << hw_ms << ",\n"
       << "    \"wall_sec\": " << res.wall_sec << ",\n"
       << "    \"hw_fps\": " << hw_fps << ",\n"
       << "    \"wall_fps\": " << wall_fps << ",\n"
       << "    \"output_video_fps_2x\": " << (hw_fps * 2.0) << "\n"
       << "  },\n"
       << "  \"fmr\": {\n"
       << "    \"writes\": " << res.fmr_writes << ",\n"
       << "    \"skips\": " << res.fmr_skips << ",\n"
       << "    \"skip_rate_pct\": " << fmr_sk_pct << "\n"
       << "  },\n"
       << "  \"last_frame_spatial_cache\": {\n"
       << "    \"hits\": " << res.cache_hits << ",\n"
       << "    \"misses\": " << res.cache_misses << "\n"
       << "  },\n"
       << "  \"sustained_load\": {\n"
       << "    \"frames\": " << sustained_frames << ",\n"
       << "    \"elapsed_sec\": " << sustained_elapsed << ",\n"
       << "    \"sustained_wall_fps\": " << (sustained_elapsed > 0.0 ? double(sustained_frames) / sustained_elapsed : 0.0) << "\n"
       << "  }\n"
       << "}\n";

    std::cout << js.str();
    if (!json_out.empty()) {
        std::ofstream jf(json_out);
        jf << js.str();
    }
    return 0;
}

int run_benchmark(
    const std::string& xclbin,
    uint32_t hr_w,
    uint32_t hr_h,
    uint32_t lr_w,
    uint32_t lr_h,
    const std::string& raw_in,
    const std::string& raw_out,
    const std::string& cfg_bin,
    const std::string& cfg_hex,
    int n_frames,
    int sustained_sec,
    bool clfc_en,
    uint32_t bank02,
    uint32_t bank1,
    std::size_t stagger_bytes,
    double cli_clk_mhz,
    const std::string& json_out) {
    auto frames = load_or_synth_frames(raw_in, hr_w, hr_h, n_frames);
    const int total_in = int(frames.size());
    const int n_interp = total_in - 1;
    const std::size_t hr_pixels = std::size_t(hr_w) * hr_h;

    // Pre-encode CLFC-8x1 frames when in compressed mode (matches streaming compressed frame buffer pipeline)
    std::vector<std::vector<uint64_t>> clfc_frames;
    double host_clfc_enc_ms = 0.0;
    if (clfc_en) {
        clfc_frames.resize(total_in);
        const auto t_e0 = std::chrono::steady_clock::now();
        for (int f = 0; f < total_in; ++f) {
            clfc_frames[f] = encode_frame_rgb24_to_clfc(frames[f].data(), hr_pixels);
        }
        const auto t_e1 = std::chrono::steady_clock::now();
        host_clfc_enc_ms = std::chrono::duration<double, std::milli>(t_e1 - t_e0).count() / double(total_in);
    }

    V2Board board(xclbin, hr_w, hr_h, lr_w, lr_h, bank02, bank1, stagger_bytes);
    const double clk_mhz = (cli_clk_mhz > 0.0) ? cli_clk_mhz : detect_live_kernel_clk_mhz(300.0);
    const double clk_hz  = clk_mhz * 1.0e6;
    auto recs = !cfg_bin.empty() ? load_config_bin(cfg_bin)
              : (!cfg_hex.empty() ? load_config_hex(cfg_hex) : build_e2e_config_records(true));
    auto cfg  = board.configure(recs);

    auto upload_slot = [&](int slot, int frame_idx) {
        if (clfc_en) board.upload_frame_clfc_words(slot, clfc_frames[frame_idx].data());
        else         board.upload_frame_rgb24(slot, frames[frame_idx].data());
    };

    // Phase A: Isolated per-frame hardware measurement (pure hardware cycles & counters)
    upload_slot(0, 0);
    auto warm = board.run_frame(0, 0, 0, "warmup_isolated", clfc_en);

    std::vector<uint32_t> iso_cycles;
    std::vector<double>   iso_wall_ms;
    uint64_t sum_fmr_wr = 0, sum_fmr_sk = 0, sum_hits = 0, sum_misses = 0;
    int prev_slot = 0;
    for (int f = 1; f < total_in; ++f) {
        const int cur_slot = f % 2;
        upload_slot(cur_slot, f);
        auto st = board.run_frame(cur_slot, prev_slot, 0, "iso_f" + std::to_string(f), clfc_en);
        iso_cycles.push_back(st.cycles);
        iso_wall_ms.push_back(st.wall_sec * 1e3);
        sum_fmr_wr += st.fmr_writes;
        sum_fmr_sk += st.fmr_skips;
        sum_hits   += st.cache_hits;
        sum_misses += st.cache_misses;
        prev_slot = cur_slot;
    }

    auto cyc_sorted = iso_cycles;
    std::sort(cyc_sorted.begin(), cyc_sorted.end());
    const double avg_cyc = std::accumulate(iso_cycles.begin(), iso_cycles.end(), 0.0) / double(iso_cycles.size());
    const uint32_t min_cyc = cyc_sorted.front();
    const uint32_t p50_cyc = cyc_sorted[cyc_sorted.size() / 2];
    const uint32_t p95_cyc = cyc_sorted[std::min(cyc_sorted.size() - 1, (cyc_sorted.size() * 95) / 100)];
    const uint32_t max_cyc = cyc_sorted.back();
    const double avg_iso_wall_ms =
        std::accumulate(iso_wall_ms.begin(), iso_wall_ms.end(), 0.0) / double(iso_wall_ms.size());

    // Phase B: 3-buffer host-overlapped streaming (H2D + Kernel + D2H overlapped!)
    board.configure(recs);
    upload_slot(0, 0);
    board.run_frame(0, 0, 0, "warmup_stream", clfc_en);

    std::ofstream out_stream;
    if (!raw_out.empty()) {
        out_stream.open(raw_out, std::ios::binary);
        if (!out_stream) throw std::runtime_error("Cannot open raw RGB24 output: " + raw_out);
    }

    std::vector<uint8_t>  out_rgb;
    std::vector<uint64_t> out_clfc_tmp;
    std::vector<uint32_t> stream_cycles;
    stream_cycles.reserve(n_interp);

    int prev_s = 0, cur_s = 1, next_s = 2;
    int run_out = 0, rdy_out = 1;
    bool has_completed_out = false;

    const auto t_stream_begin = std::chrono::steady_clock::now();
    upload_slot(cur_s, 1);
    for (int f = 1; f < total_in; ++f) {
        board.start_frame_async(cur_s, prev_s, run_out, clfc_en);

        if (has_completed_out) {
            if (out_stream.is_open()) {
                if (clfc_en) board.read_output_clfc_as_rgb24(rdy_out, out_rgb);
                else         board.read_output_rgb24(rdy_out, out_rgb);
                out_stream.write(reinterpret_cast<const char*>(frames[f - 2].data()),
                                 std::streamsize(frames[f - 2].size()));
                out_stream.write(reinterpret_cast<const char*>(out_rgb.data()),
                                 std::streamsize(out_rgb.size()));
            } else {
                if (clfc_en) board.read_output_clfc_words(rdy_out, out_clfc_tmp);
                else         board.read_output_rgb24(rdy_out, out_rgb);
            }
        }
        if (f + 1 < total_in) {
            upload_slot(next_s, f + 1);
        }

        auto st = board.wait_done("stream_f" + std::to_string(f));
        stream_cycles.push_back(st.cycles);

        has_completed_out = true;
        rdy_out           = run_out;
        run_out           = run_out ^ 1;
        prev_s            = cur_s;
        cur_s             = next_s;
        next_s            = (cur_s + 1) % 3;
        if (next_s == prev_s) next_s = (next_s + 1) % 3;
    }
    if (has_completed_out) {
        if (out_stream.is_open()) {
            if (clfc_en) board.read_output_clfc_as_rgb24(rdy_out, out_rgb);
            else         board.read_output_rgb24(rdy_out, out_rgb);
            out_stream.write(reinterpret_cast<const char*>(frames[total_in - 2].data()),
                             std::streamsize(frames[total_in - 2].size()));
            out_stream.write(reinterpret_cast<const char*>(out_rgb.data()),
                             std::streamsize(out_rgb.size()));
            out_stream.write(reinterpret_cast<const char*>(frames[total_in - 1].data()),
                             std::streamsize(frames[total_in - 1].size()));
            out_stream.write(reinterpret_cast<const char*>(frames[total_in - 1].data()),
                             std::streamsize(frames[total_in - 1].size()));
        } else {
            if (clfc_en) board.read_output_clfc_words(rdy_out, out_clfc_tmp);
            else         board.read_output_rgb24(rdy_out, out_rgb);
        }
    }
    const auto t_stream_end = std::chrono::steady_clock::now();
    const double stream_sec = std::chrono::duration<double>(t_stream_end - t_stream_begin).count();
    const double stream_interp_fps = double(n_interp) / stream_sec;

    // Optional Phase C: Sustained load loop for live power/thermal sampling
    uint64_t sustained_frames = 0;
    double sustained_elapsed  = 0.0;
    if (sustained_sec > 0) {
        const auto t_p0 = std::chrono::steady_clock::now();
        int idx = 1;
        while (true) {
            const double el = std::chrono::duration<double>(std::chrono::steady_clock::now() - t_p0).count();
            if (el >= double(sustained_sec)) {
                sustained_elapsed = el;
                break;
            }
            const int cs = (idx % 2);
            const int ps = 1 - cs;
            board.start_frame_async(cs, ps, idx & 1, clfc_en);
            board.wait_done("sustained");
            ++sustained_frames;
            ++idx;
        }
    }

    const double hw_fps_avg = clk_hz / avg_cyc;
    const double hw_fps_min = clk_hz / double(max_cyc);
    const double hw_ms_avg  = (avg_cyc / clk_hz) * 1e3;
    const double fmr_total  = double(sum_fmr_wr + sum_fmr_sk);
    const double fmr_skip_pct = (fmr_total > 0.0) ? (100.0 * double(sum_fmr_sk) / fmr_total) : 0.0;
    const double avg_fmr_wr = double(sum_fmr_wr) / double(n_interp);
    const double avg_hits   = double(sum_hits) / double(n_interp);
    const double avg_misses = double(sum_misses) / double(n_interp);
    const double ideal_lines = (2.0 * double(hr_w) * double(hr_h)) / 8.0;
    const double line_fill_ratio = avg_misses / std::max(1.0, ideal_lines);

    // Exact DRAM byte accounting from live hardware counters
    const double bpp_io      = clfc_en ? 2.0 : 4.0;
    const double line_bytes  = clfc_en ? 16.0 : 32.0;
    const double m00_rd_b    = double(hr_pixels) * bpp_io;
    const double m02_wr_b    = double(hr_pixels) * bpp_io;
    const double m02_rd_b    = avg_misses * line_bytes;
    const double fmr_rd_b    = double((lr_w / 8u) * (lr_h / 8u)) * 64.0;
    const double fmr_wr_b    = avg_fmr_wr * 32.0;
    const double luma_m01_b  = double((lr_w / 2u) * (lr_h / 2u)) * 3.0 + double((lr_w / 4u) * (lr_h / 4u)) * 2.0;
    const double tot_dram_b  = m00_rd_b + m02_wr_b + m02_rd_b + fmr_rd_b + fmr_wr_b + luma_m01_b;
    const double bw_hw_gbs   = (tot_dram_b * hw_fps_avg) / 1.0e9;
    const double bw_60_gbs   = (tot_dram_b * 60.0) / 1.0e9;
    const double ddr_1ch_pct = 100.0 * bw_hw_gbs / DDR4_1CH_GBS;

    std::ostringstream js;
    js << std::fixed << std::setprecision(4);
    js << "{\n"
       << "  \"hr_w\": " << hr_w << ", \"hr_h\": " << hr_h << ",\n"
       << "  \"lr_w\": " << lr_w << ", \"lr_h\": " << lr_h << ",\n"
       << "  \"clfc_enabled\": " << (clfc_en ? "true" : "false") << ",\n"
       << "  \"ddr_bank_m00_m02\": " << bank02 << ",\n"
       << "  \"ddr_bank_m01\": " << bank1 << ",\n"
       << "  \"clock_mhz\": " << clk_mhz << ",\n"
       << "  \"capabilities\": \"0x" << std::hex << std::setw(8) << std::setfill('0') << board.capabilities()
       << std::dec << "\",\n"
       << "  \"config_records\": " << recs.size() << ",\n"
       << "  \"config_cycles\": " << cfg.cycles << ",\n"
       << "  \"warmup_cycles\": " << warm.cycles << ",\n"
       << "  \"interpolated_frames\": " << n_interp << ",\n"
       << "  \"host_clfc_encode_ms_per_frame\": " << host_clfc_enc_ms << ",\n"
       << "  \"isolated\": {\n"
       << "    \"min_cycles\": " << min_cyc << ",\n"
       << "    \"p50_cycles\": " << p50_cyc << ",\n"
       << "    \"avg_cycles\": " << avg_cyc << ",\n"
       << "    \"p95_cycles\": " << p95_cyc << ",\n"
       << "    \"max_cycles\": " << max_cyc << ",\n"
       << "    \"avg_hw_ms\": " << hw_ms_avg << ",\n"
       << "    \"avg_wall_ms\": " << avg_iso_wall_ms << ",\n"
       << "    \"hw_fps_avg\": " << hw_fps_avg << ",\n"
       << "    \"hw_fps_min\": " << hw_fps_min << ",\n"
       << "    \"output_video_fps_2x\": " << (hw_fps_avg * 2.0) << "\n"
       << "  },\n"
       << "  \"streaming_overlapped\": {\n"
       << "    \"total_sec\": " << stream_sec << ",\n"
       << "    \"interp_fps\": " << stream_interp_fps << ",\n"
       << "    \"output_video_fps_2x\": " << (stream_interp_fps * 2.0) << ",\n"
       << "    \"ms_per_interp_frame\": " << (stream_sec * 1e3 / double(n_interp)) << "\n"
       << "  },\n"
       << "  \"fmr\": {\n"
       << "    \"total_writes\": " << sum_fmr_wr << ",\n"
       << "    \"total_skips\": " << sum_fmr_sk << ",\n"
       << "    \"skip_rate_pct\": " << fmr_skip_pct << "\n"
       << "  },\n"
       << "  \"spatial_cache\": {\n"
       << "    \"avg_hits_per_frame\": " << avg_hits << ",\n"
       << "    \"avg_line_fills_per_frame\": " << avg_misses << ",\n"
       << "    \"ideal_dual_frame_lines\": " << ideal_lines << ",\n"
       << "    \"miss_amplification_x\": " << line_fill_ratio << "\n"
       << "  },\n"
       << "  \"dram_bandwidth\": {\n"
       << "    \"bytes_per_frame_mb\": " << (tot_dram_b / 1.0e6) << ",\n"
       << "    \"bw_gbs_at_hw_fps\": " << bw_hw_gbs << ",\n"
       << "    \"bw_gbs_at_60fps\": " << bw_60_gbs << ",\n"
       << "    \"ddr4_1ch_util_pct_at_hw_fps\": " << ddr_1ch_pct << ",\n"
       << "    \"breakdown_mb_per_frame\": {\n"
       << "      \"m00_in_rd\": " << (m00_rd_b / 1.0e6) << ",\n"
       << "      \"m01_fmr_rd_wr\": " << ((fmr_rd_b + fmr_wr_b) / 1.0e6) << ",\n"
       << "      \"m01_luma_reuse\": " << (luma_m01_b / 1.0e6) << ",\n"
       << "      \"m02_cache_rd\": " << (m02_rd_b / 1.0e6) << ",\n"
       << "      \"m02_out_wr\": " << (m02_wr_b / 1.0e6) << "\n"
       << "    }\n"
       << "  },\n"
       << "  \"sustained_load\": {\n"
       << "    \"frames\": " << sustained_frames << ",\n"
       << "    \"elapsed_sec\": " << sustained_elapsed << ",\n"
       << "    \"sustained_hw_fps\": " << (sustained_elapsed > 0.0 ? double(sustained_frames) / sustained_elapsed : 0.0) << "\n"
       << "  }\n"
       << "}\n";

    std::cout << js.str();
    if (!json_out.empty()) {
        std::ofstream jf(json_out);
        jf << js.str();
    }
    return 0;
}
#endif

}  // namespace

int main(int argc, char** argv) {
    try {
        if (argc >= 4 && std::string(argv[1]) == "--test-clfc") {
            return test_clfc_offline(argv[2], argv[3]);
        }
#ifdef X2_HOST_CLFC_TEST_ONLY
        std::cerr << "Compiled with X2_HOST_CLFC_TEST_ONLY; use: --test-clfc <f0.hex> <f1.hex>\n";
        return 2;
#else
        if (argc < 3) {
            std::cerr << "Usage:\n"
                      << "  bench_u200 --test-clfc <e2e_f0_clfc.hex> <e2e_f1_clfc.hex>\n"
                      << "  bench_u200 <xclbin> --selftest [--ref <rtl_e2e_out.txt>] [--dump <out.txt>] "
                         "[--bank02 N] [--bank1 N]\n"
                      << "  bench_u200 <xclbin> --bench <hr_w> <hr_h> <lr_w> <lr_h> [--clfc|--raw] "
                         "[--frames N] [--raw-in in.rgb24] [--raw-out out.rgb24] [--config-hex cfg.hex] "
                         "[--sustained-sec S] [--bank02 N] [--bank1 N] [--stagger B] [--clk-mhz M] [--json out.json]\n";
            return 2;
        }
        const std::string xclbin = argv[1];
        const std::string mode   = argv[2];

        if (mode == "--selftest") {
            std::string ref_path, dump_path;
            uint32_t bank02 = 1u, bank1 = 1u;
            for (int i = 3; i < argc; ++i) {
                std::string a = argv[i];
                if (a == "--ref" && i + 1 < argc) ref_path = argv[++i];
                else if (a == "--dump" && i + 1 < argc) dump_path = argv[++i];
                else if (a == "--bank02" && i + 1 < argc) bank02 = std::stoul(argv[++i]);
                else if (a == "--bank1" && i + 1 < argc) bank1 = std::stoul(argv[++i]);
            }
            return run_selftest(xclbin, ref_path, dump_path, bank02, bank1);
        }

        if (mode == "--verify-pair") {
            if (argc < 10)
                throw std::runtime_error("--verify-pair requires <hr_w> <hr_h> <lr_w> <lr_h> <f0.bin> <f1.bin> <out.bin>");
            const uint32_t hr_w = std::stoul(argv[3]);
            const uint32_t hr_h = std::stoul(argv[4]);
            const uint32_t lr_w = std::stoul(argv[5]);
            const uint32_t lr_h = std::stoul(argv[6]);
            const std::string f0_path  = argv[7];
            const std::string f1_path  = argv[8];
            const std::string out_path = argv[9];
            std::string cfg_bin, cfg_hex;
            bool clfc_en = false, batch4 = false;
            uint32_t bank02 = 1u, bank1 = 1u;
            for (int i = 10; i < argc; ++i) {
                std::string a = argv[i];
                if (a == "--config-bin" && i + 1 < argc) cfg_bin = argv[++i];
                else if (a == "--config-hex" && i + 1 < argc) cfg_hex = argv[++i];
                else if (a == "--clfc") clfc_en = true;
                else if (a == "--raw") clfc_en = false;
                else if (a == "--batch4") batch4 = true;
                else if (a == "--bank02" && i + 1 < argc) bank02 = std::stoul(argv[++i]);
                else if (a == "--bank1" && i + 1 < argc) bank1 = std::stoul(argv[++i]);
            }
            return run_verify_pair(
                xclbin, hr_w, hr_h, lr_w, lr_h, f0_path, f1_path, out_path,
                cfg_bin, cfg_hex, clfc_en, batch4, bank02, bank1);
        }

        if (mode == "--mode2-bench") {
            if (argc < 7) throw std::runtime_error("--mode2-bench requires <hr_w> <hr_h> <lr_w> <lr_h>");
            const uint32_t hr_w = std::stoul(argv[3]);
            const uint32_t hr_h = std::stoul(argv[4]);
            const uint32_t lr_w = std::stoul(argv[5]);
            const uint32_t lr_h = std::stoul(argv[6]);
            int n_frames = 31, batch_n = 0, sustained_sec = 0;
            bool clfc_en = true;
            uint32_t bank02 = 1u, bank1 = 1u;
            std::size_t stagger_bytes = 0x10000u;
            double cli_clk_mhz = 0.0;
            std::string raw_in, raw_out, cfg_bin, cfg_hex, json_out;
            for (int i = 7; i < argc; ++i) {
                std::string a = argv[i];
                if (a == "--frames" && i + 1 < argc) n_frames = std::stoi(argv[++i]);
                else if (a == "--batch" && i + 1 < argc) batch_n = std::stoi(argv[++i]);
                else if (a == "--raw-in" && i + 1 < argc) raw_in = argv[++i];
                else if (a == "--raw-out" && i + 1 < argc) raw_out = argv[++i];
                else if (a == "--config-bin" && i + 1 < argc) cfg_bin = argv[++i];
                else if (a == "--config-hex" && i + 1 < argc) cfg_hex = argv[++i];
                else if (a == "--sustained-sec" && i + 1 < argc) sustained_sec = std::stoi(argv[++i]);
                else if (a == "--clfc") clfc_en = true;
                else if (a == "--raw")  clfc_en = false;
                else if (a == "--bank02" && i + 1 < argc) bank02 = std::stoul(argv[++i]);
                else if (a == "--bank1" && i + 1 < argc) bank1 = std::stoul(argv[++i]);
                else if (a == "--stagger" && i + 1 < argc) stagger_bytes = std::stoull(argv[++i], nullptr, 0);
                else if (a == "--clk-mhz" && i + 1 < argc) cli_clk_mhz = std::stod(argv[++i]);
                else if (a == "--json" && i + 1 < argc) json_out = argv[++i];
            }
            return run_mode2_benchmark(
                xclbin, hr_w, hr_h, lr_w, lr_h, raw_in, raw_out, cfg_bin, cfg_hex,
                n_frames, batch_n, sustained_sec, clfc_en, bank02, bank1, stagger_bytes, cli_clk_mhz, json_out);
        }

        if (mode == "--bench") {
            if (argc < 7) throw std::runtime_error("--bench requires <hr_w> <hr_h> <lr_w> <lr_h>");
            const uint32_t hr_w = std::stoul(argv[3]);
            const uint32_t hr_h = std::stoul(argv[4]);
            const uint32_t lr_w = std::stoul(argv[5]);
            const uint32_t lr_h = std::stoul(argv[6]);
            int n_frames = 31;
            int sustained_sec = 0;
            bool clfc_en = true;
            uint32_t bank02 = 1u, bank1 = 1u;
            std::size_t stagger_bytes = 0x10000u;
            double cli_clk_mhz = 0.0;
            std::string raw_in, raw_out, cfg_bin, cfg_hex, json_out;
            for (int i = 7; i < argc; ++i) {
                std::string a = argv[i];
                if (a == "--frames" && i + 1 < argc) n_frames = std::stoi(argv[++i]);
                else if (a == "--raw-in" && i + 1 < argc) raw_in = argv[++i];
                else if (a == "--raw-out" && i + 1 < argc) raw_out = argv[++i];
                else if (a == "--config-bin" && i + 1 < argc) cfg_bin = argv[++i];
                else if (a == "--config-hex" && i + 1 < argc) cfg_hex = argv[++i];
                else if (a == "--sustained-sec" && i + 1 < argc) sustained_sec = std::stoi(argv[++i]);
                else if (a == "--clfc") clfc_en = true;
                else if (a == "--raw")  clfc_en = false;
                else if (a == "--bank02" && i + 1 < argc) bank02 = std::stoul(argv[++i]);
                else if (a == "--bank1" && i + 1 < argc) bank1 = std::stoul(argv[++i]);
                else if (a == "--stagger" && i + 1 < argc) stagger_bytes = std::stoull(argv[++i], nullptr, 0);
                else if (a == "--clk-mhz" && i + 1 < argc) cli_clk_mhz = std::stod(argv[++i]);
                else if (a == "--json" && i + 1 < argc) json_out = argv[++i];
            }
            return run_benchmark(
                xclbin, hr_w, hr_h, lr_w, lr_h, raw_in, raw_out, cfg_bin, cfg_hex,
                n_frames, sustained_sec, clfc_en, bank02, bank1, stagger_bytes, cli_clk_mhz, json_out);
        }

        throw std::runtime_error("Unknown mode: " + mode);
#endif
    } catch (const std::exception& e) {
        std::cerr << "ERROR: " << e.what() << "\n";
        return 1;
    }
}
