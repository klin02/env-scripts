UVHS_ROOT_DIR := $(abspath $(dir $(lastword $(MAKEFILE_LIST)))/..)
UVHS_COMPILATION_DIR := $(UVHS_ROOT_DIR)/uvhs/compilation
UVHS_RUNTIME_DIR := $(UVHS_ROOT_DIR)/uvhs/runtime

UVHS_PLATFORM ?= U2.2
UVHS_V1_GLOBAL_CLOCKS ?= 14 15 16 17
UVHS_EMPTY :=
UVHS_SPACE := $(UVHS_EMPTY) $(UVHS_EMPTY)
UVHS_COMMA := ,
UVHS_TEMPLATE_DIR ?=
UVHS_UVW_AXI4_TO_DDR4_SRC ?=
DDR_ECC ?= 1
# KMH is the XiangShan target; keep the larger CPU profile enabled by default.
# NO_DIFF builds omit io_host_ila_trigger, so disable the default probe script.
UVHS_PROBE_TCL ?= $(if $(filter 1,$(NO_DIFF)),,$(if $(filter kmh xiangshan,$(CPU)),$(UVHS_COMPILATION_DIR)/probe_kmh.tcl,$(UVHS_COMPILATION_DIR)/probe_ila.tcl))
UVHS_PROBE_PATH := $(if $(strip $(UVHS_PROBE_TCL)),$(abspath $(UVHS_PROBE_TCL)),)
UVHS_DDR_AXI_WIDTH := $(if $(filter nutshell boom,$(CPU)),64,256)
UVHS_WORK_DIR := $(abspath $(ENV_SCRIPTS_HOME)/$(PRJ_NAME))
UVHS_FILELIST := $(UVHS_WORK_DIR)/rtl/filelist.f

UVHS_EXPORT_IP_FORCE ?= 0
UVHS_EXPORT_IP_JOBS := $(if $(strip $(VIVADO_JOBS)),$(VIVADO_JOBS),8)
UVHS_KEEP_FPGAS ?= $(if $(filter V1,$(UVHS_PLATFORM)),b0.f3,b0.f0 b0.f1 b0.f2)
UVHS_RUNTIME_TO ?= $(if $(filter V1,$(UVHS_PLATFORM)),$(subst $(UVHS_SPACE),$(UVHS_COMMA),$(strip $(UVHS_KEEP_FPGAS))),)
UVHS_CPU_FREQ_HZ ?=
UVHS_SHELL_BIN := $(if $(filter V1,$(UVHS_PLATFORM)),uvhs2_shell,uv_shell)
UVHS_RT_SHELL_ARGS := $(if $(filter V1,$(UVHS_PLATFORM)),-t runtime -device V1 -work,-rt_shell -workdir)
UVHS_LUT_FILL_RATE ?= $(if $(filter kmh,$(CPU)),70,)
UVHS_LUT6_FILL_RATE ?= $(if $(filter kmh,$(CPU)),35,)
# Opt-in PnR acceleration knobs (all empty/0 by default -> zero default-path change).
UVHS_PNR_MAX_THREADS ?=
UVHS_PNR_MAX_PROCESSES ?=
UVHS_PNR_STRATEGY ?=
UVHS_PNR_FPGAS ?=
UVHS_PNR_BIT_THREADS ?=
UVHS_PNR_DUMP_PRE_WR_BIT ?= 0
UVHS_PNR_SKIP_UTIL ?= 0
UVHS_PNR_SKIP_POSTBITSTREAM ?= 0
UVHS_PNR_FAST_ITER ?= 0
UVHS_PNR_INCR_DCP ?=
UVHS_PNR_INCR_DCP_PATH := $(if $(strip $(UVHS_PNR_INCR_DCP)),$(abspath $(UVHS_PNR_INCR_DCP)),)
UVHS_PNR_INCR_MODE ?=
UVHS_PNR_INCR_FPGA ?=
UVHS_PNR_INCR_SHA256 ?=

