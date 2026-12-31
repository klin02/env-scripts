#!/usr/bin/env bash
set -euo pipefail

[[ $# == 8 ]] || {
  echo "Usage: $0 ORIGIN_DIR WORK_DIR CORE_DIR JOBS FORCE DDR_SOURCE DDR_WIDTH DDR_ECC" >&2
  exit 64
}
: "${UV_ROOT:?UV_ROOT is not set}"
: "${UV_XILINX_VIVADO:?UV_XILINX_VIVADO is not set}"

origin_dir=$1
work_dir=$2
core_dir=$3
jobs=$4
force=$5
ddr_source=$6
ddr_width=$7
ddr_ecc=$8
platform=${UVHS_PLATFORM:-U2.2}
no_diff=${NO_DIFF:-0}
case "$ddr_ecc" in
  0|1) ;;
  *) echo "ERROR: DDR_ECC must be 0 or 1" >&2; exit 64 ;;
esac
case "$platform" in
  U2.2|V1) ;;
  *) echo "ERROR: UVHS_PLATFORM must be U2.2 or V1, got '$platform'" >&2; exit 64 ;;
esac
case "$no_diff" in
  0|1) ;;
  *) echo "ERROR: NO_DIFF must be 0 or 1, got '$no_diff'" >&2; exit 64 ;;
esac
hostif=${DIFFTEST_HOSTIF:-XDMA}
if [[ $platform == V1 && $no_diff == 0 && $hostif == XDMA ]]; then
  echo "ERROR: UVHS_PLATFORM=V1 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1" >&2
  exit 64
fi
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

require_file() {
  [[ -s $1 ]] || {
    echo "ERROR: required UVHS IP file is missing or empty: $1" >&2
    exit 1
  }
}

require_stub_port() {
  local stub=$1
  local pattern=$2
  local description=$3
  grep -Eq "$pattern" "$stub" || {
    echo "ERROR: generated IP stub has the wrong $description: $stub" >&2
    exit 1
  }
}

generalbus_stub_is_64() {
  grep -Eq 'output[[:space:]]+\[63:0\][[:space:]]*dut_axi_wdata' "$1" &&
    grep -Eq 'input[[:space:]]+\[63:0\][[:space:]]*dut_axi_rdata' "$1"
}

generalbus_stub_is_256() {
  grep -Eq 'output[[:space:]]+\[255:0\][[:space:]]*dut_axi_wdata' "$1" &&
    grep -Eq 'input[[:space:]]+\[255:0\][[:space:]]*dut_axi_rdata' "$1"
}

generalbd_stub_is_256() {
  grep -Eq 'input[[:space:]]+\[255:0\][[:space:]]*gbd_sysbus_i' "$1"
}

sanitize_generalbus_generator() {
  local generator=$1
  sed -i '/os[.]popen.*f_dcp_in.*f_dcp_out/c\    shutil.copy2(f_dcp_in, f_dcp_out)' \
    "$generator"
  sed -i 's|#!/bin/tcsh -f|#!/usr/bin/env bash|; s|#!/bin/tcsh|#!/usr/bin/env bash|' "$generator"
  grep -Fq 'shutil.copy2(f_dcp_in, f_dcp_out)' "$generator"
  grep -Fq '#!/usr/bin/env bash' "$generator"
}

