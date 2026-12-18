#!/usr/bin/env bash
# Build a pinned PostgreSQL release natively on macOS or Windows (MSYS2
# UCRT64/CLANG64/CLANGARM64) and install it into a fresh prefix for tests.
#
# Usage: bash scripts/native-build.sh <version> <absolute-install-prefix>
#
# The install is for disposable test clusters only. The workflow packages
# and relocates it. Start postgres with PG_FASTCLONE_PREFIX set to
# enable the feature; no launcher is installed.
#
# Environment:
#   EXPECTED_ARCH  amd64 or arm64. If set, the compiler target and the built
#                  binaries must match it.
#   JOBS           Parallel make jobs (default: number of online CPUs).
#   CC             C compiler (default: gcc on UCRT64, clang elsewhere).

# shellcheck source-path=SCRIPTDIR

set -Eeuo pipefail
umask 022
export LC_ALL=C TZ=UTC
# Keep caller and site configuration out of the build.
export CONFIG_SITE=/dev/null PYTHONDONTWRITEBYTECODE=1
unset MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS CFLAGS CPPFLAGS LDFLAGS LIBS

die() {
	printf 'native-build.sh: error: %s\n' "$*" >&2
	exit 1
}
log() { printf '==> %s\n' "$*" >&2; }

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -P -- "$script_dir/.." && pwd -P)
# shellcheck source=versions.sh
. "$script_dir/versions.sh"

usage() {
	printf 'usage: bash scripts/native-build.sh <version> <absolute-install-prefix>\nsupported versions: %s\n' \
		"${PG_SUPPORTED_VERSIONS[*]}" >&2
	exit 2
}

[[ $# -eq 2 ]] || usage
version=$1
prefix=$2
# The allowlist lookup also validates the value used in paths and the URL.
sha256=$(pg_release_sha256 "$version") || usage
url=$(pg_release_url "$version")
tarball="postgresql-$version.tar.gz"

[[ $prefix =~ ^/[A-Za-z0-9._/+-]+$ && ! $prefix =~ (^|/)\.\.?(/|$) ]] ||
	die "install prefix must be a normalized absolute path of plain characters: $prefix"
prefix=${prefix%/}
[[ -n $prefix ]] || die "refusing to install into /"
if [[ -e $prefix || -L $prefix ]]; then
	[[ -d $prefix && ! -L $prefix ]] || die "install prefix exists and is not a directory: $prefix"
	[[ -z $(ls -A -- "$prefix") ]] || die "install prefix is not empty: $prefix"
fi

case $(uname -s) in
Darwin)
	os=macos
	exe=
	default_cc=cc
	;;
MINGW* | UCRT* | CLANG*)
	os=windows
	exe=.exe
	case ${MSYSTEM-} in
	UCRT64) default_cc=gcc ;;
	CLANG64 | CLANGARM64) default_cc=clang ;;
	*) die "use an MSYS2 UCRT64, CLANG64 or CLANGARM64 shell (MSYSTEM=${MSYSTEM-unset})" ;;
	esac
	;;
*) die "only macOS and Windows (MSYS2) are supported by this script, not $(uname -s)" ;;
esac
export CC=${CC:-$default_cc}

need() {
	local c
	for c in "$@"; do
		command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"
	done
}
python=python3
if [[ $os == windows ]]; then
	# MSYS2 Python, not a MinGW one pulled in by the toolchain: it keeps POSIX
	# paths and writes LF line endings into the patched sources.
	python=/usr/bin/python3
fi
need "$CC" "$python" tar gzip make curl grep sed od tr mktemp
[[ $os == windows ]] || need lipo otool
make --version 2>/dev/null | head -n1 | grep -q 'GNU Make' || die "GNU make is required"

