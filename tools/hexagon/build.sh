#!/bin/sh
# Builds the FastRPC module for the Hexagon CDSP.
#   tools/hexagon/build.sh [output]        default .build/hexagon/libswiftos_neural_skel.so
#   tools/hexagon/build.sh --host output   same source for the host, for tests
# HEXAGON_ARCH selects the target (default v68, which every newer core runs).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
name=libswiftos_neural_skel.so
src="$here/swiftos_neural.c"

if [ "${1:-}" = "--host" ]; then
    [ $# -eq 2 ] || { echo "usage: $0 --host output" >&2; exit 2; }
    exec ${HOST_CC:-cc} -O2 -std=c11 -Wall -Werror -shared -fPIC -fvisibility=hidden \
        -o "$2" "$src" "$here/host_power.c"
fi

out=${1:-$here/../../.build/hexagon/$name}
cc=${CLANG:-/opt/homebrew/opt/llvm/bin/clang}
ld=${LLD:-/opt/homebrew/opt/lld/bin/ld.lld}
arch=${HEXAGON_ARCH:-v68}
mkdir -p "$(dirname "$out")"
obj=$(mktemp -d)
trap 'rm -rf "$obj"' EXIT

# The DSP gives the entry thread about 14 KiB of stack.
"$cc" --target=hexagon -mcpu="hexagon$arch" -O2 -std=c11 -Wall -Werror \
    -Wframe-larger-than=4096 -ffreestanding -fno-builtin -fno-stack-protector \
    -fno-vectorize -fno-slp-vectorize -fPIC -fvisibility=hidden -G0 \
    -fno-unwind-tables -fno-asynchronous-unwind-tables \
    -c "$src" -o "$obj/neural.o"

# The loader wants the SysV hash table and segments that start on a page.
"$ld" -shared -soname "$name" --hash-style=sysv \
    -z separate-code -z max-page-size=4096 -z norelro \
    --build-id=none -s -o "$out" "$obj/neural.o"
echo "$out"
