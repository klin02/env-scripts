################################################################################
# Vivado constraints that must be applied after the UVHS netlist is linked.
# Queries are scoped to shallow sub-containers (core_def / clock cones) so
# multi-million-LUT partitions avoid repeated full-netlist hierarchical scans.
################################################################################

proc fpga_diff_match_names {pool_names patterns} {
    set out {}
    array set seen {}
    foreach pat $patterns {
        foreach idx [lsearch -all -glob $pool_names $pat] {
            if {![info exists seen($idx)]} {
                set seen($idx) 1
                lappend out [lindex $pool_names $idx]
            }
        }
    }
    return $out
}

proc fpga_diff_collect_seq_names_under {inst_objs {leaf_pats ""}} {
    set out {}
    if {![llength $inst_objs]} {
        return $out
    }
    foreach c [filter $inst_objs {IS_PRIMITIVE && IS_SEQUENTIAL}] {
        lappend out "$c"
    }
    foreach h [filter $inst_objs {!IS_PRIMITIVE}] {
        set hnm "$h"
        set err [catch {
            current_instance $hnm
            if {$leaf_pats eq ""} {
                set sub [get_cells -hier -quiet -filter {IS_SEQUENTIAL}]
            } else {
                set sub [get_cells -hier -quiet $leaf_pats -filter {IS_SEQUENTIAL}]
            }
        } msg]
        current_instance
        if {$err} {
            error "fpga_diff_collect_seq_names_under($hnm): $msg"
        }
        foreach c $sub {
            lappend out "$c"
        }
    }
    return $out
}

set fpga_diff_refclk_ports {}
array set _fpga_diff_refclk_seen {}
foreach pattern {
    pcie_ep_gt_ref_clk_p_pad_net_*
    pcie_ep_gt_ref_clk_n_pad_net_*
    pcie_ep_gt_ref_clk_p
    pcie_ep_gt_ref_clk_n
} {
    foreach port [get_ports -quiet $pattern] {
        set pnm "$port"
        if {![info exists _fpga_diff_refclk_seen($pnm)]} {
            set _fpga_diff_refclk_seen($pnm) 1
            lappend fpga_diff_refclk_ports $port
        }
    }
}
if {[llength $fpga_diff_refclk_ports]} {
    # The imported XDMA IP owns the IBUFDS_GTE4. Prevent Vivado from inserting
    # a fabric input/clock buffer in front of that primitive.
    set_property IO_BUFFER_TYPE NONE $fpga_diff_refclk_ports
    set_property CLOCK_BUFFER_TYPE NONE $fpga_diff_refclk_ports
    puts "INFO: kept XDMA GT refclk pads unbuffered: $fpga_diff_refclk_ports"
}

set fpga_diff_hostif XDMA
if {[info exists ::env(DIFFTEST_HOSTIF)] && $::env(DIFFTEST_HOSTIF) ne ""} {
    set fpga_diff_hostif [string toupper $::env(DIFFTEST_HOSTIF)]
}
set fpga_diff_no_diff 0
if {[info exists ::env(NO_DIFF)] && $::env(NO_DIFF) eq "1"} {
    set fpga_diff_no_diff 1
}