target=$("$CC" -dumpmachine) || die "cannot query compiler target of $CC"
case $target in
x86_64-*) arch=amd64 ;;
aarch64-* | arm64-*) arch=arm64 ;;
*) die "unsupported compiler target: $target" ;;
esac
if [[ -n ${EXPECTED_ARCH-} && $EXPECTED_ARCH != "$arch" ]]; then
	die "compiler $CC targets $target ($arch), expected $EXPECTED_ARCH"
fi
if [[ $os == windows && $target != *-w64-* ]]; then
	die "compiler $CC targets $target, not native Windows (MinGW-w64)"
fi

if [[ -n ${JOBS-} ]]; then
	[[ $JOBS =~ ^[1-9][0-9]{0,3}$ ]] || die "JOBS must be a positive integer, got: $JOBS"
	jobs=$JOBS
else
	jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 1)
fi

if command -v sha256sum >/dev/null 2>&1; then
	sha256_cmd=(sha256sum --)
else
	need shasum
	sha256_cmd=(shasum -a 256 --)
fi
sha256_of() {
	local sum
	sum=$("${sha256_cmd[@]}" "$1")
	printf '%s\n' "${sum%% *}"
}

cd "$repo_root"
patch_script=scripts/patch.py
[[ -f $patch_script && ! -L $patch_script ]] || die "missing regular file: $repo_root/$patch_script"

work=
cleanup() {
	# Remove only the directory this script created.
	case $work in
	*/pg-native-build.??????????) [[ -d $work && ! -L $work ]] && rm -rf -- "$work" ;;
	*) ;;
	esac
}
trap cleanup EXIT

work=$(mktemp -d "${TMPDIR:-/tmp}/pg-native-build.XXXXXXXXXX")
work=$(cd -P -- "$work" && pwd -P)
[[ $work =~ ^/[A-Za-z0-9._/+-]+$ ]] ||
	die "build directory path has unsupported characters (check TMPDIR): $work"

log "building PostgreSQL $version for $os-$arch ($target) with $jobs jobs"

log "downloading $url"
curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
	--fail --location --silent --show-error \
	--retry 3 --connect-timeout 30 --max-time 900 --max-filesize 209715200 \
	--output "$work/$tarball" -- "$url"
[[ $(sha256_of "$work/$tarball") == "$sha256" ]] ||
	die "SHA-256 mismatch for downloaded $url (expected $sha256)"

top="postgresql-$version/"
listing=$(tar -tzf "$work/$tarball")
# Defense in depth: the pinned checksum already authenticates the content.
bad=$(grep -Ev -- "^postgresql-${version//./\\.}/" <<<"$listing" | head -n 5 || true)
[[ -z $bad ]] || die "unexpected path outside $top in tarball: $bad"
bad=$(grep -E '(^|/)\.\.(/|$)' <<<"$listing" | head -n 5 || true)
[[ -z $bad ]] || die "unexpected '..' path in tarball: $bad"
tar -xzf "$work/$tarball" -C "$work" --no-same-owner
src=$work/postgresql-$version
[[ -x $src/configure && -f $src/COPYRIGHT ]] || die "unexpected source layout in $tarball"
if [[ ! -f $src/src/backend/parser/gram.c ]]; then
	# Releases without prebuilt parser files (17+) need these to build.
	need bison flex perl
fi

log "applying patches"
"$python" "$patch_script" "$version" "$src"

# Link with relative install names from the start so moving the archive
# doesn't require modifying signed Mach-O binaries. Both bin/ and lib/
# resolve ../lib to the same directory.
if [[ $os == macos ]]; then
	"$python" - "$src/src/Makefile.shlib" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
anchor = "-install_name '$(libdir)/lib$(NAME)"
if text.count(anchor) != 1:
    raise SystemExit('unexpected Darwin install name')
path.write_text(text.replace(anchor, "-install_name '@loader_path/../lib/lib$(NAME)"))
PY
fi

