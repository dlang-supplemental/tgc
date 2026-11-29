#!/usr/bin/env bash
# Run the tgc-benchmark binary once with tgc and once with conservative.
# Usage:
#   benchmarks/run_pair.sh --bin PATH --job NAME --compiler NAME \
#       [--compiler-version STR] [--os OS] [--arch ARCH] [--commit SHA] \
#       [--emulated] [--out-dir DIR]
set -euo pipefail

bin=""
job=""
compiler=""
compiler_version=""
os_name=""
arch_name=""
commit=""
emulated=0
out_dir="bench-out"
passes=5

while [[ $# -gt 0 ]]; do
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
    --) shift; break ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

if [[ -z "$bin" ]]; then
  echo "--bin is required" >&2
  exit 2
fi

if [[ -f "${bin}.exe" && ! -f "$bin" ]]; then
  bin="${bin}.exe"
fi
if [[ ! "$bin" =~ ^(/|\./) ]]; then
  bin="./$bin"
fi
if [[ ! -f "$bin" && ! -x "$bin" ]]; then
  echo "benchmark binary not found: $bin" >&2
  exit 1
fi

mkdir -p "$out_dir"
# Safe filename fragment from the job name.
slug="${job:-bench}"
slug="${slug// /_}"

extra=(--passes="$passes" --compiler="$compiler" --job="$job")
if [[ -n "$compiler_version" ]]; then
  extra+=(--compiler-version="$compiler_version")
fi
if [[ -n "$os_name" ]]; then
  extra+=(--os="$os_name")
fi
if [[ -n "$arch_name" ]]; then
  extra+=(--arch="$arch_name")
fi
if [[ -n "$commit" ]]; then
  extra+=(--commit="$commit")
fi
if [[ "$emulated" -eq 1 ]]; then
  extra+=(--emulated)
fi

echo "running $bin with gc:tgc"
"$bin" --DRT-gcopt=gc:tgc --gc-name=tgc --json "$out_dir/${slug}-tgc.json" "${extra[@]}"

echo "running $bin with gc:conservative"
"$bin" --DRT-gcopt=gc:conservative --gc-name=conservative --json "$out_dir/${slug}-conservative.json" "${extra[@]}"

echo "wrote $out_dir/${slug}-tgc.json and $out_dir/${slug}-conservative.json"
