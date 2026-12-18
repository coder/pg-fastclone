"""Apply reviewed integration points to an unpacked, checksum-verified release."""
from pathlib import Path
import re
import shutil
import sys

version, directory = sys.argv[1:]
if version not in {'13.23', '16.9', '17.12', '18.7'}:
    raise SystemExit('Unsupported PostgreSQL source version')
backend = Path(directory).resolve() / 'src/backend'
provider = Path(__file__).resolve().parents[1] / 'src/fastclone.h'


def replace(path, edits):
    source = backend / path
    text = source.read_text()
    for anchor, replacement in edits:
        if text.count(anchor) != 1:
            raise SystemExit(f'Unexpected PostgreSQL source: {path}: {anchor}')
        text = text.replace(anchor, replacement)
    source.write_text(text)


# Hook the physical segment layer, not arbitrary PostgreSQL file operations.
for header in ('fastclone_md.h', 'fastclone_path.h'):
    shutil.copyfile(provider.with_name(header), backend.parent / 'include/storage' / header)
md = backend / 'storage/smgr/md.c'
text = md.read_text()


def sub(pattern, replacement, expected):
    global text
    text, count = re.subn(pattern, replacement, text)
    if count != expected:
        raise SystemExit(f'Unexpected {md}: {pattern} matched {count} times')


sub(r'} MdfdVec;', '\tOid fc_db;\n} MdfdVec;\n#include "storage/fastclone_md.h"', 1)
sub(r'File\s+fd;', 'File fd;\n\tOid inherited;', 3)
sub(r'fd = PathNameOpenFile\(([^\n]+)\);', r'fd = fc_open(\1, &inherited);', 4)
sub(r'(mdfd|v)->mdfd_vfd = fd;', r'\g<0>\n\t\1->fc_db = inherited;', 3)
sub(r'(FileReadV?|FileSize|FileSync)\((v|seg)->mdfd_vfd', r'\1(fc_file(\2, false)', 4)
if version == '18.7':
    sub(r'FileStartReadV\(ioh, v->mdfd_vfd', 'FileStartReadV(ioh, fc_file(v, false)', 1)
    sub(r'FileGetRawDesc\(v->mdfd_vfd', 'FileGetRawDesc(fc_file(v, false)', 1)
sub(r'(FileWriteV?|FileTruncate|FileZero|FileFallocate)\(v->mdfd_vfd',
    r'\1(fc_file(v, true)', 4 if version == '13.23' else 6)
sub(r'\t(ret = pg_truncate\(path|fd = OpenTransientFile\(path)', r'\tfc_hide(path);\n\t\1', 1)
sub(r'file = reln->md_seg_fds\[ftag->forknum\]\[ftag->segno\].mdfd_vfd;',
    'file = fc_file(&reln->md_seg_fds[ftag->forknum][ftag->segno], false);', 1)
md.write_text(text)

# These two callers inspect physical names directly, outside of smgr.
inc = '#include "postgres.h"'
rpath = 'rpath.str' if version == '18.7' else 'rpath'
for path, anchor, var in [('catalog/catalog.c', f'if (access({rpath}, F_OK) == 0)', rpath),
                          ('utils/adt/dbsize.c', 'if (stat(pathname, &fst) < 0)\\n\\t\\t{\\n\\t\\t\\tif (errno == ENOENT)\\n\\t\\t\\t\\tbreak;', 'pathname')]:
    anchor = anchor.replace('\\n', '\n').replace('\\t', '\t')
    replace(path, [(inc, inc + '\n#include "storage/fastclone_path.h"'),
                   (anchor, anchor.replace(var, 'fc_resolve(' + var + ', (char[MAXPGPATH]){0})'))])

