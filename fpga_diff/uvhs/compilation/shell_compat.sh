#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 wait-module MODULE_MAKEFILE | patch-makefile FILE | patch-pnr PNR_DIR | patch-signoff SIGNOFF_DIR" >&2
  exit 2
}

patch_makefile() {
  local makefile=$1
  local script_dir
  local pv_compat
  local uv_prefix
  script_dir=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)
  pv_compat=$script_dir/patched_vivado_compat.sh
  uv_prefix='(/[^[:space:]]*/bin/|\$\{?UV_ROOT\}?/bin/|\$\(UV_ROOT\)/bin/|)'

  sed -E -i \
    -e 's/until[[:space:]]+sh[[:space:]]+-c/until bash -c/' \
    -e 's#(bash[[:space:]]+)*(/[^[:space:]]*/bin/|\$\{?UV_ROOT\}?/bin/|\$\(UV_ROOT\)/bin/)patched_vivado#'"$pv_compat"'#g' \
    -e 's#(^|[[:space:]&;@])('"$uv_prefix"'(uv_shell|uvhs2_shell))([[:space:]])#\1bash \2\5#g' \
    -e 's#(^|[[:space:]&;(@])(bash[[:space:]]+)+('"$uv_prefix"'(uv_shell|uvhs2_shell))#\1bash \3#g' \
    "$makefile"
}

patch_signoff_worker() {
  local worker=$1
  local helper=$2
  local marker='# fpga_diff UVHS signoff compatibility'
  local temporary="${worker}.fpga-diff.$$"

  if grep -Fxq "$marker" "$worker"; then
    return
  fi
  if ! awk -v marker="$marker" -v helper="$helper" '
    $0 == "if {[file exists $dumpPath/cstr.tcl]} {" {
      print marker
      print "exec bash {" helper "} patch-signoff $dumpPath"
      inserted++
    }
    { print }
    END { if (inserted != 1) exit 1 }
  ' "$worker" > "$temporary"; then
    rm -f "$temporary"
    echo "ERROR: unsupported generated signoff worker: $worker" >&2
    exit 1
  fi
  chmod --reference="$worker" "$temporary"
  mv "$temporary" "$worker"
}

