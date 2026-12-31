#!/usr/bin/env bash
set -euo pipefail

# Provision dual lightweight self-hosted GitHub Actions runners (build + run)
# per x3d host on local NVMe for klin02/XiangShan.
#
# Usage:
#   setup_xs_runners.sh [open102 open103 ...]
#   setup_xs_runners.sh open104   # Once SSH login on open104 is restored!
#
# Layout on each host:
#   /var/tmp/uvhs-ci-runners/xs-<host>-build   labels: uvhs-x3d,uvhs-build,<host>
#   /var/tmp/uvhs-ci-runners/xs-<host>-run     labels: uvhs-x3d,uvhs-run,<host>
# Local _work dirs prevent NFS saturation and keep build/run concurrent on the same x3d.

REPO=${REPO:-klin02/XiangShan}
GH=${GH:-/nfs/home/youkunlin/.nvm/versions/node/v24.15.0/bin/gh}
RUNNER_SRC=${RUNNER_SRC:-/var/tmp/uvhs-ci-runner-youkunlin}
RUNNER_BASE=${RUNNER_BASE:-/var/tmp/uvhs-ci-runners}
RUNNER_VERSION=${RUNNER_VERSION:-2.321.0}
HOSTS=("$@")
if (( ${#HOSTS[@]} == 0 )); then
  HOSTS=(open102 open103)
fi

if [[ ! -x "$GH" ]]; then
  GH=$(command -v gh)
fi

echo "=== Provisioning $REPO runners on hosts: ${HOSTS[*]} ==="

get_reg_token() {
  "$GH" api -X POST "repos/${REPO}/actions/runners/registration-token" --jq '.token'
}

for host in "${HOSTS[@]}"; do
  echo "--- Checking SSH to $host ---"
  if ! ssh -o BatchMode=yes -o ConnectTimeout=10 "$host" "hostname" >/dev/null 2>&1; then
    echo "WARN: SSH to $host failed/closed; skipping (re-run '$0 $host' once SSH login is restored)"
    continue
  fi

  for role in build run; do
    name="xs-${role}-${host}"
    dir="${RUNNER_BASE}/xs-${host}-${role}"
    work="${dir}/_work"
    labels="uvhs-x3d,uvhs-${role},${host}"
    tmux_sess="uvhs-xs-${role}"

    existing=$("$GH" api "repos/${REPO}/actions/runners" --jq ".runners[] | select(.name==\"${name}\") | .status" 2>/dev/null || true)
    if [[ "$existing" == "online" ]]; then
      echo "INFO: runner $name already online; skipping registration"
      continue
    fi

    echo "--- Setting up $name ($dir, labels=$labels) ---"
    token=$(get_reg_token)

    ssh -o BatchMode=yes -o ConnectTimeout=15 "$host" bash -s -- \
      "$REPO" "$name" "$dir" "$work" "$labels" "$tmux_sess" "$RUNNER_SRC" "$RUNNER_VERSION" "$token" <<'REMOTE'
set -euo pipefail
repo=$1 name=$2 dir=$3 work=$4 labels=$5 tmux_sess=$6 src=$7 ver=$8 token=$9

mkdir -p "$dir" "$work"
chmod 755 "$dir" "$work"

if [[ ! -x "$dir/config.sh" ]]; then
  if [[ -d "$src/bin" && -d "$src/externals" ]]; then
    echo "INFO: copying pre-unpacked runner binaries from $src"
    cp -a "$src/bin" "$src/externals" "$src/config.sh" "$src/env.sh" "$src/run.sh" \
      "$src/run-helper.sh.template" "$src/run-helper.cmd.template" "$src/safe_sleep.sh" "$dir/"
  else
    echo "INFO: downloading actions-runner-linux-x64-${ver}.tar.gz"
    tmp_tar="/tmp/actions-runner-${ver}.tar.gz"
    curl -fsSL -o "$tmp_tar" "https://github.com/actions/runner/releases/download/v${ver}/actions-runner-linux-x64-${ver}.tar.gz"
    tar -xzf "$tmp_tar" -C "$dir"
    rm -f "$tmp_tar"
  fi
fi

# Stop any stale session for this exact runner name.
tmux kill-session -t "$tmux_sess" 2>/dev/null || true
rm -f "$dir/.stop"

if [[ -f "$dir/.runner" ]]; then
  "$dir/config.sh" remove --token "$token" >/dev/null 2>&1 || true
  rm -f "$dir/.runner" "$dir/.credentials" "$dir/.credentials_rsaparams"
fi

cat > "$dir/.env" <<'ENVEOF'
HOME=/nfs/home/youkunlin
UV_ROOT=/nfs/tools/UVHS/UVH_P5_0813
UV_XILINX_VIVADO=/nfs/tools/xilinx/2024.2/Vivado/2024.2
UV_LICENSE=8273@172.38.11.64
LANG=C.UTF-8
LC_ALL=C.UTF-8
ENVEOF

(
  cd "$dir"
  ./config.sh --unattended --replace \
    --url "https://github.com/${repo}" \
    --token "$token" \
    --name "$name" \
    --labels "$labels" \
    --work "$work"
)

cat > "$dir/run-forever.sh" <<EOF
#!/usr/bin/env bash
set -u
cd "$dir"
export PATH="/nfs/home/youkunlin/.local/bin:/nfs/home/youkunlin/.nvm/versions/node/v24.15.0/bin:\$PATH"
while [[ ! -f .stop ]]; do
  echo "[\$(date -Is)] starting run.sh ($name)" >> runner-supervisor.log
  ./run.sh >> runner-supervisor.log 2>&1
  rc=\$?
  echo "[\$(date -Is)] run.sh exited rc=\$rc" >> runner-supervisor.log
  [[ -f .stop ]] && break
  sleep 5
done
EOF
chmod +x "$dir/run-forever.sh"

# Ensure .path captures mill, gh, and standard system dirs.
printf '%s\n' "/nfs/home/youkunlin/.local/bin:/nfs/home/youkunlin/.nvm/versions/node/v24.15.0/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" > "$dir/.path"

tmux new-session -d -s "$tmux_sess" "$dir/run-forever.sh"
sleep 3
pgrep -af "$dir/bin/Runner.Listener" || true
REMOTE
  done
done

echo "=== Current runners on $REPO ==="
sleep 4
"$GH" api "repos/${REPO}/actions/runners" --jq '.runners[] | {id,name,status,busy,labels:[.labels[].name]}'
