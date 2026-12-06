#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
ulimit -c 0
topic="$PWD/research/testing"
work="$PWD/.zig-cache/research/testing"
cpu="${BENCH_CPU:-2}"
mkdir -p "$work"/{tmp,uv,python,cache}
export TMPDIR="$work/tmp" UV_CACHE_DIR="$work/uv" UV_PYTHON_INSTALL_DIR="$work/python"
export UV_PYTHON_DOWNLOADS=automatic UV_PYTHON_PREFERENCE=only-managed
export XDG_CACHE_HOME="$work/cache" GIT_CEILING_DIRECTORIES="$work" CCACHE_DISABLE=1
export PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 PYTHONHASHSEED=0 TERM=dumb LC_ALL=C
limit=(prlimit --as=1500000000 -- taskset -c "$cpu")
case "${1:-all}" in
  all|tree|mutmut) ;;
  *) printf 'usage: %s [all|tree|mutmut]\n' "$0" >&2; exit 64 ;;
esac
printf 'kernel=%s\n' "$(uname -rm)"
lscpu | sed -n '/^Model name:/p; /^Core(s) per socket:/p; /^Socket(s):/p; /^Thread(s) per core:/p'
sed -n '1p' /proc/meminfo
printf 'filesystem=%s cpu=%s page_bytes=%s as_limit_bytes=1500000000\n' "$(findmnt -T . -no FSTYPE)" "$cpu" "$(getconf PAGESIZE)"
if [[ ${1:-all} != mutmut ]]; then
  cc --version | sed -n '1p'
  "${limit[@]}" cc -std=c17 -O3 -Wall -Wextra -Werror "$topic/tree.c" -o "$work/tree"
  printf 'prototype_elf_bytes=%s\n' "$(wc -c < "$work/tree")"
  "${limit[@]}" python3 "$topic/measure.py" tree "$work"
fi
if [[ ${1:-all} != tree ]]; then
  "${limit[@]}" uv python install --no-bin 3.13.12 >&2
  "${limit[@]}" uv venv --allow-existing --python 3.13.12 "$work/mutmut-venv" >&2
  "${limit[@]}" uv pip sync --python "$work/mutmut-venv/bin/python" "$topic/mutmut-requirements.txt" >&2
  "${limit[@]}" "$work/mutmut-venv/bin/python" "$topic/measure.py" mutmut "$work"
fi
