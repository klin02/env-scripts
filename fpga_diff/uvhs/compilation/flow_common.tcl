namespace eval uvhs {
    variable script_dir [file dirname [file normalize [info script]]]
    variable gbus_host_clk_hz 100000000
    variable gbus_host_clk_period_ns 10.0

    proc path {name} {
        variable script_dir
        return [file join $script_dir $name]
    }

    proc env_or_default {name default} {
        if {[info exists ::env($name)] && $::env($name) ne ""} {
            return $::env($name)
        }
        return $default
    }

    proc source_required {name} {
        set file [path $name]
        if {![file exists $file]} {
            error "required UVHS flow file not found: $file"
        }
        puts "INFO: source $file"
        uplevel #0 [list source $file]
    }

    proc v1_keep_fpgas {} {
        set known {b0.f0 b0.f1 b0.f2 b0.f3}
        set keep {}
        foreach fpga [split [env_or_default UVHS_KEEP_FPGAS b0.f3]] {
            set fpga [string tolower [string trim $fpga]]
            if {$fpga ne "" && [lsearch -exact $keep $fpga] < 0} {
                if {[lsearch -exact $known $fpga] < 0} {
                    error "UVHS_KEEP_FPGAS contains unknown V1 FPGA '$fpga'"
                }
                lappend keep $fpga
            }
        }
        if {![llength $keep]} {
            error "UVHS_KEEP_FPGAS must list at least one FPGA for V1"
        }
        return $keep
    }
}