cflags='-O2'
configure_args=(
	--prefix="$prefix"
	--without-icu
	--without-readline
	--without-zlib
)
if [[ $os == windows ]]; then
	# The bundled config.guess predates current MSYS2 uname values.
	case $arch in
	amd64) triple=x86_64-w64-mingw32 ;;
	arm64)
		triple=aarch64-w64-mingw32
		# Windows on Arm requires ARMv8.1, which includes CRC32. Enabling it
		# selects the direct CRC-32C path instead of a SIGILL runtime probe.
		cflags+=' -march=armv8-a+crc'
		;;
	esac
	configure_args+=(--build="$triple" --host="$triple")
	# PostgreSQL 18 uses clock_gettime() for UUIDs. Link the MinGW runtime
	# statically so postgres.exe runs without libwinpthread-1.dll.
	configure_args+=(LDFLAGS_EX_BE=-static)
	# Fall back to the LLVM binutils names where the unprefixed ones are absent.
	for tool in ar ranlib dlltool windres strip; do
		if ! command -v "$tool" >/dev/null 2>&1 && command -v "llvm-$tool" >/dev/null 2>&1; then
			var=$(tr '[:lower:]' '[:upper:]' <<<"$tool")
			configure_args+=("$var=llvm-$tool")
		fi
	done
fi

log "configuring"
(
	cd "$src"
	./configure "${configure_args[@]}" CC="$CC" CFLAGS="$cflags"
) || {
	tail -n 60 "$src/config.log" >&2 || true
	die "configure failed"
}

log "compiling"
make -C "$src" -j"$jobs"
log "installing into $prefix"
make -C "$src" -j"$jobs" install
cp "$src/COPYRIGHT" "$prefix/COPYRIGHT"

bin=$prefix/bin
for tool in postgres psql pg_ctl initdb pg_isready; do
	[[ -f $bin/$tool$exe && -x $bin/$tool$exe ]] || die "install did not produce bin/$tool$exe"
done

# Print the PE machine field as lowercase hex (8664 amd64, aa64 arm64).
pe_machine() {
	local offset
	[[ $(od -An -tx1 -N2 -- "$1" | tr -d ' \n') == 4d5a ]] || return 1
	offset=$(od -An -tu4 -j60 -N4 -- "$1" | tr -d ' \n')
	[[ $(od -An -tx1 -j"$offset" -N4 -- "$1" | tr -d ' \n') == 50450000 ]] || return 1
	od -An -tx1 -j$((offset + 4)) -N2 -- "$1" | tr -d ' \n' | sed -e 's/^\(..\)\(..\)$/\2\1/'
}

log "checking installed binaries"
for tool in postgres psql pg_ctl initdb; do
	f=$bin/$tool$exe
	case $os in
	macos)
		got=$(lipo -archs "$f") || die "cannot read architecture of $f"
		want=$([[ $arch == amd64 ]] && echo x86_64 || echo arm64)
		;;
	windows)
		got=$(pe_machine "$f") || die "$f is not a PE executable"
		want=$([[ $arch == amd64 ]] && echo 8664 || echo aa64)
		;;
	esac
	[[ $got == "$want" ]] || die "bin/$tool$exe architecture is '$got', expected '$want'"
done
out=$("$bin/postgres$exe" --version | tr -d '\r') || die "installed postgres does not run"
[[ $out == "postgres (PostgreSQL) $version" ]] || die "postgres reports '$out'"
"$bin/psql$exe" --version >/dev/null || die "installed psql does not run"
# The feature switch must be compiled into the server.
grep -aqF PG_FASTCLONE_PREFIX "$bin/postgres$exe" || die "postgres lacks the fastclone patches"

case $os in
macos) otool -L "$bin/postgres" "$bin/psql" >&2 ;;
windows)
	if command -v objdump >/dev/null 2>&1; then
		objdump -p "$bin/postgres.exe" "$bin/psql.exe" | grep -E '^\S|DLL Name' >&2 || true
	fi
	;;
esac

log "installed PostgreSQL $version ($os-$arch) into $prefix"
