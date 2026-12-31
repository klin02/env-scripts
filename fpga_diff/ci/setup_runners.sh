#!/usr/bin/env bash
set -euo pipefail

# Idempotent deployment script for lightweight BOOM GitHub Actions self-hosted runners.
# Deploys two runners per reachable x3d host under local NVMe:
#   /var/tmp/uvhs-ci-runners/boom-<host>-build  labels: uvhs-x3d,uvhs-build,<host>
#   /var/tmp/uvhs-ci-runners/boom-<host>-run    labels: uvhs-x3d,uvhs-run,<host>
#
# Usage:
#   bash fpga_diff/ci/setup_runners.sh [open102 open103 ...]
#   (Default hosts: open102 open103; open104 is supported once admin restores SSH login.)
#
# Security: fetches a short-lived registration token via gh api, passes it over stdin,
# and never prints or persists it in logs.

REPO=${RUNNER_REPO:-klin02/riscv-boom}
RUNNER_ROOT=${RUNNER_ROOT:-/var/tmp/uvhs-ci-runners}
SEED_DIR=${RUNNER_SEED_DIR:-/var/tmp/uvhs-ci-runner-youkunlin}
SEED_FALLBACK_HOST=${SEED_FALLBACK_HOST:-open102}
GH_BIN=${GH_BIN:-/nfs/home/youkunlin/.nvm/versions/node/v24.15.0/bin/gh}
RUNNER_URL="https://github.com/${REPO}"

