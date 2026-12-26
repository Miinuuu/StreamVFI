# StreamVFI Paper Artifacts

This directory contains only the numerical evidence directly backing the figures, tables, and claims in the StreamVFI manuscript (deployed **144 KiB 2-way LRU** warp-cache build at **300.0 MHz** on AMD Alveo U200).

## Directory Layout

| Directory | Contents |
|---|---|
| [`hardware_postroute/`](hardware_postroute/) | Vivado/Vitis 2024.2 post-route signoff reports for the deployed 144 KiB 2-way LRU build (`c144/`: utilization, hierarchy, SLR placement, timing, clock signoff, sanitized `StreamVFI.xclbin.info`) and stage-level SRAM / weight-export metadata (`ooc_and_export/`). |
| [`board_u200/`](board_u200/) | Live AMD Alveo U200 measurements for the deployed build (`c144/`: Big Buck Bunny, 23-scene Xiph-4K & XTest-4K in UHD-4K/DCI-4K/CLFC/Raw, per-frame latency & 1024×576 grid, per-pair stage cycles and 72/144/288 KiB 2-way LRU warp-cache sweeps, DDR4 channel contention, `xrt-smi` board power, TEST03 board-output PSNR parity) plus board baselines compared in Sec. IV-D (`ablations_board/`: 16-line/240-cycle 2-way LRU build, 72 KiB & 288 KiB 2-way LRU builds, round-robin 144 KiB baseline, and AXI-monitor traffic verification). |
| [`simulation_rtl/`](simulation_rtl/) | Verilator cycle-accurate RTL simulation logs for stage-by-stage BBB cycles, Stage-3 3-row vs. 4-row buffer ablation, 144 KiB Stage-4 burst × lookahead sweeps (BBB and 25-input, 2-way LRU and round-robin, plus ideal reorder buffer and 72/144/288 KiB RR vs. LRU), Raw RGBX with a 256-bit refill path, and per-scene optical-flow row spread. |
| [`quality_and_ablations/`](quality_and_ablations/) | Interpolation quality evaluations (9-benchmark HW-Exact QAT, 300-epoch Float/Dyn.-QAT, retrained YCbCr 4:2:2 baseline, UHD-4K GPU/HW baselines) and architectural ablations (QKV-RMSNorm V crest factor, Stage-2 FP8/FP16/INT8 tile format, Stage-3 RGB vs. 64-row luma ring and 16/32/64/128-row lookup radius $R_y$, CLFC-8x1 codec-only PSNR & mode shares). |
| [`memory_baselines/`](memory_baselines/) | Matched-scope UHD-4K peak allocated tensor VRAM measurements on RTX PRO 6000 (BF16, batch 1) and the Layer-wise NPU: intermediate storage (81.0 MiB, 20 MiB shared SRAM plus the peak of the live DRAM buffers), board latency with 20 MiB and 2 MiB of shared SRAM (23.2 and 17.1 fps), board power (35.48 W / 6.24 W dyn. at 20.6 fps), and post-route resources (1,130 DSP). |

## Mapping Manuscript Tables & Figures to Artifact Files

