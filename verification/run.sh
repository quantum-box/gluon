#!/bin/sh
# Every formal check, or only those named: run.sh [proverif] [verus] [kani]
# Tools live in .tools (not in git); see docs/verification.md.
set -eu
cd "$(dirname "$0")/.."
[ $# -gt 0 ] || set -- proverif verus kani
for tool; do
  case $tool in
    proverif) echo "== ProVerif: the design against a storage attacker"; verification/proverif/run.sh ;;
    verus) echo "== Verus: any number of events"; verification/verus/run.sh ;;
    kani)
      echo "== Kani: every input of a bounded size"
      export RUSTUP_HOME="$PWD/.tools/rustup" KANI_HOME="$PWD/.tools/kani" CARGO_TARGET_DIR="$PWD/target/kani"
      for p in vault-format vault-crypto vault-protocol; do .tools/bin/cargo-kani kani -p "$p" --output-format terse -j 4; done ;;
    *) echo "unknown check: $tool"; exit 2 ;;
  esac
done
echo "all formal checks passed: $*"
