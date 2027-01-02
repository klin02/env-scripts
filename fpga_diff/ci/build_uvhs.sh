#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: build_uvhs.sh [--check-only | --frontend-only]

Environment variables:
  DESIGN                   nutshell | boom | xiangshan | xs-v2 | xs-v3 (default: nutshell)
  CPU                      nutshell | boom | kmh (default: derived from DESIGN)
  DESIGN_DIR               Path to checked-out design repo (required)
  ENV_SCRIPTS_DIR          Path to env-scripts repo (default: inferred from script path)
  BOARD_SLOT               Target UVHS slot: b0.f2 | b0.f3 (default: b0.f3 for nutshell/xs-v2, b0.f2 for boom/xs-v3;
                           b0.f0/b0.f1/b1.f0/b1.f1 are hard-refused)
  UVHS_V1_GLOBAL_CLOCKS    Space-separated global clocks (default: "14 15 16 17" for b0.f3, "18 19 20 21" for b0.f2)
  FORCE_BUILD              0 | 1 (default: 0)
  WORK_ROOT                Local NVMe build root (default: /var/tmp/uvhs-ci-work)
  HEAVY_BUILD_LOCK         Per-host flock file serializing heavy UVHS/Vivado PnR (default: /var/tmp/uvhs-ci-heavy-build.lock)
  MIN_AVAIL_RAM_GB         Minimum MemAvailable (GiB) required before launching uvhs PnR (default: 85 xs-v2/xs-v3, 35 nutshell/boom)
  RAM_WAIT_TIMEOUT_SEC     Max seconds to wait for MIN_AVAIL_RAM_GB (default: 14400)
  ARTIFACT_REMOTE          Remote SSH host:root (default: hejian-1902:/rd_scratch/uvhs-ci)
  NFS_BUNDLE_ROOT          Shared NFS compact bundle root (default: /nfs/home/youkunlin/uvhs-ci/bundles)
  ANCHOR_ROOT              Golden anchor root (XS: /var/tmp/uvhs-ci-anchors; NutShell: $WORK_ROOT/anchors;
                           BOOM: /nfs/home/youkunlin/uvhs-ci/anchors)
  ANCHOR_ENABLE            Set both resolve and promotion defaults (XS 1, NutShell 0, BOOM promote only)
  UVHS_PNR_INCR_ENABLE     NutShell pilot default for resolve, promotion and DCP dump (0 | 1)
  UVHS_ENABLE_INCR_ANCHOR  Resolve a golden checkpoint for incremental PnR (0 | 1)
  UVHS_PROMOTE_ANCHOR      Promote a golden checkpoint after cold PnR (0 | 1)
  UVHS_PNR_DISABLE_ACCEL   1 for baseline PnR without acceleration or anchors
  ANCHOR_VIVADO_VERSION    Vivado version checked on anchor resolve/promote (default: 2024.2)
  VIVADO_JOBS              Vivado parallel jobs (default: 8)
  UVHS_PNR_MAX_THREADS     PR #221 PnR thread cap (default: 8)
  UVHS_PNR_MAX_PROCESSES   PR #221 PnR process cap (default: unset)
  UVHS_PNR_BIT_THREADS     PR #221 write_device_image/report_drc thread cap (default: 8)
  UVHS_PNR_STRATEGY        PnR strategy (default: uv_placer_balance_slrs for XS, uv_high_fanout_explore for NutShell/BOOM)
  UVHS_PNR_SKIP_UTIL       0 | 1 (default: 1)
  UVHS_PNR_DUMP_PRE_WR_BIT 0 | 1 (default: 0 for NutShell, 1 otherwise)
  UVHS_PNR_INCR_MODE       RuntimeOptimized | TimingClosure | Quick (default: RuntimeOptimized)
  XS_CONFIG                XiangShan Scala config (default: FpgaDiffKMHV2Config for xs-v2, FpgaDiffDefaultConfig for xs-v3)
  XS_ISSUE                 XiangShan --issue arg (default: E.b)
  XS_DIFFTEST_CONFIG       XiangShan --difftest-config arg (default: ESBIFDU)
  XS_EXTERNAL_LLC          0 | 1 (default: 1 for xs-v2, 0 for xs-v3)
  XS_CHISEL_VERSION        Optional mill cross version for V3 (default: auto-detected from build.mill/Makefile)
  XS_JVM_XMX               JVM heap passed to mill for XS elaboration (default: 32G)
  RTL_INCLUDE              Extra RTL filelist (default: external_llc.f for xs-v2, empty for xs-v3)
  DIFFTEST_REPO            Optional difftest git repo override (default: https://github.com/klin02/difftest.git for XS)
  DIFFTEST_REF             Optional difftest commit/branch override (default: cd0541dce878fde568110a8d12ff3a7a078d7160 for XS)
  NUTSHELL_CORE            inorder | ooo | embedded (default: inorder)
  NUTSHELL_MILL_ARGS       Extra mill args (default: "--difftest-config ESBIFDU")
  BOOM_CONFIG              BOOM Scala config (default: MediumBoomFpgaConfig)
  BOOM_MEM_SIZE            DRAM size (default: 0x80000000)
  BOOM_DIFFTEST_CONFIG     DiffTest config (default: ESBIFDU)
  BOOM_MILL_VERSION        Mill version (default: 0.12.3)
  BOOM_JOBS                Parallel make jobs (default: 8)
  DIFFTEST_HOST_FALLBACK_REF  Relay host revision for SimTop releases without fpga-relay
  NEMU_SO                  Optional override path for riscv64-nemu-interpreter-so
  KEEP_SUCCESS             Number of unpinned bundles to retain (default: 5)
  KEEP_FAIL_PIN            Number of .pin failure bundles to retain (default: 3)
  BUNDLE_ID                Optional explicit bundle ID
  SSH_CONTROL_PATH         Local SSH ControlPath (default: /tmp/ssh-cm-%u-%r@%h:%p)
EOF
  exit 2
}

CHECK_ONLY=0
FRONTEND_ONLY=0
while (( $# )); do
  case "$1" in
    --check-only) CHECK_ONLY=1 ;;
    --frontend-only) FRONTEND_ONLY=1 ;;
    -h|--help) usage ;;
    *) echo "ERROR: unknown argument: $1" >&2; usage ;;
  esac
  shift
done

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ENV_SCRIPTS_DIR=${ENV_SCRIPTS_DIR:-$(cd -- "$SCRIPT_DIR/../.." && pwd)}
DESIGN=${DESIGN:-nutshell}
WORK_ROOT=${WORK_ROOT:-/var/tmp/uvhs-ci-work}