patch_signoff_constraints() {
  local signoff_dir=$1
  local udc="$signoff_dir/cstr/FPGA_filtered.udc"
  local clock_map="$signoff_dir/cstr.tcl"
  local alias_count
  local ddr_map_count
  local ddr_master_clock
  local identity_map_count
  local master_clock_count
  local reset_count
  local multiplier_count_before
  local multiplier_count_after

  [[ -f $udc && -f $clock_map ]] || {
    echo "ERROR: signoff constraints not found under $signoff_dir" >&2
    exit 1
  }

  alias_count=$(grep -c '^create_generated_clock -name DDR_UI_CLK ' "$udc" || true)
  ddr_map_count=$(grep -oE '\{DDR_UI_CLK [^}]+\}' "$clock_map" | wc -l || true)
  identity_map_count=$(grep -cF '{DDR_UI_CLK DDR_UI_CLK}' "$clock_map" || true)

  ((alias_count <= 1 && ddr_map_count <= 1 && identity_map_count <= 1)) || {
    echo "ERROR: ambiguous DDR signoff clock constraints in $signoff_dir" >&2
    exit 1
  }
  if ((alias_count == 1)); then
    ddr_master_clock=$(sed -nE '
      /^create_generated_clock -name DDR_UI_CLK .*\/ddr4ip_ddr4_user_clk]$/ {
        s/.* -master_clock \[get_clocks ([^]]+)\] \[get_pins .*/\1/p
      }
    ' "$udc")
    [[ $ddr_master_clock =~ ^[[:alnum:]_.:/-]+$ ]] || {
      echo "ERROR: unsupported DDR signoff clock alias in $udc" >&2
      exit 1
    }
    master_clock_count=$(grep -cF \
      "create_generated_clock -name $ddr_master_clock " "$udc" || true)
    ((identity_map_count == 1 && ddr_map_count == 1 &&
      master_clock_count == 1)) || {
      echo "ERROR: DDR signoff clock mapping has no unique MIG MMCM clock" >&2
      exit 1
    }
    sed -i "s/{DDR_UI_CLK DDR_UI_CLK}/{DDR_UI_CLK $ddr_master_clock}/" \
      "$clock_map"
    sed -i '/^create_generated_clock -name DDR_UI_CLK .*\/ddr4ip_ddr4_user_clk]$/d' \
      "$udc"
    grep -Fq "{DDR_UI_CLK $ddr_master_clock}" "$clock_map" || {
      echo "ERROR: failed to map DDR signoff clock to $ddr_master_clock" >&2
      exit 1
    }
  fi

  reset_count=$(awk '
    /^set_multicycle_path / && / -reset_path / { count++ }
    END { print count + 0 }
  ' "$udc")
  multiplier_count_before=$(grep -c ' -path_multiplier ' "$udc" || true)
  if ((reset_count > 0)); then
    sed -E -i '
      /^set_multicycle_path .* -reset_path .* [0-9]+$/ {
        s/ -reset_path//
        s/ ([0-9]+)$/ -path_multiplier \1/
      }
    ' "$udc"
  fi
  multiplier_count_after=$(grep -c ' -path_multiplier ' "$udc" || true)

  ! grep -q '^create_generated_clock -name DDR_UI_CLK ' "$udc" || {
    echo "ERROR: failed to remove DDR signoff clock alias" >&2
    exit 1
  }
  ! grep -q '^set_multicycle_path .* -reset_path ' "$udc" || {
    echo "ERROR: failed to translate Vivado reset-path constraints" >&2
    exit 1
  }
  ((multiplier_count_after == multiplier_count_before + reset_count)) || {
    echo "ERROR: incomplete multicycle-path translation in $udc" >&2
    exit 1
  }
  echo "INFO: normalized UVHS signoff constraints: DDR aliases=$alias_count, reset paths=$reset_count"
}

wait_for_module_makefile() {
  local module_makefile=$1

  for ((attempt = 0; attempt < 12000; attempt++)); do
    if [[ -f $module_makefile ]]; then
      patch_makefile "$module_makefile"
      grep -Eq 'bash[[:space:]]+([^[:space:]]*/)?(uv_shell|uvhs2_shell)[[:space:]]' \
        "$module_makefile" || {
          echo "ERROR: failed to select Bash for $module_makefile" >&2
          exit 1
        }
      echo "INFO: selected Bash for UVHS frontend workers: $module_makefile"
      return
    fi
    sleep 0.05
  done
  echo "ERROR: timed out waiting for $module_makefile" >&2
  exit 1
}

patch_pnr_scripts() {
  local pnr_dir=$1
  local helper
  local wrapper_count=0
  local makefile_count=0
  local worker_count=0

  helper=$(realpath "$0")

  [[ -d $pnr_dir ]] || {
    echo "ERROR: PnR script directory not found: $pnr_dir" >&2
    exit 1
  }
  while IFS= read -r -d '' wrapper; do
    sed -i '1s|^#!/bin/sh$|#!/bin/bash|' "$wrapper"
    patch_makefile "$wrapper"
    head -n 1 "$wrapper" | grep -Fxq '#!/bin/bash' || {
      echo "ERROR: unsupported generated wrapper shell: $wrapper" >&2
      exit 1
    }
    chmod 755 "$wrapper"
    ((wrapper_count += 1))
  done < <(find "$pnr_dir" -type f -name uv_vivado_wrapper.sh -print0)
  while IFS= read -r -d '' makefile; do
    patch_makefile "$makefile"
    ((makefile_count += 1))
  done < <(find "$pnr_dir" -type f -name Makefile -print0)
  while IFS= read -r -d '' worker; do
    patch_signoff_worker "$worker" "$helper"
    ((worker_count += 1))
  done < <(find "$pnr_dir" -type f -name signoff_worker.tcl -print0)

  ((wrapper_count > 0)) || {
    echo "ERROR: no generated Vivado wrapper found under $pnr_dir" >&2
    exit 1
  }
  ((makefile_count > 0)) || {
    echo "ERROR: no generated PnR Makefile found under $pnr_dir" >&2
    exit 1
  }
  ((worker_count > 0)) || {
    echo "ERROR: no generated signoff worker found under $pnr_dir" >&2
    exit 1
  }
  echo "INFO: selected Bash in $wrapper_count wrappers and $makefile_count PnR Makefiles; patched $worker_count signoff workers"

  # Opt-in PnR acceleration knobs; skipped entirely when unset (zero default-path side effects).
  local knob_args=()
  [[ -n "${UVHS_PNR_MAX_THREADS:-}" ]] && knob_args+=(--max-threads "$UVHS_PNR_MAX_THREADS")
  [[ -n "${UVHS_PNR_BIT_THREADS:-}" ]] && knob_args+=(--bit-threads "$UVHS_PNR_BIT_THREADS")
  [[ "${UVHS_PNR_DUMP_PRE_WR_BIT:-0}" == "1" ]] && knob_args+=(--dump-pre-wr-bit)
  [[ "${UVHS_PNR_SKIP_UTIL:-0}" == "1" ]] && knob_args+=(--skip-util)
  [[ "${UVHS_PNR_SKIP_POSTBITSTREAM:-0}" == "1" ]] && knob_args+=(--skip-post-bitstream-tcl)
  [[ "${UVHS_PNR_FAST_ITER:-0}" == "1" ]] && knob_args+=(--fast-iter)
  if [[ -n "${UVHS_PNR_INCR_DCP:-}" ]]; then
    knob_args+=(--incr-dcp "$UVHS_PNR_INCR_DCP")
    [[ -n "${UVHS_PNR_INCR_MODE:-}" ]] && knob_args+=(--incr-mode "$UVHS_PNR_INCR_MODE")
    [[ -n "${UVHS_PNR_INCR_FPGA:-}" ]] && knob_args+=(--incr-fpga "$UVHS_PNR_INCR_FPGA")
    [[ -n "${UVHS_PNR_INCR_SHA256:-}" ]] && knob_args+=(--incr-sha256 "$UVHS_PNR_INCR_SHA256")
  fi
  if (( ${#knob_args[@]} > 0 )); then
    local script_dir
    script_dir=$(dirname -- "$helper")
    python3 "$script_dir/patch_pnr_knobs.py" --pnr-dir "$pnr_dir" "${knob_args[@]}"
  fi
}

[[ $# -eq 2 ]] || usage
case $1 in
  wait-module) wait_for_module_makefile "$2" ;;
  patch-makefile) patch_makefile "$2" ;;
  patch-pnr) patch_pnr_scripts "$2" ;;
  patch-signoff) patch_signoff_constraints "$2" ;;
  *) usage ;;
esac