UVHS_DDR_RTL_INST := fpga_top_debug.core_def.U_UVHS_UVW_AXI4_TO_DDR4
UVHS_RUNTIME_LIB_DIR := $(UVHS_WORK_DIR)/.uvhs-runtime-lib
UVHS_COMPAT_BIN := $(UVHS_WORK_DIR)/.uvhs-compat-bin
UVHS_RUNTIME_DB := $(UVHS_WORK_DIR)/hw.dat
UVHS_RUNTIME_WORK_DIR := $(UVHS_WORK_DIR)/runtime-work
UVHS_RUNTIME_COMMAND_FILE := $(UVHS_RUNTIME_WORK_DIR)/command.tcl
UVHS_RUNTIME_PID_FILE := $(UVHS_RUNTIME_WORK_DIR)/uv_shell.pid
UVHS_RUNTIME_READY_FILE := $(UVHS_RUNTIME_WORK_DIR)/uv_shell.ready
UVHS_RUNTIME_LOG := $(UVHS_RUNTIME_WORK_DIR)/uv_shell.log
UVHS_RUNTIME_TIMEOUT ?= 600
# Leave empty by default so runtime_server.tcl reads hw.dat/fpga_diff_flash_fpga;
# set explicitly only to override the recorded Flash generalBus endpoint.
UVHS_FLASH_FPGA ?=
UVHS_FLASH_INSTANCE ?=
# Derive clk8_p from the sign-off clk5_p runtime frequency.
UVHS_TMCLK_CPU_RATIO ?= 50

UVHS_ILA_TIMEOUT ?= 60
UVHS_ILA_DEPTH ?= 1000000
UVHS_ILA_POSITION ?= 0
UVHS_ILA_CLOCK ?= clk5_p
UVHS_ILA_TRIGGER ?= $(UVHS_RUNTIME_DIR)/trigger.ini
# uv_shell writes UHD output below its project-local runtime work directory.
UVHS_ILA_OUTPUT_DIR := $(UVHS_RUNTIME_WORK_DIR)/UHD/uvhs_ila
UVHS_ILA_USDB := $(UVHS_ILA_OUTPUT_DIR)/UvData.usdb
UVHS_ILA_VCD := $(UVHS_ILA_OUTPUT_DIR)/UvData.vcd

UVHS_TOOL_ENV = \
	PATH="$$UV_ROOT/bin:$$UV_ROOT/lib/venv3.8/bin:$$UV_ROOT/lib/gcc10.3/bin:$$PATH:/sbin:/usr/sbin" \
	MAKEFLAGS="$${MAKEFLAGS:+$$MAKEFLAGS }SHELL=/bin/bash" \
	UVHS_PLATFORM="$(UVHS_PLATFORM)" \
	UVHS_RUNTIME_TO="$(UVHS_RUNTIME_TO)" \
	UVHS_CPU_FREQ_HZ="$(UVHS_CPU_FREQ_HZ)" \
	UVHS_RUNTIME_LIB_DIR="$(UVHS_RUNTIME_LIB_DIR)" \
	UVHS_COMPAT_BIN="$(UVHS_COMPAT_BIN)" \
	UVHS_TMCLK_CPU_RATIO="$(UVHS_TMCLK_CPU_RATIO)" \
	UVHS_FLASH_FPGA="$(UVHS_FLASH_FPGA)" \
	UVHS_FLASH_INSTANCE="$(UVHS_FLASH_INSTANCE)" \
	UVSHELL_EXEC_NAME="$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh"