DEFAULT_SLOT=b0.f3
DEFAULT_XS_CONFIG=""
DEFAULT_XS_EXT_LLC=0
DEFAULT_RTL_INCLUDE=""
DEFAULT_NEMU_SO=""
DEFAULT_DIFFTEST_REPO=""
DEFAULT_DIFFTEST_REF=""
DEFAULT_ANCHOR_ROOT=/var/tmp/uvhs-ci-anchors
DEFAULT_ANCHOR_RESOLVE=1
DEFAULT_ANCHOR_PROMOTE=1

case "$DESIGN" in
  nutshell)
    DEFAULT_CPU=nutshell
    DEFAULT_ANCHOR_ROOT="$WORK_ROOT/anchors"
    DEFAULT_ANCHOR_RESOLVE=${UVHS_PNR_INCR_ENABLE:-0}
    DEFAULT_ANCHOR_PROMOTE=$DEFAULT_ANCHOR_RESOLVE
    DEFAULT_SLOT=b0.f3
    DEFAULT_PNR_STRATEGY="uv_high_fanout_explore"
    DEFAULT_MIN_AVAIL_RAM_GB=35
    ;;
  boom)
    DEFAULT_CPU=boom
    DEFAULT_ANCHOR_ROOT=/nfs/home/youkunlin/uvhs-ci/anchors
    DEFAULT_ANCHOR_RESOLVE=0
    DEFAULT_SLOT=b0.f2
    DEFAULT_PNR_STRATEGY="uv_high_fanout_explore"
    DEFAULT_MIN_AVAIL_RAM_GB=35
    DEFAULT_NEMU_SO="/nfs/home/youkunlin/workspace/minjie-playground/ready-to-run/boom100-pr185-linux-coremark-20261025/reference/ordinary/riscv64-nemu-interpreter-so"
    ;;
  xs-v2|xiangshan)
    DESIGN=xs-v2
    DEFAULT_CPU=kmh
    DEFAULT_SLOT=b0.f3
    DEFAULT_XS_CONFIG="FpgaDiffKMHV2Config"
    DEFAULT_XS_EXT_LLC=1
    DEFAULT_RTL_INCLUDE="/nfs/home/youkunlin/workspace/cmn/external_llc/external_llc.f"
    DEFAULT_NEMU_SO="/nfs/home/youkunlin/workspace/minjie-playground/jobs/20261113-kmhv2-bwaves-lmul4-fork/artifacts/riscv64-nemu-interpreter-so"
    DEFAULT_DIFFTEST_REPO="https://github.com/klin02/difftest.git"
    DEFAULT_DIFFTEST_REF="cd0541dce878fde568110a8d12ff3a7a078d7160"
    DEFAULT_PNR_STRATEGY="uv_placer_balance_slrs"
    DEFAULT_MIN_AVAIL_RAM_GB=85
    ;;
  xs-v3)
    DEFAULT_CPU=kmh
    DEFAULT_SLOT=b0.f2
    DEFAULT_XS_CONFIG="FpgaDiffDefaultConfig"
    DEFAULT_XS_EXT_LLC=0
    DEFAULT_RTL_INCLUDE=""
    DEFAULT_NEMU_SO="/nfs/home/youkunlin/workspace/minjie-v3-tuning/XiangShan/ready-to-run/riscv64-nemu-interpreter-so"
    DEFAULT_DIFFTEST_REPO="https://github.com/klin02/difftest.git"
    DEFAULT_DIFFTEST_REF="cd0541dce878fde568110a8d12ff3a7a078d7160"
    DEFAULT_PNR_STRATEGY="uv_placer_balance_slrs"
    DEFAULT_MIN_AVAIL_RAM_GB=85
    ;;
  *)
    echo "ERROR: unsupported DESIGN=$DESIGN (expected nutshell, boom, xs-v2, xs-v3, or xiangshan)" >&2
    exit 2
    ;;
esac

CPU=${CPU:-$DEFAULT_CPU}
DESIGN_DIR=${DESIGN_DIR:?DESIGN_DIR is required}
BOARD_SLOT=$(printf '%s' "${BOARD_SLOT:-$DEFAULT_SLOT}" | tr '[:upper:]' '[:lower:]')

case "$BOARD_SLOT" in
  b0.f0|b0.f1|b1.f0|b1.f1)
    echo "ERROR: refusing forbidden BOARD_SLOT=$BOARD_SLOT (occupied/protected)" >&2
    exit 3
    ;;
  b0.f3)
    DEFAULT_CLOCKS="14 15 16 17"
    ;;
  b0.f2)
    DEFAULT_CLOCKS="18 19 20 21"
    ;;
  *)
    if [[ "${ALLOW_OTHER_SLOT:-0}" != "1" ]]; then
      echo "ERROR: refusing non-whitelisted BOARD_SLOT=$BOARD_SLOT (allowed: b0.f2, b0.f3; set ALLOW_OTHER_SLOT=1 to override)" >&2
      exit 3
    fi
    DEFAULT_CLOCKS="14 15 16 17"
    ;;
esac

