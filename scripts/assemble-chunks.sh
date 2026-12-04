#!/bin/sh
# Join chunk bundles into one library bundle.
#
#   scripts/assemble-chunks.sh NAME OUT CHUNK_BUNDLE...
#       -> OUT/lib/libNAME.so (Linux), OUT/lib/libNAME.dylib (macOS), OUT/bin/libNAME.dll (Windows)
#
# Each CHUNK_BUNDLE is a bundle built by scripts/build-library.jl with CNLP_CHUNK set
# (NAME_k/lib/libNAME_k.so, its Julia runtime, its share/julia artifacts, and MODELS). The
# bundles are merged into OUT by moving their files (a file present in two of them must be the same file; the chunk
# bundles are consumed), and libNAME is written: a small C
# library that answers the library-level calls (cnlp_abi_version, cnlp_nmodels,
# cnlp_model_name) for all the models, and lists every libNAME_k as a dependency, so each
# model's symbols resolve into its chunk and consumers load the joined library exactly as a
# single one. On Linux and macOS a symbol looked up through a handle is also searched in the
# libraries that handle depends on. On Windows it is not (GetProcAddress searches the one
# DLL), so libNAME.dll exports each model symbol as a forwarder to its chunk's DLL
# (scripts/dll-exports.jl lists them), and imports one symbol from each chunk so the loader
# loads the chunks with it. Each chunk keeps its own (privatized) Julia runtime, which starts
# the first time one of its models is called.
set -eu
NAME=$1 OUT=$2; shift 2
HERE=$(cd "$(dirname "$0")" && pwd)
case "$(uname -s)" in
    Linux) OS=linux D=lib X=so ;;
    Darwin) OS=macos D=lib X=dylib ;;
    MINGW* | MSYS* | CYGWIN*) OS=windows D=bin X=dll ;;
    *) echo "assemble-chunks: unsupported system $(uname -s)"; exit 1 ;;
esac
mkdir -p "$OUT/$D"
SALTS=" " FWD=$(mktemp) ANCHORS="" I=0
: > "$OUT/MODELS"
LIBS=""
for B in "$@"; do
    C=$(basename "$B")
    [ -f "$B/$D/lib$C.$X" ] || { echo "$B: no $D/lib$C.$X"; exit 1; }
    case $OS in
    linux)
        # the dependency is recorded under the library's SONAME, which must be its file name
        S=$(readelf -d "$B/lib/lib$C.so" | sed -n 's/.*(SONAME).*\[\(.*\)\]/\1/p')
        [ -z "$S" ] || [ "$S" = "lib$C.so" ] || { echo "$B: SONAME $S is not lib$C.so"; exit 1; } ;;
    macos)
        # the dependency is recorded under the library's install name, found through the
        # joined library's rpath (@loader_path)
        S=$(otool -D "$B/lib/lib$C.dylib" | sed -n 2p)
        [ "$S" = "@rpath/lib$C.dylib" ] || { echo "$B: install name $S is not @rpath/lib$C.dylib"; exit 1; } ;;
    windows)
        # each chunk's runtime must be its own: two chunks that drew the same 3-letter salt
        # would merge into one runtime, which two images cannot share
        for f in $(ls "$B/bin" | sed -n 's/^\([a-z][a-z][a-z]\)julia\.dll$/\1/p'); do
            [ "$f" != lib ] || { echo "$B: the runtime is not privatized (bin/libjulia.dll)"; exit 1; }
            case "$SALTS" in *" $f "*) echo "$B: runtime salt $f is another chunk's too; build the chunk again"; exit 1 ;; esac
            SALTS="$SALTS$f "
        done
        # the model symbols, forwarded from the joined library; the first one also anchors
        # the chunk as a dependency of the joined library
        E=$(mktemp)
        julia --startup-file=no "$HERE/dll-exports.jl" "$B/bin/lib$C.dll" "$B/MODELS" > "$E"
        [ -s "$E" ] || { echo "$B: lib$C.dll exports no model symbols"; exit 1; }
        sed "s/.*/    & = lib$C.&/" "$E" >> "$FWD"
        printf 'LIBRARY lib%s.dll\nEXPORTS\n    cnlp_chunk_anchor_%s == %s\n' "$C" "$I" "$(head -1 "$E")" > "$E.def"
        dlltool -d "$E.def" -l "$OUT/anchor_$I.a"
        ANCHORS="$ANCHORS $I"
        rm -f "$E" "$E.def" ;;
    esac
    I=$((I + 1))
    # the list first: the loop moves files out of the tree find would still be walking
    L=$(mktemp); (cd "$B" && find . \( -type f -o -type l \) ! -name MODELS) > "$L"
    while read -r f; do
        if [ -L "$B/$f" ] && [ -L "$OUT/$f" ] && [ "$(readlink "$B/$f")" != "$(readlink "$OUT/$f")" ]; then
            # a versioned soname link (libstdc++.so.6) that chunks built on different
            # runners point at different versions: keep the newest, which every chunk loads
            # with; the versioned files themselves differ in name and are all kept
            n=$(printf '%s\n%s\n' "$(readlink "$B/$f")" "$(readlink "$OUT/$f")" | sort -V | tail -1)
            [ "$n" = "$(readlink "$OUT/$f")" ] || { rm "$OUT/$f"; mv "$B/$f" "$OUT/$f"; }
        elif [ -e "$OUT/$f" ] || [ -L "$OUT/$f" ]; then
            cmp -s "$B/$f" "$OUT/$f" || { echo "$f differs between chunks"; exit 1; }
        else
            mkdir -p "$OUT/$(dirname "$f")"
            mv "$B/$f" "$OUT/$f"
        fi
    done < "$L"
    rm -f "$L"
    cat "$B/MODELS" >> "$OUT/MODELS"
    LIBS="$LIBS -l:lib$C.so" MACLIBS="${MACLIBS:-} -l$C"