UVHS_FLOW_ENV = \
	$(UVHS_TOOL_ENV) \
	UVHS_FLOW=1 \
	NO_DIFF="$(NO_DIFF)" \
	UVHS_V1_GLOBAL_CLOCKS="$(UVHS_V1_GLOBAL_CLOCKS)" \
	UVHS_PROBE_TCL="$(UVHS_PROBE_PATH)" \
	XDMA_LINK_WIDTH="$(XDMA_LINK_WIDTH)" \
	DIFFTEST_HOSTIF="$(DIFFTEST_HOSTIF)" \
	DIFFTEST_HOST_DEFINE="$(DIFFTEST_HOST_DEFINE)" \
	UVHS_KEEP_FPGAS="$(UVHS_KEEP_FPGAS)" \
	UVHS_LUT_FILL_RATE="$(UVHS_LUT_FILL_RATE)" \
	UVHS_LUT6_FILL_RATE="$(UVHS_LUT6_FILL_RATE)" \
	UVHS_PNR_MAX_THREADS="$(UVHS_PNR_MAX_THREADS)" \
	UVHS_PNR_MAX_PROCESSES="$(UVHS_PNR_MAX_PROCESSES)" \
	UVHS_PNR_STRATEGY="$(UVHS_PNR_STRATEGY)" \
	UVHS_PNR_FPGAS="$(UVHS_PNR_FPGAS)" \
	UVHS_PNR_BIT_THREADS="$(UVHS_PNR_BIT_THREADS)" \
	UVHS_PNR_DUMP_PRE_WR_BIT="$(UVHS_PNR_DUMP_PRE_WR_BIT)" \
	UVHS_PNR_SKIP_UTIL="$(UVHS_PNR_SKIP_UTIL)" \
	UVHS_PNR_SKIP_POSTBITSTREAM="$(UVHS_PNR_SKIP_POSTBITSTREAM)" \
	UVHS_PNR_FAST_ITER="$(UVHS_PNR_FAST_ITER)" \
	UVHS_PNR_INCR_DCP="$(UVHS_PNR_INCR_DCP_PATH)" \
	UVHS_PNR_INCR_MODE="$(UVHS_PNR_INCR_MODE)" \
	UVHS_PNR_INCR_FPGA="$(UVHS_PNR_INCR_FPGA)" \
	UVHS_PNR_INCR_SHA256="$(UVHS_PNR_INCR_SHA256)"

.PHONY: uvhs uvhs_project uvhs_preflight uvhs_prepare \
	uvhs_frontend uvhs_backend uvhs_clean uvhs_write_bitstream \
	uvhs_halt_soc uvhs_reset_cpu uvhs_write_ddr uvhs_read_ddr uvhs_write_flash \
	uvhs_ila_arm uvhs_ila_upload uvhs_vcd uvhs_ila_clear \
	uvhs_runtime_status uvhs_runtime_stop uvhs_bitstream \
	uvhs_stage_bitstream uvhs_host_env

# Validate host tools and external inputs before starting a multi-hour build.
uvhs_preflight: check_project_name
	@bash -c 'set -euo pipefail; \
		for variable in UV_ROOT UV_XILINX_VIVADO UV_LICENSE; do \
			[[ -n "$${!variable:-}" ]] || { echo "ERROR: $$variable is not set" >&2; exit 1; }; \
		done; \
		[[ -n "$(CPU)" ]] || { echo "ERROR: CPU is not set" >&2; exit 1; }; \
		case "$(UVHS_PLATFORM)" in U2.2|V1) ;; *) echo "ERROR: UVHS_PLATFORM must be U2.2 or V1" >&2; exit 1 ;; esac; \
		if [[ "$(UVHS_PLATFORM)" == "V1" && "$(NO_DIFF)" != "1" && "$(DIFFTEST_HOSTIF)" == "XDMA" ]]; then \
			echo "ERROR: UVHS_PLATFORM=V1 does not support DIFFTEST_HOSTIF=XDMA; use DIFFTEST_HOSTIF=GBUS or NO_DIFF=1" >&2; exit 1; \
		fi; \
		for command in bash python3 gzip ldconfig; do \
			PATH="$$PATH:/sbin:/usr/sbin" command -v "$$command" >/dev/null || { echo "ERROR: command not found: $$command" >&2; exit 1; }; \
		done; \
		for executable in \
			"$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" "$$UV_ROOT/bin/uv_shell_exec" \
			"$$UV_XILINX_VIVADO/bin/vivado" \
			"$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/shell_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/make_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/patched_vivado_compat.sh" \
			"$(UVHS_COMPILATION_DIR)/prepare_ip.sh" \
			"$(UVHS_ROOT_DIR)/tools/update_core_flist.sh"; do \
			[[ -x "$$executable" ]] || { echo "ERROR: executable not found: $$executable" >&2; exit 1; }; \
		done; \
		for file in \
			"$(UVHS_COMPILATION_DIR)/vivado_pre_opt.tcl" \
			"$(UVHS_COMPILATION_DIR)/patch_pnr_knobs.py" \
			"$(UVHS_COMPILATION_DIR)/partition.tcl"; do \
			[[ -f "$$file" ]] || { echo "ERROR: file not found: $$file" >&2; exit 1; }; \
		done; \
		[[ -d "$(CORE_DIR)" ]] || { echo "ERROR: directory not found: $(CORE_DIR)" >&2; exit 1; }; \
		if [[ "$(UVHS_PLATFORM)" == "V1" ]]; then \
			[[ -f "$(UVHS_COMPILATION_DIR)/assemble_v1.tcl" ]] || { \
				echo "ERROR: file not found: $(UVHS_COMPILATION_DIR)/assemble_v1.tcl" >&2; exit 1; }; \
		else \
			for file in \
				"$(UVHS_TEMPLATE_DIR)/Makefile" \
				"$(UVHS_TEMPLATE_DIR)/script/1B_4F_HGC_assemble.tcl"; do \
				[[ -f "$$file" ]] || { echo "ERROR: file not found: $$file" >&2; exit 1; }; \
			done; \
			for directory in "$(UVHS_TEMPLATE_DIR)/script" "$(UVHS_UVW_AXI4_TO_DDR4_SRC)"; do \
				[[ -d "$$directory" ]] || { echo "ERROR: directory not found: $$directory" >&2; exit 1; }; \
			done; \
		fi; \
		if [[ -n "$(UVHS_PROBE_PATH)" && ! -f "$(UVHS_PROBE_PATH)" ]]; then \
			echo "ERROR: UVHS probe script not found: $(UVHS_PROBE_PATH)" >&2; exit 1; \
		fi; \
		if [[ -n "$(UVHS_PNR_INCR_DCP_PATH)" && ! -f "$(UVHS_PNR_INCR_DCP_PATH)" ]]; then \
			echo "ERROR: UVHS incremental anchor DCP not found: $(UVHS_PNR_INCR_DCP_PATH)" >&2; exit 1; \
		fi'

