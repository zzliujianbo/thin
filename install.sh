#!/usr/bin/env bash
# Build a release binary, then atomically replace the installed executable.
set -euo pipefail

usage() {
    printf '%s\n' \
        'Usage: ./install.sh' \
        'Build with Zig 0.17.0 (-Doptimize=small) and install /usr/local/bin/thin.' \
        'HTTP requires libcurl development files to build and the matching library to run; no runtime curl CLI.' \
        'Linux x86_64 also builds a pinned private libssh (CMake, make, cc, OpenSSL/zlib dev, xz).' \
        'Only downloading the libssh archive requires the curl CLI; an offline tarball avoids this.' \
        'Intel macOS runs in local mode without libssh; installation requires system Perl.' \
        'Create t -> thin in the same directory (without changing shell configuration).' \
        '' \
        'Environment:' \
        '  ZIG          Compiler executable (default: zig)' \
        '  INSTALL_DIR  Absolute installation directory (default: /usr/local/bin)' \
        '  THIN_LIBSSH_TARBALL  Absolute path to the pinned Linux source archive for offline builds' \
        '' \
        'Build output: zig-out/release/bin/thin' \
        'Build runs as the current user; sudo is used only if installation requires it.'
}

if [[ $# -eq 1 && ( $1 == --help || $1 == -h ) ]]; then
    usage
    exit 0
fi
if [[ $# -ne 0 ]]; then
    usage >&2
    exit 2
fi

zig_bin=${ZIG:-zig}
install_dir=${INSTALL_DIR:-/usr/local/bin}
if [[ $install_dir != /* ]]; then
    printf 'INSTALL_DIR must be an absolute path.\n' >&2
    exit 2
fi
if ! command -v "$zig_bin" >/dev/null 2>&1; then
    printf 'Zig 0.17.0 was not found. Set ZIG to its executable path.\n' >&2
    exit 1
fi

platform=$(uname -s)
perl_bin=''
case $platform in
    Linux)
        [[ $(uname -m) == x86_64 ]] || { printf 'The Linux installer supports x86_64 only.\n' >&2; exit 1; }
        if [[ -n ${THIN_LIBSSH_TARBALL:-} && $THIN_LIBSSH_TARBALL != /* ]]; then
            printf 'THIN_LIBSSH_TARBALL must be an absolute path.\n' >&2
            exit 2
        fi
        ;;
    Darwin)
        if [[ $(uname -m) != x86_64 ]]; then
            printf 'The macOS installer supports Intel (x86_64) only.\n' >&2
            exit 1
        fi
        if ! perl_bin=$(command -v perl); then
            printf 'macOS installation requires system Perl for atomic file publication.\n' >&2
            exit 1
        fi
        ;;
    *) printf 'Installation supports Linux x86_64 and Intel macOS only.\n' >&2; exit 1 ;;
esac

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
cd -- "$project_dir"
prefix="$project_dir/zig-out/release"
printf 'Checking build environment...\n'
version=$("$zig_bin" version) || { printf 'Cannot run Zig: %s\n' "$zig_bin" >&2; exit 1; }
if [[ $version != 0.17.0 ]]; then
    printf 'Expected Zig 0.17.0, found %s. Set ZIG to the correct executable.\n' "$version" >&2
    exit 1
fi
missing=0
if [[ $platform == Linux ]]; then
    tools=(cmake tar xz sha256sum)
    case ${CMAKE_GENERATOR:-Unix Makefiles} in
        'Unix Makefiles') tools+=(make) ;;
        Ninja|'Ninja Multi-Config') tools+=(ninja) ;;
    esac
    if [[ -z ${THIN_LIBSSH_TARBALL:-} ]]; then
        tools+=(curl)
    elif [[ ! -f $THIN_LIBSSH_TARBALL || ! -r $THIN_LIBSSH_TARBALL ]]; then
        printf 'Cannot read THIN_LIBSSH_TARBALL: %s\n' "$THIN_LIBSSH_TARBALL" >&2
        missing=1
    fi
    if [[ -z ${CC:-} ]] && ! command -v cc >/dev/null && ! command -v gcc >/dev/null && ! command -v clang >/dev/null; then
        printf 'Missing a C compiler for the private SSH build.\n' >&2
        missing=1
    fi
    for tool in "${tools[@]}"; do
        if ! command -v "$tool" >/dev/null; then
            printf 'Missing build tool: %s\n' "$tool" >&2
            missing=1
        fi
    done
fi
# A curl executable or libcurl.so.4 alone does not prove that development
# headers and the link-time library are usable by this Zig installation.
if ! "$zig_bin" build check-install-deps -Doptimize=small; then
    printf 'Native dependency check failed; see the compiler/linker or library diagnostic above.\n' >&2
    missing=1
fi
if (( missing )); then
    if [[ $platform == Linux ]]; then
        printf 'Ubuntu/Debian build dependencies: sudo apt install build-essential cmake xz-utils libcurl4-openssl-dev libssl-dev zlib1g-dev\n' >&2
        if [[ -z ${THIN_LIBSSH_TARBALL:-} ]] && ! command -v curl >/dev/null; then
            printf 'For downloads also install curl, or supply THIN_LIBSSH_TARBALL for an offline build.\n' >&2
        fi
    else
        printf 'Check the Xcode Command Line Tools and libcurl development files.\n' >&2
    fi
    exit 1
fi
printf 'Building release (small)...\n'
build_args=(build -Doptimize=small --prefix "$prefix")
if [[ $platform == Linux ]]; then
    build_args+=(-Dprivate-libssh=true)
    if [[ -n ${THIN_LIBSSH_TARBALL:-} ]]; then build_args+=("-Dlibssh-tarball=$THIN_LIBSSH_TARBALL"); fi
fi
"$zig_bin" "${build_args[@]}"
artifact="$prefix/bin/thin"
if [[ ! -f $artifact || ! -x $artifact ]]; then
    printf 'Build did not produce an executable: %s\n' "$artifact" >&2
    exit 1
fi

# Empty array expansion under `set -u` fails in macOS's system Bash 3.2.
use_sudo=0
run_install() {
    if [[ $use_sudo == 1 ]]; then sudo "$@"; else "$@"; fi
}
if ! mkdir -p -- "$install_dir" 2>/dev/null || [[ ! -w $install_dir ]]; then
    if [[ $EUID -eq 0 ]] || ! command -v sudo >/dev/null 2>&1; then
        printf 'Cannot write to %s; use a writable INSTALL_DIR or install with administrator privileges.\n' "$install_dir" >&2
        exit 1
    fi
    use_sudo=1
    run_install mkdir -p -- "$install_dir"
fi

# The one-letter entry must not overwrite an unrelated command. A relative
# target keeps it paired with thin when INSTALL_DIR contains spaces or moves.
alias_path="$install_dir/t"
alias_is_thin() {
    # Preserve any trailing newlines in a different target's name.
    run_install test -L "$alias_path" && [[ $(run_install readlink "$alias_path" && printf .) == $'thin\n.' ]]
}
check_alias() {
    if run_install test -e "$alias_path" || run_install test -L "$alias_path"; then
        if ! alias_is_thin; then
            printf 'Refusing to replace an unrelated command: %s\n' "$alias_path" >&2
            return 1
        fi
    fi
}
check_alias

temporary=''
cleanup() {
    if [[ -n $temporary ]]; then
        run_install rm -f -- "$temporary" || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# A same-directory rename keeps the previous binary intact if copying fails,
# and supports replacing an executable that an existing process is still using.
temporary=$(run_install mktemp "$install_dir/.thin.XXXXXX")
run_install install -m 0755 "$artifact" "$temporary"

# BSD ln/mv lack GNU -T: plain -h still treats a real destination directory as
# a container, including one raced into place. Perl's symlink/rename builtins
# operate on the exact destination leaf, preserving the Linux -T semantics.
publish_alias() {
    if [[ $platform == Darwin ]]; then
        run_install "$perl_bin" -e 'symlink($ARGV[0], $ARGV[1]) or die "symlink: $!\n";' -- thin "$alias_path"
    else
        run_install ln -sT -- thin "$alias_path"
    fi
}
publish_binary() {
    if [[ $platform == Darwin ]]; then
        run_install "$perl_bin" -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n";' -- "$temporary" "$install_dir/thin"
    else
        run_install mv -fT -- "$temporary" "$install_dir/thin"
    fi
}
# Publish without replacing anything: a check followed by rename could clobber
# an unrelated t created between those operations. On collision, accept only a
# currently verified relative link (including a dangling one) to thin.
# Do this before replacing the binary so alias failure preserves that binary.
alias_error=$(publish_alias 2>&1) || {
    status=$?
    if ! alias_is_thin; then
        printf 'Cannot create alias %s (exit %d)%s\n' "$alias_path" "$status" "${alias_error:+: $alias_error}" >&2
        exit "$status"
    fi
}
publish_binary
temporary=''
printf 'Installed: %s/thin\nAlias: %s/t -> thin\n' "$install_dir" "$install_dir"
