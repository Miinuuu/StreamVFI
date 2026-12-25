# =============================================================================
# StreamVFI AMD/Xilinx AXI VIP + Vivado XSim Behavioral Verification Runner
# Patterned directly after FIACCEL_HW_vp/sw/tb/run_vip.tcl:
#   - Instantiates Xilinx `axi_vip` v1.1 (`fi_mem_vip` 3x AXI4 64b/32b slaves +
#     `fi_ctrl_vip` AXI4-Lite 12b/32b master) with randomized AXI stalls.
# Usage (from repository root):
#   vivado -mode batch -nolog -nojournal \
#       -source hw/tb/run_vip.tcl -tclargs hw/tb/vec_unit/vip_run [32]
# =============================================================================
if {$argc < 1} {
    error "Usage: vivado -mode batch -source hw/tb/run_vip.tcl -tclargs RUN_DIR [DATA_WIDTH]"
}
set output [file normalize [lindex $argv 0]]
set dw 128
if {$argc > 1} {
    set dw [lindex $argv 1]
}
set root [file normalize [file join [file dirname [info script]] ../..]]
file mkdir $output

# Read RTL manifest hw/rtl/files.f
set fp [open [file join $root hw rtl files.f] r]
set fdata [read $fp]
close $fp
set rtl_sources [list]
foreach line [split $fdata "\n"] {
    set t [string trim $line]
    if {$t eq "" || [string match "//*" $t] || [string match "#*" $t]} {
        continue
    }
    lappend rtl_sources [file join $root $t]
}

create_project -force fiaccel_v2_vip [file join $output project] -part xcu200-fsgd2104-2-e
set_property target_language Verilog [current_project]
set_property simulator_language Mixed [current_project]

create_ip -name axi_vip -vendor xilinx.com -library ip -version 1.1 -module_name fi_mem_vip
set_property -dict [list \
    CONFIG.PROTOCOL AXI4 \
    CONFIG.INTERFACE_MODE SLAVE \
    CONFIG.ADDR_WIDTH 64 \
    CONFIG.DATA_WIDTH $dw \
    CONFIG.ID_WIDTH 4 \
    CONFIG.HAS_ARESETN 1 \
    CONFIG.HAS_BURST 1 \
    CONFIG.HAS_BRESP 1 \
    CONFIG.HAS_RRESP 1 \
    CONFIG.HAS_LOCK 0 \
    CONFIG.HAS_CACHE 0 \
    CONFIG.HAS_PROT 0 \
    CONFIG.HAS_QOS 0 \
    CONFIG.HAS_REGION 0 \
    CONFIG.SUPPORTS_NARROW 1] [get_ips fi_mem_vip]

create_ip -name axi_vip -vendor xilinx.com -library ip -version 1.1 -module_name fi_ctrl_vip
set_property -dict [list \
    CONFIG.PROTOCOL AXI4LITE \
    CONFIG.INTERFACE_MODE MASTER \
    CONFIG.ADDR_WIDTH 12 \
    CONFIG.DATA_WIDTH 32 \
    CONFIG.HAS_PROT 0 \
    CONFIG.HAS_ARESETN 1] [get_ips fi_ctrl_vip]

generate_target all [get_ips]

add_files -norecurse $rtl_sources
set_property file_type Verilog [get_files $rtl_sources]
set_property top StreamVFI [get_filesets sources_1]

add_files -fileset sim_1 -norecurse [list \
    [file join $root hw tb fi_memory_model.sv] \
    [file join $root hw tb tb_fiaccel_v2_e2e.sv]]
set_property verilog_define [list XILINX_VIP AXI_DW=$dw] [get_filesets sim_1]
set_property top tb_fiaccel_v2_e2e [get_filesets sim_1]
set_property xsim.simulate.runtime all [get_filesets sim_1]
set_property xsim.elaborate.debug_level off [get_filesets sim_1]

# Stage XDA LUT .mem files and TB fixtures inside the XSim run working directory so $readmemh resolves
set simdir [file join $output project fiaccel_v2_vip.sim sim_1 behav xsim]
set sim_mem_dir [file join $simdir hw lut_config mem]
file mkdir $sim_mem_dir
foreach mem_f [glob [file join $root hw lut_config mem *.mem]] {
    file copy -force $mem_f [file join $sim_mem_dir [file tail $mem_f]]
    file copy -force $mem_f [file join $simdir [file tail $mem_f]]
}
set sim_fix_dir [file join $simdir hw tb fixtures]
file mkdir $sim_fix_dir
foreach fix_f [glob -nocomplain [file join $root hw tb fixtures *.hex]] {
    file copy -force $fix_f [file join $sim_fix_dir [file tail $fix_f]]
}

update_compile_order -fileset sim_1
launch_simulation -simset sim_1 -mode behavioral
close_sim

foreach name {rtl_e2e_out.txt simulate.log} {
    if {[file exists [file join $simdir $name]]} {
        file copy -force [file join $simdir $name] [file join $output $name]
    }
}
close_project

set sim_log [file join $output simulate.log]
if {![file exists $sim_log]} {
    error "Missing simulation log: $sim_log"
}
set lfp [open $sim_log r]
set ltxt [read $lfp]
close $lfp
if {![string match "*FIACCEL_X2_E2E_PASS*" $ltxt] || [regexp -nocase -line {^\s*(Fatal:|ERROR:)} $ltxt]} {
    error "VIP simulation failed; inspect $sim_log"
}