uvhs_prepare: uvhs_preflight
	test -n "$(UVHS_WORK_DIR)"
	rm -rf "$(UVHS_WORK_DIR)/script"
	mkdir -p "$(UVHS_WORK_DIR)"
	mkdir -p "$(UVHS_COMPAT_BIN)"
	ln -sfn "$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh" \
		"$(UVHS_COMPAT_BIN)/python"
	ln -sfn "$(UVHS_RUNTIME_DIR)/uv_shell_exec_compat.sh" \
		"$(UVHS_COMPAT_BIN)/python3"
	ln -sfn "$(UVHS_COMPILATION_DIR)/make_compat.sh" \
		"$(UVHS_COMPAT_BIN)/make"
	if [ "$(UVHS_PLATFORM)" != "V1" ]; then \
		cp -a "$(UVHS_TEMPLATE_DIR)/script" "$(UVHS_WORK_DIR)/"; \
		cp -f "$(UVHS_TEMPLATE_DIR)/Makefile" "$(UVHS_WORK_DIR)/Makefile"; \
	else \
		rm -f "$(UVHS_WORK_DIR)/Makefile"; \
	fi
	mkdir -p "$(UVHS_WORK_DIR)/rtl/soc" "$(UVHS_WORK_DIR)/rtl/device/pcie"
	$(UVHS_FLOW_ENV) bash "$(UVHS_COMPILATION_DIR)/prepare_ip.sh" \
		"$(UVHS_ROOT_DIR)" "$(UVHS_WORK_DIR)" "$(CORE_DIR)" \
		"$(UVHS_EXPORT_IP_JOBS)" "$(UVHS_EXPORT_IP_FORCE)" \
		"$(UVHS_UVW_AXI4_TO_DDR4_SRC)" "$(UVHS_DDR_AXI_WIDTH)" "$(DDR_ECC)"

uvhs_project: uvhs_prepare
	UVHS_PLATFORM="$(UVHS_PLATFORM)" NO_DIFF="$(NO_DIFF)" DIFFTEST_HOSTIF="$(DIFFTEST_HOSTIF)" \
		bash "$(UVHS_ROOT_DIR)/tools/update_core_flist.sh" uvhs \
		"$(CORE_DIR)" "$(UVHS_WORK_DIR)" "$(CPU)" "$(UVHS_FILELIST)" \
		-- $(RTL_INCLUDE)

uvhs_frontend: uvhs_project
	bash -c 'set -euo pipefail; cd "$(UVHS_WORK_DIR)"; \
		$(UVHS_FLOW_ENV) \
		bash "$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" -bypass_vivado_version_check \
		-s "$(UVHS_COMPILATION_DIR)/frontend_run.tcl" < /dev/null |& tee frontend_run.log; \
		grep -Fxq UVHS_FRONTEND_SUCCESS frontend_run.log'