UVHS_V1_GLOBAL_CLOCKS=${UVHS_V1_GLOBAL_CLOCKS:-$DEFAULT_CLOCKS}
FORCE_BUILD=${FORCE_BUILD:-0}
HEAVY_BUILD_LOCK=${HEAVY_BUILD_LOCK:-/var/tmp/uvhs-ci-heavy-build.lock}
MIN_AVAIL_RAM_GB=${MIN_AVAIL_RAM_GB:-$DEFAULT_MIN_AVAIL_RAM_GB}
RAM_WAIT_TIMEOUT_SEC=${RAM_WAIT_TIMEOUT_SEC:-14400}
ARTIFACT_REMOTE=${ARTIFACT_REMOTE:-hejian-1902:/rd_scratch/uvhs-ci}
NFS_BUNDLE_ROOT=${NFS_BUNDLE_ROOT:-/nfs/home/youkunlin/uvhs-ci/bundles}
ANCHOR_ROOT=${ANCHOR_ROOT:-$DEFAULT_ANCHOR_ROOT}
UVHS_ENABLE_INCR_ANCHOR=${UVHS_ENABLE_INCR_ANCHOR:-${ANCHOR_ENABLE:-$DEFAULT_ANCHOR_RESOLVE}}
UVHS_PROMOTE_ANCHOR=${UVHS_PROMOTE_ANCHOR:-${ANCHOR_ENABLE:-$DEFAULT_ANCHOR_PROMOTE}}
ANCHOR_VIVADO_VERSION=${ANCHOR_VIVADO_VERSION:-2024.2}
VIVADO_JOBS=${VIVADO_JOBS:-8}
UVHS_PNR_MAX_THREADS=${UVHS_PNR_MAX_THREADS:-8}
UVHS_PNR_MAX_PROCESSES=${UVHS_PNR_MAX_PROCESSES:-}
UVHS_PNR_BIT_THREADS=${UVHS_PNR_BIT_THREADS:-8}
UVHS_PNR_STRATEGY=${UVHS_PNR_STRATEGY:-$DEFAULT_PNR_STRATEGY}
UVHS_PNR_SKIP_UTIL=${UVHS_PNR_SKIP_UTIL:-1}
UVHS_PNR_DUMP_PRE_WR_BIT=${UVHS_PNR_DUMP_PRE_WR_BIT:-$DEFAULT_ANCHOR_PROMOTE}
UVHS_PNR_INCR_MODE=${UVHS_PNR_INCR_MODE:-RuntimeOptimized}
if [[ "${UVHS_PNR_DISABLE_ACCEL:-0}" == 1 ]]; then
  UVHS_PNR_MAX_THREADS=
  UVHS_PNR_MAX_PROCESSES=
  UVHS_PNR_BIT_THREADS=
  UVHS_PNR_STRATEGY=
  UVHS_PNR_SKIP_UTIL=0
  UVHS_PNR_DUMP_PRE_WR_BIT=0
  UVHS_ENABLE_INCR_ANCHOR=0
  UVHS_PROMOTE_ANCHOR=0
fi

XS_CONFIG=${XS_CONFIG:-$DEFAULT_XS_CONFIG}
XS_ISSUE=${XS_ISSUE:-E.b}
XS_DIFFTEST_CONFIG=${XS_DIFFTEST_CONFIG:-ESBIFDU}
XS_EXTERNAL_LLC=${XS_EXTERNAL_LLC:-$DEFAULT_XS_EXT_LLC}
XS_CHISEL_VERSION=${XS_CHISEL_VERSION:-}
XS_JVM_XMX=${XS_JVM_XMX:-32G}
RTL_INCLUDE=${RTL_INCLUDE-$DEFAULT_RTL_INCLUDE}
DIFFTEST_REPO=${DIFFTEST_REPO-$DEFAULT_DIFFTEST_REPO}
DIFFTEST_REF=${DIFFTEST_REF-$DEFAULT_DIFFTEST_REF}

NUTSHELL_CORE=${NUTSHELL_CORE:-inorder}
NUTSHELL_MILL_ARGS=${NUTSHELL_MILL_ARGS:-"--difftest-config ESBIFDU"}
BOOM_CONFIG=${BOOM_CONFIG:-MediumBoomFpgaConfig}
BOOM_MEM_SIZE=${BOOM_MEM_SIZE:-0x80000000}
BOOM_DIFFTEST_CONFIG=${BOOM_DIFFTEST_CONFIG:-ESBIFDU}
BOOM_MILL_VERSION=${BOOM_MILL_VERSION:-0.12.3}
BOOM_JOBS=${BOOM_JOBS:-8}
DIFFTEST_HOST_FALLBACK_REF=${DIFFTEST_HOST_FALLBACK_REF:-9bb96358532968f2028b9c5930866d871f45b854}
KEEP_SUCCESS=${KEEP_SUCCESS:-5}
KEEP_FAIL_PIN=${KEEP_FAIL_PIN:-3}
SSH_CONTROL_PATH=${SSH_CONTROL_PATH:-/tmp/ssh-cm-%u-%r@%h:%p}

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
  SUBMODULE_DIFFTEST_SHA=$(git -C "$DESIGN_DIR/difftest" rev-parse HEAD)
else
  SUBMODULE_DIFFTEST_SHA="unknown"
fi
EFFECTIVE_DIFFTEST_SHA="${DIFFTEST_REF:-$SUBMODULE_DIFFTEST_SHA}"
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
  SHOULD_BUILD=$(python3 - "$LATEST_BUILT" "$DESIGN_SHA" "$EFFECTIVE_DIFFTEST_SHA" "$ENV_SCRIPTS_SHA" "$BOARD_SLOT" "$XS_CONFIG" "$FORCE_BUILD" <<'PY'
import json, os, sys
path, d_sha, dt_sha, e_sha, slot, xs_cfg, force = sys.argv[1:8]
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
    and data.get("board_slot") == slot
    and (not xs_cfg or data.get("xs_config", "") == xs_cfg)
    and data.get("backend_ok") is True
)
print("false" if match else "true")
PY
)
  emit_output "should_build" "$SHOULD_BUILD"
  emit_output "design_sha" "$DESIGN_SHA"
  emit_output "difftest_sha" "$EFFECTIVE_DIFFTEST_SHA"
  emit_output "env_scripts_sha" "$ENV_SCRIPTS_SHA"
  if [[ "$SHOULD_BUILD" == "false" ]]; then
    echo "INFO: no update (design=$DESIGN_SHA difftest=$EFFECTIVE_DIFFTEST_SHA env_scripts=$ENV_SCRIPTS_SHA slot=$BOARD_SLOT); skip build"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      {
        echo "## UVHS Build Check ($DESIGN)"
        echo ""
        echo "- Result: **SKIPPED (no source update)**"
        echo "- Board Slot: \`$BOARD_SLOT\` (clocks \`$UVHS_V1_GLOBAL_CLOCKS\`)"
        echo "- Design SHA: \`${DESIGN_SHA:0:12}\`"
        echo "- DiffTest SHA: \`${EFFECTIVE_DIFFTEST_SHA:0:12}\`"
        echo "- env-scripts SHA: \`${ENV_SCRIPTS_SHA:0:12}\`"
        echo "- Latest built metadata: \`$LATEST_BUILT\`"
      } >> "$GITHUB_STEP_SUMMARY"
    fi
  else
    echo "INFO: build required (force=$FORCE_BUILD design=${DESIGN_SHA:0:12} difftest=${EFFECTIVE_DIFFTEST_SHA:0:12} env=${ENV_SCRIPTS_SHA:0:12} slot=$BOARD_SLOT)"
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
for cmd in bash python3 git rsync java mill verilator make nm sha256sum flock; do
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

