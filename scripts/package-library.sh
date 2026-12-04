#!/bin/sh
# Pack a library bundle with its notices, and the shared artifact of its runtime.
#
#   JULIA_LIBDIR=... scripts/package-library.sh BUNDLE NAME VERSION PLATFORM LICENSE_FILE [DEVICE]
#       -> NAME-PLATFORM.tar.gz
#
# The file name carries no version, so each release's asset has a stable URL; the version
# is in the VERSION file inside. The bundled Julia runtime is kept whole: its module
# initializers load every library it carries (SuiteSparse among them), so a pruned bundle
# fails in any process that is not Julia already (C, Python, cnlp solve). The GPL and LGPL
# sources go in a separate archive (scripts/gpl-sources.sh).
#
# A library can share files with other libraries through artifacts: archives named by a
# hash of their content, listed in the library's ARTIFACTS file as `NAME-HASH TARGET` lines.
# `cnlp install` fetches each once, from the library's release (NAME-HASH.artifact.tar.gz),
# into $CNLPLIB_HOME/artifacts/NAME-HASH, and links its files into the library's TARGET
# directory (scripts/link-artifacts.sh does the same for a check).
#
# The Julia runtime is shared that way, from the official Julia release itself. Each
# library's own copy of libjulia and libjulia-internal is renamed with a random prefix
# (privatized), so libraries loaded in one process, or into Julia, never share one; those stay
# in the library. Every other file of lib/julia that is byte for byte the official Julia's
# (JULIA_LIBDIR, default: the lib/julia of the `julia` on PATH, which must be the version the
# bundle was built with) is left out, and ARTIFACTS names `julia-VERSION lib/julia`: `cnlp
# install` takes that Julia's lib/julia from its official release (or a local juliaup copy of
# it) and links in what the library does not carry. A file that differs (a newer libstdc++
# that a dependency brings) stays in the library.
set -eu
B=$1 NAME=$2 VERSION=$3 PLAT=$4 LIC=$5 DEVICE=${6:-}
HERE=$(cd "$(dirname "$0")" && pwd)
S=$(mktemp -d); mkdir "$S/$NAME"; cp -a "$B"/. "$S/$NAME"/
# share/ goes, except the artifacts the bundle carries in share/julia/artifacts: a bundled
# runtime looks for artifacts only in its own depot (ExaModelsCompiler's BundleDepot), and a
# package it loads may need one (OpenSpecFun_jll, under SpecialFunctions)
if [ -d "$S/$NAME/share/julia/artifacts" ]; then
    mv "$S/$NAME/share/julia/artifacts" "$S/artifacts.keep"
    rm -rf "$S/$NAME/share"; mkdir -p "$S/$NAME/share/julia"
    mv "$S/artifacts.keep" "$S/$NAME/share/julia/artifacts"
else
    rm -rf "$S/$NAME/share"