# Keep frontend and backend serialized even when the caller enables parallel make.
uvhs: uvhs_frontend
	$(MAKE) uvhs_backend

uvhs_bitstream: uvhs

uvhs_backend:
	bash -c 'set -euo pipefail; cd "$(UVHS_WORK_DIR)"; \
		$(UVHS_FLOW_ENV) \
		bash "$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" -bypass_vivado_version_check \
		-s "$(UVHS_COMPILATION_DIR)/backend_run.tcl" < /dev/null |& tee backend_run.log; \
		grep -Fxq UVHS_BACKEND_SUCCESS backend_run.log'

# The process that downloads the database must retain its runtime ownership.
uvhs_write_bitstream:
	@case "$(UVHS_PLATFORM)" in U2.2|V1) ;; *) echo "ERROR: UVHS_PLATFORM must be U2.2 or V1" >&2; exit 1 ;; esac
	test -d "$(UVHS_RUNTIME_DB)"
	test -f "$(UVHS_RUNTIME_DIR)/runtime_server.tcl"
	test -x "$(UVHS_RUNTIME_DIR)/runtime_session.sh"
	mkdir -p "$(UVHS_RUNTIME_WORK_DIR)"
	cd "$(UVHS_RUNTIME_WORK_DIR)" && \
	$(UVHS_TOOL_ENV) UVHS_DB_PATH="$(abspath $(UVHS_RUNTIME_DB))" \
	UVHS_RUNTIME_WORK_DIR="$(UVHS_RUNTIME_WORK_DIR)" \
	UVHS_COMMAND_FILE="$(UVHS_RUNTIME_COMMAND_FILE)" \
	UVHS_RUNTIME_READY_FILE="$(UVHS_RUNTIME_READY_FILE)" \
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" start \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)" \
		"$(UVHS_RUNTIME_LOG)" "$(UVHS_RUNTIME_COMMAND_FILE)" \
		"$(UVHS_RUNTIME_TIMEOUT)" \
		bash "$$UV_ROOT/bin/$(UVHS_SHELL_BIN)" $(UVHS_RT_SHELL_ARGS) \
		"$(UVHS_RUNTIME_WORK_DIR)" \
		-script "$(UVHS_RUNTIME_DIR)/runtime_server.tcl"

uvhs_runtime_status:
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" check \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)"
	@echo "UVHS_RUNTIME_LOG=$(UVHS_RUNTIME_LOG)"

define uvhs_runtime_command
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" check \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)"
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" enqueue \
		"$(UVHS_RUNTIME_COMMAND_FILE)" "$(UVHS_RUNTIME_TIMEOUT)" $(1)
endef

uvhs_halt_soc:
	$(call uvhs_runtime_command,halt_soc)

uvhs_reset_cpu:
	$(call uvhs_runtime_command,reset_cpu)

uvhs_write_ddr:
	test -f "$(WORKLOAD)"
	$(call uvhs_runtime_command,write_ddr "$(abspath $(WORKLOAD))" "$(UVHS_DDR_RTL_INST)" "$(UVHS_DDR_AXI_WIDTH)")

READ_START ?= 0
READ_END ?= 15
READ_OUT ?= $(UVHS_RUNTIME_WORK_DIR)/ddr_read.hex
uvhs_read_ddr:
	$(call uvhs_runtime_command,read_ddr "$(UVHS_DDR_RTL_INST)" "$(READ_START)" "$(READ_END)" "$(abspath $(READ_OUT))")

uvhs_write_flash:
	test -f "$(WORKLOAD)"
	$(call uvhs_runtime_command,write_flash "$(abspath $(WORKLOAD))" 0x0 0x8000 "$(UVHS_FLASH_INSTANCE)")

uvhs_stage_bitstream:
	@test -n "$(FPGA_BIT_ARTIFACT_DIR)" && test "$(FPGA_BIT_ARTIFACT_DIR)" != "/" || { \
		echo "ERROR: please set a safe FPGA_BIT_ARTIFACT_DIR=..." >&2; exit 2; \
	}
	@test -d "$(UVHS_RUNTIME_DB)"
	@mkdir -p "$(FPGA_BIT_ARTIFACT_DIR)/runtime"
	@test ! -e "$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)" || { \
		echo "ERROR: runtime artifact already exists; clean the bit archive first" >&2; exit 2; \
	}
	@mkdir -p "$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)"
	@cp -a --reflink=auto "$(UVHS_RUNTIME_DB)" \
		"$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)/"
	@echo "FPGA_RUNTIME_ARTIFACT=$(FPGA_BIT_ARTIFACT_DIR)/runtime/$(PRJ_NAME)"
	@echo "FPGA_RUNTIME_DEST=env-scripts/fpga_diff/$(PRJ_NAME)"

