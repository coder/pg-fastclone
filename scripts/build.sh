#!/usr/bin/env bash
# Build a relocatable PostgreSQL binary archive from a pinned upstream release.
#
# Usage: bash scripts/build.sh <version>
#
# Output: dist/postgres-<version>-linux-<amd64|arm64>.tar.xz (+ .sha256)
#
# Environment:
#   PG_SOURCE_CACHE    Directory for source tarballs. A tarball found there is
#                      used only if it matches the pinned SHA-256; a missing
#                      tarball is downloaded, verified and stored there.
#   JOBS               Parallel make jobs (default: number of online CPUs).
#   SOURCE_DATE_EPOCH  Timestamp for archive entries (default: upstream
#                      tarball timestamp).
#   CC                 C compiler used by configure (default: configure's choice).

# shellcheck source-path=SCRIPTDIR

set -Eeuo pipefail
umask 022
export LC_ALL=C TZ=UTC
# Keep caller and site configuration out of the build.
export CONFIG_SITE=/dev/null PYTHONDONTWRITEBYTECODE=1
unset MAKEFLAGS MFLAGS MAKELEVEL GNUMAKEFLAGS CFLAGS CPPFLAGS LDFLAGS LIBS

die() {
	printf 'build.sh: error: %s\n' "$*" >&2
	exit 1
}
log() { printf '==> %s\n' "$*" >&2; }
warn() { printf 'build.sh: warning: %s\n' "$*" >&2; }

script_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(cd -P -- "$script_dir/.." && pwd -P)
# shellcheck source=versions.sh
. "$script_dir/versions.sh"

usage() {
	printf 'usage: bash scripts/build.sh <version>\nsupported versions: %s\n' \
		"${PG_SUPPORTED_VERSIONS[*]}" >&2
	exit 2
}

[[ $# -eq 1 ]] || usage
version=$1
# The allowlist lookup also validates the value used in paths and the URL.
sha256=$(pg_release_sha256 "$version") || usage
url=$(pg_release_url "$version")
tarball="postgresql-$version.tar.gz"

[[ $(uname -s) == Linux ]] || die "only Linux builds are supported"
case $(uname -m) in
x86_64 | amd64) arch=amd64 elf_machine='X86-64' ;;
aarch64 | arm64) arch=arm64 elf_machine='AArch64' ;;
*) die "unsupported architecture: $(uname -m)" ;;
esac

if [[ -n ${JOBS-} ]]; then
	[[ $JOBS =~ ^[1-9][0-9]{0,3}$ ]] || die "JOBS must be a positive integer, got: $JOBS"
	jobs=$JOBS
else
	jobs=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
fi

cache_dir=
if [[ -n ${PG_SOURCE_CACHE-} ]]; then
	mkdir -p -- "$PG_SOURCE_CACHE"
	cache_dir=$(cd -P -- "$PG_SOURCE_CACHE" && pwd -P)
fi

cd "$repo_root"

patch_script=scripts/patch.py
fastclone=scripts/pg-fastclone
for f in "$patch_script" "$fastclone"; do
	[[ -f $f && ! -L $f ]] || die "missing regular file: $repo_root/$f"
done

need() {
	local c
	for c in "$@"; do
		command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"
	done
}
need tar xz sha256sum make python3 readelf find sort sed grep install mktemp stat cp mv
tar --version 2>/dev/null | head -n1 | grep -q 'GNU tar' || die "GNU tar is required"
make --version 2>/dev/null | head -n1 | grep -q 'GNU Make' || die "GNU make is required"

# Fixed install prefix. It contains "postgres", so PostgreSQL installs its
# modules directly in lib/ and its data in share/. Binaries locate share/ and
# lib/ relative to their own path, so the prefix is never used at runtime.
prefix="/opt/pg-fastclone/postgresql-$version"
# shellcheck disable=SC2016 # Literal $ORIGIN is intended.
runpath='$ORIGIN/../lib'
# Placeholder for the random build directory in installed text files.
build_placeholder=/usr/src/pg-fastclone

