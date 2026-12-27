# StreamVFI Paper Artifacts

This directory contains only the numerical evidence directly backing the figures, tables, and claims in the StreamVFI manuscript (deployed sub-1 MiB **996.8 KiB / 0.97 MiB** bfloat16 build with **144 KiB 2-way LRU** warp cache at **300.0 MHz** on AMD Alveo U200).

## Directory Layout

| Directory | Contents |
|---|---|
| [`hardware_postroute/`](hardware_postroute/) | Vivado/Vitis 2024.2 post-route signoff reports for the deployed 300.0 MHz sub-1 MiB bfloat16 build (`c144/`: utilization, top & deep hierarchy, SLR placement, timing, clock signoff, sanitized `StreamVFI.xclbin.info`) and weight-export metadata (`ooc_and_export/`). |
| [`board_u200/`](board_u200/) | Live AMD Alveo U200 measurements for the deployed build (`c144/`: Big Buck Bunny UHD/DCI/576/Raw/Serial, 23-scene Xiph-4K & XTest-4K in UHD-4K CLFC & Raw, per-frame latency & 1024×576 grid, per-pair stage cycles and 72/144/288 KiB 2-way LRU warp-cache sweeps, DDR4 channel contention with repeats & borderline runs, `xrt-smi` board power, AXI-monitor traffic check) plus board baselines compared in Sec. IV-D (`ablations_board/`: 16-line/240-cycle 2-way LRU build, 72 KiB & 288 KiB 2-way LRU builds, round-robin 144 KiB baseline). |
| [`simulation_rtl/`](simulation_rtl/) | Verilator cycle-accurate RTL simulation logs for Stage-3 3-row vs. 4-row buffer ablation (`realflow_bbb_rows{3,4}_n*.json`), 144 KiB Stage-4 burst × lookahead sweeps (`s4_sim_v2eff_144k_lru.json`, `s4_sim_144k_lru.json` with ideal ROB & RR vs. LRU, `BBB__rr_b2_pf{120,200}_s512.json`, RitualDance demand misses, `lru_cost_synth/`), Raw RGBX with a 256-bit refill path, and per-scene optical-flow row spread. |
| [`quality_and_ablations/`](quality_and_ablations/) | Interpolation quality evaluations (bfloat16 9-benchmark HW-Aware QAT, UHD-4K Xiph/XTest-4K, Stage-2 tile format, Stage-3 luma ring, and QKV-RMSNorm in `manuscript_gpu_metrics_bf16.json`; 300-epoch Float/Dyn.-QAT, UHD-4K GPU/HW baselines) and architectural ablations (`ring_rows_ablation.json`, `qknorm_and_clamp_ablation.json`, `rgb_vs_luma_ablation.json`, CLFC-8x1 codec-only PSNR & mode shares). |
| [`memory_baselines/`](memory_baselines/) | Matched-scope UHD-4K peak allocated tensor VRAM measurements on RTX PRO 6000 (BF16, batch 1) and the Layer-wise NPU: intermediate storage (81.0 MiB, 20 MiB shared SRAM plus the peak of the live DRAM buffers), board latency with 20, 1, and 0 MiB of shared SRAM, or 22.0, 3.0, and 2.0 MiB of total SRAM including BRAM (23.2, 13.6, and 12.5 fps), board energy per frame during 4K streaming (1.62, 2.73, and 2.98 J), and post-route resources (1,130 DSP). |

## Mapping Manuscript Tables & Figures to Artifact Files