echo "=== UVHS CI Build: bundle=$BUNDLE_ID design=$DESIGN cpu=$CPU slot=$BOARD_SLOT clocks='$UVHS_V1_GLOBAL_CLOCKS' host=$BUILD_HOST ==="
echo "SHAs: design=$DESIGN_SHA submodule_difftest=$SUBMODULE_DIFFTEST_SHA effective_difftest=$EFFECTIVE_DIFFTEST_SHA env_scripts=$ENV_SCRIPTS_SHA"
free -h || true

BUILD_DESIGN_DIR="$DESIGN_DIR"
DIFFTEST_SHA="$SUBMODULE_DIFFTEST_SHA"

# Apply optional difftest override (e.g. OpenXiangShan/difftest#1106 FpgaTop support) cleanly.
if [[ -n "$DIFFTEST_REPO" && -n "$DIFFTEST_REF" ]]; then
  echo "--- [0/5] Align difftest submodule to $DIFFTEST_REPO @ $DIFFTEST_REF ---"
  git -C "$BUILD_DESIGN_DIR/difftest" remote get-url uvhs-ci-difftest >/dev/null 2>&1 \
    || git -C "$BUILD_DESIGN_DIR/difftest" remote add uvhs-ci-difftest "$DIFFTEST_REPO"
  git -C "$BUILD_DESIGN_DIR/difftest" fetch --depth 5 uvhs-ci-difftest "$DIFFTEST_REF" \
    || git -C "$BUILD_DESIGN_DIR/difftest" fetch uvhs-ci-difftest
  git -C "$BUILD_DESIGN_DIR/difftest" checkout --detach "$DIFFTEST_REF"
  DIFFTEST_SHA=$(git -C "$BUILD_DESIGN_DIR/difftest" rev-parse HEAD)
  echo "INFO: difftest checked out at $DIFFTEST_SHA"
fi

if [[ "$DESIGN" == "nutshell" ]]; then
  echo "--- [1/5] Generate NutShell Verilog (BOARD=fpgadiff CORE=$NUTSHELL_CORE) ---"
  rm -rf "$BUILD_DESIGN_DIR/build/rtl" "$BUILD_DESIGN_DIR/build/generated-src"
  NOOP_HOME="$BUILD_DESIGN_DIR" make -C "$BUILD_DESIGN_DIR" sim-verilog \
    BOARD=fpgadiff CORE="$NUTSHELL_CORE" \
    MILL_ARGS="$NUTSHELL_MILL_ARGS" \
    2>&1 | tee "$LOG_DIR/01-verilog.log"

  DEFAULT_NEMU_SO="$BUILD_DESIGN_DIR/ready-to-run/riscv64-nemu-interpreter-so"
elif [[ "$DESIGN" == "boom" ]]; then
  echo "--- [1/5] Generate BOOM Verilog (CONFIG=$BOOM_CONFIG DIFFTEST_CONFIG=$BOOM_DIFFTEST_CONFIG) ---"
  rm -rf "$BUILD_DESIGN_DIR/build/rtl" "$BUILD_DESIGN_DIR/build/generated-src"
  NOOP_HOME="$BUILD_DESIGN_DIR" make -C "$BUILD_DESIGN_DIR" verilog \
    CONFIG="$BOOM_CONFIG" MEM_SIZE="$BOOM_MEM_SIZE" DIFFTEST_CONFIG="$BOOM_DIFFTEST_CONFIG" \
    MILL_VERSION="$BOOM_MILL_VERSION" -j"$BOOM_JOBS" \
    2>&1 | tee "$LOG_DIR/01-verilog.log"
else
  if [[ -n "$RTL_INCLUDE" && ! -f "$RTL_INCLUDE" ]]; then
    echo "ERROR: RTL_INCLUDE file not found: $RTL_INCLUDE" >&2
    exit 1
  fi
  echo "--- [1/5] Generate XiangShan Verilog (DESIGN=$DESIGN CONFIG=$XS_CONFIG ISSUE=$XS_ISSUE DIFFTEST=$XS_DIFFTEST_CONFIG EXT_LLC=$XS_EXTERNAL_LLC) ---"
  rm -rf "$BUILD_DESIGN_DIR/build/rtl" "$BUILD_DESIGN_DIR/build/generated-src"
  mkdir -p "$BUILD_DESIGN_DIR/build/rtl"

  XS_MILL_TARGET="xiangshan.runMain"
  if grep -qE 'xiangshan\[\$\(CHISEL_VERSION\)\]' "$BUILD_DESIGN_DIR/Makefile"; then
    XS_MILL_TARGET="xiangshan[${XS_CHISEL_VERSION}].runMain"
  fi
  TOPMAIN_ARGS=(
    --target-dir build/rtl
    --config "$XS_CONFIG"
    --issue "$XS_ISSUE"
    --num-cores 1
    --difftest-config "$XS_DIFFTEST_CONFIG"
    --target systemverilog
    --firtool-opt "-O=release --disable-annotation-unknown --lowering-options=explicitBitcast,disallowLocalVariables,disallowPortDeclSharing,locationInfoStyle=none"
    --split-verilog
    --dump-fir
    --fpga-platform
  )
  if [[ "$XS_EXTERNAL_LLC" == "1" ]]; then
    TOPMAIN_ARGS+=(--external-llc)
  fi
  if [[ "$DESIGN" == "xs-v3" ]]; then
    # kunminghu-v3 emits self-contained SRAM RTL directly (no gen_sep_mem.sh / --repl-seq-mem).
    TOPMAIN_ARGS+=(--firtool-opt "--default-layer-specialization=disable")
  else
    TOPMAIN_ARGS+=(--firtool-opt "--repl-seq-mem --repl-seq-mem-file=XSTop.sv.conf")
    TOPMAIN_ARGS+=(--disable-all --remove-assert --disable-clockgate)
  fi
  (
    cd "$BUILD_DESIGN_DIR"
    NOOP_HOME="$BUILD_DESIGN_DIR" mill -i "-Djvm-xmx=${XS_JVM_XMX}" -Djvm-xss=256m "$XS_MILL_TARGET" top.TopMain "${TOPMAIN_ARGS[@]}"
    if [[ "$DESIGN" == "xs-v2" && -x ./scripts/gen_sep_mem.sh && -f build/rtl/XSTop.sv.conf ]]; then
      echo "--- [1b/5] Generate separated SRAM modules (gen_sep_mem.sh) ---"
      ./scripts/gen_sep_mem.sh ./scripts/vlsi_mem_gen build/rtl/XSTop.sv.conf build/rtl
    fi
  ) 2>&1 | tee "$LOG_DIR/01-verilog.log"
