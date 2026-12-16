#!/usr/bin/env bash
# One process group, log and working directory per test module.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
index=$1 compiler=$2 backend=$3
cd -- "$index"
mv -- "../$index.wasm" guest.wasm
if [[ -f ../$index.vm ]]; then
  {
    IFS= read -r -d '' prefix
    IFS= read -r -d '' filter
    read -r traps seconds
  } <"../$index.vm"
  "$dir/pen-bin" --allow-files "$PWD" -- --test-module "$prefix" "$filter" "$traps" "$seconds"
else
  # Cache a single large test module between edits and filter changes.
  # A full suite can stage hundreds of distinct modules. Keep those local.
  cache=
  if [[ $index == 1 && ! -f ../2.plan && $(stat -c %s guest.wasm) -ge 131072 ]]; then
    # shellcheck source=./aot.sh
    source "$dir/aot.sh"
    cache=$(guest_compiler="$compiler" guest_backend="$backend" aot_cache_path test-v1 2>/dev/null) || cache=
  fi
  if [[ -n $cache ]] && { [[ ! -e $cache ]] || [[ -d $cache && -w $cache && -O $cache && ! -L $cache ]]; }; then
    # wtime verifies the module key and library digest before reuse.
    # Pin a private copy for all tests in this plan.
    library=$("$compiler" build guest.wasm --backend "$backend" --cdylib --cache "$cache")
    cp --reflink=auto -- "$library" guest.so
  else
    "$compiler" guest.wasm --backend "$backend" --cdylib -o guest.so
  fi
  passed=0 failed=0
  while IFS= read -r -d '' name; do
    read -r kind tag flags seconds
    status=0
    timeout --foreground -k 1 "$seconds" "$dir/test-aot" "$name" "$kind" "$tag" "$flags" </dev/null || status=$?
    if [[ $status == 0 ]]; then
      echo "PASS $name"
      ((passed+=1))
    else
      if [[ $status == 124 ]]; then echo "execution deadline exceeded"; fi
      echo "FAIL $name (exit $status)"
      ((failed+=1))
    fi
  done <"../$index.plan"
  echo "$passed $failed" >tally
fi
rm -f -- guest.wasm guest.so