UV_ROOT_VAL=${UV_ROOT:-/nfs/tools/UVHS/UVH_P5_0813}
UV_VIVADO_VAL=${UV_XILINX_VIVADO:-/nfs/tools/xilinx/2024.2/Vivado/2024.2}
UV_LICENSE_VAL=${UV_LICENSE:-8273@172.38.11.64}
PATH_VAL="/nfs/home/youkunlin/.local/bin:/nfs/home/youkunlin/.nvm/versions/node/v24.15.0/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# Known x3d fleet (open104 currently closes SSH post-auth; pass explicitly once restored).
KNOWN_HOSTS=(open102 open103 open104)
if (( $# > 0 )); then
  HOSTS=("$@")
else
  HOSTS=(open102 open103)
fi

if ! command -v "$GH_BIN" >/dev/null 2>&1; then
  GH_BIN=$(command -v gh)
fi

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

echo "=== Deploying runners for $REPO on hosts: ${HOSTS[*]} (fleet: ${KNOWN_HOSTS[*]}) ==="

for host in "${HOSTS[@]}"; do
  echo "--- Checking SSH to $host ---"
  if ! ssh "${SSH_OPTS[@]}" "$host" 'echo ok' >/dev/null 2>&1; then
    echo "WARN: skipping unreachable host $host (re-run: bash $0 $host once SSH is restored)" >&2
    continue
  fi

  # Ensure actions-runner binaries exist on host under RUNNER_ROOT/_seed or SEED_DIR.
  has_seed=$(ssh "${SSH_OPTS[@]}" "$host" "test -x '$SEED_DIR/bin/Runner.Listener' && echo local || (test -x '$RUNNER_ROOT/_seed/bin/Runner.Listener' && echo cached || echo missing)")
  if [[ "$has_seed" == "local" ]]; then
    host_seed="$SEED_DIR"
  elif [[ "$has_seed" == "cached" ]]; then
    host_seed="$RUNNER_ROOT/_seed"
  else
    echo "INFO: streaming actions-runner binaries from $SEED_FALLBACK_HOST:$SEED_DIR -> $host:$RUNNER_ROOT/_seed"
    ssh "${SSH_OPTS[@]}" "$host" "mkdir -p '$RUNNER_ROOT/_seed'"
    ssh "${SSH_OPTS[@]}" "$SEED_FALLBACK_HOST" \
      "tar -C '$SEED_DIR' --exclude='.runner' --exclude='.credentials' --exclude='.credentials_rsaparams' --exclude='.env' --exclude='.path' --exclude='.stop' --exclude='_diag' --exclude='_work' --exclude='runner-supervisor.log' -cf - ." \
      | ssh "${SSH_OPTS[@]}" "$host" "tar -C '$RUNNER_ROOT/_seed' -xf -"
    host_seed="$RUNNER_ROOT/_seed"
  fi

  for role in build run; do
    name="boom-${role}-${host}"
    dir="${RUNNER_ROOT}/boom-${host}-${role}"
    labels="uvhs-x3d,uvhs-${role},${host}"
    session="${name}"

    echo "--- Setting up $name at $host:$dir (labels=$labels) ---"
    already_cfg=$(ssh "${SSH_OPTS[@]}" "$host" "test -f '$dir/.runner' && echo yes || echo no")

    # Step 1: copy binaries, write .env/.path/run-forever.sh (no token needed).
    ssh "${SSH_OPTS[@]}" "$host" bash -s -- \
      "$name" "$dir" "$host_seed" "$RUNNER_ROOT" \
      "$UV_ROOT_VAL" "$UV_VIVADO_VAL" "$UV_LICENSE_VAL" "$PATH_VAL" <<'REMOTE_PREP'
set -euo pipefail
name=$1
dir=$2
seed=$3
runner_root=$4
uv_root=$5
uv_vivado=$6
uv_license=$7
path_val=$8

mkdir -p "$runner_root" "$dir"
if [[ ! -x "$dir/bin/Runner.Listener" ]]; then
  rsync -a --delete \
    --exclude='.runner' --exclude='.credentials' --exclude='.credentials_rsaparams' \
    --exclude='.env' --exclude='.path' --exclude='.stop' \
    --exclude='_diag' --exclude='_work' --exclude='runner-supervisor.log' \
    "$seed/" "$dir/"
fi

cat > "$dir/.env" <<EOF
HOME=/nfs/home/youkunlin
UV_ROOT=${uv_root}
UV_XILINX_VIVADO=${uv_vivado}
UV_LICENSE=${uv_license}
LANG=C.UTF-8
LC_ALL=C.UTF-8
EOF
printf '%s\n' "$path_val" > "$dir/.path"

cat > "$dir/run-forever.sh" <<EOF
#!/usr/bin/env bash
set -u
cd "${dir}"
while [[ ! -f .stop ]]; do
  echo "[\$(date -Is)] starting run.sh (${name})" >> runner-supervisor.log
  ./run.sh >> runner-supervisor.log 2>&1
  rc=\$?
  echo "[\$(date -Is)] run.sh exited rc=\$rc" >> runner-supervisor.log
  [[ -f .stop ]] && break
  sleep 5
done
EOF
chmod +x "$dir/run-forever.sh"
REMOTE_PREP

    # Step 2: register runner if not yet configured, passing token via stdin only.
    if [[ "$already_cfg" != "yes" ]]; then
      reg_token=$("$GH_BIN" api -X POST "repos/${REPO}/actions/runners/registration-token" --jq '.token')
      [[ -n "$reg_token" ]] || { echo "ERROR: failed to obtain registration token for $REPO" >&2; exit 1; }
      printf '%s\n' "$reg_token" | ssh "${SSH_OPTS[@]}" "$host" \
        "bash -c 'set -euo pipefail; IFS= read -r tok; cd \"\$1\"; ./config.sh --unattended --url \"\$2\" --token \"\$tok\" --name \"\$3\" --labels \"\$4\" --work _work --replace' _ '$dir' '$RUNNER_URL' '$name' '$labels'"
      unset reg_token
    fi

    # Step 3: ensure tmux supervisor is running.
    ssh "${SSH_OPTS[@]}" "$host" bash -s -- "$dir" "$session" <<'REMOTE_START'
set -euo pipefail
dir=$1
session=$2
rm -f "$dir/.stop"
if tmux has-session -t "$session" 2>/dev/null; then
  echo "INFO: tmux session $session already running on $(hostname -s)"
else
  tmux new-session -d -s "$session" "$dir/run-forever.sh"
  echo "INFO: started tmux session $session on $(hostname -s)"
fi
REMOTE_START
  done
done