generate_generalbus_v1() {
  local data_width=$1
  local gbus_source=$UV_ROOT/platform/V1/Prototype/ips/gbus
  local gbus_gen=$work_dir/ip-gen/generalbus_v1_${data_width}
  local gbus_release=$gbus_gen/uvw_general_bus
  local width_check=generalbus_stub_is_${data_width}

  require_file "$gbus_source/gen_general_bus_ip.py"
  require_file "$gbus_source/uvw_general_bus.json"
  if [[ $force == 1 || ! -s $gbus_release/uvw_general_bus.dcp ||
        ! -s $gbus_release/uvw_general_bus_Stub.v ]] ||
      ! "$width_check" "$gbus_release/uvw_general_bus_Stub.v"; then
    rm -rf "$gbus_gen"
    mkdir -p "$gbus_gen"
    cp -a "$gbus_source" "$gbus_gen/ip-src"
    local generator=$gbus_gen/ip-src/gen_general_bus_ip.py
    sanitize_generalbus_generator "$generator"
    local json=$gbus_gen/uvw_general_bus.json
    python3 - "$gbus_source/uvw_general_bus.json" "$json" "$gbus_gen/ip-src" "$data_width" <<'PY'
import json, pathlib, sys
src, dst, ip_loc = map(pathlib.Path, sys.argv[1:4])
dw = sys.argv[4]
data = json.loads(src.read_text())
data["PLATFORM_PART"] = "xcvp1902-vsva6865-2MP-e-S"
data["IP_LOCATION"] = str(ip_loc)
data["PRJ_LOCATION"] = "./"
data["AXI_VER"] = "3"
data["NUM_PORT"] = "1"
data["ADDR_WIDTH"] = "28"
data["ID_WIDTH"] = "8"
data["DATA_WIDTH"] = str(dw)
dst.write_text(json.dumps(data, indent=2) + "\n")
PY
    (cd "$gbus_gen" && PATH="$UV_XILINX_VIVADO/bin:$PATH" \
      python3 "$generator" -j "$json")
  fi
  require_file "$gbus_release/uvw_general_bus.dcp"
  require_file "$gbus_release/uvw_general_bus_Stub.v"
  "$width_check" "$gbus_release/uvw_general_bus_Stub.v"
  require_stub_port "$gbus_release/uvw_general_bus_Stub.v" \
    'output[[:space:]]+\[31:0\][[:space:]]*dut_axi_awaddr' \
    'V1 generalBus AXI address width; expected 32 bits'
  require_stub_port "$gbus_release/uvw_general_bus_Stub.v" \
    'output[[:space:]]+\[3:0\][[:space:]]*dut_axi_awlen' \
    'V1 generalBus AXI3 len width; expected 4 bits'
  rm -rf "$work_dir/rtl/soc/uvw_general_bus"
  mkdir -p "$work_dir/rtl/soc" "$work_dir/rtl/stubs"
  cp -a "$gbus_release" "$work_dir/rtl/soc/uvw_general_bus"
  cp -f "$gbus_release/uvw_general_bus_Stub.v" \
    "$work_dir/rtl/soc/uvw_general_bus/uvw_general_bus_Stub.v"
  cp -f "$gbus_release/uvw_general_bus_Stub.v" "$work_dir/rtl/stubs/uvw_general_bus.v"
  echo "INFO: prepared ${data_width}-bit V1 UVHS generalBus DCP"
}

