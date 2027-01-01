#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: build_uvhs.sh [--check-only]

Environment variables:
  DESIGN                nutshell | xiangshan | xs-v2 | xs-v3 | boom (default: nutshell)
  CPU                   nutshell | kmh | boom (default: derived from DESIGN)
  DESIGN_DIR            Path to checked-out design repo (required)
  ENV_SCRIPTS_DIR       Path to env-scripts repo (default: inferred from script path)
  BOARD_SLOT            UVHS target slot (default: b0.f3; b0.f2 allowed; b0.f0/b0.f1/b1.f0/b1.f1 hard-refused)
  UVHS_V1_GLOBAL_CLOCKS Space-separated global clocks (default: "14 15 16 17" for b0.f3; override e.g. "18 19 20 21" for b0.f2)
  FORCE_BUILD           0 | 1 (default: 0)
  WORK_ROOT             Local NVMe build root (default: /var/tmp/uvhs-ci-work)
  ANCHOR_ROOT           Persistent star-topology incremental anchor root (default: $WORK_ROOT/anchors)
  UVHS_PNR_DISABLE_ACCEL Set 1 to run baseline unaccelerated UVHS PnR (default: 0)
  UVHS_PLATFORM         UVHS platform (default: V1; VP1902 disables incr/dump by default due to Vivado Rubik limit)
  UVHS_PNR_INCR_ENABLE  0 | 1 enable incremental anchor resolve/promote (default: 0 on V1/VP1902, 1 otherwise)
  UVHS_PNR_MAX_THREADS  Vivado PnR thread count (default: 8)
  UVHS_PNR_BIT_THREADS  write_device_image/report_drc thread count (default: 8)
  UVHS_PNR_SKIP_UTIL    0 | 1 skip report_utilization -packthru (default: 1)
  UVHS_PNR_DUMP_PRE_WR_BIT 0 | 1 dump pnr_pre_wr_bit.dcp (default: 0 on V1/VP1902, 1 otherwise)
  UVHS_PNR_STRATEGY     Optional override (default: uv_high_fanout_explore for nutshell/boom, uv_placer_balance_slrs for xiangshan/xs-*)
  UVHS_PNR_INCR_MODE    Optional override (default: RuntimeOptimized for nutshell/boom, TimingClosure for xiangshan/xs-*)
  ARTIFACT_REMOTE       Remote SSH host:root (default: hejian-1902:/rd_scratch/uvhs-ci)
  NFS_BUNDLE_ROOT       Shared NFS compact bundle root (default: /nfs/home/youkunlin/uvhs-ci/bundles)
  VIVADO_JOBS           Vivado parallel jobs (default: 8)
  NUTSHELL_CORE         inorder | ooo | embedded (default: inorder)
  NUTSHELL_MILL_ARGS    Extra mill args (default: "--difftest-config ESBIFDU")
  NEMU_SO               Optional override path for riscv64-nemu-interpreter-so
  KEEP_SUCCESS          Number of unpinned bundles to retain (default: 5)
  KEEP_FAIL_PIN         Number of .pin failure bundles to retain (default: 3)
  BUNDLE_ID             Optional explicit bundle ID
  SSH_CONTROL_PATH      Local SSH ControlPath (default: /tmp/ssh-cm-%u-%r@%h:%p)
EOF
  exit 2
}

CHECK_ONLY=0
while (( $# )); do
  case "$1" in
    --check-only) CHECK_ONLY=1 ;;
    -h|--help) usage ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage ;;
  esac
  shift
done

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ENV_SCRIPTS_DIR=${ENV_SCRIPTS_DIR:-$(cd -- "$SCRIPT_DIR/../.." && pwd)}
DESIGN=${DESIGN:-nutshell}
case "$DESIGN" in
  nutshell)
    DEFAULT_CPU=nutshell
    DEFAULT_PNR_STRATEGY=uv_high_fanout_explore
    DEFAULT_INCR_MODE=RuntimeOptimized
    ;;
  boom)
    DEFAULT_CPU=boom
    DEFAULT_PNR_STRATEGY=uv_high_fanout_explore
    DEFAULT_INCR_MODE=RuntimeOptimized
    ;;
  xiangshan|xs-v2|xs-v3)
    DEFAULT_CPU=kmh
    DEFAULT_PNR_STRATEGY=uv_placer_balance_slrs
    DEFAULT_INCR_MODE=TimingClosure
    ;;
  *) echo "ERROR: unsupported DESIGN=$DESIGN (expected nutshell, xiangshan, xs-v2, xs-v3, or boom)" >&2; exit 2 ;;
esac
CPU=${CPU:-$DEFAULT_CPU}
DESIGN_DIR=${DESIGN_DIR:?DESIGN_DIR is required}
BOARD_SLOT=$(printf '%s' "${BOARD_SLOT:-b0.f3}" | tr '[:upper:]' '[:lower:]')
if [[ -z "${UVHS_V1_GLOBAL_CLOCKS:-}" ]]; then
  case "$BOARD_SLOT" in
    b0.f2) UVHS_V1_GLOBAL_CLOCKS="18 19 20 21" ;; # disjoint HDIO LVDS_25 group; verify b0.f1 before first run
    *)     UVHS_V1_GLOBAL_CLOCKS="14 15 16 17" ;;
  esac
