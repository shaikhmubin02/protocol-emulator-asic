# SPDX-FileCopyrightText: © 2026 Mubin
# SPDX-License-Identifier: Apache-2.0
#
# OpenSTA: power at the typical corner (1.20 V, 25 C) and 50 MHz, from the signed-off netlist and
# its parasitics. First with the clock running and every other input still, then with every net's
# switching read from a VCD of a gate-level simulation. Set by run.sh: PDK_ROOT, SUB (the gds
# run's tt_submission files), VCD.
set lib $::env(PDK_ROOT)/ihp-sg13cmos5l/libs.ref
read_liberty $lib/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_typ_1p20V_25C.lib
read_liberty $lib/sg13cmos5l_sram/lib/RM_IHPSG13_1P_256x16_c2_bm_bist_typ_1p20V_25C.lib
read_verilog [glob $::env(SUB)/*.v]
link_design tt_um_shaikhmubin02_pemu
read_spef [glob $::env(SUB)/*.nom.spef]
create_clock -name clk -period 20 [get_ports clk]
set_input_delay 0 -clock clk [delete_from_list [all_inputs] [get_ports clk]]

puts "=== the clock running, every other input still"
set_power_activity -input -activity 0
report_power

puts "=== switching from $::env(VCD)"
read_vcd -scope tb/user_project $::env(VCD)
report_power