fi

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
tar -xzf "$RELEASE_TAR" -C "$STAGE_DIR/releases"
rm -rf "$BUILD_DESIGN_DIR/$RELEASE_NAME"
[[ -d "$RELEASE_HOME/build/rtl" ]] || { echo "ERROR: unpacked release RTL missing: $RELEASE_HOME/build/rtl" >&2; exit 1; }

FPGA_DIFF_DIR="$ENV_SCRIPTS_DIR/fpga_diff"
HOST_BUILD_HOME="$RELEASE_HOME"
HOST_DIFFTEST_SHA="$DIFFTEST_SHA"
if [[ ( "$DESIGN" == nutshell || "$DESIGN" == boom ) && ! -s "$RELEASE_HOME/build/rtl/FpgaTop.sv" ]]; then
  # Both pilot generators emit SimTop. Stage their common board shell and filelist
  # from the last shared SimTop revision, keeping the unified UVHS flow and GBus.
  SIMTOP_REV=3ce35f98494c9cda0ee665dd3d64a261ca0bc7d7
  if ! git -C "$ENV_SCRIPTS_DIR" cat-file -e "$SIMTOP_REV^{commit}"; then
    git -C "$ENV_SCRIPTS_DIR" fetch --no-tags --depth=1 origin "$SIMTOP_REV"
  fi
  git -C "$ENV_SCRIPTS_DIR" archive "$ENV_SCRIPTS_SHA" fpga_diff | tar -x -C "$STAGE_DIR"
  git -C "$ENV_SCRIPTS_DIR" archive "$SIMTOP_REV" fpga_diff/src/rtl/common \
    "fpga_diff/src/rtl/$DESIGN/SimTop_wrapper.sv" fpga_diff/tools/update_core_flist.sh | tar -x -C "$STAGE_DIR"
  FPGA_DIFF_DIR="$STAGE_DIR/fpga_diff"
  python3 - "$DESIGN" "$RELEASE_HOME/build/rtl/SimTop.sv" "$FPGA_DIFF_DIR/src/rtl/$DESIGN/SimTop_wrapper.sv" <<'PY'
import re, sys
from pathlib import Path

design, top, wrapper = sys.argv[1:]
sim = Path(top).read_text()
if design == "nutshell":
    # sim-verilog skips NutShell's bus flattening; preserve child .port names.
    sim = re.sub(r"(?<![\w.])(io_mmio|io_frontend)_(aw|ar|w|r|b)_(?:bits_)?", r"\1_\2", sim)
    Path(top).write_text(sim)
header = re.search(r"\bmodule\s+SimTop\s*\((.*?)\);", sim, re.S).group(1)
instance = re.search(r"\bSimTop\s+u_SimTop\s*\((.*?)\);", Path(wrapper).read_text(), re.S).group(1)
ports = set(re.findall(r"\b(\w+)\s*(?:,|$)", re.sub(r"//.*", "", header)))
missing = set(re.findall(r"\.(\w+)\s*\(", instance)) - ports
if missing:
    sys.exit(f"{design} SimTop.sv missing wrapper ports: {sorted(missing)}")
print(f"INFO: verified {design} SimTop.sv against {wrapper}")
PY

  if [[ ! -f "$RELEASE_HOME/difftest/src/test/csrc/plugin/fpga-relay/host/fpga_relay.h" ]]; then
    echo "INFO: $DESIGN difftest@$DIFFTEST_SHA lacks fpga-relay; building host at $DIFFTEST_HOST_FALLBACK_REF"
    HOST_BUILD_HOME="$STAGE_DIR/host-difftest-build"
    mkdir -p "$HOST_BUILD_HOME/build"
    cp -a "$RELEASE_HOME/build/generated-src" "$HOST_BUILD_HOME/build/"
    git init -q "$HOST_BUILD_HOME/difftest"
    git -C "$HOST_BUILD_HOME/difftest" fetch --depth=1 https://github.com/OpenXiangShan/difftest.git "$DIFFTEST_HOST_FALLBACK_REF"
    git -C "$HOST_BUILD_HOME/difftest" checkout -q FETCH_HEAD
    HOST_DIFFTEST_SHA=$(git -C "$HOST_BUILD_HOME/difftest" rev-parse HEAD)
  fi
else
  if [[ ! -s "$RELEASE_HOME/build/rtl/FpgaTop.sv" ]]; then
    echo "ERROR: FpgaTop.sv missing in release RTL ($RELEASE_HOME/build/rtl/FpgaTop.sv); ensure difftest#1106 and Top.scala fpgaTop patch are applied" >&2
    exit 1
  fi
  echo "INFO: verified FpgaTop.sv ($(stat -c%s "$RELEASE_HOME/build/rtl/FpgaTop.sv") bytes)"
fi

echo "--- [3/5] Build fpga-host (GBus/XDMA relay-capable) ---"
NOOP_HOME="$HOST_BUILD_HOME" DESIGN_DIR="$HOST_BUILD_HOME" make -C "$HOST_BUILD_HOME/difftest" fpga-host \
  RELEASE=1 FPGA=1 DIFFTEST_PERFCNT=1 USE_XDMA_H2C=1 \
  USE_THREAD_MEMPOOL=1 DIFFTEST_FAST_REF=1 DIFFTEST_FORK_REF=1 \
  2>&1 | tee "$LOG_DIR/03-fpga-host.log"
FPGA_HOST_BIN="$HOST_BUILD_HOME/build/fpga-host"
[[ -x "$FPGA_HOST_BIN" ]] || { echo "ERROR: fpga-host binary missing: $FPGA_HOST_BIN" >&2; exit 1; }
if ldd "$FPGA_HOST_BIN" | grep -F libuvgbus >/dev/null; then
  echo "ERROR: fpga-host must NOT link libuvgbus.so" >&2
  exit 1
fi

if ! grep -aqF FPGA_RELAY_LISTEN "$FPGA_HOST_BIN"; then
  echo "ERROR: fpga-host lacks FPGA relay support (missing FPGA_RELAY_LISTEN)" >&2
  exit 1
fi

