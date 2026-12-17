#!/usr/bin/env bash
# Test the installed server via loopback on Linux, macOS and Windows.
set -euo pipefail
umask 077
bin=${1:?expected install prefix}/bin
root=$(mktemp -d)
ctl() { "$bin/pg_ctl" -D "$root/data" -w "$@"; }
cleanup() {
  if [[ -f $root/data/postmaster.pid ]]; then ctl stop -m immediate || return 1; fi
  rm -rf -- "$root"
}
trap cleanup EXIT
trap 'exit 1' INT TERM
PGPORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])' | tr -d '\r')
export PGHOST=127.0.0.1 PGPORT PGUSER=postgres PGDATABASE=postgres LC_ALL=C
unset PG_FASTCLONE_PREFIX
PGPASSWORD=$(python3 -c 'import secrets; print(secrets.token_hex(24))' | tr -d '\r')
export PGPASSWORD
printf '%s\n' "$PGPASSWORD" >"$root/password"
"$bin/initdb" -D "$root/data" -U postgres --no-sync -E UTF8 -A scram-sha-256 --pwfile="$root/password" >/dev/null
rm "$root/password"
printf "unix_socket_directories = ''\n" >>"$root/data/postgresql.conf"
opts="-c listen_addresses=127.0.0.1 -p $PGPORT -c fsync=off -c full_page_writes=off -c synchronous_commit=off -c shared_buffers=2MB -c autovacuum=off -c restart_after_crash=off"
PG_FASTCLONE_PREFIX=tpl_ ctl -l "$root/log" -o "$opts" start || { tail -20 "$root/log"; exit 1; }
sql() { "$bin/psql" -XAtq -v ON_ERROR_STOP=1 -d "$1" -c "$2" | tr -d '\r'; }
strategy=' STRATEGY FILE_COPY'
if (( $(sql postgres 'show server_version_num') < 150000 )); then strategy=''; fi
clone() { sql postgres "CREATE DATABASE $1 TEMPLATE tpl_test$strategy"; }
sql postgres 'CREATE DATABASE tpl_test'
# Keep t larger than shared_buffers so the scan after CHECKPOINT forces
# PostgreSQL 18 I/O workers to reread pages after the first private write.
sql tpl_test 'CREATE TABLE t(i int PRIMARY KEY, val int) WITH (fillfactor=10); INSERT INTO t SELECT i,0 FROM generate_series(1, 8192) i; CREATE SEQUENCE s'
sql tpl_test 'VACUUM FREEZE t'
rel=$(sql tpl_test "SELECT pg_relation_filenode('t')")
size=$(sql tpl_test "SELECT pg_relation_size('t')")
clone first_copy
child=$(sql postgres "SELECT oid FROM pg_database WHERE datname='first_copy'")
dir=$root/data/base/$child
[[ -f $dir/FC_SOURCE && ! -e $dir/$rel ]]
[[ $(sql first_copy "SELECT pg_relation_size('t')") == "$size" ]]
[[ $(sql first_copy 'SELECT sum(val) FROM t') == 0 && ! -e $dir/$rel ]]
# Compare the same warm template with and without prefix matching. One
# psql process per sample; timing excludes reconnects and process startup.
# Keep the measured table large enough to expose the first-copy cost.
bench() {
  local mode=$1 template=$2 sample=$3
  "$bin/psql" -XAtq -v ON_ERROR_STOP=1 -d postgres <<SQL | tr -d '\r' | awk -v mode="$mode" -v sample="$sample" '
    /^Time:/ {print mode, sample, ++n, $2}
    END {if (n != 4) exit 1}'
\\timing on
CREATE DATABASE measured TEMPLATE $template$strategy;
\\connect measured
SELECT sum(val) FROM t;
UPDATE t SET val=1 WHERE i=1;
\\connect postgres
DROP DATABASE measured;
SQL
}
if [[ ${FC_BENCHMARK:-1} == 1 ]]; then
  echo 'mode sample operation(1=create,2=read,3=write,4=drop) ms'
  for i in {1..6}; do
    if (( i % 2 )); then bench portable tpl_test "$i"; fi
    sql postgres 'ALTER DATABASE tpl_test RENAME TO ordinary'
    bench stock ordinary "$i"
    sql postgres 'ALTER DATABASE ordinary RENAME TO tpl_test'
    if (( i % 2 == 0 )); then bench portable tpl_test "$i"; fi
  done
