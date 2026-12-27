# StreamVFI Hardware Verification & Vivado 2024.2 Makefile
# Note: Core RTL in hw/rtl/StreamVFI.vp is IEEE 1735 v2 simulation-only encrypted (key: xilinxt_2023_11).
#       Synthesis, bitstream, probing, schematic, netlist export, and modification are disabled.
#       Open-source simulators (iverilog/verilator) cannot parse .vp files.
#       Use AMD Vivado/Vitis/xsim 2024.2+ for elaboration and simulation.
REPO_ROOT   := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
VIVADO      ?= vivado
VIP_RUN_DIR ?= hw/tb/vec_unit/vip_run

.PHONY: all elab vip clean

all: elab

elab:
	cd $(REPO_ROOT) && rm -rf /tmp/streamvfi_elab && mkdir -p /tmp/streamvfi_elab && \
	cd /tmp/streamvfi_elab && \
	xvlog "$(XILINX_VIVADO)/data/verilog/src/glbl.v" && \
	xvlog -sv $$(grep -v -E '^\s*(//|$$)' $(REPO_ROOT)/hw/rtl/files.f | sed "s|^|$(REPO_ROOT)/|") && \
	xelab -L xpm -L unisims_ver StreamVFI glbl -s streamvfi_sim_elab && \
	rm -rf /tmp/streamvfi_elab

vip:
	cd $(REPO_ROOT) && $(VIVADO) -mode batch -nolog -nojournal -source hw/tb/run_vip.tcl -tclargs $(VIP_RUN_DIR)

clean:
	rm -rf $(REPO_ROOT)/hw/tb/vec_out/*.vvp $(REPO_ROOT)/hw/tb/vec_unit/*.vvp $(REPO_ROOT)/hw/tb/vec_unit/obj_e2e $(REPO_ROOT)/hw/tb/vec_unit/obj_4k_perf $(REPO_ROOT)/hw/tb/vec_unit/vip_run