echo "--- [4/5] Verify NEMU REF .so ABI ---"
NEMU_SO_SRC=${NEMU_SO:-$DEFAULT_NEMU_SO}
[[ -f "$NEMU_SO_SRC" ]] || { echo "ERROR: NEMU REF .so not found: $NEMU_SO_SRC" >&2; exit 1; }
NEMU_SYMS=$(nm -D "$NEMU_SO_SRC")
for sym in difftest_init difftest_exec difftest_memcpy difftest_csrcpy difftest_display; do
  if ! grep -qE "[[:space:]]T[[:space:]]+${sym}$" <<< "$NEMU_SYMS"; then
    echo "ERROR: NEMU REF .so missing required symbol: $sym ($NEMU_SO_SRC)" >&2
    exit 1
  fi
done
NEMU_FAST_REF=0
if grep -qE "[[:space:]]T[[:space:]]+difftest_set_exec_mode$" <<< "$NEMU_SYMS"; then
  NEMU_FAST_REF=1
fi
echo "INFO: NEMU REF .so verified: $NEMU_SO_SRC (fast_ref=$NEMU_FAST_REF)"
NEMU_SO_STAGE="$STAGE_DIR/riscv64-nemu-interpreter-so"
cp -f "$NEMU_SO_SRC" "$NEMU_SO_STAGE"

echo "--- [5/5] Build UVHS VP1902 (V1) bitstream (slot=$BOARD_SLOT clocks='$UVHS_V1_GLOBAL_CLOCKS') ---"
PRJ_SUFFIX="ci-${BUNDLE_ID}"
PRJ_NAME="fpga_uvhs_${CPU}-${PRJ_SUFFIX}"
UVHS_WORK_DIR="$STAGE_DIR/uvhs-out/$PRJ_NAME"
ANCHOR_MGR="$ENV_SCRIPTS_DIR/fpga_diff/uvhs/compilation/anchor_manager.py"
ANCHOR_DCP_USED=""
ANCHOR_PROMOTED=""

# Resolve the golden incremental anchor for this design and slot.
if [[ "$UVHS_ENABLE_INCR_ANCHOR" == 1 && ( "$DESIGN" != nutshell || "$FORCE_BUILD" != 1 ) ]]; then
  if resolve_out=$(python3 "$ANCHOR_MGR" resolve \
      --root "$ANCHOR_ROOT" \
      --design "$DESIGN" \
      --chip "$BOARD_SLOT" \
      --vivado-version "$ANCHOR_VIVADO_VERSION" 2>"$LOG_DIR/anchor-resolve.err"); then
    read -r ANCHOR_DCP_USED ANCHOR_SHA < <(python3 -c '
import json, sys
anchor = json.load(sys.stdin)
print(anchor["dcp"], anchor["sha256"])
' <<< "$resolve_out")
    echo "INFO: using golden incremental anchor for $DESIGN/$BOARD_SLOT: $ANCHOR_DCP_USED (mode=$UVHS_PNR_INCR_MODE)"
  else
    echo "INFO: no valid golden anchor yet for $DESIGN/$BOARD_SLOT ($(tr '\n' ' ' < "$LOG_DIR/anchor-resolve.err")); running cold PnR"
  fi
fi

# Seed libpcre.so.1 compat library for hosts without system PCRE1 (e.g. Ubuntu 24.04 open102/open103).
COMPAT_PCRE="${UVHS_COMPAT_LIB_DIR:-/nfs/home/youkunlin/uvhs-ci/compat-lib}/libpcre.so.1"
if [[ -f "$COMPAT_PCRE" ]]; then
  mkdir -p "$UVHS_WORK_DIR/.uvhs-runtime-lib"
  ln -sfn "$COMPAT_PCRE" "$UVHS_WORK_DIR/.uvhs-runtime-lib/libpcre.so.1"
  export LD_LIBRARY_PATH="$(dirname "$COMPAT_PCRE")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
fi

UVHS_TARGET=uvhs
if (( FRONTEND_ONLY )); then
  UVHS_TARGET=uvhs_frontend
fi

MAKE_UVHS_ARGS=(
  -C "$FPGA_DIFF_DIR" "$UVHS_TARGET"
  ENV_SCRIPTS_HOME="$STAGE_DIR/uvhs-out"
  FPGA_BACKEND=uvhs
  UVHS_PLATFORM=V1
  CPU="$CPU"
  NO_DIFF=0
  DIFFTEST_HOSTIF=GBUS
  UVHS_KEEP_FPGAS="$BOARD_SLOT"
  UVHS_V1_GLOBAL_CLOCKS="$UVHS_V1_GLOBAL_CLOCKS"
  UVHS_PROBE_TCL=
  VIVADO_JOBS="$VIVADO_JOBS"
  UVHS_PNR_MAX_THREADS="$UVHS_PNR_MAX_THREADS"
  UVHS_PNR_BIT_THREADS="$UVHS_PNR_BIT_THREADS"
  UVHS_PNR_STRATEGY="$UVHS_PNR_STRATEGY"
  UVHS_PNR_SKIP_UTIL="$UVHS_PNR_SKIP_UTIL"
  UVHS_PNR_DUMP_PRE_WR_BIT="$UVHS_PNR_DUMP_PRE_WR_BIT"
  CORE_DIR="$RELEASE_HOME/build"
  SUFFIX="$PRJ_SUFFIX"
)
if [[ -n "$UVHS_PNR_MAX_PROCESSES" ]]; then
  MAKE_UVHS_ARGS+=(UVHS_PNR_MAX_PROCESSES="$UVHS_PNR_MAX_PROCESSES")
fi
if [[ -n "$RTL_INCLUDE" ]]; then
  MAKE_UVHS_ARGS+=(RTL_INCLUDE="$RTL_INCLUDE")
fi
if [[ -n "$ANCHOR_DCP_USED" ]]; then
  MAKE_UVHS_ARGS+=(
    UVHS_PNR_INCR_DCP="$ANCHOR_DCP_USED"
    UVHS_PNR_INCR_SHA256="$ANCHOR_SHA"
    UVHS_PNR_INCR_MODE="$UVHS_PNR_INCR_MODE"
    UVHS_PNR_INCR_FPGA="$BOARD_SLOT"
  )
fi

# Host-wide OOM guard: serialize heavy UVHS/Vivado PnR across parallel repos on 125 GiB x3d hosts.
if (( ! FRONTEND_ONLY )); then
  mkdir -p "$(dirname "$HEAVY_BUILD_LOCK")"
  echo "INFO: waiting for host-wide heavy build lock: $HEAVY_BUILD_LOCK"
  LOCK_WAIT_START=$(date +%s)
  exec 9>"$HEAVY_BUILD_LOCK"
  flock -x 9
  LOCK_WAIT_SEC=$(( $(date +%s) - LOCK_WAIT_START ))
  echo "INFO: acquired $HEAVY_BUILD_LOCK after ${LOCK_WAIT_SEC}s"
  RAM_WAIT_DEADLINE=$(( $(date +%s) + RAM_WAIT_TIMEOUT_SEC ))
  while :; do
    avail_kb=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)
    avail_gb=$(( avail_kb / 1024 / 1024 ))
    if (( avail_gb >= MIN_AVAIL_RAM_GB )); then
      echo "INFO: MemAvailable=${avail_gb} GiB >= MIN_AVAIL_RAM_GB=${MIN_AVAIL_RAM_GB} GiB; starting UVHS PnR"
      break
    fi
    if (( $(date +%s) >= RAM_WAIT_DEADLINE )); then
      echo "ERROR: timed out waiting for MemAvailable >= ${MIN_AVAIL_RAM_GB} GiB (current=${avail_gb} GiB)" >&2
      flock -u 9 || true
      exec 9>&-
      exit 1
    fi
    echo "INFO: MemAvailable=${avail_gb} GiB < MIN_AVAIL_RAM_GB=${MIN_AVAIL_RAM_GB} GiB; sleeping 60s before starting UVHS PnR"
    sleep 60
  done
  free -h || true