done
N=$(grep -c . "$OUT/MODELS")
[ "$N" -eq "$(sort -u "$OUT/MODELS" | grep -c .)" ] || { echo "a model is in two chunks"; exit 1; }
SRC=$(mktemp -d)/lib$NAME.c
{
    printf '#include <stdint.h>\n#include <string.h>\nstatic const char* NAMES[%s] = {\n' "$N"
    sed 's/.*/    "&",/' "$OUT/MODELS"
    printf '};\nint64_t cnlp_abi_version(void) { return 2; }\n'
    printf 'int64_t cnlp_nmodels(void) { return %s; }\n' "$N"
    printf 'int64_t cnlp_model_name(int64_t k, uint8_t* buf, int64_t cap) {\n'
    printf '    if (k < 0 || k >= %s) return 0;\n' "$N"
    printf '    int64_t n = (int64_t)strlen(NAMES[k]);\n'
    printf '    if (cap > 0) memcpy(buf, NAMES[k], (size_t)(n < cap ? n : cap));\n'
    printf '    return n;\n}\n'
} > "$SRC"
case $OS in
linux)
    # shellcheck disable=SC2086
    cc -std=c99 -O2 -shared -fPIC -o "$OUT/lib/lib$NAME.so" "$SRC" \
        -L"$OUT/lib" -Wl,--no-as-needed $LIBS -Wl,-rpath,'$ORIGIN' ;;
macos)
    # shellcheck disable=SC2086
    cc -std=c99 -O2 -dynamiclib -o "$OUT/lib/lib$NAME.dylib" "$SRC" \
        -L"$OUT/lib" $MACLIBS -Wl,-rpath,@loader_path -Wl,-install_name,@rpath/lib$NAME.dylib ;;
windows)
    # the export table holds at most 65535 names
    F=$(grep -c . "$FWD")
    [ "$F" -le 65532 ] || { echo "$F model symbols: more than a DLL can export"; exit 1; }
    {
        for i in $ANCHORS; do printf 'void cnlp_chunk_anchor_%s(void);\n' "$i"; done
        printf 'void* const cnlp_chunk_anchors[] __attribute__((used)) = {'
        for i in $ANCHORS; do printf '(void*)cnlp_chunk_anchor_%s, ' "$i"; done
        printf '0};\n'
    } >> "$SRC"
    DEF=$(dirname "$SRC")/lib$NAME.def
    { printf 'LIBRARY lib%s.dll\nEXPORTS\n    cnlp_abi_version\n    cnlp_nmodels\n    cnlp_model_name\n' "$NAME"; cat "$FWD"; } > "$DEF"
    # shellcheck disable=SC2046
    gcc -std=c99 -O2 -shared -o "$OUT/bin/lib$NAME.dll" "$SRC" "$DEF" $(for i in $ANCHORS; do echo "$OUT/anchor_$i.a"; done)
    rm -f "$OUT"/anchor_*.a
    echo "lib$NAME.dll: $F model symbols forwarded" ;;
esac
rm -f "$FWD"
echo "lib$NAME.$X: $N models in $# chunks"
