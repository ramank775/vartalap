#!/usr/bin/env bash
# The Rust core links the app's own SQLite, which it meets only on the phone:
# every function it uses (packages/vartalap_core/rust/sqlite.symbols) must be in
# the libsqlite3.so of each kind of phone in FILE, and the core beside it.
#   scripts/core_gate.sh app.apk|app.aab
set -euo pipefail
file=$(realpath "$1")
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
unzip -q "$file" '*lib/*/libsqlite3.so' '*lib/*/libvartalap_core.so' -d "$dir"
nm=$(ls "${ANDROID_HOME:-$HOME/Android/Sdk}"/ndk/*/toolchains/llvm/prebuilt/*/bin/llvm-nm | sort -V | tail -1)
found=0
while read -r sqlite; do
  [ -f "$(dirname "$sqlite")/libvartalap_core.so" ] || { echo "no core beside $sqlite"; exit 1; }
  missing=$(comm -23 <(sort packages/vartalap_core/rust/sqlite.symbols) \
    <("$nm" -D --defined-only "$sqlite" | awk '{print $3}' | sort -u))
  [ -z "$missing" ] || { echo "${sqlite#"$dir"/} lacks:" $missing; exit 1; }
  found=$((found + 1))
done < <(find "$dir" -name libsqlite3.so)
[ "$found" -gt 0 ] || { echo "no libsqlite3.so in $file"; exit 1; }
echo "the Rust core has its SQLite on all $found kinds of phone"