# Shallow container discovery (O(depth); never traverses the CPU core).
set _fpga_diff_core_def_names {}
foreach c [get_cells -quiet {core_def */core_def */*/core_def */*/*/core_def}] {
    lappend _fpga_diff_core_def_names "$c"
}
set _fpga_diff_core_def_names [lsort -unique $_fpga_diff_core_def_names]

set _fpga_diff_clkcone_names {}
foreach c [get_cells -quiet {
    UV_REPLICATED_CLOCKCONE
    */UV_REPLICATED_CLOCKCONE
    */*/UV_REPLICATED_CLOCKCONE
    */*/*/UV_REPLICATED_CLOCKCONE
}] {
    lappend _fpga_diff_clkcone_names "$c"
}
set _fpga_diff_clkcone_names [lsort -unique $_fpga_diff_clkcone_names]

set _fpga_diff_xdma_pats {}
foreach cd $_fpga_diff_core_def_names {
    lappend _fpga_diff_xdma_pats "${cd}/xdma_ep_i"
}
set _fpga_diff_xdma_cells {}
if {[llength $_fpga_diff_xdma_pats]} {
    set _fpga_diff_xdma_cells [get_cells -quiet $_fpga_diff_xdma_pats]
}

set _fpga_diff_xdma_raw {}
set _fpga_diff_gbus_raw {}
set _fpga_diff_ddr_raw {}
if {[llength $_fpga_diff_core_def_names]} {
    if {[llength $_fpga_diff_xdma_cells]} {
        set _fpga_diff_xdma_raw \
            [fpga_diff_collect_seq_names_under $_fpga_diff_xdma_cells {*reg*}]
    }
    foreach cd $_fpga_diff_core_def_names {
        set gbus_pats [list \
            "${cd}/gbus_rstn_sync_ff_reg*" \
            "${cd}/gbus_sys_rstn_sync_ff_reg*" \
        ]
        if {$fpga_diff_no_diff != 1 && $fpga_diff_hostif eq "GBUS"} {
            lappend gbus_pats \
                "${cd}/U_GBUS_HOST/*difftest_cfg_axilite_cdc*" \
                "${cd}/U_GBUS_HOST_UVin_difftest_cfg_axilite_cdc*"
        }
        foreach nm [fpga_diff_collect_seq_names_under [get_cells -quiet $gbus_pats]] {
            lappend _fpga_diff_gbus_raw $nm
        }
        set ddr_cells [get_cells -quiet "${cd}/U_UVHS_UVW_AXI4_TO_DDR4"]
        if {[llength $ddr_cells]} {
            foreach nm [fpga_diff_collect_seq_names_under $ddr_cells {*ACTIVE_LOW_PR_OUT_DFF*}] {
                lappend _fpga_diff_ddr_raw $nm
            }
        }
    }
    set _fpga_diff_xdma_pool [lsort -unique $_fpga_diff_xdma_raw]
    set _fpga_diff_gbus_pool [lsort -unique $_fpga_diff_gbus_raw]
    set _fpga_diff_ddr_pool [lsort -unique $_fpga_diff_ddr_raw]
} else {
    # Fallback when core_def sits deeper than expected: single scan instead of ~30.
    foreach c [get_cells -hier -quiet {*reg* *ACTIVE_LOW_PR_OUT_DFF*} -filter {IS_SEQUENTIAL}] {
        lappend _fpga_diff_xdma_raw "$c"
    }
    set _fpga_diff_xdma_pool [lsort -unique $_fpga_diff_xdma_raw]
    set _fpga_diff_gbus_pool $_fpga_diff_xdma_pool
    set _fpga_diff_ddr_pool $_fpga_diff_xdma_pool
}

proc fpga_diff_mark_async_regs {label pool_names patterns} {
    set matched_names [fpga_diff_match_names $pool_names $patterns]
    if {[llength $matched_names]} {
        set_property ASYNC_REG TRUE [get_cells -quiet $matched_names]
    }
    puts "INFO: XDMA CDC $label ASYNC_REG count=[llength $matched_names]"
    return $matched_names
}

set fpga_diff_xdma_cdc_cells {}
array set _fpga_diff_cdc_seen {}
foreach {label pool_var patterns} {
    axi_clock_converter _fpga_diff_xdma_pool {
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/gen_clock_conv.gen_async_lite_conv*/clock_conv_lite_*/handshake/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*clock_conv_lite*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*handshake*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*sync*/*_reg*
    }
    axi_xpm_cdc _fpga_diff_xdma_pool {
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/*xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/inst/*xpm_cdc*/inst/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/axi_interconnect_0/*/auto_cc/*xpm_cdc*/inst/*_reg*
    }
    xdma_reset_and_link _fpga_diff_xdma_pool {
        */core_def/xdma_ep_i/xdma_0/inst/*/*cdc*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/*cdc*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/xpm_cdc*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/xpm_cdc*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/arststages_ff_reg*
        */core_def/xdma_ep_i/xdma_0/inst/*/*user_rst*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/udma_wrapper/dma_top/user_rst*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/udma_wrapper/dma_top/*user_rst*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*cdc*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*cdc*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*sync*/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*sync*/inst/*_reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*rst*sync*reg*
        */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/*reset*sync*reg*
    }
    gbus_reset_sync _fpga_diff_gbus_pool {
        */core_def/gbus_rstn_sync_ff_reg*
        */core_def/gbus_sys_rstn_sync_ff_reg*
    }
} {
    foreach nm [fpga_diff_mark_async_regs $label [set $pool_var] $patterns] {
        if {![info exists _fpga_diff_cdc_seen($nm)]} {
            set _fpga_diff_cdc_seen($nm) 1
            lappend fpga_diff_xdma_cdc_cells $nm
        }
    }
}
puts "INFO: XDMA CDC total ASYNC_REG count=[llength $fpga_diff_xdma_cdc_cells]"

