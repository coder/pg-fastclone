# shellcheck shell=bash
# Pinned upstream PostgreSQL source releases, sourced by scripts/build.sh.
#
# Each SHA-256 must match the upstream checksum published at
# https://ftp.postgresql.org/pub/source/v<version>/postgresql-<version>.tar.gz.sha256
# Never update a value without checking it against that file.

# shellcheck disable=SC2034 # Used by scripts that source this file.
PG_SUPPORTED_VERSIONS=(13.23 16.9 17.12 18.7)

# Print the pinned SHA-256 of the source tarball, or fail for an unknown version.
pg_release_sha256() {
	case ${1-} in
	13.23) printf '%s\n' f5eb642f659d59a9a65df08a1364fed8e83db5df116eff17a2f063a02854069b ;;
	16.9) printf '%s\n' df5aaddcf7841457cbf9d31b7d79124a2057cdc7cdae47e8e0271c973546618e ;;
	17.12) printf '%s\n' b46f61048797e9cf1728dd4ac459831f5126c4745581f729500541c86e59a8ac ;;
	18.7) printf '%s\n' 19c2dc7d8520e10532d082b43c36c4d2dcc6cd9e40506c6f598e7338f84bbde7 ;;
	*) return 1 ;;
	esac
}

# Print the official HTTPS download URL of the source tarball.
pg_release_url() {
	pg_release_sha256 "${1-}" >/dev/null || return 1
	printf 'https://ftp.postgresql.org/pub/source/v%s/postgresql-%s.tar.gz\n' "$1" "$1"
}