prepare_generalbd_v1() {
  # Synthesize the handshake generalBD RTL for VP1902 using xpm_memory_tdpram
  # and wrap it with V1 targetPlatform metadata so uvhs_gbus_host_wrapper.sv
  # and fpga-gbus-relay stay identical across U2.2 (VU19P) and V1 (VP1902).
  local u2_gbd=$UV_ROOT/platform/U2.2/Prototype/ips/gbd/generalBD
  local v1_prepare_ip_py=$UV_ROOT/platform/V1/Prototype/ips/gbd/prepare_ip.py
  local gbd_gen=$work_dir/ip-gen/generalbd_v1
  local gbd_release=$gbd_gen/generalBD

  require_file "$u2_gbd/rtl/generalBD.v"
  require_file "$u2_gbd/rtl/sys_bram_ctrl.v"
  require_file "$u2_gbd/rtl/dut_bram_ctrl.v"
  require_file "$u2_gbd/rtl/tick_cnt.v"
  require_file "$u2_gbd/script/generalBD.json"
  require_file "$v1_prepare_ip_py"

  if [[ $force == 1 || ! -s $gbd_release/generalBD.dcp ||
        ! -s $gbd_release/generalBD_stub.vp ||
        ! -s $gbd_release/generalBD_Resource.txt ]] ||
      ! generalbd_stub_is_256 "$gbd_release/generalBD_stub.vp"; then
    rm -rf "$gbd_gen"
    mkdir -p "$gbd_gen/output"
    cat >"$gbd_gen/dual_port_ram.v" <<'VERILOG'
module dual_port_ram (
    input  wire        clka,
    input  wire        ena,
    input  wire [0:0]  wea,
    input  wire [3:0]  addra,
    input  wire [31:0] dina,
    output wire [31:0] douta,
    input  wire        clkb,
    input  wire        enb,
    input  wire [0:0]  web,
    input  wire [3:0]  addrb,
    input  wire [31:0] dinb,
    output wire [31:0] doutb
);
  xpm_memory_tdpram #(
      .ADDR_WIDTH_A       (4),
      .ADDR_WIDTH_B       (4),
      .BYTE_WRITE_WIDTH_A (32),
      .BYTE_WRITE_WIDTH_B (32),
      .CLOCKING_MODE      ("independent_clock"),
      .ECC_MODE           ("no_ecc"),
      .MEMORY_PRIMITIVE   ("block"),
      .MEMORY_SIZE        (512),
      .READ_DATA_WIDTH_A  (32),
      .READ_DATA_WIDTH_B  (32),
      .READ_LATENCY_A     (1),
      .READ_LATENCY_B     (1),
      .WRITE_DATA_WIDTH_A (32),
      .WRITE_DATA_WIDTH_B (32),
      .WRITE_MODE_A       ("write_first"),
      .WRITE_MODE_B       ("no_change")
  ) u_tdpram (
      .clka           (clka),
      .ena            (ena),
      .wea            (wea),
      .addra          (addra),
      .dina           (dina),
      .douta          (douta),
      .rsta           (1'b0),
      .regcea         (1'b1),
      .injectsbiterra (1'b0),
      .injectdbiterra (1'b0),
      .sbiterra       (),
      .dbiterra       (),
      .clkb           (clkb),
      .enb            (enb),
      .web            (web),
      .addrb          (addrb),
      .dinb           (dinb),
      .doutb          (doutb),
      .rstb           (1'b0),
      .regceb         (1'b1),
      .injectsbiterrb (1'b0),
      .injectdbiterrb (1'b0),
      .sbiterrb       (),
      .dbiterrb       (),
      .sleep          (1'b0)
  );
endmodule
VERILOG
    cat >"$gbd_gen/synth_gbd_v1.tcl" <<'TCL'
set rtl_dir [lindex $argv 0]
set out_dir [lindex $argv 1]
set ram_rtl [lindex $argv 2]

create_project -in_memory -part xcvp1902-vsva6865-2MP-e-S
set_property XPM_LIBRARIES {XPM_MEMORY} [current_project]
read_verilog $ram_rtl
read_verilog [file join $rtl_dir tick_cnt.v]
read_verilog [file join $rtl_dir sys_bram_ctrl.v]
read_verilog [file join $rtl_dir dut_bram_ctrl.v]
read_verilog [file join $rtl_dir generalBD.v]

synth_design -top generalBD -part xcvp1902-vsva6865-2MP-e-S -mode out_of_context -no_iobuf
file mkdir $out_dir
write_checkpoint -force [file join $out_dir generalBD.dcp]
write_verilog -force -mode synth_stub [file join $out_dir generalBD_stub.v]
report_utilization -file [file join $out_dir generalBD_resource.v]
exit
TCL
    "$UV_XILINX_VIVADO/bin/vivado" -mode batch -nojournal -nolog \
      -source "$gbd_gen/synth_gbd_v1.tcl" \
      -tclargs "$u2_gbd/rtl" "$gbd_gen/output" "$gbd_gen/dual_port_ram.v"
    require_file "$gbd_gen/output/generalBD.dcp"
    require_file "$gbd_gen/output/generalBD_stub.v"
    require_file "$gbd_gen/output/generalBD_resource.v"
    python3 - "$u2_gbd/script/generalBD.json" "$gbd_gen" <<'PY'
import json, pathlib, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
data = json.loads(src.read_text())
data["PLATFORM_PART"] = "xcvp1902-vsva6865-2MP-e-S"
data["RESOURCE_FILE"] = str(dst / "output/generalBD_resource.v")
data["STUB_FILE"] = str(dst / "output/generalBD_stub.v")
data["DCP_FILE"] = str(dst / "output/generalBD.dcp")
(dst / "generalBD.json").write_text(json.dumps(data, indent=2) + "\n")
PY
    (cd "$gbd_gen" && python3 "$v1_prepare_ip_py" -j "$gbd_gen/generalBD.json" \
      -p V1 --gbd --nolib)
  fi
  require_file "$gbd_release/generalBD.dcp"
  require_file "$gbd_release/generalBD_stub.vp"
  require_file "$gbd_release/generalBD_Resource.txt"
  require_stub_port "$gbd_release/generalBD_stub.vp" \
    'input[[:space:]]+\[255:0\][[:space:]]*gbd_sysbus_i' \
    'V1 GeneralBD sysbus width; expected 256 bits'
  require_stub_port "$gbd_release/generalBD_stub.vp" \
    'output[[:space:]]+o_wr_en' \
    'V1 GeneralBD handshake interface (o_wr_en)'
  grep -Fq 'targetPlatform:<V1>' "$gbd_release/generalBD_stub.vp" || {
    echo "ERROR: V1 GeneralBD stub missing targetPlatform:<V1>" >&2
    exit 1
  }
  mkdir -p "$work_dir/rtl/soc" "$work_dir/rtl/stubs"
  cp -f "$gbd_release/generalBD.dcp" "$work_dir/rtl/soc/generalBD.dcp"
  cp -f "$gbd_release/generalBD_stub.vp" "$work_dir/rtl/stubs/generalBD.v"
  echo "INFO: prepared V1 handshake GeneralBD DCP for VP1902"
}

prepare_ddr_v1() {
  local ddr_width=$1
  local ddr_v1_source=$UV_ROOT/platform/V1/Prototype/ips/memory/axi2ddr/axi2ddr_noc
  local ddr_gen=$work_dir/ip-gen/ddr_v1_${ddr_width}
  local ddr_release=$ddr_gen/uvw_axi4_to_ddr4
  local last_bit=$((ddr_width - 1))

  require_file "$ddr_v1_source/gen_ddr4_ip.py"
  require_file "$ddr_v1_source/uvw_axi4_to_ddr4.json"
  if [[ $force == 1 || ! -s $ddr_release/uvw_axi4_to_ddr4.dcp ||
        ! -s $ddr_release/uvw_axi4_to_ddr4_Stub.v ]] ||
      ! grep -Eq "input[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_wdata" \
          "$ddr_release/uvw_axi4_to_ddr4_Stub.v"; then
    rm -rf "$ddr_gen"
    mkdir -p "$ddr_gen"
    cp -a "$ddr_v1_source" "$ddr_gen/ip-src"
    # Vendor V1 uvw_axi4_to_ddr4.v unconditionally defines AXI4_*_WIDTH which
    # overrides Vivado -verilog_define; guard them with `ifndef in our copy.
    python3 - "$ddr_gen/ip-src/src/rtl/ddr/uvw_axi4_to_ddr4.v" \
              "$ddr_gen/ip-src/gen_ddr4_ip.py" <<'PY'
import pathlib, re, sys
rtl = pathlib.Path(sys.argv[1])
text = rtl.read_text()
for macro in ("AXI4_ID_WIDTH", "AXI4_ADDR_WIDTH", "AXI4_DATA_WIDTH"):
    text, n = re.subn(
        rf"^`define\s+{macro}\s+(\d+)\r?$",
        rf"`ifndef {macro}\n`define {macro} \1\n`endif",
        text,
        count=1,
        flags=re.M,
    )
    if n != 1:
        raise RuntimeError(f"failed to guard `{macro} in {rtl}")
rtl.write_text(text)

gen_py = pathlib.Path(sys.argv[2])
gtext = gen_py.read_text()
gtext = gtext.replace(
    '#f_runme.write("#!/bin/tcsh\\n");',
    'f_runme.write("#!/usr/bin/env bash\\n");',
)
gen_py.write_text(gtext)
PY
    local json=$ddr_gen/uvw_axi4_to_ddr4.json
    python3 - "$ddr_v1_source/uvw_axi4_to_ddr4.json" "$json" "$ddr_gen/ip-src" "$ddr_width" <<'PY'
import json, pathlib, sys
src, dst, ip_loc = map(pathlib.Path, sys.argv[1:4])
dw = sys.argv[4]
data = json.loads(src.read_text())
data["PLATFORM_PART"] = "xcvp1902-vsva6865-2MP-e-S"
data["IP_LOCATION"] = str(ip_loc)
data["ADDR_WIDTH"] = "34"
data["DATA_WIDTH"] = str(dw)
data["ID_WIDTH"] = "14"
data["WR_OUTSTANDING"] = "4"
data["RD_OUTSTANDING"] = "4"
dst.write_text(json.dumps(data, indent=2) + "\n")
PY
    (cd "$ddr_gen" && PATH="$UV_XILINX_VIVADO/bin:$PATH" \
      python3 "$ddr_gen/ip-src/gen_ddr4_ip.py" -j "$json")
  fi
  require_file "$ddr_release/uvw_axi4_to_ddr4.dcp"
  require_file "$ddr_release/uvw_axi4_to_ddr4_Stub.v"
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    "input[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_wdata" \
    "V1 DDR AXI write data width; expected $ddr_width bits"
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    "output[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_rdata" \
    "V1 DDR AXI read data width; expected $ddr_width bits"
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    'input[[:space:]]+\[33:0\][[:space:]]*ddr4ip_dut_axi_awaddr' \
    'V1 DDR AXI address width; expected 34 bits'
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    'input[[:space:]]+\[13:0\][[:space:]]*ddr4ip_dut_axi_awid' \
    'V1 DDR AXI ID width; expected 14 bits'
  require_stub_port "$ddr_release/uvw_axi4_to_ddr4_Stub.v" \
    'input[[:space:]]+\[1023:0\][[:space:]]*sysbus_gsbd_i' \
    'V1 DDR NoC sysbus_gsbd width; expected 1024 bits'
  mkdir -p "$work_dir/rtl/soc"
  cp -f "$ddr_release/uvw_axi4_to_ddr4.dcp" "$work_dir/rtl/soc/uvw_axi4_to_ddr4.dcp"
  cp -f "$ddr_release/uvw_axi4_to_ddr4_Stub.v" "$work_dir/rtl/soc/uvw_axi4_to_ddr4_Stub.v"
  echo "INFO: V1 axi2ddr_noc uses fixed on-board NoC DDRMC; DDR_ECC=$ddr_ecc is hardware-managed"
  echo "INFO: prepared ${ddr_width}-bit V1 axi2ddr_noc DDR DCP for VP1902"
}

generate_generalbus() {
  local data_width=$1
  local gbus_source=$UV_ROOT/platform/U2.2/Prototype/ips/uvw_gbus.3.1
  local gbus_gen=$work_dir/ip-gen/generalbus_${data_width}
  local gbus_release=$gbus_gen/uvw_general_bus
  local width_check=generalbus_stub_is_${data_width}

  require_file "$gbus_source/gen_generalbus_ip.py"
  require_file "$gbus_source/uvw_axi3_generalbus.json"
  if [[ $force == 1 || ! -s $gbus_release/uvw_general_bus.dcp ||
        ! -s $gbus_release/uvw_general_bus_Stub.v ]] ||
      ! "$width_check" "$gbus_release/uvw_general_bus_Stub.v"; then
    rm -rf "$gbus_gen"
    mkdir -p "$gbus_gen"
    cp -a "$gbus_source" "$gbus_gen/ip-src"
    local generator=$gbus_gen/ip-src/gen_generalbus_ip.py
    sanitize_generalbus_generator "$generator"
    local json=$gbus_gen/uvw_axi3_generalbus.json
    cp -f "$gbus_source/uvw_axi3_generalbus.json" "$json"
    sed -i -E \
      "s|(\"IP_LOCATION\"[[:space:]]*:[[:space:]]*)\"[^\"]*\"|\1\"$gbus_gen/ip-src\"|; \
       s|(\"DATA_WIDTH\"[[:space:]]*:[[:space:]]*)\"[^\"]*\"|\1\"$data_width\"|" "$json"
    (cd "$gbus_gen" && PATH="$UV_XILINX_VIVADO/bin:$PATH" \
      python3 "$generator" -j "$json")
  fi
  require_file "$gbus_release/uvw_general_bus.dcp"
  require_file "$gbus_release/uvw_general_bus_Stub.v"
  "$width_check" "$gbus_release/uvw_general_bus_Stub.v"
  rm -rf "$work_dir/rtl/soc/uvw_general_bus"
  mkdir -p "$work_dir/rtl/soc" "$work_dir/rtl/stubs"
  cp -a "$gbus_release" "$work_dir/rtl/soc/uvw_general_bus"
  cp -f "$gbus_release/uvw_general_bus_Stub.v" \
    "$work_dir/rtl/soc/uvw_general_bus/uvw_general_bus_Stub.v"
  cp -f "$gbus_release/uvw_general_bus_Stub.v" "$work_dir/rtl/stubs/uvw_general_bus.v"
  echo "INFO: prepared ${data_width}-bit UVHS generalBus DCP"
}

prepare_generalbd() {
  local vendor_gbd=$UV_ROOT/platform/U2.2/Prototype/ips/gbd/generalBD
  local vendor_dcp=$vendor_gbd/generalBD.dcp
  local vendor_stub=$vendor_gbd/output/generalBD_stub.v
  local prepare_ip_py=$UV_ROOT/etc/auxtools/prepare_ip/prepare_ip.py
  local gbd_gen=$work_dir/ip-gen/generalbd
  local gbd_release=$gbd_gen/generalBD

  require_file "$vendor_dcp"
  require_file "$prepare_ip_py"
  require_file "$vendor_gbd/script/generalBD.json"
  if [[ $force == 1 || ! -s $gbd_release/generalBD.dcp ||
        ! -s $gbd_release/generalBD_Stub.v ||
        ! -s $gbd_release/generalBD_Resource.txt ]] ||
      ! generalbd_stub_is_256 "$gbd_release/generalBD_Stub.v"; then
    rm -rf "$gbd_gen"
    mkdir -p "$gbd_gen/output"
    local vendor_resource=$vendor_gbd/output/generalBD_resource.v
    if [[ ! -s $vendor_stub || ! -s $vendor_resource ]]; then
      echo "INFO: regenerating GeneralBD synth stub and utilization report from vendor DCP"
      cat >"$gbd_gen/write_stub.tcl" <<'TCL'
set dcp [lindex $argv 0]
set stub [lindex $argv 1]
set resource [lindex $argv 2]
open_checkpoint $dcp
if {$stub ne ""} {
  file mkdir [file dirname $stub]
  write_verilog -force -mode synth_stub $stub
}
if {$resource ne ""} {
  file mkdir [file dirname $resource]
  report_utilization -file $resource
}
close_design
TCL
      local gen_stub=""
      local gen_resource=""
      if [[ ! -s $vendor_stub ]]; then
        gen_stub=$gbd_gen/output/generalBD_stub.v
      else
        cp -f "$vendor_stub" "$gbd_gen/output/generalBD_stub.v"
      fi
      if [[ ! -s $vendor_resource ]]; then
        gen_resource=$gbd_gen/output/generalBD_resource.v
      else
        cp -f "$vendor_resource" "$gbd_gen/output/generalBD_resource.v"
      fi
      "$UV_XILINX_VIVADO/bin/vivado" -mode batch -nojournal -nolog \
        -source "$gbd_gen/write_stub.tcl" \
        -tclargs "$vendor_dcp" "$gen_stub" "$gen_resource"
    else
      cp -f "$vendor_stub" "$gbd_gen/output/generalBD_stub.v"
      cp -f "$vendor_resource" "$gbd_gen/output/generalBD_resource.v"
    fi
    vendor_stub=$gbd_gen/output/generalBD_stub.v
    require_file "$vendor_stub"
    require_file "$gbd_gen/output/generalBD_resource.v"
    cp -f "$vendor_dcp" "$gbd_gen/output/generalBD.dcp"
    python3 - "$vendor_gbd/script/generalBD.json" "$gbd_gen" <<'PY'
import json, pathlib, sys
src, dst = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
data = json.loads(src.read_text())
data["RESOURCE_FILE"] = str(dst / "output/generalBD_resource.v")
data["STUB_FILE"] = str(dst / "output/generalBD_stub.v")
data["DCP_FILE"] = str(dst / "output/generalBD.dcp")
(dst / "generalBD.json").write_text(json.dumps(data, indent=2) + "\n")
PY
    (cd "$gbd_gen" && python3 "$prepare_ip_py" -j "$gbd_gen/generalBD.json" \
      -p U2 --gbd --nolib)
  fi
  require_file "$gbd_release/generalBD.dcp"
  require_file "$gbd_release/generalBD_Stub.v"
  require_file "$gbd_release/generalBD_Resource.txt"
  require_stub_port "$gbd_release/generalBD_Stub.v" \
    'input[[:space:]]+\[255:0\][[:space:]]*gbd_sysbus_i' \
    'GeneralBD sysbus width; expected 256 bits'
  mkdir -p "$work_dir/rtl/soc" "$work_dir/rtl/stubs"
  cp -f "$gbd_release/generalBD.dcp" "$work_dir/rtl/soc/generalBD.dcp"
  cp -f "$gbd_release/generalBD_Stub.v" "$work_dir/rtl/stubs/generalBD.v"
  echo "INFO: prepared UVHS GeneralBD DCP from vendor IP"
}

# Export the Vivado IP owned by this repository.
if [[ $force == 1 ]]; then
  rm -f "$work_dir/rtl/stubs"/*.v \
    "$work_dir/rtl/soc/gbus_clk_wiz.dcp" \
    "$work_dir/rtl/soc/generalBD.dcp" \
    "$work_dir/rtl/device/pcie/xdma_ep.dcp"
fi
vivado=$UV_XILINX_VIVADO/bin/vivado
vivado_args=(
  --origin_dir "$origin_dir" --out_dir "$work_dir"
  --core_dir "$core_dir" --jobs "$jobs"
  --hostif "$hostif"
  --platform "$platform"
  --no_diff "$no_diff"
)
[[ $force != 1 ]] || vivado_args+=(--force)
export VIVADO_HOME=$UV_XILINX_VIVADO XILINX_VIVADO=$UV_XILINX_VIVADO
"$vivado" -mode batch -source "$script_dir/export_vivado_ip.tcl" \
  -tclargs "${vivado_args[@]}"

flash_axi_width=64
if [[ $no_diff == 1 ]]; then
  if [[ $platform == V1 ]]; then
    generate_generalbus_v1 64
  else
    generate_generalbus 64
  fi
elif [[ $hostif == GBUS ]]; then
  flash_axi_width=256
  if [[ $platform == V1 ]]; then
    generate_generalbus_v1 256
    prepare_generalbd_v1
  else
    generate_generalbus 256
    prepare_generalbd
  fi
else
  # XDMA still needs the 64-bit vendor generalBus used by the existing UVHS
  # flash/runtime path. Generate it locally instead of checking in a DCP.
  generate_generalbus 64
fi
flash_last_bit=$((flash_axi_width - 1))
require_stub_port "$work_dir/rtl/stubs/AXI_bridge.v" \
  "input[[:space:]]+\[$flash_last_bit:0\][[:space:]]*UVHS_FLASH_AXI_wdata" \
  "AXI_bridge UVHS_FLASH_AXI write data width; expected $flash_axi_width bits (rerun with UVHS_EXPORT_IP_FORCE=1 if switching host interface)"
require_stub_port "$work_dir/rtl/stubs/AXI_bridge.v" \
  "output[[:space:]]+\[$flash_last_bit:0\][[:space:]]*UVHS_FLASH_AXI_rdata" \
  "AXI_bridge UVHS_FLASH_AXI read data width; expected $flash_axi_width bits (rerun with UVHS_EXPORT_IP_FORCE=1 if switching host interface)"

[[ $ddr_width == 64 || $ddr_width == 256 ]] || {
  echo "ERROR: unsupported UVHS DDR AXI width: $ddr_width" >&2
  exit 1
}
if [[ $platform == V1 ]]; then
  prepare_ddr_v1 "$ddr_width"
  exit 0
fi

# Import the externally generated U2.2 DDR DCP using its canonical work-tree names.
ddr_files=(
  rtl/soc/uvw_axi4_to_ddr4.dcp rtl/soc/uvw_axi4_to_ddr4_Stub.v
  script/uvw_axi4_to_ddr4_pblock.tcl script/custom_parts_ddr4_KSM26SES8_2666.csv
)
for rel in "${ddr_files[@]}"; do
  base=${rel##*/}
  destination=$work_dir/$rel
  source_file=
  for candidate in "$ddr_source/$rel" "$ddr_source/$base"; do
    [[ ! -f $candidate ]] || { source_file=$candidate; break; }
  done
  [[ -n $source_file ]] || source_file=$(find "$ddr_source" -type f -name "$base" -size +0c -print -quit)
  case "$rel" in
    rtl/soc/*) require_file "${source_file:-$ddr_source/$rel}" ;;
  esac
  [[ -z $source_file ]] || { mkdir -p "$(dirname "$destination")"; cp -f "$source_file" "$destination"; }
done
for rel in "${ddr_files[@]:0:3}"; do require_file "$work_dir/$rel"; done
ddr_stub=$work_dir/rtl/soc/uvw_axi4_to_ddr4_Stub.v
if gzip -t "$ddr_stub" 2>/dev/null; then
  gzip -dc "$ddr_stub" >"$ddr_stub.decompressed"
  mv -f "$ddr_stub.decompressed" "$ddr_stub"
fi
last_bit=$((ddr_width - 1))
require_stub_port "$ddr_stub" \
  "input[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_wdata" \
  "DDR AXI write data width; expected $ddr_width bits"
require_stub_port "$ddr_stub" \
  "output[[:space:]]+\[$last_bit:0\][[:space:]]*ddr4ip_dut_axi_rdata" \
  "DDR AXI read data width; expected $ddr_width bits"
echo "INFO: verified UVHS DDR DCP AXI data width: $ddr_width"
python3 "$script_dir/verify_ddr_ip.py" "$ddr_ecc" "$ddr_stub" \
  "$work_dir/rtl/soc/uvw_axi4_to_ddr4.dcp"

ddr_pblock=$work_dir/script/uvw_axi4_to_ddr4_pblock.tcl
carve_src=$script_dir/ddr_pblock_carve.tcl
require_file "$carve_src"
carve_marker="# FPGA_DIFF_DDR_PBLOCK_CARVE"
if ! grep -qF "$carve_marker" "$ddr_pblock"; then
  printf '\n' >>"$ddr_pblock"
  cat "$carve_src" >>"$ddr_pblock"
fi
grep -qF "$carve_marker" "$ddr_pblock" || {
  echo "ERROR: failed to append DDR pblock carve to $ddr_pblock" >&2
  exit 1
}
