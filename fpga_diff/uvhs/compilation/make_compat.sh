#!/usr/bin/env bash
set -euo pipefail

real_make=/usr/bin/make
script_dir=$(cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)
compat=$script_dir/shell_compat.sh

makefile=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  arg=${args[i]}
  case "$arg" in
    -f|--file|--makefile)
      if ((i + 1 < ${#args[@]})); then
        makefile=${args[i + 1]}
      fi
      ;;
    --file=*|--makefile=*)
      makefile=${arg#*=}
      ;;
  esac
done

if [[ -z $makefile && -f Makefile ]]; then
  makefile=Makefile
fi

if [[ -n $makefile && -f $makefile && -w $makefile ]]; then
  abs_mf=$(readlink -f -- "$makefile" 2>/dev/null || true)
  if [[ $abs_mf == */hw.dat/* ]]; then
    if grep -Eq '(patched_vivado|uv_shell|uvhs2_shell|until[[:space:]]+sh[[:space:]]+-c)' "$abs_mf"; then
      bash "$compat" patch-makefile "$abs_mf"
    fi
  fi
fi

exec "$real_make" "$@"