# UVHS emits replicated clock cones as primary clocks in each FPGA constraint
# file. Rebuild their source relationship after Vivado links the partition so
# CDC signoff still recognizes the original master clock.
foreach {fpga_diff_clock fpga_diff_master fpga_diff_gate} {
    SOC_GATED_CLK CPU_CLK_IN SOC_CLK_CTRL_UVin_bufgce_1
    RTC_GATED_CLK TMCLK      RTC_CLK_CTRL_UVin_bufgce_1
} {
    set fpga_diff_gate_input {}
    set fpga_diff_gate_output {}
    if {[llength $_fpga_diff_clkcone_names]} {
        foreach cc $_fpga_diff_clkcone_names {
            set err [catch {
                current_instance $cc
                set sub_in [get_pins -hier -quiet "*${fpga_diff_gate}/I"]
                set sub_out [get_pins -hier -quiet "*${fpga_diff_gate}/O"]
            } msg]
            current_instance
            if {$err} {
                error "replicated clock cone scan ($cc): $msg"
            }
            foreach p $sub_in {
                lappend fpga_diff_gate_input $p
            }
            foreach p $sub_out {
                lappend fpga_diff_gate_output $p
            }
        }
    } else {
        set fpga_diff_gate_input [get_pins -hierarchical -quiet -filter \
            "NAME =~ */UV_REPLICATED_CLOCKCONE/*${fpga_diff_gate}/I"]
        set fpga_diff_gate_output [get_pins -hierarchical -quiet -filter \
            "NAME =~ */UV_REPLICATED_CLOCKCONE/*${fpga_diff_gate}/O"]
    }
    if {![llength $fpga_diff_gate_input] && ![llength $fpga_diff_gate_output]} {
        continue
    }
    set fpga_diff_master_clock [get_clocks -quiet $fpga_diff_master]
    if {[llength $fpga_diff_master_clock] != 1 ||
        [llength $fpga_diff_gate_input] != 1 ||
        [llength $fpga_diff_gate_output] != 1} {
        error "required replicated clock path not found for $fpga_diff_clock"
    }
    create_generated_clock -add -name $fpga_diff_clock \
        -master_clock $fpga_diff_master_clock -source $fpga_diff_gate_input \
        -divide_by 1 $fpga_diff_gate_output
}

set fpga_diff_async_groups [list]
set fpga_diff_async_clock_names {TMCLK CPU_CLK_IN jtag_vclk pcie_ep_refclk}
set fpga_diff_has_gbus_clk [expr {[llength [get_clocks -quiet GBUS_HOST_CLK]] > 0}]
if {$fpga_diff_has_gbus_clk || $fpga_diff_hostif eq "GBUS" || $fpga_diff_no_diff == 1} {
    lappend fpga_diff_async_clock_names UART_CLK_IN
}
foreach fpga_diff_clock $fpga_diff_async_clock_names {
    set fpga_diff_clks [get_clocks -quiet -include_generated_clocks $fpga_diff_clock]
    if {[llength $fpga_diff_clks]} {
        lappend fpga_diff_async_groups -group $fpga_diff_clks
    }
}
# Keep ddr_ref_clk and GBus MMCM clocks (clk_out1_gbus_clk_wiz / GBUS_HOST_CLK)
# in one combined group so generated clocks never appear in two async groups.
set fpga_diff_ddr_gbus_clocks [lsort -unique [concat \
    [get_clocks -quiet -include_generated_clocks ddr_ref_clk] \
    [get_clocks -quiet -include_generated_clocks GBUS_HOST_CLK]]]
if {[llength $fpga_diff_ddr_gbus_clocks]} {
    lappend fpga_diff_async_groups -group $fpga_diff_ddr_gbus_clocks
}
if {[llength $fpga_diff_async_groups] >= 4} {
    set_clock_groups -asynchronous {*}$fpga_diff_async_groups
}

