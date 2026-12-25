# Protected RTL Package

[`StreamVFI.vp`](StreamVFI.vp) packages the full accelerator RTL (including the `StreamVFI` top module) as a single encrypted IEEE 1735-2014 V2 (`Vivado 2024.2`, `AES128-CBC`) file with **simulation-only** rights. Comments are stripped and internal module names are obfuscated.

[`files.f`](files.f) lists the encrypted source relative to the repository root, [`manifest.json`](manifest.json) records package metadata, and [`clock.xdc`](clock.xdc) carries the timing constraints.

Synthesis, probing, schematic visibility, modification, netlist export, configuration visibility, and bitstream generation are disabled. Run `make -C hw elab` from the repository root (requires Vivado **2024.2+**).

