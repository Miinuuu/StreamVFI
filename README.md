# StreamVFI

**A Memory-Efficient Accelerator Enabling Multi-Scale Cross-Attention for Real-Time 4K Video Frame Interpolation**

0.665M-parameter INT8 streaming accelerator running at **300 MHz** on an AMD Alveo U200 with **2.17 MiB** of on-chip SRAM and a single DDR4-2400 channel. Its memory hierarchy keeps on chip only the data each operation references and reads compressed 4K frames directly from DRAM. Includes simulation-only encrypted RTL ([`hw/rtl/`](hw/rtl/)) and XRT host runtime.

> Encrypted RTL ([`hw/rtl/StreamVFI.vp`](hw/rtl/StreamVFI.vp)) uses IEEE 1735 v2 with **simulation-only** rights (comments removed, internal module names obfuscated; synthesis, bitstream generation, probing, schematic visibility, netlist export, and modification are disabled). Requires AMD Vivado/Vitis **2024.2+**.

> Detailed architecture descriptions and experimental analyses are omitted from this README until publication.

## Demo

[![Animated preview: frame-hold vs. StreamVFI UHD-4K CLFC-8x1 on Alveo U200](media/demo_preview.gif)](media/streamvfi_u200_demo.mp4)

[Watch MP4](media/streamvfi_u200_demo.mp4) — Big Buck Bunny UHD-4K on Alveo U200 (300 MHz, **34.58 fps** / **69.2 fps** 2× output).

## Qualitative Comparison

[![Qualitative comparison on SNU-FILM Extreme and UHD-4K XTest-4K TEST03](docs/assets/fig7_qualitative.png)](docs/assets/fig7_qualitative.pdf)

Large-motion ROIs from SNU-FILM Extreme (Rows 1–4) and UHD-4K XTest-4K TEST03 (Row 5, where StreamVFI is the Alveo U200 board output), comparing FIACCEL (INT8 HW, 0.20M), four FP32 GPU models (VFIformer, AMT-S, EMA-VFI, VFIMamba), StreamVFI (HW-Exact QAT, 0.665M, CLFC-8x1), and ground truth ([open PDF](docs/assets/fig7_qualitative.pdf)).

## RTL Schematics

- **Top-level (`StreamVFI`)** — AXI4-Lite control & AXI4 master wrapper ([open SVG](docs/assets/streamvfi_vivado_top.svg)):

  [![StreamVFI top-level Vivado RTL schematic](docs/assets/streamvfi_vivado_top.svg)](docs/assets/streamvfi_vivado_top.svg)

- **Core (`u_v2_top`)** — DMAs, AXI NoCs, spatial cache reader, and engine interconnect ([open SVG](docs/assets/streamvfi_vivado_core.svg)):

  [![StreamVFI core Vivado RTL schematic](docs/assets/streamvfi_vivado_core.svg)](docs/assets/streamvfi_vivado_core.svg)

- **Engine (`u_engine`)** — 3-SLR multi-stage pipeline and inter-SLR pipes ([open SVG](docs/assets/streamvfi_vivado_engine.svg)):

  [![StreamVFI engine Vivado RTL schematic](docs/assets/streamvfi_vivado_engine.svg)](docs/assets/streamvfi_vivado_engine.svg)

## Highlights

| Metric | Alveo U200 (300 MHz) |
|---|---:|
| UHD-4K throughput (CLFC-8x1) | **34.60 fps** (69.2 fps 2×) |
| UHD-4K DRAM bandwidth | **3.38 GB/s** (17.6% of 1 DDR4-2400 ch.) |
| 4K multi-scene real-time | **23/23 ≥ 30 fps** (min 32.11 fps) |
| Vimeo-90K / Xiph-4K PSNR | **33.83 / 33.27 dB** |
| On-chip SRAM / DSP | **2.17 MiB** / 1,465 |
| Board power / energy | 38.57 W / **1.11 J/frame** |

> All figures, tables, and numerical claims in the manuscript are backed by post-route reports, live Alveo U200 measurements, RTL simulation logs, and quality evaluations in [`artifacts/`](artifacts/) (indexed in [`artifacts/README.md`](artifacts/README.md)).