fi
FORCE_BUILD=${FORCE_BUILD:-0}
WORK_ROOT=${WORK_ROOT:-/var/tmp/uvhs-ci-work}
ANCHOR_ROOT=${ANCHOR_ROOT:-"$WORK_ROOT/anchors"}
UVHS_PLATFORM=${UVHS_PLATFORM:-V1}
UVHS_PNR_DISABLE_ACCEL=${UVHS_PNR_DISABLE_ACCEL:-0}
case "$(printf '%s' "$UVHS_PLATFORM" | tr '[:lower:]' '[:upper:]')" in
  V1|VP1902)
    # Vivado 2024.2 and 2025.2 both disable Incremental Implementation on xcvp1902 (Rubik).
    DEFAULT_INCR_ENABLE=0
    DEFAULT_DUMP_PRE_WR_BIT=0
    ;;
  *)
    DEFAULT_INCR_ENABLE=1
    DEFAULT_DUMP_PRE_WR_BIT=1
    ;;
esac
UVHS_PNR_INCR_ENABLE=${UVHS_PNR_INCR_ENABLE:-$DEFAULT_INCR_ENABLE}
UVHS_PNR_MAX_THREADS=${UVHS_PNR_MAX_THREADS:-8}
UVHS_PNR_BIT_THREADS=${UVHS_PNR_BIT_THREADS:-8}
UVHS_PNR_SKIP_UTIL=${UVHS_PNR_SKIP_UTIL:-1}
UVHS_PNR_DUMP_PRE_WR_BIT=${UVHS_PNR_DUMP_PRE_WR_BIT:-$DEFAULT_DUMP_PRE_WR_BIT}
UVHS_PNR_STRATEGY=${UVHS_PNR_STRATEGY:-$DEFAULT_PNR_STRATEGY}
UVHS_PNR_INCR_MODE=${UVHS_PNR_INCR_MODE:-$DEFAULT_INCR_MODE}
ARTIFACT_REMOTE=${ARTIFACT_REMOTE:-hejian-1902:/rd_scratch/uvhs-ci}
NFS_BUNDLE_ROOT=${NFS_BUNDLE_ROOT:-/nfs/home/youkunlin/uvhs-ci/bundles}
VIVADO_JOBS=${VIVADO_JOBS:-8}
NUTSHELL_CORE=${NUTSHELL_CORE:-inorder}
NUTSHELL_MILL_ARGS=${NUTSHELL_MILL_ARGS:-"--difftest-config ESBIFDU"}
KEEP_SUCCESS=${KEEP_SUCCESS:-5}
KEEP_FAIL_PIN=${KEEP_FAIL_PIN:-3}
SSH_CONTROL_PATH=${SSH_CONTROL_PATH:-/tmp/ssh-cm-%u-%r@%h:%p}

# Hard hardware safety guard for shared VP1902 box.
case "$BOARD_SLOT" in
  b0.f0|b0.f1|b1.f0|b1.f1)
    echo "ERROR: refusing forbidden BOARD_SLOT=$BOARD_SLOT (occupied/protected)" >&2
    exit 3
    ;;
  b0.f3|b0.f2) ;;
  *)
    if [[ "${ALLOW_OTHER_SLOT:-0}" != "1" ]]; then
      echo "ERROR: refusing non-default BOARD_SLOT=$BOARD_SLOT (only b0.f3/b0.f2 permitted without ALLOW_OTHER_SLOT=1)" >&2
      exit 3
    fi
    ;;
esac