else
  LOCK_WAIT_SEC=0
  free -h || true
fi

UVHS_RC=0
"${TIME_CMD[@]}" make "${MAKE_UVHS_ARGS[@]}" 2>&1 | tee "$LOG_DIR/05-uvhs.log" || UVHS_RC=$?

if (( ! FRONTEND_ONLY )); then
  # Release heavy build lock immediately after UVHS/Vivado exits.
  flock -u 9 || true
  exec 9>&-
  echo "INFO: released $HEAVY_BUILD_LOCK (uvhs_rc=$UVHS_RC)"
fi

if (( UVHS_RC != 0 )); then
  exit "$UVHS_RC"
fi

FRONTEND_LOG="$UVHS_WORK_DIR/frontend_run.log"
BACKEND_LOG="$UVHS_WORK_DIR/backend_run.log"
HW_DAT="$UVHS_WORK_DIR/hw.dat"

[[ -f "$FRONTEND_LOG" ]] && cp -f "$FRONTEND_LOG" "$LOG_DIR/frontend_run.log"
if (( FRONTEND_ONLY )); then
  grep -Fxq UVHS_FRONTEND_SUCCESS "$FRONTEND_LOG" || {
    echo "ERROR: UVHS frontend did not report UVHS_FRONTEND_SUCCESS" >&2
    exit 1
  }
  echo "UVHS_CI_FRONTEND_ONLY_SUCCESS bundle_id=$BUNDLE_ID"
  exit 0
fi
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

# Extract timing/DRC metrics and promote golden incremental anchor when eligible.
METRICS_JSON="$STAGE_DIR/metrics.json"
python3 - "$BACKEND_LOG" "$HW_DAT" "$BOARD_SLOT" "$METRICS_JSON" <<'PY'
import json, re, sys
from pathlib import Path

be_log, hw_dat, slot, out_json = sys.argv[1:]
be_text = Path(be_log).read_text(errors="replace")
b, f = slot.upper().split(".")
slot_dir = Path(hw_dat) / "Compile" / "PnR" / b / f
# VP1902 uses Task_strategy_0 as well as Strategy_<name>. Never combine
# a checkpoint from one strategy with another strategy's Vivado log.
dcps = list(slot_dir.rglob("bitstream/pnr_pre_wr_bit.dcp"))
if len(dcps) > 1:
    sys.exit(f"Expected a single PnR strategy for {slot}, found {dcps}")
if dcps:
    pnr_log = dcps[0].parents[1] / "Log" / "pnr_vivado.log"
else:
    pnr_logs = list(slot_dir.rglob("Log/pnr_vivado.log"))
    pnr_log = pnr_logs[0] if len(pnr_logs) == 1 else None
pnr_text = pnr_log.read_text(errors="replace") if pnr_log and pnr_log.is_file() else ""
combined = be_text + "\n" + pnr_text

number = r"([+-]?\d+(?:\.\d+)?)"
metric = r"\b{}(?:\(ns\))?[ \t:=|]+" + number
slacks = {key: re.findall(metric.format(key), combined) for key in ("WNS", "TNS", "WHS")}
# The post-route summary lists two endpoint counts between TNS and WHS.
summary = re.findall(
    r"WNS\(ns\).*TNS\(ns\).*WHS\(ns\).*\n[- \t]+\n\s*"
    rf"{number}\s+{number}\s+\d+\s+\d+\s+{number}", pnr_text)
if summary:
    for key, value in zip(("WNS", "TNS", "WHS"), summary[-1]):
        slacks[key].append(value)
# Preserve UVHS's final signoff WNS in preference to intermediate Vivado values.
slacks["WNS"].extend(re.findall(r"\(WNS:\s*" + number + r"\)", be_text))
drc_m = re.findall(r"\bDRC\s+(?:errors?|violations?)[:= \t]+(\d+)", combined, re.I)
drc_m += re.findall(r"(?:\bDRC finished|\breport_drc\b).*?(\d+)\s+errors?\b", combined, re.I)
drc_m += re.findall(r"report_drc completed.*\n[^\n]*?\b(\d+)\s+errors?\b", combined, re.I)

data = {
    **{key.lower() + "_ns": float(vals[-1]) if vals else None for key, vals in slacks.items()},
    "drc_errors": max(map(int, drc_m)) if drc_m else None,
    "pre_wr_bit_dcp": str(dcps[0]) if dcps else "",
}
with open(out_json, "w", encoding="utf-8") as fh:
    json.dump(data, fh, indent=2)
PY

