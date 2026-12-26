#!/bin/sh
# Proves anchor.rs, after checking that the proved body is still the shipped one.
set -eu
here=$(cd "$(dirname "$0")" && pwd); top=$here/../..
work=$(mktemp -d "${TMPDIR:-/tmp}/vlt.XXXXXX"); trap 'rm -rf "$work"' EXIT
squash() { tr -d ' \n' ; }
for f in require_successor standing; do
  sed -n "/^\/\/ BODY $f\$/,/^\/\/ END/p" "$here/anchor.rs" | grep -v '^//' | grep -v '//@$' | squash > "$work/proved"
  awk "/^pub fn $f</{on=1;next} on&&/^}/{exit} on" "$top/crates/vault-protocol/src/rules.rs" | squash > "$work/shipped"
  [ -s "$work/shipped" ] && cmp "$work/proved" "$work/shipped" || { echo "FAIL  the proved $f is not the shipped code"; exit 1; }
done
[ "$(grep -h '^pub const MAX_CATCH_UP' "$here/anchor.rs" "$top/crates/vault-protocol/src/rules.rs" | sort -u | wc -l)" -eq 1 ] || { echo "FAIL  MAX_CATCH_UP differs"; exit 1; }
RUSTUP_HOME=$top/.tools/rustup RUSTUP_TOOLCHAIN=1.100.1-aarch64-apple-darwin "$top/.tools/verus-arm64-macos/verus" --triggers-mode silent "$here/anchor.rs"