| Manuscript Item | Artifact Files |
|---|---|
| **Table I & Table II** Arch spec, post-route SRAM/DSP/LUT/FF & timing (300 MHz, 2.17 MiB, 274,573 LUT, 280,037 FF) | `hardware_postroute/c144/fiaccel_v2_{clock,resources,timing}.json`, `hardware_postroute/c144/fiaccel_v2_{utilization,hierarchy}_route.rpt`, `hardware_postroute/c144/fiaccel_v2_slr_routed.rpt`, `hardware_postroute/c144/StreamVFI.xclbin.info`, `hardware_postroute/ooc_and_export/{utilization_hier.rpt,config_x2_exact_summary.json}` |
| **Table III** Hardware comparison & U200 power (38.57 W / 6.70 W dyn.) | `board_u200/c144/bbb_uhd_clfc.json`, `board_u200/c144/pwr_lru{a,b}.json`, `board_u200/c144/pwr_lru{a,b}.bench.json`, `memory_baselines/npu_{board_latency,board_power,postroute_utilization}.json` |
| **Fig. 4(a–b)** Stage resource share & BBB cycles (board) | `hardware_postroute/c144/fiaccel_v2_hierarchy_route.rpt`, `board_u200/c144/board_pairs_summary.json`, `simulation_rtl/stage_realflow_result.json`, `board_u200/c144/bbb_{uhd_clfc,uhd_raw,serial_clfc,serial_raw,dci_clfc,uhd576_clfc}.json` |
| **Fig. 4(c)** 23-scene board fps vs. read amplification (CLFC vs. Raw) | `board_u200/c144/board_{xiph4k,xtest}_c144_lru.json`, `board_u200/c144/board_{xiph4k,xtest}_c144_lru_dci.json`, `board_u200/c144/board_raw_23scenes_c144_lru.json` |
| **Fig. 4(d)** Per-frame completion time & 1024×576 grid | `board_u200/c144/board_c144_lru_perframe_576.json` |
| **Fig. 4(e)** 23-scene DDR4 channel contention | `board_u200/c144/board_contention_{23scenes,repeats}_c144_lru.json` |
| **Fig. 4(f)** Representative scenes & read amplification / flow row spread | `board_u200/c144/board_pairs_summary.json`, `simulation_rtl/flow_row_spread.json` |
| **Table IV & Fig. 5** 9-benchmark quality & Xiph-4K PSNR vs. params | `quality_and_ablations/exp1_rtl_qat_clfc.json`, `quality_and_ablations/exp1_new.json`, `quality_and_ablations/ycbcr422_finetuned_eval.json` |
| **Table V & Fig. 6** UHD-4K (3840×2160) quality & TEST03 board parity | `quality_and_ablations/eval_4k_baselines.json`, `quality_and_ablations/v8_inference_suite.json`, `quality_and_ablations/rtl_qat_xtest4k_eval.json`, `board_u200/c144/board_544_psnr.json` |
| **Table VI** Stage-2 tile format | `quality_and_ablations/ry_and_fp8_ablation.json` |
| **Fig. 7(a)** Stage-2 DRAM traffic vs. tile width | Calculated from the transfer rules of the tile DMA; no measurement file |
| **Fig. 7(b)** Stage-3 luma ring height ($R_y$) | `quality_and_ablations/ring_rows_ablation.json` |
| **Fig. 8(a)** Stage-3 3-row vs. 4-row buffer cycles | `simulation_rtl/rtl_row_release_2x2_ablation.json`, `simulation_rtl/stage_realflow_result.json` |
| **Fig. 8(b)** CLFC-8x1 codec-only PSNR & mode shares | `quality_and_ablations/ycbcr422_control_rtl_qat.json`, `quality_and_ablations/codec_posthoc_vimeo_ep300.json` |
| **Fig. 8(c–d)** Stage-4 burst × lookahead & 25-input lookahead sweep (2-way LRU & RR comparison, ideal ROB) | `simulation_rtl/s4_sim_144k_lru.json`, `simulation_rtl/s4_sim_144k.json`, `board_u200/ablations_board/board_{xiph4k,xtest}_b16pf240_lru.json`, `board_u200/ablations_board/board_xiph4k_c144_rr.json`, `board_u200/ablations_board/board_c144_rr_perframe_576.json` |
| **Fig. 8(e) & Sec. IV-D** 72 / 144 / 288 KiB warp-cache capacity comparison (2-way LRU) | `board_u200/c144/board_pairs_summary.json`, `board_u200/c144/board_pairs_{72k,144k,288k}.json`, `board_u200/ablations_board/board_c{72,288}_lru_perframe_576.json`, `simulation_rtl/s4_sim_144k_lru.json` |
| **Sec. IV-D** Raw RGBX with a 256-bit refill path vs. CLFC-8x1 with 128 bits (Stage-4 simulation) | `simulation_rtl/raw_256bit_refill_lru.json` |
| **Sec. IV-A / IV-D** AXI monitor traffic check, memory baselines, QKV-RMSNorm & RGB vs. Luma Ring | `board_u200/c144/aim_{bbb,xiph,xtest}.json`, `memory_baselines/{full_uhd4k_vram.json,npu_live_memory.txt,npu_board_latency.json}`, `quality_and_ablations/{qknorm_and_clamp_ablation.json,rgb_vs_luma_ablation.json}` |
