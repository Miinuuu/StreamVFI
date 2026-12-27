# StreamVFI-S Artifacts

Post-route implementation reports and live AMD Alveo U200 measurements for **StreamVFI-S** (`300.0 MHz`, `733.5 KiB` on-chip SRAM, `982` DSPs).

| Path | Contents |
|---|---|
| `hardware_postroute/` | Vivado/Vitis 2024.2 post-route utilization, hierarchy, SLR crossing, timing, clock signoff, and `StreamVFI.xclbin.info` |
| `board_u200/` | Live Alveo U200 measurements: UHD-4K/DCI-4K throughput (`bbb_*.json`), 23-scene Xiph-4K and XTest-4K (`board_xiph4k.json`, `board_xtest.json`), 23-scene DRAM contention up to 5.76 GB/s (`board_contention_23scenes.json`), and steady-state board power (`pwr_steady.json`) |