proc fpga_diff_min_clock_period {label cells} {
    set clks [get_clocks -quiet -of_objects \
        [get_pins -quiet -of_objects $cells -filter {IS_CLOCK}]]
    if {![llength $clks]} {
        error "no clock found on $label registers"
    }
    set min_period ""
    foreach clk_obj $clks {
        set period [get_property PERIOD $clk_obj]
        if {$min_period eq "" || $period < $min_period} {
            set min_period $period
        }
    }
    return $min_period
}

proc fpga_diff_constrain_gray_bus_skew {label pool_names dst_patterns expected_width} {
    set dst_names [fpga_diff_match_names $pool_names $dst_patterns]
    set dst_cells {}
    if {[llength $dst_names]} {
        set dst_cells [get_cells -quiet $dst_names]
    }
    if {[llength $dst_cells] != $expected_width} {
        error [format "expected %d Gray sync registers for %s, got %d" \
            $expected_width $label [llength $dst_cells]]
    }
    set d_pins [get_pins -quiet -of_objects $dst_cells -filter {REF_PIN_NAME == D}]
    set src_cells {}
    foreach cell [all_fanin -flat -startpoints_only -only_cells -trace_arcs all $d_pins] {
        if {[get_property IS_SEQUENTIAL $cell] && $cell ni $src_cells} {
            lappend src_cells $cell
        }
    }
    if {[llength $src_cells] != $expected_width} {
        error [format "expected %d Gray launch registers for %s, got %d" \
            $expected_width $label [llength $src_cells]]
    }
    set launch_period [fpga_diff_min_clock_period "$label launch" $src_cells]
    set capture_period [fpga_diff_min_clock_period "$label capture" $dst_cells]
    set skew_bound [expr {$launch_period < $capture_period ? $launch_period : $capture_period}]
    set_bus_skew -from $src_cells -to $dst_cells $skew_bound
    puts [format "INFO: constrained %s Gray bus skew <= %.3f ns (src=%d dst=%d)" \
        $label $skew_bound [llength $src_cells] [llength $dst_cells]]
    return [list $src_cells $dst_cells]
}

if {$fpga_diff_no_diff != 1 && $fpga_diff_hostif eq "GBUS"} {
    set fpga_diff_owns_gbus_axilite_cdc [expr {
        [llength [fpga_diff_match_names $_fpga_diff_gbus_pool {
            */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/*
            */core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc_UVin_*
            */core_def/U_GBUS_HOST_UVin_difftest_cfg_axilite_cdc*
        }]] > 0
    }]
    if {$fpga_diff_owns_gbus_axilite_cdc} {
        foreach fifo_name {u_write_req u_write_resp u_read_req u_read_resp} {
            foreach {dir dst_name} {
                {wgray->wgray_rsync1} wgray_rsync1
                {rgray->rgray_wsync1} rgray_wsync1
            } {
                fpga_diff_constrain_gray_bus_skew \
                    "U_GBUS_HOST/difftest_cfg_axilite_cdc/${fifo_name} ${dir}" \
                    $_fpga_diff_gbus_pool [list \
                    "*/core_def/U_GBUS_HOST/difftest_cfg_axilite_cdc/${fifo_name}/${dst_name}_reg*" \
                    "*/core_def/U_GBUS_HOST/*difftest_cfg_axilite_cdc*${fifo_name}*${dst_name}_reg*" \
                    "*/core_def/U_GBUS_HOST_UVin_difftest_cfg_axilite_cdc*${fifo_name}*${dst_name}_reg*"] 3
            }
        }
    } else {
        puts "INFO: skipping GBus AXI-Lite CDC Gray bus-skew constraints on this partition"
    }
}

