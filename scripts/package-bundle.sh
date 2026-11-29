#!/bin/sh
# Pack a self-contained library bundle (macOS, Windows), with its notices.
#
#   scripts/package-bundle.sh BUNDLE NAME VERSION PLATFORM LICENSE_FILE [DEVICE] -> NAME-PLATFORM.tar.gz
#
# Unlike scripts/package-library.sh (Linux), the Julia runtime stays in the bundle: no
# shared artifact is split off. On Windows the bundle has no privatized runtime (juliac
# does not implement it there), so the library loads from C and Python but not into Julia.
set -eu
B=$1 NAME=$2 VERSION=$3 PLAT=$4 LIC=$5 DEVICE=${6:-}
HERE=$(cd "$(dirname "$0")" && pwd)
S=$(mktemp -d); mkdir "$S/$NAME"; cp -a "$B"/. "$S/$NAME"/
rm -rf "$S/$NAME/share"
cp "$LIC" "$S/$NAME/LICENSE"
cp "$HERE/THIRD_PARTY_NOTICES" "$S/$NAME/THIRD_PARTY_NOTICES"
JULIA=$(julia --startup-file=no -e 'print(VERSION)')
printf 'name = %s\nversion = %s\ncnlp_abi = 0.2\njulia = %s\nplatform = %s\ndevice = %s\n' \
    "$NAME" "$VERSION" "$JULIA" "$PLAT" "$DEVICE" > "$S/$NAME/VERSION"
OUT="$NAME-$PLAT.tar.gz"
tar -C "$S" -czf "$OUT" "$NAME"
rm -rf "$S"
echo "$OUT $(du -h "$OUT" | cut -f1) julia=$JULIA (runtime in the bundle)"
