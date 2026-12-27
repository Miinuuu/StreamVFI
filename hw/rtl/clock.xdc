# StreamVFI Alveo U200 (xcu200-fsgd2104-2-e) 300 MHz Signoff Constraints
create_clock -name ap_clk -period 3.333 [get_ports ap_clk]
set_clock_uncertainty -setup 0.100 [get_clocks ap_clk]

# Async external reset input (synchronized internally via 3-stage ASYNC_REG rst_async_sync)
set_false_path -from [get_ports ap_rst_n]