if [[ "$UVHS_PROMOTE_ANCHOR" == 1 && "$UVHS_PNR_DUMP_PRE_WR_BIT" == 1 && -z "$ANCHOR_DCP_USED" ]]; then
  read -r PROM_DCP PROM_WNS PROM_WHS PROM_DRC < <(python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
print(m["pre_wr_bit_dcp"] or "-", m["wns_ns"] if m["wns_ns"] is not None else "-", m["whs_ns"] if m["whs_ns"] is not None else "-", m["drc_errors"] if m["drc_errors"] is not None else "-")
' "$METRICS_JSON")
  if [[ "$PROM_DCP" != "-" && "$PROM_WNS" != "-" && "$PROM_WHS" != "-" && "$PROM_DRC" != "-" ]]; then
    if prom_out=$(python3 "$ANCHOR_MGR" promote \
        --root "$ANCHOR_ROOT" \
        --design "$DESIGN" \
        --chip "$BOARD_SLOT" \
        --tag "${DESIGN_SHA:0:7}" \
        --dcp "$PROM_DCP" \
        --vivado-version "$ANCHOR_VIVADO_VERSION" \
        --git-commit "$DESIGN_SHA" \
        --wns "$PROM_WNS" \
        --whs "$PROM_WHS" \
        --drc-errors "$PROM_DRC" 2>&1); then
      ANCHOR_PROMOTED=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["active"])' "$prom_out")
      echo "INFO: promoted golden anchor for $DESIGN/$BOARD_SLOT: $ANCHOR_PROMOTED"
    else
      echo "INFO: skipped anchor promotion (non-golden or gated): $prom_out"
    fi
  else
    echo "INFO: skipped anchor promotion (dcp=$PROM_DCP wns=$PROM_WNS whs=$PROM_WHS drc=$PROM_DRC)"
  fi
fi

FINISHED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
END_EPOCH=$(date +%s)
DURATION_SEC=$((END_EPOCH - START_EPOCH))

MANIFEST_PATH="$STAGE_DIR/manifest.json"
python3 - "$MANIFEST_PATH" "$HW_DAT" "$FPGA_HOST_BIN" "$NEMU_SO_STAGE" "$FRONTEND_LOG" "$BACKEND_LOG" "$LOG_DIR/time.log" "$METRICS_JSON" \
  "$BUNDLE_ID" "$DESIGN" "$CPU" "$BOARD_SLOT" "$UVHS_V1_GLOBAL_CLOCKS" \
  "$DESIGN_SHA" "$DIFFTEST_SHA" "$HOST_DIFFTEST_SHA" "$ENV_SCRIPTS_SHA" "$BUILD_HOST" \
  "$STARTED_AT" "$FINISHED_AT" "$DURATION_SEC" \
  "$XS_CONFIG" "$RTL_INCLUDE" "$UVHS_PNR_STRATEGY" "$UVHS_PNR_MAX_THREADS" "$UVHS_PNR_BIT_THREADS" \
  "$ANCHOR_DCP_USED" "$ANCHOR_PROMOTED" "$NEMU_FAST_REF" "$LOCK_WAIT_SEC" <<'PY'
import glob, hashlib, json, os, re, sys

(
    manifest_path, hw_dat, fpga_host, nemu_so, fe_log, be_log, time_log, metrics_json,
    bundle_id, design, cpu, board_slot, global_clocks,
    design_sha, difftest_sha, host_difftest_sha, env_sha, build_host,
    started_at, finished_at, duration_sec,
    xs_config, rtl_include, pnr_strategy, pnr_max_threads, pnr_bit_threads,
    anchor_used, anchor_promoted, nemu_fast_ref, lock_wait_sec,
) = sys.argv[1:]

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
metrics = json.load(open(metrics_json)) if os.path.isfile(metrics_json) else {}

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
    "schema_version": 2,
    "bundle_id": bundle_id,
    "design": design,
    "cpu": cpu,
    "board_slot": board_slot,
    "global_clocks": global_clocks,
    "xs_config": xs_config,
    "rtl_include": rtl_include,
    "design_sha": design_sha,
    "difftest_sha": difftest_sha,
    "host_difftest_sha": host_difftest_sha,
    "env_scripts_sha": env_sha,
    "build_host": build_host,
    "started_at": started_at,
    "finished_at": finished_at,
    "duration_sec": int(duration_sec),
    "lock_wait_sec": int(lock_wait_sec),
    "peak_mem_mb": max(uv_peak_mb) if uv_peak_mb else None,
    "peak_rss_mb": peak_rss_mb,
    "wns_ns": metrics.get("wns_ns"),
    "tns_ns": metrics.get("tns_ns"),
    "whs_ns": metrics.get("whs_ns"),
    "drc_errors": metrics.get("drc_errors"),
    "clk5_mhz": float(clk_match[-1]) if clk_match else None,
    "pnr_strategy": pnr_strategy,
    "pnr_max_threads": pnr_max_threads,
    "pnr_bit_threads": pnr_bit_threads,
    "incr_anchor_used": anchor_used,
    "anchor_promoted": anchor_promoted,
    "nemu_fast_ref": bool(int(nemu_fast_ref)),
    "frontend_ok": "UVHS_FRONTEND_SUCCESS" in fe_text.splitlines(),
    "backend_ok": "UVHS_BACKEND_SUCCESS" in be_text.splitlines(),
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
    fh.write(f"| Design / CPU | `{m['design']}` / `{m['cpu']}` (`{m.get('xs_config') or '-'}`) |\n")
    fh.write(f"| Build Host | `{m['build_host']}` |\n")
    fh.write(f"| Target Slot | `{m['board_slot']}` (clocks `{m['global_clocks']}`) |\n")
    fh.write(f"| Design SHA | `{m['design_sha'][:12]}` |\n")
    fh.write(f"| DiffTest SHA | `{m['difftest_sha'][:12]}` |\n")
    fh.write(f"| env-scripts SHA | `{m['env_scripts_sha'][:12]}` |\n")
    fh.write(f"| PnR Strategy / Threads | `{m.get('pnr_strategy')}` / `{m.get('pnr_max_threads')}` (bit `{m.get('pnr_bit_threads')}`) |\n")
    fh.write(f"| Incremental Anchor | used=`{m.get('incr_anchor_used') or '-'}` promoted=`{m.get('anchor_promoted') or '-'}` |\n")
    fh.write(f"| Duration (lock wait) | `{m['duration_sec']}s` (`{m.get('lock_wait_sec', 0)}s`) |\n")
    fh.write(f"| UVHS Peak Mem / RSS | `{m['peak_mem_mb']} MB` / `{m['peak_rss_mb']} MB` |\n")
    fh.write(f"| WNS / WHS / TNS / DRC | `{m['wns_ns']}` / `{m.get('whs_ns')}` / `{m['tns_ns']}` ns / `{m.get('drc_errors')}` |\n")
    fh.write(f"| clk5_p | `{m['clk5_mhz']} MHz` |\n")
    fh.write(f"| Markers | frontend=`{m['frontend_ok']}` backend=`{m['backend_ok']}` fast_ref=`{m.get('nemu_fast_ref')}` |\n\n")
PY
fi

echo "UVHS_CI_BUILD_SUCCESS bundle_id=$BUNDLE_ID duration_sec=$DURATION_SEC"