uvhs_ila_arm:
	test -f "$(UVHS_ILA_TRIGGER)"
	$(call uvhs_runtime_command,ila_arm \
		"$(abspath $(UVHS_ILA_TRIGGER))" "$(UVHS_ILA_POSITION)" \
		"$(UVHS_ILA_CLOCK)")

uvhs_ila_upload:
	$(call uvhs_runtime_command,ila_upload uvhs_ila \
		"$(UVHS_ILA_TIMEOUT)" "$(UVHS_ILA_DEPTH)" \
		"$(UVHS_ILA_CLOCK)")
	test -s "$(UVHS_ILA_USDB)"
	$(MAKE) uvhs_vcd
	@echo "UVHS_ILA_USDB=$(UVHS_ILA_USDB)"

# Print sourceable ILA/DDR hooks, then optionally establish the UART bridge.
uvhs_host_env:
	@FPGA_RUNTIME="$(FPGA_RUNTIME)" \
		REMOTE_ENV="$(REMOTE_ENV)" CPU="$(CPU)" SUFFIX="$(SUFFIX)" \
		WORKLOAD="$(WORKLOAD)" \
		UVHS_ILA_TRIGGER="$(UVHS_ILA_TRIGGER)" \
		UVHS_ILA_POSITION="$(UVHS_ILA_POSITION)" \
		UVHS_ILA_CLOCK="$(UVHS_ILA_CLOCK)" \
		UVHS_ILA_TIMEOUT="$(UVHS_ILA_TIMEOUT)" \
		UVHS_ILA_DEPTH="$(UVHS_ILA_DEPTH)" \
		bash "$(UVHS_RUNTIME_DIR)/ila_host_env.sh"
	@if [ "$(BIND_UART)" = 1 ]; then \
		FPGA_RUNTIME="$(FPGA_RUNTIME)" REMOTE_ENV="$(REMOTE_ENV)" \
			bash "$(UVHS_RUNTIME_DIR)/bind_uart.sh"; \
	fi

uvhs_vcd:
	test -s "$(UVHS_ILA_USDB)"
	rm -f "$(UVHS_ILA_VCD)"
	@bash -c 'set -euo pipefail; \
		usdb2vcd=""; \
		for cand in "$$UV_ROOT/uvd/bin/usdb2vcd" "$$UV_ROOT/uvd/uvs/bin/usdb2vcd"; do \
			if [[ -x "$$cand" ]]; then usdb2vcd="$$cand"; break; fi; \
		done; \
		[[ -n "$$usdb2vcd" ]] || { echo "ERROR: usdb2vcd not found under $$UV_ROOT/uvd" >&2; exit 1; }; \
		$(UVHS_TOOL_ENV) "$$usdb2vcd" -i "$(UVHS_ILA_USDB)" -o "$(UVHS_ILA_VCD)"'
	test -s "$(UVHS_ILA_VCD)"
	@echo "UVHS_ILA_VCD=$(UVHS_ILA_VCD)"

uvhs_ila_clear:
	$(call uvhs_runtime_command,ila_clear)

uvhs_runtime_stop:
	$(call uvhs_runtime_command,stop)
	bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" wait \
		"$(UVHS_RUNTIME_PID_FILE)" "$(UVHS_RUNTIME_READY_FILE)" \
		"$(UVHS_RUNTIME_COMMAND_FILE)" "$(UVHS_RUNTIME_TIMEOUT)"

uvhs_clean: check_project_name
	@! bash "$(UVHS_RUNTIME_DIR)/runtime_session.sh" check \
		"$(UVHS_RUNTIME_PID_FILE)" >/dev/null 2>&1 || \
		{ echo "ERROR: stop the UVHS runtime before cleaning" >&2; exit 1; }
	test -n "$(UVHS_WORK_DIR)"
	rm -rf "$(UVHS_WORK_DIR)"
