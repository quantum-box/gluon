#!/bin/sh
# Checks the real design and, as a test of the model itself, copies with a defence removed.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
pv=${PROVERIF:-$here/../../.tools/bin/proverif}
work=$(mktemp -d "${TMPDIR:-/tmp}/vlt.XXXXXX"); trap 'rm -rf "$work"' EXIT
check='let (=hi, =hv) = (h(ei), h(ev)) in'
status=0
# name, contexts, digest check, extra query, leak, expected answers in query order
try() {
  sed -e "s/@AAD@/$2/" -e "s/@CHECK@/$3/" -e "s/@WEAK@/$4/" -e "s/@LEAK@/$5/" -e "s/@LEAKD@/${7:-}/" "$here/vault.pv.in" > "$work/$1.pv"
  "$pv" "$work/$1.pv" > "$work/$1.out" 2>&1 || { cat "$work/$1.out"; exit 1; }
  got=$(sed -n '/^Verification summary/,$p' "$work/$1.out" | sed -nE 's/^(Query|Weak secret).* (is true|is false|cannot be proved)( .*)?\.$/\2/p' | sed 's/is //;s/cannot be proved/unknown/' | tr '\n' ' ')
  if [ "$got" = "$6 " ]; then echo "ok    $1: $got"; else echo "FAIL  $1: got '$got' want '$6'"; sed -n '/^Verification summary/,$p' "$work/$1.out"; status=1; fi
}
# The leaked ones record limits, not defences. Whoever has the recovery code and a copy can read and
# forge. Whoever has the device secret and the box in memory can too, but never learns the root key.
# Answers: secret stays secret, root stays secret, what is read was saved, "nothing is ever read".
try design          x    "$check" "" "" "true true true false"
try without-context none "$check" "" "" "true true true false"
try without-digests x    ""       "" "" "true true true false"
try without-both    none ""       "" "" "true true false false"
try guessable-password x "$check" "weaksecret pw." "" "true true true false false"
try leaked-code     x    "$check" "" "| out(c, rec)" "false false false false"
try leaked-device   x    "$check" "" "" "false true false false" "| out(c, d)"

# Replacing the root key: everything old is known to the attacker. Each weakened copy keeps one old thing.
# name, password, recovery code, item key, expected answers
rotate() {
  sed -e "s/@PW@/$2/" -e "s/@REC@/$3/" -e "s/@IK@/$4/" "$here/rotation.pv.in" > "$work/$1.pv"
  "$pv" "$work/$1.pv" > "$work/$1.out" 2>&1 || { cat "$work/$1.out"; exit 1; }
  got=$(sed -n '/^Verification summary/,$p' "$work/$1.out" | sed -nE 's/^Query.* (is true|is false|cannot be proved)( .*)?\.$/\1/p' | sed 's/is //;s/cannot be proved/unknown/' | tr '\n' ' ')
  if [ "$got" = "$5 " ]; then echo "ok    $1: $got"; else echo "FAIL  $1: got '$got' want '$5'"; sed -n '/^Verification summary/,$p' "$work/$1.out"; status=1; fi
}
rotate rotation              newpw newrec newik "true true true false"
rotate rotation-old-password oldpw newrec newik "false false false false"
rotate rotation-old-code     newpw oldrec newik "false false false false"
rotate rotation-old-item-key newpw newrec oldik "false true true false"
exit $status
