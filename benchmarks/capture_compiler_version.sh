#!/bin/sh
# Print the compiler identity lines used as the conservative GC version.
# Captures more than the first line so LDC's "based on DMD vX.Y.Z" frontend
# is recorded. Usage: sh benchmarks/capture_compiler_version.sh [ldc2|dmd|gdc]
set -eu
cmd="${1:-ldc2}"
if ! command -v "$cmd" >/dev/null 2>&1; then
  echo "capture_compiler_version: $cmd not found" >&2
  exit 1
fi
"$cmd" --version 2>&1 | awk '
  BEGIN { n = 0 }
  /^[ \t]*Registered Targets/ { exit }
  /^[ \t]*Copyright/ { exit }
  { print; n++; if (n >= 8) exit }
'