REMOTE_HOST=${ARTIFACT_REMOTE%%:*}
REMOTE_ROOT=${ARTIFACT_REMOTE#*:}
if [[ -z "$REMOTE_HOST" || -z "$REMOTE_ROOT" || "$REMOTE_HOST" == "$REMOTE_ROOT" ]]; then
  echo "ERROR: ARTIFACT_REMOTE must be host:/abs/path (got $ARTIFACT_REMOTE)" >&2
  exit 2
fi

SSH_OPTS=(
  -o BatchMode=yes
  -o ConnectTimeout=45
  -o ServerAliveInterval=15
  -o ServerAliveCountMax=4
  -o ControlMaster=auto
  -o ControlPersist=10m
  -o "ControlPath=${SSH_CONTROL_PATH}"
)

DESIGN_SHA=$(git -C "$DESIGN_DIR" rev-parse HEAD)
if [[ -d "$DESIGN_DIR/difftest/.git" || -f "$DESIGN_DIR/difftest/.git" ]]; then
  DIFFTEST_SHA=$(git -C "$DESIGN_DIR/difftest" rev-parse HEAD)
else
  DIFFTEST_SHA="unknown"
fi
ENV_SCRIPTS_SHA=$(git -C "$ENV_SCRIPTS_DIR" rev-parse HEAD)

emit_output() {
  local key=$1 val=$2
  printf '%s=%s\n' "$key" "$val"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$val" >> "$GITHUB_OUTPUT"
  fi
}

LATEST_BUILT="$NFS_BUNDLE_ROOT/$DESIGN/latest-built.json"

if (( CHECK_ONLY )); then
  SHOULD_BUILD=$(python3 - "$LATEST_BUILT" "$DESIGN_SHA" "$DIFFTEST_SHA" "$ENV_SCRIPTS_SHA" "$FORCE_BUILD" <<'PY'
import json, os, sys
path, d_sha, dt_sha, e_sha, force = sys.argv[1:6]
if force == "1":
    print("true")
    sys.exit(0)
if not os.path.isfile(path):
    print("true")
    sys.exit(0)
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    print("true")
    sys.exit(0)
match = (
    data.get("design_sha") == d_sha
    and data.get("difftest_sha") == dt_sha
    and data.get("env_scripts_sha") == e_sha
    and data.get("backend_ok") is True
)
print("false" if match else "true")
PY
)
  emit_output "should_build" "$SHOULD_BUILD"
  emit_output "design_sha" "$DESIGN_SHA"
  emit_output "difftest_sha" "$DIFFTEST_SHA"
  emit_output "env_scripts_sha" "$ENV_SCRIPTS_SHA"
  if [[ "$SHOULD_BUILD" == "false" ]]; then
    echo "INFO: no update (design=$DESIGN_SHA difftest=$DIFFTEST_SHA env_scripts=$ENV_SCRIPTS_SHA); skip build"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      {
        echo "## UVHS Build Check ($DESIGN)"
        echo ""
        echo "- Result: **SKIPPED (no source update)**"
        echo "- Design SHA: \`${DESIGN_SHA:0:12}\`"
        echo "- DiffTest SHA: \`${DIFFTEST_SHA:0:12}\`"
        echo "- env-scripts SHA: \`${ENV_SCRIPTS_SHA:0:12}\`"
        echo "- Latest built metadata: \`$LATEST_BUILT\`"
      } >> "$GITHUB_STEP_SUMMARY"
    fi
  else
    echo "INFO: build required (force=$FORCE_BUILD design=${DESIGN_SHA:0:12} difftest=${DIFFTEST_SHA:0:12} env=${ENV_SCRIPTS_SHA:0:12})"
  fi
  exit 0
fi

# Ensure user-local toolchains (mill, gh) are discoverable on self-hosted runners.
for extra_bin in "$HOME/.local/bin" "/nfs/home/youkunlin/.local/bin" "/nfs/home/youkunlin/.nvm/versions/node/v24.15.0/bin"; do
  if [[ -d "$extra_bin" && ":$PATH:" != *":$extra_bin:"* ]]; then
    export PATH="$extra_bin:$PATH"
  fi
done

# Preflight required environment variables and tools.
for var in UV_ROOT UV_XILINX_VIVADO UV_LICENSE; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: $var is not set" >&2
    exit 1
  fi
done
for cmd in bash python3 git rsync java mill verilator make nm sha256sum; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: required command not found in PATH: $cmd" >&2
    exit 1
  fi
done

TIMESTAMP=$(date -u +%Y%m%dT%H%M%SZ)
BUNDLE_ID=${BUNDLE_ID:-"${DESIGN}-${TIMESTAMP}-${DESIGN_SHA:0:7}-${ENV_SCRIPTS_SHA:0:7}"}
if [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "ERROR: invalid BUNDLE_ID=$BUNDLE_ID" >&2
  exit 2
fi

BUILD_HOST=$(hostname -s)
STARTED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
START_EPOCH=$(date +%s)

STAGE_DIR="$WORK_ROOT/build-$BUNDLE_ID"
LOG_DIR="$WORK_ROOT/logs/$BUNDLE_ID"
mkdir -p "$STAGE_DIR/releases" "$STAGE_DIR/uvhs-out" "$LOG_DIR"
export TMPDIR="${TMPDIR:-/tmp}"

TIME_CMD=()
if [[ -x /usr/bin/time ]]; then
  TIME_CMD=(/usr/bin/time -v -o "$LOG_DIR/time.log")
fi

echo "=== UVHS CI Build: bundle=$BUNDLE_ID design=$DESIGN cpu=$CPU slot=$BOARD_SLOT host=$BUILD_HOST ==="
echo "SHAs: design=$DESIGN_SHA difftest=$DIFFTEST_SHA env_scripts=$ENV_SCRIPTS_SHA"

# Copy design into local NVMe build space if it's not already under WORK_ROOT?
# On GitHub Actions self-hosted runner, GITHUB_WORKSPACE is already on local NVMe (/var/tmp/uvhs-ci-work).
BUILD_DESIGN_DIR="$DESIGN_DIR"

if [[ "$DESIGN" == "nutshell" ]]; then
  echo "--- [1/5] Generate NutShell Verilog (BOARD=fpgadiff CORE=$NUTSHELL_CORE) ---"
  rm -rf "$BUILD_DESIGN_DIR/build/rtl" "$BUILD_DESIGN_DIR/build/generated-src"
  NOOP_HOME="$BUILD_DESIGN_DIR" make -C "$BUILD_DESIGN_DIR" sim-verilog \
    BOARD=fpgadiff CORE="$NUTSHELL_CORE" \
    MILL_ARGS="$NUTSHELL_MILL_ARGS" \
    2>&1 | tee "$LOG_DIR/01-verilog.log"

  echo "--- [2/5] Generate fpga-release ---"
  RELEASE_SUFFIX="ci-${BUNDLE_ID}"
  make -C "$BUILD_DESIGN_DIR/difftest" \
    NOOP_HOME="$BUILD_DESIGN_DIR" \
    RELEASE_DIR="$STAGE_DIR/releases" \
    RELEASE_SUFFIX="$RELEASE_SUFFIX" \
    fpga-release \
    2>&1 | tee "$LOG_DIR/02-release.log"

  RELEASE_TAR=$(ls -1t "$STAGE_DIR/releases"/*"${RELEASE_SUFFIX}".tar.gz | head -n 1)
  [[ -f "$RELEASE_TAR" ]] || { echo "ERROR: fpga-release tarball not found" >&2; exit 1; }
  RELEASE_NAME=$(basename "$RELEASE_TAR" .tar.gz)
  RELEASE_HOME="$STAGE_DIR/releases/$RELEASE_NAME"
  mkdir -p "$STAGE_DIR/releases"
  tar -xzf "$RELEASE_TAR" -C "$STAGE_DIR/releases"
  # Remove the duplicate in-tree release directory created by release.sh
  rm -rf "$BUILD_DESIGN_DIR/$RELEASE_NAME"
  [[ -d "$RELEASE_HOME/build/rtl" ]] || { echo "ERROR: unpacked release RTL missing: $RELEASE_HOME/build/rtl" >&2; exit 1; }

  # NutShell `make sim-verilog` omits the AXI4 port-flattening pass that `make verilog` applies.
  # Flatten io_mmio/io_frontend AXI port names in SimTop.sv (keeping child `.port` names intact)
  # to match env-scripts/fpga_diff/src/rtl/nutshell/SimTop_wrapper.sv, and assert zero missing ports.
  python3 - "$RELEASE_HOME/build/rtl/SimTop.sv" "$ENV_SCRIPTS_DIR/fpga_diff/src/rtl/nutshell/SimTop_wrapper.sv" <<'PY'
import re, sys
simtop_path, wrapper_path = sys.argv[1:3]
orig = open(simtop_path, "r", encoding="utf-8").read()
new = re.sub(r"(?<![A-Za-z0-9_.])(io_mmio|io_frontend)_(aw|ar|w|r|b)_(?:bits_)?", r"\1_\2", orig)
if new != orig:
    open(simtop_path, "w", encoding="utf-8").write(new)
m = re.search(r"module\s+SimTop\s*\((.*?)\);", new, re.S)
assert m, f"module SimTop header not found in {simtop_path}"
st_ports = {re.sub(r"//.*", "", l).strip().rstrip(",").split()[-1] for l in m.group(1).splitlines() if re.sub(r"//.*", "", l).strip().rstrip(",")}
wr = open(wrapper_path, "r", encoding="utf-8").read()
m2 = re.search(r"SimTop\s+u_SimTop\s*\((.*?)\);", wr, re.S)
assert m2, f"u_SimTop instance not found in {wrapper_path}"
wr_ports = set(re.findall(r"\.([A-Za-z0-9_]+)\s*\(", m2.group(1)))
missing = sorted(wr_ports - st_ports)
assert not missing, f"SimTop.sv missing wrapper ports: {missing}"
print(f"INFO: flattened NutShell SimTop.sv AXI ports ({len(st_ports)} ports, 0 missing vs wrapper)")
PY

  echo "--- [3/5] Build fpga-host (GBus/XDMA relay-capable) ---"
  NOOP_HOME="$RELEASE_HOME" DESIGN_DIR="$RELEASE_HOME" make -C "$RELEASE_HOME/difftest" fpga-host \
    RELEASE=1 FPGA=1 DIFFTEST_PERFCNT=1 USE_XDMA_H2C=1 \
    USE_THREAD_MEMPOOL=1 DIFFTEST_FAST_REF=1 DIFFTEST_FORK_REF=1 \
    2>&1 | tee "$LOG_DIR/03-fpga-host.log"
  FPGA_HOST_BIN="$RELEASE_HOME/build/fpga-host"
  [[ -x "$FPGA_HOST_BIN" ]] || { echo "ERROR: fpga-host binary missing: $FPGA_HOST_BIN" >&2; exit 1; }
  if ldd "$FPGA_HOST_BIN" | grep -q libuvgbus; then
    echo "ERROR: fpga-host must NOT link libuvgbus.so" >&2
    exit 1
  fi

  echo "--- [4/5] Verify NEMU REF .so ABI ---"
  NEMU_SO_SRC=${NEMU_SO:-"$BUILD_DESIGN_DIR/ready-to-run/riscv64-nemu-interpreter-so"}
  [[ -f "$NEMU_SO_SRC" ]] || { echo "ERROR: NEMU REF .so not found: $NEMU_SO_SRC" >&2; exit 1; }
  for sym in difftest_init difftest_exec difftest_memcpy difftest_csrcpy difftest_display; do
    if ! nm -D "$NEMU_SO_SRC" | grep -qE "[[:space:]]T[[:space:]]+${sym}$"; then
      echo "ERROR: NEMU REF .so missing required symbol: $sym ($NEMU_SO_SRC)" >&2
      exit 1
    fi
  done
  NEMU_SO_STAGE="$STAGE_DIR/riscv64-nemu-interpreter-so"
  cp -f "$NEMU_SO_SRC" "$NEMU_SO_STAGE"
else
  echo "ERROR: DESIGN=$DESIGN build recipe is reserved for Phase 2" >&2
  exit 2
fi

echo "--- [5/5] Build UVHS VP1902 (V1) bitstream ---"
PRJ_SUFFIX="ci-${BUNDLE_ID}"
PRJ_NAME="fpga_uvhs_${CPU}-${PRJ_SUFFIX}"
UVHS_WORK_DIR="$STAGE_DIR/uvhs-out/$PRJ_NAME"
# Seed libpcre.so.1 compat library for hosts without system PCRE1 (e.g. Ubuntu 24.04 open102/open103).
COMPAT_PCRE="${UVHS_COMPAT_LIB_DIR:-/nfs/home/youkunlin/uvhs-ci/compat-lib}/libpcre.so.1"
if [[ -f "$COMPAT_PCRE" ]]; then
  mkdir -p "$UVHS_WORK_DIR/.uvhs-runtime-lib"
  ln -sfn "$COMPAT_PCRE" "$UVHS_WORK_DIR/.uvhs-runtime-lib/libpcre.so.1"
  export LD_LIBRARY_PATH="$(dirname "$COMPAT_PCRE")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

# Opt-in PR #221 L1 acceleration & star-topology golden anchor resolution.
ANCHOR_MGR="$ENV_SCRIPTS_DIR/fpga_diff/uvhs/compilation/anchor_manager.py"
UVHS_PNR_ARGS=()
ANCHOR_DCP=""
ANCHOR_SHA=""
ANCHOR_USED_ID=""
if [[ "$UVHS_PNR_DISABLE_ACCEL" != "1" ]]; then
  UVHS_PNR_ARGS+=(
    "UVHS_PNR_MAX_THREADS=$UVHS_PNR_MAX_THREADS"
    "UVHS_PNR_BIT_THREADS=$UVHS_PNR_BIT_THREADS"
    "UVHS_PNR_SKIP_UTIL=$UVHS_PNR_SKIP_UTIL"
    "UVHS_PNR_DUMP_PRE_WR_BIT=$UVHS_PNR_DUMP_PRE_WR_BIT"
    "UVHS_PNR_STRATEGY=$UVHS_PNR_STRATEGY"
  )
  ANCHOR_ACTIVE="$ANCHOR_ROOT/build/incr-anchors/$DESIGN/uvhs/$BOARD_SLOT/active"
  if [[ "$UVHS_PNR_INCR_ENABLE" == "1" && "$FORCE_BUILD" != "1" && -f "$ANCHOR_MGR" && ( -L "$ANCHOR_ACTIVE" || -d "$ANCHOR_ACTIVE" ) ]]; then
    if ANCHOR_JSON=$(python3 "$ANCHOR_MGR" resolve \
      --root "$ANCHOR_ROOT" --design "$DESIGN" --chip "$BOARD_SLOT" --vivado-version 2024.2 2>&1); then
      read -r ANCHOR_DCP ANCHOR_SHA ANCHOR_USED_ID < <(python3 -c '
import json, os, sys
d = json.loads(sys.stdin.read())
print(d["dcp"], d["sha256"], os.path.basename(d["anchor_dir"]))
' <<< "$ANCHOR_JSON")
      if [[ -n "$ANCHOR_DCP" && -n "$ANCHOR_SHA" ]]; then
        echo "INFO: using star-topology golden anchor $ANCHOR_USED_ID (mode=$UVHS_PNR_INCR_MODE)"
        UVHS_PNR_ARGS+=(
          "UVHS_PNR_INCR_DCP=$ANCHOR_DCP"
          "UVHS_PNR_INCR_SHA256=$ANCHOR_SHA"
          "UVHS_PNR_INCR_MODE=$UVHS_PNR_INCR_MODE"
        )
      fi
    else
      echo "WARN: golden anchor resolve failed, falling back to clean full PnR: $ANCHOR_JSON" >&2
    fi
  fi
  echo "INFO: UVHS PnR accel enabled: ${UVHS_PNR_ARGS[*]}"
else
  echo "INFO: UVHS PnR accel disabled (baseline mode)"
fi

"${TIME_CMD[@]}" make -C "$ENV_SCRIPTS_DIR/fpga_diff" uvhs \
  ENV_SCRIPTS_HOME="$STAGE_DIR/uvhs-out" \
  FPGA_BACKEND=uvhs \
  UVHS_PLATFORM="$UVHS_PLATFORM" \
  CPU="$CPU" \
  NO_DIFF=0 \
  DIFFTEST_HOSTIF=GBUS \
  UVHS_KEEP_FPGAS="$BOARD_SLOT" \
  UVHS_V1_GLOBAL_CLOCKS="$UVHS_V1_GLOBAL_CLOCKS" \
  UVHS_PROBE_TCL= \
  VIVADO_JOBS="$VIVADO_JOBS" \
  CORE_DIR="$RELEASE_HOME/build" \
  SUFFIX="$PRJ_SUFFIX" \
  "${UVHS_PNR_ARGS[@]}" \
  2>&1 | tee "$LOG_DIR/05-uvhs.log"

FRONTEND_LOG="$UVHS_WORK_DIR/frontend_run.log"
BACKEND_LOG="$UVHS_WORK_DIR/backend_run.log"
HW_DAT="$UVHS_WORK_DIR/hw.dat"

[[ -f "$FRONTEND_LOG" ]] && cp -f "$FRONTEND_LOG" "$LOG_DIR/frontend_run.log"
[[ -f "$BACKEND_LOG" ]] && cp -f "$BACKEND_LOG" "$LOG_DIR/backend_run.log"

FRONTEND_OK=0
BACKEND_OK=0
grep -Fxq UVHS_FRONTEND_SUCCESS "$FRONTEND_LOG" && FRONTEND_OK=1
grep -Fxq UVHS_BACKEND_SUCCESS "$BACKEND_LOG" && BACKEND_OK=1
if (( FRONTEND_OK != 1 || BACKEND_OK != 1 )); then
  echo "ERROR: UVHS build did not report both success markers (frontend=$FRONTEND_OK backend=$BACKEND_OK)" >&2
  exit 1
fi
[[ -d "$HW_DAT" ]] || { echo "ERROR: hw.dat directory missing: $HW_DAT" >&2; exit 1; }

# Star-topology golden anchor promotion: only promote from clean full builds
# (never from incremental builds) when DCP + verified WNS>=0, WHS>=0, DRC==0 exist.
ANCHOR_PROMOTED_ID=""
if [[ "$UVHS_PNR_DISABLE_ACCEL" != "1" && "$UVHS_PNR_INCR_ENABLE" == "1" && "$UVHS_PNR_DUMP_PRE_WR_BIT" == "1" && -z "$ANCHOR_USED_ID" && -f "$ANCHOR_MGR" ]]; then
  PROMOTE_INFO=$(python3 - "$HW_DAT" "$BOARD_SLOT" "$BACKEND_LOG" <<'PY'
import glob, json, os, re, sys
hw_dat, slot, be_log = sys.argv[1:4]
m = re.fullmatch(r"b([0-9]+)\.f([0-9]+)", slot.lower())
if not m:
    sys.exit(0)
bdir, fdir = f"B{m.group(1)}", f"F{m.group(2)}"
cands = sorted(glob.glob(os.path.join(hw_dat, "Compile", "PnR", bdir, fdir, "vivado", "Rundir", "*", "bitstream", "pnr_pre_wr_bit.dcp")))
if not cands:
    print(json.dumps({"skip": "pnr_pre_wr_bit.dcp not found"}))
    sys.exit(0)
dcp = cands[-1]
rundir = os.path.dirname(os.path.dirname(dcp))
be_txt = open(be_log, "r", encoding="utf-8", errors="replace").read() if os.path.isfile(be_log) else ""
wns_m = re.findall(r"\(WNS:\s*([+-]?[0-9]+(?:\.[0-9]+)?)\)", be_txt)
whs_m = re.findall(r"\bWHS[:=\s]+([+-]?[0-9]+(?:\.[0-9]+)?)", be_txt)
drc_m = None
viv_logs = sorted(glob.glob(os.path.join(rundir, "Log", "*.log")))
for vl in viv_logs:
    vt = open(vl, "r", encoding="utf-8", errors="replace").read()
    if not whs_m:
        whs_m = re.findall(r"\bWHS\(ns\)\s*[:|]?\s*([+-]?[0-9]+(?:\.[0-9]+)?)", vt)
    dm = re.findall(r"report_drc completed.*?(\d+)\s+Errors", vt, re.I | re.S)
    if dm:
        drc_m = int(dm[-1])
    elif drc_m is None and re.search(r"ERROR:\s*\[DRC\s", vt):
        drc_m = len(re.findall(r"ERROR:\s*\[DRC\s", vt))
if not wns_m or not whs_m or drc_m is None:
    print(json.dumps({"skip": f"incomplete metrics (wns={bool(wns_m)} whs={bool(whs_m)} drc={drc_m})", "dcp": dcp}))
    sys.exit(0)
print(json.dumps({"dcp": dcp, "wns": float(wns_m[-1]), "whs": float(whs_m[-1]), "drc": int(drc_m)}))
PY
)
  PROMOTE_DCP=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print("" if "skip" in d else d["dcp"])' "$PROMOTE_INFO")
  if [[ -n "$PROMOTE_DCP" ]]; then
    read -r P_WNS P_WHS P_DRC < <(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["wns"], d["whs"], d["drc"])' "$PROMOTE_INFO")
    if PROMOTE_OUT=$(python3 "$ANCHOR_MGR" promote \
      --root "$ANCHOR_ROOT" --design "$DESIGN" --chip "$BOARD_SLOT" --tag "$BUNDLE_ID" \
      --dcp "$PROMOTE_DCP" --vivado-version 2024.2 --git-commit "$DESIGN_SHA" \
      --wns "$P_WNS" --whs "$P_WHS" --drc-errors "$P_DRC" --keep 3 2>&1); then
      ANCHOR_PROMOTED_ID=$(python3 -c 'import json,sys; print(json.loads(sys.stdin.read()).get("active",""))' <<< "$PROMOTE_OUT" 2>/dev/null || true)
      echo "INFO: promoted golden anchor $ANCHOR_PROMOTED_ID (WNS=$P_WNS WHS=$P_WHS DRC=$P_DRC)"
    else
      echo "INFO: golden anchor promote refused/skipped: $PROMOTE_OUT"
    fi
  else
    echo "INFO: skipping golden anchor promote: $PROMOTE_INFO"
  fi
fi

FINISHED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
END_EPOCH=$(date +%s)
DURATION_SEC=$((END_EPOCH - START_EPOCH))

MANIFEST_PATH="$STAGE_DIR/manifest.json"
python3 - "$MANIFEST_PATH" "$HW_DAT" "$FPGA_HOST_BIN" "$NEMU_SO_STAGE" "$FRONTEND_LOG" "$BACKEND_LOG" "$LOG_DIR/time.log" \
  "$BUNDLE_ID" "$DESIGN" "$CPU" "$BOARD_SLOT" "$UVHS_V1_GLOBAL_CLOCKS" \
  "$DESIGN_SHA" "$DIFFTEST_SHA" "$ENV_SCRIPTS_SHA" "$BUILD_HOST" \
  "$STARTED_AT" "$FINISHED_AT" "$DURATION_SEC" \
  "$UVHS_PNR_DISABLE_ACCEL" "$UVHS_PNR_MAX_THREADS" "$UVHS_PNR_BIT_THREADS" \
  "$UVHS_PNR_SKIP_UTIL" "$UVHS_PNR_STRATEGY" "$ANCHOR_USED_ID" "$ANCHOR_PROMOTED_ID" <<'PY'
import glob, hashlib, json, os, re, sys

(
    manifest_path, hw_dat, fpga_host, nemu_so, fe_log, be_log, time_log,
    bundle_id, design, cpu, board_slot, global_clocks,
    design_sha, difftest_sha, env_sha, build_host,
    started_at, finished_at, duration_sec,
    pnr_disable_accel, pnr_max_threads, pnr_bit_threads,
    pnr_skip_util, pnr_strategy, anchor_used, anchor_promoted,
) = sys.argv[1:27]

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def read_text(path):
    if not path or not os.path.isfile(path):
        return ""
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        return fh.read()

fe_text = read_text(fe_log)
be_text = read_text(be_log)
time_text = read_text(time_log)

wns_match = re.findall(r"\(WNS:\s*([+-]?[0-9]+(?:\.[0-9]+)?)\)", be_text)
if not wns_match:
    wns_match = re.findall(r"\bWNS[:=\s]+([+-]?[0-9]+(?:\.[0-9]+)?)", be_text)
tns_match = re.findall(r"\bTNS[:=\s]+([+-]?[0-9]+(?:\.[0-9]+)?)", be_text)
uv_peak_mb = [int(x) for x in re.findall(r"Peak memory \(mega bytes\):\s*([0-9]+)", fe_text + "\n" + be_text)]
rss_kb_match = re.findall(r"Maximum resident set size \(kbytes\):\s*([0-9]+)", time_text)
clk_match = re.findall(r"clk5_p\s+[0-9.]+\s+[0-9.]+\s+([0-9.]+)", be_text)

hw_files = {}
key_patterns = [
    "Compile/PnR/B*/F*/MOD_*.bin",
    "DB/Sys_Design/sys.db.gz",
    "DB/Runtime/uvrtdb/runtime.dat.zst",
    "fpga_diff_flash_fpga",
    "fpga_diff_gbus_host_clk_hz",
]
for pat in key_patterns:
    for p in sorted(glob.glob(os.path.join(hw_dat, pat))):
        if os.path.isfile(p):
            rel = os.path.relpath(p, hw_dat)
            hw_files[rel] = {
                "size": os.path.getsize(p),
                "sha256": sha256_file(p),
            }

peak_rss_mb = round(int(rss_kb_match[-1]) / 1024.0, 1) if rss_kb_match else None
manifest = {
    "schema_version": 1,
    "bundle_id": bundle_id,
    "design": design,
    "cpu": cpu,
    "board_slot": board_slot,
    "global_clocks": global_clocks,
    "design_sha": design_sha,
    "difftest_sha": difftest_sha,
    "env_scripts_sha": env_sha,
    "build_host": build_host,
    "started_at": started_at,
    "finished_at": finished_at,
    "duration_sec": int(duration_sec),
    "peak_mem_mb": max(uv_peak_mb) if uv_peak_mb else None,
    "peak_rss_mb": peak_rss_mb,
    "wns_ns": float(wns_match[-1]) if wns_match else None,
    "tns_ns": float(tns_match[-1]) if tns_match else None,
    "clk5_mhz": float(clk_match[-1]) if clk_match else None,
    "frontend_ok": "UVHS_FRONTEND_SUCCESS" in fe_text.splitlines(),
    "backend_ok": "UVHS_BACKEND_SUCCESS" in be_text.splitlines(),
    "pnr_accel": {
        "enabled": pnr_disable_accel != "1",
        "max_threads": int(pnr_max_threads) if pnr_disable_accel != "1" else None,
        "bit_threads": int(pnr_bit_threads) if pnr_disable_accel != "1" else None,
        "skip_util": pnr_skip_util == "1" if pnr_disable_accel != "1" else False,
        "strategy": pnr_strategy if pnr_disable_accel != "1" else None,
        "anchor_used": anchor_used or None,
        "anchor_promoted": anchor_promoted or None,
    },
    "host_files": {
        "fpga-host": {"size": os.path.getsize(fpga_host), "sha256": sha256_file(fpga_host)},
        "riscv64-nemu-interpreter-so": {"size": os.path.getsize(nemu_so), "sha256": sha256_file(nemu_so)},
    },
    "hw_dat_files": hw_files,
}

with open(manifest_path, "w", encoding="utf-8") as fh:
    json.dump(manifest, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY

echo "=== Atomic staging to NFS ($NFS_BUNDLE_ROOT/$DESIGN/$BUNDLE_ID) ==="
NFS_DESIGN_DIR="$NFS_BUNDLE_ROOT/$DESIGN"
NFS_STAGE="$NFS_DESIGN_DIR/.staging-$BUNDLE_ID"
NFS_FINAL="$NFS_DESIGN_DIR/$BUNDLE_ID"
mkdir -p "$NFS_STAGE"
cp -f "$FPGA_HOST_BIN" "$NFS_STAGE/fpga-host"
cp -f "$NEMU_SO_STAGE" "$NFS_STAGE/riscv64-nemu-interpreter-so"
cp -f "$MANIFEST_PATH" "$NFS_STAGE/manifest.json"
cp -f "$FRONTEND_LOG" "$NFS_STAGE/frontend_run.log"
cp -f "$BACKEND_LOG" "$NFS_STAGE/backend_run.log"
printf '%s\n' "$ENV_SCRIPTS_SHA" > "$NFS_STAGE/env_scripts_sha.txt"
chmod +x "$NFS_STAGE/fpga-host"
mv -Tf "$NFS_STAGE" "$NFS_FINAL"
cp -f "$MANIFEST_PATH" "$NFS_DESIGN_DIR/.latest-built.json.tmp.$$"
mv -f "$NFS_DESIGN_DIR/.latest-built.json.tmp.$$" "$NFS_DESIGN_DIR/latest-built.json"

echo "=== Atomic staging to $REMOTE_HOST:$REMOTE_ROOT ==="
SSH_STR="ssh"
for opt in "${SSH_OPTS[@]}"; do
  SSH_STR+=" $(printf '%q' "$opt")"
done
REMOTE_STAGE="$REMOTE_ROOT/staging/$BUNDLE_ID"
REMOTE_FINAL="$REMOTE_ROOT/artifacts/$DESIGN/$BUNDLE_ID"

ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" "mkdir -p '$REMOTE_STAGE/hw.dat' '$REMOTE_ROOT/artifacts/$DESIGN'"
rsync -a --delete -e "$SSH_STR" "$HW_DAT/" "$REMOTE_HOST:$REMOTE_STAGE/hw.dat/"
rsync -a -e "$SSH_STR" "$MANIFEST_PATH" "$FRONTEND_LOG" "$BACKEND_LOG" "$REMOTE_HOST:$REMOTE_STAGE/"

ssh "${SSH_OPTS[@]}" "$REMOTE_HOST" bash -s -- "$REMOTE_STAGE" "$REMOTE_FINAL" "$REMOTE_ROOT/artifacts/$DESIGN/latest.json" "$REMOTE_ROOT/artifacts/$DESIGN" "$REMOTE_ROOT/locks" "$KEEP_SUCCESS" "$KEEP_FAIL_PIN" <<'REMOTE'
set -euo pipefail
stage=$1
final=$2
latest=$3
design_dir=$4
locks_dir=$5
keep_ok=$6
keep_pin=$7

test -d "$stage/hw.dat"
test -s "$stage/manifest.json"
test -e "$stage/hw.dat/DB/Runtime/uvrtdb/runtime.dat.zst"
rm -rf "$final"
mv "$stage" "$final"
cp -f "$final/manifest.json" "${latest}.tmp.$$"
mv -f "${latest}.tmp.$$" "$latest"

python - "$design_dir" "$latest" "$locks_dir" "$keep_ok" "$keep_pin" <<'PY'
import json, os, shutil, sys
design_dir, latest_path, locks_dir, keep_ok, keep_pin = sys.argv[1:6]
keep_ok, keep_pin = int(keep_ok), int(keep_pin)

protected = set()
if os.path.isfile(latest_path):
    try:
        protected.add(json.load(open(latest_path)).get("bundle_id", ""))
    except Exception:
        pass
if os.path.isdir(locks_dir):
    for fn in os.listdir(locks_dir):
        if fn.endswith(".json"):
            try:
                protected.add(json.load(open(os.path.join(locks_dir, fn))).get("bundle_id", ""))
            except Exception:
                pass

normal, pinned = [], []
for name in os.listdir(design_dir):
    path = os.path.join(design_dir, name)
    if not os.path.isdir(path) or name.startswith("."):
        continue
    if os.path.exists(os.path.join(path, ".pin")):
        pinned.append((os.path.getmtime(path), name, path))
    else:
        normal.append((os.path.getmtime(path), name, path))

for lst, keep in ((normal, keep_ok), (pinned, keep_pin)):
    lst.sort(reverse=True)
    for _, name, path in lst[keep:]:
        if name in protected:
            continue
        print("GC removing remote bundle:", path)
        shutil.rmtree(path, ignore_errors=True)
PY
du -sh "$final" "$final/hw.dat"
REMOTE

echo "=== Retention GC on NFS ($NFS_DESIGN_DIR) ==="
python3 - "$NFS_DESIGN_DIR" "$NFS_DESIGN_DIR/latest-built.json" "$KEEP_SUCCESS" "$KEEP_FAIL_PIN" <<'PY'
import json, os, shutil, sys
design_dir, latest_path, keep_ok, keep_pin = sys.argv[1:5]
keep_ok, keep_pin = int(keep_ok), int(keep_pin)
protected = set()
if os.path.isfile(latest_path):
    try:
        protected.add(json.load(open(latest_path)).get("bundle_id", ""))
    except Exception:
        pass
normal, pinned = [], []
for name in os.listdir(design_dir):
    path = os.path.join(design_dir, name)
    if not os.path.isdir(path) or name.startswith("."):
        continue
    if os.path.exists(os.path.join(path, ".pin")):
        pinned.append((os.path.getmtime(path), name, path))
    else:
        normal.append((os.path.getmtime(path), name, path))
for lst, keep in ((normal, keep_ok), (pinned, keep_pin)):
    lst.sort(reverse=True)
    for _, name, path in lst[keep:]:
        if name in protected:
            continue
        print("GC removing NFS bundle:", path)
        shutil.rmtree(path, ignore_errors=True)
PY

echo "=== Cleanup local NVMe scratch ($STAGE_DIR) ==="
rm -rf "$STAGE_DIR"

emit_output "should_build" "true"
emit_output "bundle_id" "$BUNDLE_ID"
emit_output "design_sha" "$DESIGN_SHA"
emit_output "difftest_sha" "$DIFFTEST_SHA"
emit_output "env_scripts_sha" "$ENV_SCRIPTS_SHA"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  python3 - "$NFS_FINAL/manifest.json" "$GITHUB_STEP_SUMMARY" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
with open(sys.argv[2], "a", encoding="utf-8") as fh:
    fh.write(f"## UVHS Build Summary (`{m['bundle_id']}`)\n\n")
    fh.write("| Field | Value |\n| --- | --- |\n")
    fh.write(f"| Design / CPU | `{m['design']}` / `{m['cpu']}` |\n")
    fh.write(f"| Build Host | `{m['build_host']}` |\n")
    fh.write(f"| Target Slot | `{m['board_slot']}` (clocks `{m['global_clocks']}`) |\n")
    fh.write(f"| Design SHA | `{m['design_sha'][:12]}` |\n")
    fh.write(f"| DiffTest SHA | `{m['difftest_sha'][:12]}` |\n")
    fh.write(f"| env-scripts SHA | `{m['env_scripts_sha'][:12]}` |\n")
    fh.write(f"| Duration | `{m['duration_sec']}s` |\n")
    fh.write(f"| UVHS Peak Mem | `{m['peak_mem_mb']} MB` |\n")
    fh.write(f"| Host Peak RSS | `{m['peak_rss_mb']} MB` |\n")
    fh.write(f"| WNS / TNS | `{m['wns_ns']}` / `{m['tns_ns']}` ns |\n")
    fh.write(f"| clk5_p | `{m['clk5_mhz']} MHz` |\n")
    fh.write(f"| Markers | frontend=`{m['frontend_ok']}` backend=`{m['backend_ok']}` |\n\n")
PY
fi

echo "UVHS_CI_BUILD_SUCCESS bundle_id=$BUNDLE_ID duration_sec=$DURATION_SEC"
