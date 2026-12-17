# Maintaining pg-fastclone

Keep the server patch small. It exists to make per-test databases cheap without
sharing mutable data or requiring a particular filesystem. Never trade isolation
for speed.

## Add or update a PostgreSQL version

Even a minor release can change the source that we patch.

1. Pin the version and SHA-256 in `scripts/versions.sh`. Verify against
   `https://ftp.postgresql.org/pub/source/v<VERSION>/postgresql-<VERSION>.tar.gz.sha256`.
2. Update the allowlist and review every exact-version branch in `scripts/patch.py`.
   Compare upstream database creation and deletion, storage I/O, and startup paths.
   Adapt `src/` as needed. Keep mismatched patch anchors and match counts fatal.
3. Update `.github/workflows/build.yml` (Linux) or `.github/workflows/native.yml`
   (macOS and Windows). Keep the asset names and counts in `.github/workflows/release.yml` in sync.
4. On Linux, run `bash scripts/build.sh <version>` then `bash tests/smoke.sh <archive>`
   with the resulting `dist/*.tar.xz`. Check affected native builds too. Verify
   relocation, write isolation, nested clones, template invalidation, and restart refusal.
5. After merge, run the release workflow from `main` with a fresh SemVer (no `v`).
   In `coder/coder`, update `.github/scripts/install-fastclone.sh` and review the
   new pins in `.github/scripts/fastclone.sha256`. For major upgrades, check
   `.github/workflows/ci.yaml`. Verify the normal PostgreSQL jobs.
