# pg-fastclone

Coder’s integration tests create thousands of isolated databases with
`CREATE DATABASE ... TEMPLATE`. PostgreSQL copies the whole migrated template
for each test, even when the test changes only a few rows.

Our [builds](https://github.com/coder/pg-fastclone/releases) add copy-on-write
cloning to the PostgreSQL server, not `psql`. Clones share an immutable snapshot
of the template and copy each relation segment only on first write. Tests still
get isolated databases without changes to test code.

**Disposable CI clusters only.** Restart and recovery are unsupported.
Discard the data directory when the server exits.

Set `PG_FASTCLONE_PREFIX=tpl_` on the server to opt in source templates whose
names start with `tpl_`. Use the default tablespace and the file-copy strategy:

```sql
CREATE DATABASE test_1 TEMPLATE tpl_base STRATEGY FILE_COPY;
```

On PostgreSQL 13, omit `STRATEGY FILE_COPY`.

## When can we delete this?

Switch back to stock PostgreSQL when `CREATE DATABASE ... TEMPLATE` can make
isolated clones without copying the whole template or forcing costly checkpoints
per clone. It needs to work on Linux, macOS, and Windows, including RAM disks
without filesystem reflinks.

See [AGENTS.md](AGENTS.md) for PostgreSQL upgrades.
