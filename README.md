# StreamVFI

**A Memory-Efficient Accelerator Enabling Multi-Scale Cross-Attention for Real-Time 4K Video Frame Interpolation**

0.66M-parameter INT8/bfloat16 streaming accelerator running at **300 MHz** on an AMD Alveo U200 with **0.97 MiB (996.8 KiB)** of on-chip SRAM and a single DDR4-2400 channel. Its memory hierarchy keeps on chip only the data each operation references and reads compressed 4K frames directly from DRAM. Includes simulation-only encrypted RTL ([`hw/rtl/`](hw/rtl/)) and XRT host runtime.

> Encrypted RTL ([`hw/rtl/StreamVFI.vp`](hw/rtl/StreamVFI.vp)) uses IEEE 1735 v2 with **simulation-only** rights (obfuscated; synthesis, bitstream generation, inspection, and export disabled). Requires AMD Vivado/Vitis **2024.2+**.

> Detailed architecture descriptions and experimental analyses are omitted from this README until publication.

> **Follow-up hardware revision (`StreamVFI-S`):** A further optimized, bit-exact hardware revision (**733.5 KiB** SRAM, **982** DSP, **41.8 fps** UHD-4K, **0.90 J/frame** at 300 MHz on Alveo U200) is available on the [`StreamVFI-S`](https://github.com/Miinuuu/StreamVFI/tree/StreamVFI-S) branch. This `main` branch keeps the baseline revision (**996.8 KiB** SRAM, **1,188** DSP, **34.2 fps**).

## Demo

[![Animated preview: frame-hold vs. StreamVFI UHD-4K CLFC-8x1 on Alveo U200](media/demo_preview.gif)](media/streamvfi_u200_demo.mp4)

[Watch MP4](media/streamvfi_u200_demo.mp4) — Big Buck Bunny UHD-4K on Alveo U200 (300 MHz, 0.97 MiB SRAM, CLFC-8x1, **34.2 fps** / **68.4 fps** 2× output).

## Qualitative Comparison

[![Qualitative comparison on SNU-FILM Extreme and UHD-4K XTest-4K TEST03](docs/assets/fig7_qualitative.png)](docs/assets/fig7_qualitative.pdf)

Large-motion ROIs from SNU-FILM Extreme (Rows 1–4) and UHD-4K XTest-4K TEST03 (Row 5, where StreamVFI is the Alveo U200 board output), comparing FIACCEL (INT8, 0.19M), four FP32 GPU models (VFIformer, AMT-S, EMA-VFI, VFIMamba), StreamVFI (hardware-aware QAT, 0.66M, CLFC-8x1), and ground truth ([open PDF](docs/assets/fig7_qualitative.pdf)).

## FPGA Floorplan

[![StreamVFI post-route 3-SLR floorplan on AMD Alveo U200](docs/assets/streamvfi_u200_floorplan.png)](docs/assets/streamvfi_u200_floorplan.png)

Post-route AMD Alveo U200 (`xcu200`, 300.0 MHz) Device View showing the 3-SLR partition: **SLR2** (Stage 2 tiled multi-scale cross-attention), **SLR1** (Stage 1 encoder, shared DMA/interconnect, and static PCIe/DDR4-2400 platform shell), and **SLR0** (Stage 3 luma-ring flow decoder and Stage 4 144 KiB 2-way LRU warp cache & CLFC-8x1 synthesis).

## Highlights

| Metric | Alveo U200 (300 MHz) |
|---|---:|
| UHD-4K throughput (CLFC-8x1) | **34.2 fps** (68.4 fps 2×) |
| UHD-4K DRAM bandwidth | **3.34 GB/s** (17.4% of 1 DDR4-2400 ch.) |
| 4K multi-scene real-time | **23/23 ≥ 30 fps** (min 31.8 fps) |
| Vimeo-90K / Xiph-4K PSNR | **33.83 / 33.26 dB** |
| On-chip SRAM / DSP | **0.97 MiB (996.8 KiB)** / 1,188 |
| Board power / energy | 36.02 W / **1.05 J/frame** |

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

### 2. Benchmark & RTL simulation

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
| `artifacts/` | Numerical evidence backing the manuscript (post-route reports, live U200 JSONs, RTL sweeps, quality & ablations) with Table/Figure index ([`artifacts/README.md`](artifacts/README.md)) |
| `hw/rtl/` | Single obfuscated encrypted RTL file ([`StreamVFI.vp`](hw/rtl/StreamVFI.vp)), manifest, and constraints |
| `hw/u200/prebuilt/` | Sanitized prebuilt Alveo U200 device image (`StreamVFI.xclbin`, 300 MHz, 996.8 KiB SRAM, bfloat16, 144 KiB 2-way LRU warp cache, `manifest.json`) |
| `hw/host/` | XRT host benchmark and 4K video interpolation runner |
| `hw/tb/` | AXI VIP testbench, memory models, and simulation fixtures |
| `hw/export_x2/` | Pre-packed hardware weight configuration binary (`config_x2_exact.bin`) |
| `docs/assets/` | Post-route Alveo U200 3-SLR floorplan (`streamvfi_u200_floorplan.png`) and qualitative comparison (`fig7_qualitative.{png,pdf}`) |
| `media/` | Live Alveo U200 demo video and animated preview (`streamvfi_u200_demo.mp4`, `demo_preview.gif`) |

## License

[MIT License](LICENSE)