fi
cp "$LIC" "$S/$NAME/LICENSE"
cp "$HERE/THIRD_PARTY_NOTICES" "$S/$NAME/THIRD_PARTY_NOTICES"
# the runtime the bundle carries: lib/..._libjulia.so.X.Y.Z (Linux), lib/..._libjulia.X.Y.Z.dylib
# (macOS); a Windows bundle keeps its runtime in bin/, under a name with no version
case "$PLAT" in
    linux-*) JULIA=$(ls "$B"/lib/*libjulia.so.*.*.* 2>/dev/null | sed -n 's/.*libjulia\.so\.//p' | head -1) ;;
    macos-*) JULIA=$(ls "$B"/lib/*libjulia.*.*.*.dylib 2>/dev/null | sed -n 's/.*libjulia\.\([0-9]*\.[0-9]*\.[0-9]*\)\.dylib$/\1/p' | head -1) ;;
    *) JULIA=$(julia --startup-file=no -e 'print(VERSION)') ;;
esac
[ -n "$JULIA" ] || { echo "no Julia runtime in $B"; exit 1; }
printf 'name = %s\nversion = %s\ncnlp_abi = 0.2\njulia = %s\nplatform = %s\ndevice = %s\n' \
    "$NAME" "$VERSION" "$JULIA" "$PLAT" "$DEVICE" > "$S/$NAME/VERSION"
OUT="$NAME-$PLAT.tar.gz"

# Windows: the runtime stays whole in the library (bin/, next to the library's DLL, is where
# Windows finds a DLL's dependencies), privatized by ExaModelsCompiler, which renames
# libjulia*.dll to <salt>julia*.dll: one that still has the standard name is not private
case "$PLAT" in windows-*)
    [ ! -e "$S/$NAME/bin/libjulia.dll" ] || { echo "$B/bin/libjulia.dll: the runtime is not privatized"; exit 1; }
    ls "$S/$NAME/bin/" | grep -Eq '^[a-z]{3}julia\.dll$' || { echo "no privatized runtime in $B/bin"; exit 1; }
    tar -C "$S" -czf "$OUT" "$NAME"
    rm -rf "$S"
    echo "$OUT $(du -h "$OUT" | cut -f1) julia=$JULIA (runtime carried whole)"
    exit 0 ;;
esac
case "$PLAT" in macos-*) SO='dylib' ;; *) SO='so' ;; esac

# the privatizing prefixes: one per runtime in the bundle (a joined chunked library has several)
SALTS=$(ls "$S/$NAME/lib" | sed -n "s/^\(.*\)_libjulia\.$SO\$/\1/p")
[ -n "$SALTS" ] || { echo "no privatized libjulia in $B/lib"; exit 1; }
private() { for s in $SALTS; do case "$1" in "${s}"_*) return 0 ;; esac; done; return 1; }
JL=${JULIA_LIBDIR:-$(julia --startup-file=no -e 'print(abspath(Sys.BINDIR, "..", "lib", "julia"))')}
V=$(julia --startup-file=no -e 'print(VERSION)')
[ -z "${JULIA_LIBDIR:-}" ] || V=$(ls "$JL"/../libjulia.so.*.*.* "$JL"/../libjulia.*.*.*.dylib 2>/dev/null |
    sed -n 's/.*libjulia\.so\.//p; s/.*libjulia\.\([0-9]*\.[0-9]*\.[0-9]*\)\.dylib$/\1/p' | head -1)
[ "$V" = "$JULIA" ] || { echo "$JL is Julia $V, but the bundle carries $JULIA"; exit 1; }
same() {   # the same file as the official one: a symlink to the same target, or the same bytes
    if [ -L "$1" ]; then [ -L "$2" ] && [ "$(readlink "$1")" = "$(readlink "$2")" ]
    else [ -f "$2" ] && [ ! -L "$2" ] && cmp -s "$1" "$2"; fi
}
n=0
for f in $(ls -A "$S/$NAME/lib/julia"); do
    private "$f" && continue
    same "$S/$NAME/lib/julia/$f" "$JL/$f" && { rm "$S/$NAME/lib/julia/$f"; n=$((n + 1)); }
done
printf 'julia-%s lib/julia\n' "$JULIA" > "$S/$NAME/ARTIFACTS"

# No file may need a newer glibc than the official Julia does, or the library loads only on
# machines as new as the one that built it. A build machine with a newer system libstdc++ than
# Julia's own puts that one in the bundle (Julia loads the newer of the two; the builds set
# JULIA_PROBE_LIBSTDCXX=0 against this), and it needs that machine's glibc.
# (a Linux library only)
glibc_max() { objdump -T "$1" 2>/dev/null | grep -o 'GLIBC_2\.[0-9]*' | sort -t. -k2 -n -u | tail -1; }
limit=""
case "$PLAT" in linux-*) ;; *) JL=/nonexistent ;; esac
for f in "$JL"/*.so*; do
    [ -f "$f" ] || continue
    g=$(glibc_max "$f"); [ -n "$g" ] || continue
    [ -z "$limit" ] || [ "${g#GLIBC_2.}" -gt "${limit#GLIBC_2.}" ] && limit=$g
done
bad=""
for f in $(find "$S/$NAME/lib" -type f -name '*.so*'); do
    [ -n "$limit" ] || break
    g=$(glibc_max "$f"); [ -n "$g" ] || continue
    [ "${g#GLIBC_2.}" -le "${limit#GLIBC_2.}" ] || bad="$bad\n  ${f#"$S/"} needs $g"
done
[ -z "$bad" ] || { printf "files need a newer glibc than the official Julia ($limit):$bad\n"; exit 1; }

tar -C "$S" -czf "$OUT" "$NAME"
rm -rf "$S"
echo "$OUT $(du -h "$OUT" | cut -f1) julia=$JULIA ($n runtime files from the official Julia)"