# A cached directory is immutable until the whole cluster is discarded.
# Retire the cache on template access, including by background workers, or
# before dropping the original (a later CREATE can explicitly reuse an OID).
retire = '''
/* Keep storage bounded even when a template is frequently reopened. */
#define FC_GENERATIONS 8

static void
fc_retire(Oid id)
{
	char ready[80], retired[80];
	int generation;

	if (!getenv("PG_FASTCLONE_PREFIX"))
		return;
	for (generation = 0; generation < FC_GENERATIONS; generation++)
	{
		snprintf(retired, sizeof(retired), "pg_fastclone/template-%u-%d/retired", id, generation);
		if (access(retired, F_OK) == 0)
			continue;
		if (errno != ENOENT)
			elog(ERROR, "cannot inspect fastclone template: %m");
		snprintf(ready, sizeof(ready), "pg_fastclone/template-%u-%d/ready", id, generation);
		if (rename(ready, retired) && errno != ENOENT)
			elog(ERROR, "cannot retire fastclone template: %m");
		break;
	}
}
'''
include = '#include "utils/syscache.h"'
copy = 'copydir(srcpath, dstpath, false);'
target = 'dboid' if version == '13.23' else 'dst_dboid'
indent = '\t' * (4 if version == '13.23' else 3)
move = 'src_dbpath = GetDatabasePath(db_id, src_tblspcoid);'
unsupported = 'dst_deftablespace != DEFAULTTABLESPACE_OID'
if version != '13.23':
    unsupported += ' || dbstrategy != CREATEDB_FILE_COPY'
replace('commands/dbcommands.c', [
    (include, include + '\n' + retire + '\n#include "fastclone.h"'),
    (copy, f'if (!fc_clone(src_dboid, {target}, srcpath, dstpath))\n' + indent + copy),
    ('if (!rmtree(dstpath, true))', 'fc_retire(db_id);\n\t\tif (!rmtree(dstpath, true))'),
    ('if (CountOtherDBBackends(src_dboid,', f'''if (({unsupported}) && fc_is_child(src_dboid))
		elog(ERROR, "cannot use a fastclone child as a template without FILE_COPY in the default tablespace");
	if (CountOtherDBBackends(src_dboid,'''),
    (move, '''if (getenv("PG_FASTCLONE_PREFIX"))
		ereport(ERROR, (errmsg("moving databases is not supported in fastclone mode")));
	''' + move),
])
shutil.copyfile(provider, backend / 'commands/fastclone.h')
# At this point RowExclusiveLock excludes concurrent CREATE DATABASE.
mark = 'MyProc->databaseId = MyDatabaseId;'
replace('utils/init/postinit.c', [
    (include, include + '\n' + retire),
    (mark, mark + '\n\tfc_retire(MyDatabaseId);'),
])
# A client can close a connection just before DROP. Split the first 100ms
# into a quick recheck and the remainder; preserve the five-second budget.
replace('storage/ipc/procarray.c', [
    ('for (tries = 0; tries < 50; tries++)',
     'bool fast = getenv("PG_FASTCLONE_PREFIX") != NULL;\n\tfor (tries = 0; tries < (fast ? 51 : 50); tries++)'),
    ('pg_usleep(100 * 1000L); /* 100ms */',
     'pg_usleep(fast && tries < 2 ? (tries == 0 ? 1000L : 99000L) : 100000L);'),
])
# Disposable snapshots are not WAL-replayed. Never restart this cluster.
lock = 'CreateDataDirLockFile(true);'
replace('postmaster/postmaster.c', [
    ('!restart_after_crash', '!restart_after_crash || getenv("PG_FASTCLONE_PREFIX")'),
    (lock, lock + '''
	if (getenv("PG_FASTCLONE_PREFIX"))
	{
		if (MakePGDirectory("pg_fastclone"))
			elog(FATAL, "fastclone requires a fresh disposable cluster: %m");
	}
	else if (access("pg_fastclone", F_OK) == 0 || errno != ENOENT)
		elog(FATAL, "refusing to restart a disposable fastclone cluster");''')])
