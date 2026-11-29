#!/bin/sh
# Run the tgc-benchmark binary once with tgc and once with conservative.
# POSIX sh so it runs on FreeBSD VMs that do not ship bash.
# Usage:
#   sh benchmarks/run_pair.sh --bin PATH --job NAME --compiler NAME \
#       [--compiler-version STR] [--os OS] [--arch ARCH] [--commit SHA] \
#       [--emulated] [--out-dir DIR]
set -eu

bin=""
job=""
compiler=""
compiler_version=""
os_name=""
arch_name=""
commit=""
emulated=0
stall_mb=""
out_dir="bench-out"
passes=5

while [ $# -gt 0 ]; do
  case "$1" in
    --bin) bin="$2"; shift 2 ;;
    --job) job="$2"; shift 2 ;;
    --compiler) compiler="$2"; shift 2 ;;
    --compiler-version) compiler_version="$2"; shift 2 ;;
    --os) os_name="$2"; shift 2 ;;
    --arch) arch_name="$2"; shift 2 ;;
    --commit) commit="$2"; shift 2 ;;
    --out-dir) out_dir="$2"; shift 2 ;;
    --passes) passes="$2"; shift 2 ;;
    --emulated) emulated=1; shift ;;
    --stall-mb) stall_mb="$2"; shift 2 ;;
    --) shift; break ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [ -z "$bin" ]; then
  echo "--bin is required" >&2
  exit 2
fi

if [ -f "${bin}.exe" ] && [ ! -f "$bin" ]; then
  bin="${bin}.exe"
fi
case "$bin" in
  /*|./*) ;;
  *) bin="./$bin" ;;
esac
if [ ! -f "$bin" ] && [ ! -x "$bin" ]; then
  echo "benchmark binary not found: $bin" >&2
  exit 1
fi

mkdir -p "$out_dir"
slug="${job:-bench}"
slug=$(printf '%s' "$slug" | tr ' ' '_')

set -- --passes="$passes" --compiler="$compiler" --job="$job"
if [ -n "$compiler_version" ]; then
  set -- "$@" --compiler-version="$compiler_version"
fi
if [ -n "$os_name" ]; then
  set -- "$@" --os="$os_name"
fi
if [ -n "$arch_name" ]; then
  set -- "$@" --arch="$arch_name"
fi
if [ -n "$commit" ]; then
  set -- "$@" --commit="$commit"
fi
if [ "$emulated" -eq 1 ]; then
  set -- "$@" --emulated
fi
if [ -n "$stall_mb" ]; then
  set -- "$@" --stall-mb="$stall_mb"
fi

echo "running $bin with gc:tgc"
"$bin" --DRT-gcopt=gc:tgc --gc-name=tgc --json "$out_dir/${slug}-tgc.json" "$@"

echo "running $bin with gc:conservative"
"$bin" --DRT-gcopt=gc:conservative --gc-name=conservative --json "$out_dir/${slug}-conservative.json" "$@"

echo "wrote $out_dir/${slug}-tgc.json and $out_dir/${slug}-conservative.json"