## Quickstart

Requires XRT, `g++` (C++17), FFmpeg, the prebuilt U200 image ([`hw/u200/prebuilt/StreamVFI.xclbin`](hw/u200/prebuilt/)), and [`hw/export_x2/config_x2_exact.bin`](hw/export_x2/README.md).

### 1. Build host & interpolate 4K video

```bash
source /opt/xilinx/xrt/setup.sh
make -C hw/host

ffmpeg -i input_4k.mp4 -frames:v 31 -f rawvideo -pix_fmt rgb24 input_4k.rgb24
./hw/host/bench_u200 hw/u200/prebuilt/StreamVFI.xclbin \
  --mode2-bench 3840 2160 1024 544 \
  --config-bin hw/export_x2/config_x2_exact.bin \
  --frames 31 --raw-in input_4k.rgb24 --raw-out output_4k60.rgb24 --clfc
ffmpeg -f rawvideo -pix_fmt rgb24 -s 3840x2160 -r 60 \
  -i output_4k60.rgb24 -c:v libx264 -pix_fmt yuv420p output_4k60.mp4
```

### 2. Hardware emulation (`hw_emu`, no U200 required)

Requires Vivado/Vitis **2024.2+** and XRT. Uses the prebuilt sanitized runtime in [`hw/u200/hw_emu/`](hw/u200/hw_emu/) (`StreamVFI` kernel, 300 MHz modeled clock; 4K-sized RTL, so full 4K frames are not practical in emulation).

```bash
source /opt/xilinx/xrt/setup.sh
make -C hw/host

mkdir -p build/hw_emu
cp hw/u200/hw_emu/{StreamVFI.xclbin,emconfig.json,xrt.ini} build/hw_emu/
export XCL_EMULATION_MODE=hw_emu EMCONFIG_PATH="$PWD/build/hw_emu" XRT_INI_PATH="$PWD/build/hw_emu/xrt.ini"
STREAMVFI_TIMEOUT_SECONDS=600 ./hw/host/bench_u200 build/hw_emu/StreamVFI.xclbin \
  --selftest --ref hw/tb/fixtures/selftest_ref.txt
unset XCL_EMULATION_MODE EMCONFIG_PATH XRT_INI_PATH
```

### 3. Benchmark & RTL simulation

```bash
# Throughput benchmark (on U200)
./hw/host/bench_u200 hw/u200/prebuilt/StreamVFI.xclbin \
  --mode2-bench 3840 2160 1024 544 \
  --config-bin hw/export_x2/config_x2_exact.bin --frames 31 --batch 60 --clfc

# RTL elaboration & AXI VIP simulation (Vivado 2024.2+)
make -C hw elab
make -C hw vip
```

## Layout

| Path | Contents |
|---|---|
| `artifacts/` | Paper-only numerical evidence (post-route reports, live U200 JSONs, RTL sweeps, quality & ablations) with Table/Figure index ([`artifacts/README.md`](artifacts/README.md)) |
| `hw/rtl/` | Single obfuscated encrypted RTL file ([`StreamVFI.vp`](hw/rtl/StreamVFI.vp)), manifest, and constraints |
| `hw/u200/prebuilt/` | Sanitized prebuilt Alveo U200 device image (`StreamVFI.xclbin`, 300 MHz, 144 KiB 2-way LRU warp cache, `manifest.json`) |
| `hw/u200/hw_emu/` | Sanitized prebuilt `hw_emu` image (`StreamVFI.xclbin`, `emconfig.json`, `xrt.ini`, `manifest.json`) |
| `hw/host/` | XRT host benchmark and video runner (`StreamVFI` and legacy `FIACCEL_V2` `.xclbin` supported) |
| `hw/build/`, `hw/tb/` | FPGA build scripts, AXI VIP testbench, and fixtures |
| `hw/export_x2/` | Pre-packed hardware weight configuration binary (`config_x2_exact.bin`) |
| `docs/assets/` | Glue-free Vivado RTL schematics (`streamvfi_vivado_{top,core,engine}.svg`) and qualitative comparison (`fig7_qualitative.{png,pdf}`) |
| `media/` | Demo video and animated preview |

## License

[MIT License](LICENSE)