work=
out_tmp=
cleanup() {
	[[ -n $out_tmp && -f $out_tmp ]] && rm -f -- "$out_tmp"
	# Remove only the directory this script created.
	case $work in
	*/pg-fastclone-build.??????????) [[ -d $work && ! -L $work ]] && rm -rf -- "$work" ;;
	*) ;;
	esac
}
trap cleanup EXIT

work=$(mktemp -d "${TMPDIR:-/tmp}/pg-fastclone-build.XXXXXXXXXX")
work=$(cd -P -- "$work" && pwd -P)
[[ $work =~ ^/[A-Za-z0-9._/+-]+$ ]] ||
	die "build directory path has unsupported characters (check TMPDIR): $work"

sha256_of() {
	local sum
	sum=$(sha256sum -- "$1")
	printf '%s\n' "${sum%% *}"
}

verified() { [[ $(sha256_of "$1") == "$sha256" ]]; }

download() {
	need curl
	log "downloading $url"
	curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
		--fail --location --silent --show-error \
		--retry 3 --connect-timeout 30 --max-time 900 --max-filesize 209715200 \
		--output "$1" -- "$url"
}

# Print a path as a sed basic regular expression matching it literally.
# Only plain path characters are accepted, so '.' is the only one to escape.
sed_literal() {
	[[ $1 =~ ^[A-Za-z0-9._/+-]+$ ]] || die "unsupported characters in path: $1"
	printf '%s' "$1" | sed -e 's/\./\\./g'
}

# Fetch the source into the private build directory and verify it there, so
# the verified bytes are the bytes that get extracted.
fetch_source() {
	local dest=$work/$tarball part
	if [[ -n $cache_dir && -e $cache_dir/$tarball ]]; then
		[[ -f $cache_dir/$tarball ]] || die "not a regular file: $cache_dir/$tarball"
		log "using cached $cache_dir/$tarball"
		cp -- "$cache_dir/$tarball" "$dest"
		verified "$dest" ||
			die "SHA-256 mismatch for $cache_dir/$tarball (expected $sha256); refusing to use it"
		return
	fi
	download "$dest"
	verified "$dest" || die "SHA-256 mismatch for downloaded $url (expected $sha256)"
	if [[ -n $cache_dir ]]; then
		part=$(mktemp "$cache_dir/.$tarball.XXXXXX")
		cp -- "$dest" "$part"
		chmod 0644 -- "$part"
		mv -f -- "$part" "$cache_dir/$tarball"
		log "stored verified tarball in $cache_dir/$tarball"
	fi
}

extract_source() {
	local top="postgresql-$version/" bad
	# Defense in depth: the pinned checksum already authenticates the content.
	bad=$(tar -tzf "$work/$tarball" | grep -Ev "^$(sed_literal "$top")" | head -n 5 || true)
	[[ -z $bad ]] || die "unexpected path outside $top in tarball: $bad"
	bad=$(tar -tzf "$work/$tarball" | grep -E '(^|/)\.\.(/|$)' | head -n 5 || true)
	[[ -z $bad ]] || die "unexpected '..' path in tarball: $bad"
	tar -xzf "$work/$tarball" -C "$work" --no-same-owner --no-same-permissions
	src=$work/postgresql-$version
	[[ -x $src/configure && -f $src/COPYRIGHT ]] || die "unexpected source layout in $tarball"
}