| Manuscript Item | Artifact Files |
|---|---|
| **Table I & Table II** Arch spec, post-route SRAM/DSP/LUT/FF & timing (300 MHz, 996.8 KiB / 0.97 MiB, 1,188 DSP, 250,620 LUT, 250,525 FF) | `hardware_postroute/c144/fiaccel_v2_{clock,resources,timing}.json`, `hardware_postroute/c144/fiaccel_v2_{utilization,hierarchy,hierarchy_deep}_route.rpt`, `hardware_postroute/c144/fiaccel_v2_slr_routed.rpt`, `hardware_postroute/c144/StreamVFI.xclbin.info`, `hardware_postroute/ooc_and_export/config_x2_exact_summary.json` |
| **Table III** Hardware comparison & U200 power (36.02 W / 6.34 W dyn., 1.05 J/frame) | `board_u200/c144/bbb_uhd_clfc.json`, `board_u200/c144/pwr_300m_steady.json`, `board_u200/c144/pwr_bench_300m_steady.json` |
| **Fig. 4(a–b)** Stage resource share & BBB cycles (board) | `hardware_postroute/c144/fiaccel_v2_hierarchy_deep_route.rpt`, `board_u200/c144/board_summary.json`, `board_u200/c144/bbb_{uhd_clfc,uhd_raw,serial_clfc,serial_raw,dci_clfc,uhd576_clfc}.json` |
| **Fig. 4(c)** 23-scene board fps vs. read amplification (CLFC vs. Raw) | `board_u200/c144/board_{xiph4k,xtest}_v2eff.json`, `board_u200/c144/board_raw_23scenes_v2eff.json` |
| **Fig. 4(d)** Per-frame completion time & 1024×576 grid | `board_u200/c144/board_v2eff_perframe_576.json` |
| **Fig. 4(e)** 23-scene DDR4 channel contention | `board_u200/c144/board_contention_{23scenes,repeats,borderline}_v2eff.json` |
| **Fig. 4(f)** Representative scenes & read amplification / flow row spread | `board_u200/c144/board_summary.json`, `board_u200/c144/board_pairs_144k.json`, `simulation_rtl/flow_row_spread.json` |
| **Table IV & Fig. 5** 9-benchmark quality & Xiph-4K PSNR vs. params | `quality_and_ablations/manuscript_gpu_metrics_bf16.json`, `quality_and_ablations/exp1_new.json`, `quality_and_ablations/fiaccel_int8_benchmarks.json` (FIACCEL row) |
| **Table V & Fig. 6** UHD-4K (3840×2160) quality | `quality_and_ablations/manuscript_gpu_metrics_bf16.json`, `quality_and_ablations/eval_4k_baselines.json`, `quality_and_ablations/v8_inference_suite.json` |
| **Table VI** Layer-wise NPU vs. StreamVFI (total SRAM, DSP, fps, energy per frame) | `memory_baselines/npu_{board_latency,board_power,postroute_utilization}.json`, `board_u200/c144/bbb_uhd_clfc.json`, `board_u200/c144/pwr_300m_steady.json` |
| **Table VII** Stage-2 tile format (bfloat16 / FP8 E5M2 / INT8) | `quality_and_ablations/manuscript_gpu_metrics_bf16.json` |
| **Fig. 7(a)** Stage-2 DRAM traffic vs. tile width | Calculated from the transfer rules of the tile DMA; no measurement file |
| **Fig. 7(b)** Stage-3 luma ring height ($R_y$, 1,027 pairs, bfloat16) | `quality_and_ablations/ring_rows_ablation.json`, `quality_and_ablations/manuscript_gpu_metrics_bf16.json` |
| **Fig. 8(a)** Stage-3 3-row vs. 4-row buffer cycles | `simulation_rtl/realflow_bbb_rows{3,4}_n1.json`, `simulation_rtl/realflow_bbb_rows4_n3.json` |
| **Fig. 8(b)** CLFC-8x1 codec-only PSNR & mode shares | `quality_and_ablations/ycbcr422_control_rtl_qat.json`, `quality_and_ablations/codec_posthoc_vimeo_ep300.json` |
| **Fig. 8(c–d)** Stage-4 burst × lookahead & 25-input lookahead sweep (2-way LRU & RR comparison, ideal ROB) | `simulation_rtl/s4_sim_v2eff_144k_lru.json`, `simulation_rtl/burst16_240_summary.json`, `simulation_rtl/BBB__rr_b2_pf{120,200}_s512.json`, `simulation_rtl/rr_b2_pf120_s512.json`, `simulation_rtl/s4_sim_144k_lru.json`, `board_u200/ablations_board/board_{xiph4k,xtest}_b16pf240_lru.json`, `board_u200/ablations_board/board_xiph4k_c144_rr.json`, `board_u200/ablations_board/board_c144_rr_perframe_576.json` |
| **Fig. 8(e) & Sec. IV-D** 72 / 144 / 288 KiB warp-cache capacity comparison (2-way LRU) & LRU area | `board_u200/c144/board_pairs_summary.json`, `board_u200/c144/board_pairs_{72k,144k,288k}.json`, `board_u200/ablations_board/board_c{72,288}_lru_perframe_576.json`, `simulation_rtl/demand_misses_ritualdance.json`, `simulation_rtl/new_b2_pf120_s{512,1024}.json`, `simulation_rtl/lru_cost_synth/util_lru{0,1}.rpt` |
| **Sec. IV-D** Raw RGBX with a 256-bit refill path vs. CLFC-8x1 with 128 bits (Stage-4 simulation) | `simulation_rtl/raw_256bit_refill_lru.json` |
| **Sec. IV-A / IV-D** AXI monitor traffic check, memory baselines, QKV-RMSNorm, hardware-constraint PSNR loss & RGB vs. Luma Ring | `board_u200/c144/aim_{bbb,xiph,xtest}.json`, `memory_baselines/{full_uhd4k_vram.json,npu_live_memory.txt,npu_board_latency.json,npu_board_power.json,npu_postroute_utilization.json}`, `quality_and_ablations/{manuscript_gpu_metrics_bf16.json,hw_constraint_loss.json,qknorm_and_clamp_ablation.json,rgb_vs_luma_ablation.json}` |