fi
# Independent concurrent writers force copy-up and then reopen from new sessions.
pids=()
for i in {0..3}; do
  sql first_copy "UPDATE t SET val=1 WHERE i%4=$i" & pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
sql first_copy 'CHECKPOINT'
[[ -f $dir/$rel && $(sql first_copy 'SELECT sum(val) FROM t') == 8192 ]]
[[ $(sql first_copy "SELECT nextval('s')") == 1 ]]
# A modified child can itself be a template. Even a matching template name
# must preserve both its private files and its original inherited relations.
sql postgres "CREATE DATABASE tpl_child TEMPLATE first_copy$strategy"
sql tpl_child 'CREATE TABLE extra AS SELECT 42 AS value'
sql postgres "CREATE DATABASE nested TEMPLATE tpl_child$strategy"
sql postgres 'DROP DATABASE tpl_child'
[[ $(sql nested 'SELECT value FROM extra') == 42 ]]
[[ $(sql nested 'SELECT sum(val) FROM t') == 8192 ]]
sql nested 'UPDATE t SET val=2 WHERE i=1'
[[ $(sql first_copy 'SELECT val FROM t WHERE i=1') == 1 ]]
if [[ -n $strategy ]]; then
  if sql postgres 'CREATE DATABASE unsupported TEMPLATE first_copy STRATEGY WAL_LOG' 2>"$root/nested"; then exit 1; fi
  grep -q 'cannot use a fastclone child' "$root/nested"
fi
worker() {
  local name=clone_$1 db
  clone "$name"
  db=$(sql postgres "SELECT oid FROM pg_database WHERE datname='$name'")
  [[ -f $root/data/base/$db/FC_SOURCE ]]
  [[ $(sql "$name" 'SELECT sum(val) FROM t') == 0 ]]
  [[ $(sql "$name" "SELECT nextval('s')") == 1 ]]
  sql "$name" 'BEGIN; DROP TABLE t; ROLLBACK; TRUNCATE t; INSERT INTO t VALUES (1,42); REINDEX TABLE t; CREATE TEMP TABLE tmp AS SELECT * FROM t'
  [[ $(sql "$name" 'SELECT val FROM t') == 42 ]]
  sql "$name" 'DROP TABLE t'
  [[ -e $root/data/base/$db/$rel.gone ]]
  sql postgres "DROP DATABASE $name"
  [[ ! -d $root/data/base/$db ]]
}
pids=()
for i in {1..8}; do worker "$i" & pids+=("$!"); done
for pid in "${pids[@]}"; do wait "$pid"; done
for value in {2..9}; do
  sql tpl_test "UPDATE t SET val=$value WHERE i=1"
  clone refreshed
  db=$(sql postgres "SELECT oid FROM pg_database WHERE datname='refreshed'")
  if (( value <= 8 )); then [[ -f $root/data/base/$db/FC_SOURCE ]]; else [[ ! -e $root/data/base/$db/FC_SOURCE ]]; fi
  [[ $(sql refreshed 'SELECT val FROM t WHERE i=1') == "$value" ]]
  sql postgres 'DROP DATABASE refreshed'
done
sql postgres 'DROP DATABASE tpl_test'
[[ $(sql first_copy 'SELECT sum(val) FROM t') == 8192 ]]
sql postgres 'DROP DATABASE first_copy'
[[ $(sql nested 'SELECT sum(val) FROM t') == 8193 ]]
sql postgres 'DROP DATABASE nested'
[[ ! -d $dir ]]
ctl stop -m fast
if ctl -l "$root/restart" -o "$opts" start; then exit 1; fi
grep -q 'refusing to restart a disposable fastclone cluster' "$root/restart"
"$bin/postgres" --version