# Reject any ELF file whose dependencies or search paths would break
# relocation or require libraries outside the archive and glibc.
check_elf_files() {
	local root=$1 f magic dyn header n rp internal glibc=
	local -a needed paths
	local -A system_libs=(
		[libc.so.6]=1 [libm.so.6]=1 [libdl.so.2]=1 [libpthread.so.0]=1 [librt.so.1]=1
		[ld-linux-x86-64.so.2]=1 [ld-linux-aarch64.so.1]=1
	)
	while IFS= read -r -d '' f; do
		magic=
		IFS= read -r -N 4 magic <"$f" || true
		[[ $magic == $'\x7fELF' ]] || continue
		header=$(readelf -hW -- "$f")
		grep -Eq "Machine:[[:space:]]+.*$elf_machine" <<<"$header" ||
			die "${f#"$root"/}: not a $elf_machine binary"
		dyn=$(readelf -dW -- "$f")
		mapfile -t needed < <(sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p' <<<"$dyn")
		mapfile -t paths < <(sed -n 's/.*(R\(UN\)\{0,1\}PATH).*\[\(.*\)\]$/\2/p' <<<"$dyn")
		for rp in "${paths[@]}"; do
			[[ $rp == "$runpath" ]] || die "${f#"$root"/}: unexpected rpath/runpath: $rp"
		done
		internal=0
		for n in "${needed[@]}"; do
			if [[ -f $root/lib/$n ]]; then
				internal=1
			elif [[ -z ${system_libs[$n]-} ]]; then
				die "${f#"$root"/}: depends on non-bundled library $n"
			fi
		done
		if ((internal)) && [[ ${paths[*]-} != "$runpath" ]]; then
			die "${f#"$root"/}: needs bundled libraries but lacks runpath $runpath"
		fi
		glibc+=$(readelf -VW -- "$f" | grep -o 'GLIBC_[0-9][0-9.]*' || true)$'\n'
	done < <(find "$root" -type f -print0)
	glibc_max=$(grep . <<<"$glibc" | sort -uV | tail -n 1 || true)
}

smoke_test() {
	local archive=$1 reloc=$work/relocated/pkg out
	mkdir -p -- "$reloc"
	tar -xJf "$archive" -C "$reloc" --no-same-owner
	reloc=$(cd -P -- "$reloc" && pwd -P)
	[[ -x $reloc/bin/pg-fastclone && -f $reloc/COPYRIGHT ]] ||
		die "archive is missing bin/pg-fastclone or COPYRIGHT"
	run() { env -u LD_LIBRARY_PATH -u PGDATA "$@"; }
	out=$(run "$reloc/bin/pg_config" --version) || die "relocated pg_config does not run"
	[[ $out == "PostgreSQL $version" ]] || die "pg_config reports '$out'"
	out=$(run "$reloc/bin/postgres" --version) || die "relocated postgres does not run"
	[[ $out == "postgres (PostgreSQL) $version" ]] || die "postgres reports '$out'"
	run "$reloc/bin/psql" --version >/dev/null || die "psql does not start"
	for out in bindir:bin sharedir:share pkglibdir:lib libdir:lib; do
		[[ $(run "$reloc/bin/pg_config" "--${out%%:*}") == "$reloc/${out#*:}" ]] ||
			die "pg_config --${out%%:*} is not relocated to $reloc/${out#*:}"
	done
	if [[ $(id -u) -eq 0 ]]; then
		warn "running as root; skipping initdb smoke test (initdb refuses root)"
		return
	fi
	run "$reloc/bin/initdb" -D "$work/smoke-data" -U postgres -A trust -E UTF8 \
		--no-locale --no-sync >"$work/initdb.log" 2>&1 || {
		cat "$work/initdb.log" >&2
		die "initdb from the relocated archive failed"
	}
}

log "building PostgreSQL $version for linux-$arch with $jobs jobs"
fetch_source
extract_source

if [[ ! -f $src/src/backend/parser/gram.c ]]; then
	# Releases without prebuilt parser files (17+) need these to build.
	need bison flex perl
fi

source_date_epoch=${SOURCE_DATE_EPOCH:-$(stat -c %Y -- "$src/COPYRIGHT")}
[[ $source_date_epoch =~ ^[0-9]{1,12}$ ]] || die "SOURCE_DATE_EPOCH must be an integer"
export SOURCE_DATE_EPOCH=$source_date_epoch

log "applying patches"
python3 "$patch_script" "$version" "$src"

log "configuring"
# '\$$ORIGIN' survives make ($$ -> $) and the shell (\$ -> $), including the
# double-quoted VAL_LDFLAGS define, so the linker receives a literal $ORIGIN.
# shellcheck disable=SC2016 # Literal $ORIGIN is intended.
ldflags='-Wl,-z,relro -Wl,-z,now -Wl,--enable-new-dtags -Wl,-rpath,\$$ORIGIN/../lib'
(
	cd "$src"
	./configure \
		--prefix="$prefix" \
		--disable-rpath \
		--without-readline \
		--without-icu \
		--without-zlib \
		CFLAGS='-O2 -fstack-protector-strong -fstack-clash-protection' \
		CPPFLAGS='-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2' \
		LDFLAGS="$ldflags"
) || {
	tail -n 40 "$src/config.log" >&2 || true
	die "configure failed"
}

log "compiling"
make -C "$src" -j"$jobs" AROPT=crsD
log "installing into staging directory"
make -C "$src" -j"$jobs" AROPT=crsD DESTDIR="$work/destdir" install
stage=$work/destdir$prefix
[[ -x $stage/bin/postgres ]] || die "install did not produce bin/postgres"

[[ ! -e $stage/bin/pg-fastclone ]] || die "bin/pg-fastclone already exists in the install"
install -m 0755 -- "$fastclone" "$stage/bin/pg-fastclone"
install -m 0644 -- "$src/COPYRIGHT" "$stage/COPYRIGHT"

# pkg-config files: resolve the install prefix relative to the .pc file.
prefix_re=$(sed_literal "$prefix")
if [[ -d $stage/lib/pkgconfig ]]; then
	find "$stage/lib/pkgconfig" -type f -name '*.pc' -exec \
		sed -i -e "s|$prefix_re|\${pcfiledir}/../..|g" -- {} +
fi
# Installed text files such as pgxs Makefile.global record the build path.
work_re=$(sed_literal "$work")
while IFS= read -r -d '' f; do
	sed -i -e "s|$work_re|$build_placeholder|g" -- "$f"
done < <(grep -rlIZF -- "$work" "$stage" || true)
leaks=$(grep -rlaF -- "$work" "$stage" || true)
[[ -z $leaks ]] || warn "build directory path remains in: ${leaks//"$stage"\//}"

bad=$(find "$stage" -type l -lname '/*' -printf '%P\n')
[[ -z $bad ]] || die "absolute symlinks break relocation: $bad"
bad=$(find "$stage" -perm /6000 -printf '%P\n')
[[ -z $bad ]] || die "setuid/setgid files in install: $bad"

log "checking ELF dependencies"
glibc_max=
check_elf_files "$stage"

log "creating archive"
out_name="postgres-$version-linux-$arch.tar.xz"
mkdir -p dist
out_tmp=$(mktemp "dist/.$out_name.XXXXXX")
find "$stage" -mindepth 1 -maxdepth 1 -printf '%P\0' | sort -z |
	tar -C "$stage" --null -T - \
		--sort=name --format=gnu \
		--mtime="@$SOURCE_DATE_EPOCH" \
		--owner=0 --group=0 --numeric-owner \
		--mode='u+w,go-w' \
		-cf - |
	xz -9 --threads=1 -c >"$out_tmp"

log "smoke-testing extracted archive at an unrelated path"
smoke_test "$out_tmp"

chmod 0644 -- "$out_tmp"
mv -f -- "$out_tmp" "dist/$out_name"
out_tmp=
archive_sha=$(sha256_of "dist/$out_name")
printf '%s  %s\n' "$archive_sha" "$out_name" >"dist/$out_name.sha256.tmp"
mv -f -- "dist/$out_name.sha256.tmp" "dist/$out_name.sha256"

log "wrote dist/$out_name"
log "sha256 $archive_sha"
log "requires glibc >= ${glibc_max#GLIBC_}"
