#!/usr/bin/env bash
# Isolated installer checks; never write to /usr/local/bin or invoke sudo.
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
fixture=$(mktemp -d)
trap 'rm -rf -- "$fixture"' EXIT
project="$fixture/project with spaces"
bin="$fixture/installed bin"
mkdir -p -- "$project" "$bin" "$fixture/fake tools"
cp -- "$root/install.sh" "$project/install.sh"
export REAL_INSTALL
REAL_INSTALL=$(command -v install)
export REAL_MV
REAL_MV=$(command -v mv)
export REAL_LN
REAL_LN=$(command -v ln)
export REAL_PERL
REAL_PERL=$(command -v perl || true)
export HOST_OS
HOST_OS=$(uname -s)
export FIXTURE_OS=${FIXTURE_OS:-$HOST_OS}
if [[ ( $HOST_OS == Darwin || $FIXTURE_OS == Darwin ) && -z $REAL_PERL ]]; then
    printf 'Darwin installer fixtures require Perl.\n' >&2
    exit 1
fi
export FIXTURE_PROJECT="$project"
export ZIG="$fixture/fake tools/zig"
export INSTALL_DIR="$bin"

cat > "$ZIG" <<'ZIG'
#!/usr/bin/env bash
set -euo pipefail
[[ $PWD == "$FIXTURE_PROJECT" ]]
if [[ $# == 1 && $1 == version ]]; then printf '%s\n' "${FIXTURE_ZIG_VERSION:-0.17.0}"; exit 0; fi
if [[ $# == 3 && $1 == build && $2 == check-install-deps && $3 == -Doptimize=small ]]; then
    exit "${FAIL_DEPS:-0}"
fi
[[ $1 == build && $2 == -Doptimize=small && $3 == --prefix && $4 == "$PWD/zig-out/release" ]]
if [[ $FIXTURE_OS == Linux ]]; then
    [[ $5 == -Dprivate-libssh=true ]]
    if [[ -n ${THIN_LIBSSH_TARBALL:-} ]]; then
        [[ $# -eq 6 && $6 == "-Dlibssh-tarball=$THIN_LIBSSH_TARBALL" ]]
    else
        [[ $# -eq 5 ]]
    fi
else
    [[ $# -eq 4 ]]
fi
: > "$FIXTURE_PROJECT/build-invoked"
[[ ${FAIL_BUILD:-0} == 0 ]] || exit 42
mkdir -p -- "$4/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "%s"\n' "${FIXTURE_RELEASE:-release-fixture}" > "$4/bin/thin"
chmod 0755 "$4/bin/thin"
ZIG
cat > "$fixture/fake tools/install" <<'INSTALL'
#!/usr/bin/env bash
[[ ${FAIL_INSTALL:-0} == 0 ]] || exit 43
exec "$REAL_INSTALL" "$@"
INSTALL
cat > "$fixture/fake tools/mv" <<'MOVE'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${RACE_ALIAS:-} != '' && ${!#} == "$INSTALL_DIR/t" ]]; then
    source "$RACE_HOOK" mv
fi
[[ ${FAIL_MOVE:-0} == 0 ]] || exit 44
if [[ ${FAIL_BINARY_MOVE:-0} != 0 && ${!#} == "$INSTALL_DIR/thin" ]]; then exit 45; fi
if [[ $HOST_OS == Darwin && $1 == -fT ]]; then
    [[ $# -eq 4 && $2 == -- ]]
    exec "$REAL_PERL" -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n";' -- "$3" "$4"
fi
exec "$REAL_MV" "$@"
MOVE
cat > "$fixture/fake tools/ln" <<'LINK'
#!/usr/bin/env bash
set -euo pipefail
if [[ ${RACE_ALIAS:-} != '' && ${!#} == "$INSTALL_DIR/t" ]]; then
    source "$RACE_HOOK" ln
fi
[[ ${FAIL_LINK:-0} == 0 ]] || { printf 'ln: fixture filesystem is read-only\n' >&2; exit 46; }
if [[ $HOST_OS == Darwin && $1 == -sT ]]; then
    [[ $# -eq 4 && $2 == -- ]]
    exec "$REAL_PERL" -e 'symlink($ARGV[0], $ARGV[1]) or die "symlink: $!\n";' -- "$3" "$4"
fi
exec "$REAL_LN" "$@"
LINK
cat > "$fixture/fake tools/perl" <<'PERL'
#!/usr/bin/env bash
set -euo pipefail
[[ $# -eq 5 && $1 == -e && $3 == -- ]]
case $2 in
    *'symlink('*)
        if [[ ${RACE_ALIAS:-} != '' && ${!#} == "$INSTALL_DIR/t" ]]; then source "$RACE_HOOK" ln; fi
        [[ ${FAIL_LINK:-0} == 0 ]] || { printf 'symlink: fixture filesystem is read-only\n' >&2; exit 46; }
        ;;
    *'rename('*)
        [[ ${FAIL_MOVE:-0} == 0 && ${FAIL_BINARY_MOVE:-0} == 0 ]] || exit 45
        ;;
    *) exit 98 ;;
esac
exec "$REAL_PERL" "$@"
PERL
cat > "$fixture/fake tools/uname" <<'UNAME'
#!/bin/sh
case "$1" in
    -s) printf '%s\n' "$FIXTURE_OS" ;;
    -m) printf '%s\n' "${FIXTURE_ARCH:-x86_64}" ;;
    *) exit 98 ;;
esac
UNAME
chmod 0755 "$ZIG" "$fixture/fake tools/"{install,mv,ln,perl,uname}
# The stub Zig build must not run these tools; the installer only checks PATH.
for tool in cmake make cc tar xz curl; do
    printf '#!/bin/sh\nexit 98\n' > "$fixture/fake tools/$tool"
    chmod +x "$fixture/fake tools/$tool"
done
if ! command -v sha256sum >/dev/null; then "$REAL_LN" -s cc "$fixture/fake tools/sha256sum"; fi
export CMAKE_GENERATOR='Unix Makefiles'
export PATH="$fixture/fake tools:$PATH"
# Fail closed if the test ever tries to elevate privileges.
cat > "$fixture/fake tools/sudo" <<'SUDO'
#!/bin/sh
exit 99
SUDO
chmod 0755 "$fixture/fake tools/sudo"

# Both publication implementations must hit this hook: old staged mv and new ln.
export RACE_HOOK="$fixture/race-hook"
cat > "$RACE_HOOK" <<'RACE'
[[ ! -e "$INSTALL_DIR/t" && ! -L "$INSTALL_DIR/t" ]]
case $RACE_ALIAS in
    file) printf 'racing-command\n' > "$INSTALL_DIR/t" ;;
    link) "$REAL_LN" -s "$RACE_TARGET" "$INSTALL_DIR/t" ;;
    directory) mkdir "$INSTALL_DIR/t"; printf 'keep-directory\n' > "$INSTALL_DIR/t/keep" ;;
    *) exit 97 ;;
esac
printf '%s\n' "$1" > "$RACE_MARKER"
RACE

no_temps() {
    if compgen -G "$bin/.thin.*" >/dev/null; then
        printf 'Installer left a temporary file.\n' >&2
        exit 1
    fi
}
expect_failure() {
    if "$@" > "$fixture/failure.log" 2>&1; then
        printf 'Expected installer failure.\n' >&2
        exit 1
    fi
}

cd -- "$fixture"
ZIG=/does/not/exist "$project/install.sh" --help >/dev/null
expect_failure "$project/install.sh" unexpected-argument
expect_failure env INSTALL_DIR=relative "$project/install.sh"
expect_failure env FIXTURE_OS=FreeBSD "$project/install.sh"
expect_failure env FIXTURE_OS=Darwin FIXTURE_ARCH=arm64 "$project/install.sh"
expect_failure env FIXTURE_OS=Linux FIXTURE_ARCH=arm64 "$project/install.sh"
expect_failure env FIXTURE_OS=Linux THIN_LIBSSH_TARBALL=relative "$project/install.sh"
[[ ! -e "$project/zig-out" ]]
printf 'previous-binary\n' > "$bin/thin"
expect_failure env ZIG=/does/not/exist "$project/install.sh"
expect_failure env FIXTURE_ZIG_VERSION=0.16.0 "$project/install.sh"
grep -F 'Expected Zig 0.17.0' "$fixture/failure.log" >/dev/null
expect_failure env FAIL_DEPS=1 "$project/install.sh"
grep -F 'Native dependency check failed' "$fixture/failure.log" >/dev/null
if [[ $FIXTURE_OS == Linux ]]; then
    expect_failure env THIN_LIBSSH_TARBALL="$fixture/missing.tar.xz" "$project/install.sh"
    grep -F 'Cannot read THIN_LIBSSH_TARBALL' "$fixture/failure.log" >/dev/null
    # Deliberately omit cmake and curl, even when installed on this host.
    tools="$fixture/probe-tools"; mkdir "$tools"
    for cmd in bash dirname; do "$REAL_LN" -s "$(command -v "$cmd")" "$tools/$cmd"; done
    "$REAL_LN" -s "$fixture/fake tools/uname" "$tools/uname"
    for cmd in make cc tar xz sha256sum; do "$REAL_LN" -s "$(command -v "$cmd")" "$tools/$cmd"; done
    expect_failure env PATH="$tools" FAIL_DEPS=1 "$project/install.sh"
    grep -F 'Missing build tool: cmake' "$fixture/failure.log" >/dev/null
    grep -F 'Missing build tool: curl' "$fixture/failure.log" >/dev/null
    grep -F 'libcurl4-openssl-dev' "$fixture/failure.log" >/dev/null
    : > "$fixture/local archive"
    expect_failure env PATH="$tools" THIN_LIBSSH_TARBALL="$fixture/local archive" "$project/install.sh"
    grep -F 'Missing build tool: cmake' "$fixture/failure.log" >/dev/null
    if grep -F 'Missing build tool: curl' "$fixture/failure.log" >/dev/null; then exit 1; fi
fi
[[ ! -e "$project/build-invoked" && ! -e "$project/zig-out" ]]
expect_failure env FAIL_BUILD=1 "$project/install.sh"
[[ $(< "$bin/thin") == previous-binary ]]
no_temps
printf 'PASS installer preflight and build failure\n'

if [[ $HOST_OS == Linux && $FIXTURE_OS == Linux ]]; then
    # An empty PATH proves usage handling does not start a build or download.
    shell=$(command -v bash)
    helper="$root/deploy/build-libssh.sh"
    PATH= "$shell" "$helper" --help | grep -F 'Usage:' >/dev/null
    rc=0; PATH= "$shell" "$helper" --typo >"$fixture/failure.log" 2>&1 || rc=$?
    [[ $rc == 2 ]] && grep -F 'Usage:' "$fixture/failure.log" >/dev/null || exit 1
    # No curl on PATH: only a download needs it. An offline archive must still
    # reach the real digest gate (and bad bytes never reach extraction/CMake).
    bootstrap="$fixture/offline-tools"
    mkdir "$bootstrap"
    for cmd in realpath mktemp rm cp sha256sum; do "$REAL_LN" -s "$(command -v "$cmd")" "$bootstrap/$cmd"; done
    expect_failure env PATH="$bootstrap" "$shell" "$helper" "$fixture/pq-prefix"
    grep -F 'Downloading private libssh requires curl' "$fixture/failure.log" >/dev/null
    expect_failure env LC_ALL=C PATH="$bootstrap" "$shell" "$helper" "$fixture/pq-prefix" /dev/null
    grep -F '.tar.xz: FAILED' "$fixture/failure.log" >/dev/null
    [[ ! -e "$fixture/pq-prefix" ]]
    printf 'PASS private libssh rejects unverified offline source\n'
fi

for fault in FAIL_INSTALL FAIL_MOVE FAIL_LINK FAIL_BINARY_MOVE; do
    rm -f -- "$bin/t"
    expect_failure env "$fault=1" "$project/install.sh"
    if [[ $fault == FAIL_LINK ]]; then
        grep -F 'fixture filesystem is read-only' "$fixture/failure.log" >/dev/null
        if grep -F 'unrelated command' "$fixture/failure.log" >/dev/null; then exit 1; fi
    fi
    [[ $(< "$bin/thin") == previous-binary ]]
    no_temps
done
printf 'PASS installer atomic failure and cleanup\n'

race_failed=0
for kind in file link directory; do
    rm -f -- "$bin/t"
    printf 'previous-binary\n' > "$bin/thin"
    target="$fixture/racing target"
    marker="$fixture/race-$kind.marker"
    printf 'untouched-racing-target\n' > "$target"
    status=0
    env RACE_ALIAS="$kind" RACE_TARGET="$target" RACE_MARKER="$marker" \
        "$project/install.sh" > "$fixture/race-$kind.log" 2>&1 || status=$?
    [[ -f $marker ]] || { printf 'Race hook did not run: %s\n' "$kind" >&2; exit 1; }
    hook=$(< "$marker")
    [[ $hook == mv || $hook == ln ]]
    printf 'RACE hook=%s kind=%s installer_status=%s\n' "$hook" "$kind" "$status"
    preserved=0
    if [[ $kind == file ]]; then
        if [[ -f "$bin/t" && ! -L "$bin/t" && $(< "$bin/t") == racing-command ]]; then preserved=1; fi
    elif [[ $kind == link && -L "$bin/t" && $(readlink "$bin/t") == "$target" ]]; then
        preserved=1
    elif [[ $kind == directory && -d "$bin/t" && ! -L "$bin/t" && $(< "$bin/t/keep") == keep-directory && ! -e "$bin/t/thin" ]]; then
        preserved=1
    fi
    [[ $(< "$target") == untouched-racing-target ]]
    no_temps
    if [[ $status == 0 || $preserved == 0 || $(< "$bin/thin") != previous-binary ]]; then
        printf 'FAIL race %s: must reject publish and preserve unrelated t and previous binary (t_preserved=%s).\n' "$kind" "$preserved" >&2
        race_failed=1
    fi
    if [[ $kind == directory ]]; then rm "$bin/t/keep"; rmdir "$bin/t"; fi
done
[[ $race_failed == 0 ]] || exit 1
rm -f -- "$bin/t"
printf 'PASS installer atomic alias race refusal (file, symlink and directory)\n'

rm -f -- "$bin/t"
printf 'unrelated-command\n' > "$bin/t"
expect_failure "$project/install.sh"
grep -F 'Refusing to replace an unrelated command' "$fixture/failure.log" >/dev/null
[[ $(< "$bin/t") == unrelated-command && $(< "$bin/thin") == previous-binary ]]
no_temps
rm -- "$bin/t"
printf 'unrelated-link-target\n' > "$fixture/other command"
ln -s -- "$fixture/other command" "$bin/t"
expect_failure "$project/install.sh"
[[ $(readlink -- "$bin/t") == "$fixture/other command" && $(< "$fixture/other command") == unrelated-link-target ]]
[[ $(< "$bin/thin") == previous-binary ]]
no_temps
rm -- "$bin/t"
printf 'PASS installer refuses unrelated t files and links\n'

printf 'untouched-target\n' > "$fixture/symlink target"
ln -sf -- "$fixture/symlink target" "$bin/thin"
"$project/install.sh" >/dev/null
[[ ! -L "$bin/thin" && $(< "$fixture/symlink target") == untouched-target ]]
[[ $("$bin/thin") == release-fixture ]]
if [[ $HOST_OS == Darwin ]]; then
    [[ $(stat -f '%Lp' "$bin/thin") == 755 ]]
else
    [[ $(stat -c '%a' -- "$bin/thin") == 755 ]]
fi
no_temps
[[ -L "$bin/t" && $(readlink -- "$bin/t") == thin ]]
[[ $("$bin/t") == release-fixture ]]
printf 'PASS installer paths, permissions and symlink replacement\n'

: > "$fixture/source archive.tar.xz"
THIN_LIBSSH_TARBALL="$fixture/source archive.tar.xz" FIXTURE_RELEASE=release-upgraded "$project/install.sh" >/dev/null 2>"$fixture/reinstall.err"
[[ ! -s "$fixture/reinstall.err" ]]
[[ $("$bin/thin") == release-upgraded && $("$bin/t") == release-upgraded ]]
[[ $(readlink -- "$bin/t") == thin ]]
no_temps
printf 'PASS installer repeated upgrade keeps t paired with thin\n'

rm -- "$bin/thin"
[[ -L "$bin/t" && ! -e "$bin/t" && $(readlink -- "$bin/t") == thin ]]
FIXTURE_RELEASE=release-from-dangling "$project/install.sh" >/dev/null
[[ $(readlink -- "$bin/t") == thin && $("$bin/t") == release-from-dangling ]]
no_temps
printf 'PASS installer accepts existing dangling t -> thin\n'

# Exact-leaf publication must replace a symlink to a directory, never copy
# into it, and must reject a real destination directory without changing it.
rm "$bin/thin"
mkdir "$fixture/directory target"
printf 'untouched-directory\n' > "$fixture/directory target/keep"
ln -s "$fixture/directory target" "$bin/thin"
"$project/install.sh" >/dev/null
[[ ! -L "$bin/thin" && -f "$bin/thin" && $(< "$fixture/directory target/keep") == untouched-directory ]]
[[ ! -e "$fixture/directory target/thin" ]]
rm "$bin/thin"
mkdir "$bin/thin"
printf 'keep-destination\n' > "$bin/thin/keep"
expect_failure "$project/install.sh"
[[ $(< "$bin/thin/keep") == keep-destination && $(find "$bin/thin" -type f | wc -l) -eq 1 ]]
no_temps
printf 'PASS installer exact-leaf directory protection (%s)\n' "$FIXTURE_OS"
