#!/bin/sh
# Puts together the extension for Safari: that for Chrome, with the files here in the place of its own.
#   chrome/safari/copy.sh <folder>
set -eu
to=$1 here=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$to"
for from in "$here/../extension" "$here"; do
    (cd "$from" && find . -type f ! -name .DS_Store ! -name copy.sh) | while read -r f; do
        mkdir -p "$to/$(dirname "$f")"
        install -m 644 "$from/$f" "$to/$f"
    done
done