# The XDMA IP creates a 1 MHz pre-PERST clock on this BUFG_GT. It is an
# independent primary clock imported with the XDMA DCP, so it is not included
# in the generated clocks rooted at the board PCIe reference clock above.
set fpga_diff_xdma_intclk_pins {}
if {[llength $_fpga_diff_core_def_names]} {
    foreach cd $_fpga_diff_core_def_names {
        foreach pcie_inst [get_cells -quiet "${cd}/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst"] {
            set pcie_nm "$pcie_inst"
            set err [catch {
                current_instance $pcie_nm
                set sub_pins [get_pins -hier -quiet -filter \
                    {NAME =~ */phy_clk_i/bufg_gt_intclk/O}]
            } msg]
            current_instance
            if {$err} {
                error "XDMA pre-PERST intclk scan ($pcie_nm): $msg"
            }
            foreach p $sub_pins {
                lappend fpga_diff_xdma_intclk_pins $p
            }
        }
    }
} else {
    set fpga_diff_xdma_intclk_pins [get_pins -hierarchical -quiet -filter {
        NAME =~ */core_def/xdma_ep_i/xdma_0/inst/pcie4c_ip_i/inst/*/phy_clk_i/bufg_gt_intclk/O
    }]
}
set fpga_diff_xdma_intclks [get_clocks -quiet -of_objects \
    $fpga_diff_xdma_intclk_pins]
set fpga_diff_pcie_refclks [get_clocks -quiet pcie_ep_refclk]
if {[llength $fpga_diff_xdma_intclks] && [llength $fpga_diff_pcie_refclks]} {
    set_clock_groups -asynchronous \
        -group $fpga_diff_xdma_intclks -group $fpga_diff_pcie_refclks
    puts "INFO: constrained XDMA pre-PERST clock-to-PCIe refclk CDC: \
        sources=[llength $fpga_diff_xdma_intclks] \
        destinations=[llength $fpga_diff_pcie_refclks]"
} else {
    puts "INFO: no XDMA pre-PERST clock-to-PCIe refclk CDC on this FPGA"
}

# The DDR reset controller is clocked by the MIG MMCM. When partitioning puts
# its peripheral_aresetn consumer on another FPGA, UVHS inserts a TDM input
# synchronizer clocked by the GT TX clock. The MIG clock is not a DUT clock, so
# the generated DUT-to-TDM exceptions do not cover this reset-only crossing.
set fpga_diff_ddr_reset_names [fpga_diff_match_names $_fpga_diff_ddr_pool {
    */core_def/U_UVHS_UVW_AXI4_TO_DDR4/*/proc_sys_reset_0/U0/ACTIVE_LOW_PR_OUT_DFF*
}]
set fpga_diff_ddr_reset_regs {}
if {[llength $fpga_diff_ddr_reset_names]} {
    set fpga_diff_ddr_reset_regs [get_cells -quiet $fpga_diff_ddr_reset_names]
}
if {[llength $fpga_diff_ddr_reset_regs]} {
    set fpga_diff_ddr_reset_q [get_pins -of_objects $fpga_diff_ddr_reset_regs \
        -filter {REF_PIN_NAME == Q}]
    set fpga_diff_ddr_reset_endpoints [all_fanout -flat -endpoints_only \
        -trace_arcs all -from $fpga_diff_ddr_reset_q]
    set fpga_diff_tdm_tx_sync_d_pins {}
    foreach fpga_diff_pin $fpga_diff_ddr_reset_endpoints {
        set pnm "$fpga_diff_pin"
        if {([string match "*/uvtdm_tx_ctrl_inst/sync_flop_0_reg*/D" $pnm] ||
             [string match "*/tx_data_*/uvtdm_parity_g/sync_flop_0_reg*/D" $pnm]) &&
            [get_property -quiet REF_PIN_NAME $fpga_diff_pin] eq "D" &&
            [string is true -strict [get_property -quiet ASYNC_REG [get_cells -quiet -of_objects $fpga_diff_pin]]]} {
            lappend fpga_diff_tdm_tx_sync_d_pins $fpga_diff_pin
        }
    }
    if {[llength $fpga_diff_tdm_tx_sync_d_pins]} {
        set_false_path -from $fpga_diff_ddr_reset_regs \
            -to $fpga_diff_tdm_tx_sync_d_pins
        puts "INFO: constrained DDR reset-to-TDM CDC: \
            sources=[llength $fpga_diff_ddr_reset_regs] \
            destinations=[llength $fpga_diff_tdm_tx_sync_d_pins]"
    } else {
        puts "INFO: no DDR reset-to-TDM CDC endpoints on this FPGA"
    }
} else {
    puts "INFO: no DDR reset-to-TDM CDC sources on this FPGA"
}
