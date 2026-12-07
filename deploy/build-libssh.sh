#!/usr/bin/env bash
# Zig build step, native Linux only. Never publish a library into the system.
set -euo pipefail
usage() { printf 'Usage: %s EMPTY_OUTPUT_DIRECTORY [TARBALL]\n' "$0"; }
if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then usage; exit 0; fi
if [[ $# -lt 1 || $# -gt 2 || -z ${1:-} || $1 == -* || ( $# == 2 && ( -z $2 || $2 == -* ) ) ]]; then usage >&2; exit 2; fi
prefix=$(realpath -m -- "$1")
if [[ -e $prefix && ( ! -d $prefix || -n $(ls -A -- "$prefix") ) ]]; then
    printf 'Private libssh needs an empty output directory: %s\n' "$prefix" >&2; exit 1
fi
version=0.12.2
archive="libssh-$version.tar.xz"
# The upstream release signature and its published full fingerprint were verified
# when pinning this digest. Local/offline input goes through the identical gate.
sha256=49560f677d96e3706a904ac2de1116e25f3680937d51e5c92198fcba4a1c1e9f
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
if [[ $# == 2 ]]; then
    cp -- "$2" "$work/$archive"
else
    command -v curl >/dev/null 2>&1 || {
        printf 'Downloading private libssh requires curl; supply the pinned tarball for an offline build.\n' >&2
        exit 1
    }
    curl -q --fail --silent --show-error --proto '=https' --connect-timeout 10 \
        --max-time 120 --max-filesize 1048576 --retry 1 \
        --output "$work/$archive" "https://www.libssh.org/files/0.12/$archive"
fi
cd -- "$work"
printf '%s  %s\n' "$sha256" "$archive" | sha256sum --check --strict -
tar --extract --xz --file "$archive" --no-same-owner
cmake -S "libssh-$version" -B build -DCMAKE_INSTALL_PREFIX="$prefix" -DCMAKE_INSTALL_LIBDIR=lib \
    -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF \
    -DWITH_SERVER=ON -DWITH_GSSAPI=OFF -DWITH_NACL=OFF -DWITH_SFTP=OFF -DWITH_EXEC=OFF \
    -DWITH_PCAP=OFF -DWITH_EXAMPLES=OFF -DWITH_SYMBOL_VERSIONING=OFF
cmake --build build --target ssh --parallel 1
cmake --install build
