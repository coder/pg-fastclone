/* Included by dbcommands.c, under PostgreSQL's template ShareLock. */
#include "storage/fastclone_path.h"

static bool
fc_exists(const char *path)
{
	if (access(path, F_OK) == 0)
		return true;
	if (errno != ENOENT)
		elog(ERROR, "cannot inspect fastclone path %s: %m", path);
	return false;
}

static void
fc_check_source(Oid source)
{
	char marker[64];

	if (!getenv("PG_FASTCLONE_PREFIX"))
		return;
	snprintf(marker, sizeof(marker), "base/%u/FC_SOURCE", source);
	if (fc_exists(marker))
		elog(ERROR, "cannot use a fastclone child as a template");
}

static bool
fc_clone(Oid source, Oid target, char *src, const char *dst)
{
	const char *prefix = getenv("PG_FASTCLONE_PREFIX");
	const char *name;
	char cache[64], lower[80], ready[80], retired[80];
	char path[MAXPGPATH], dest[MAXPGPATH];
	FcSource ref;
	int fd;

	if (!prefix || !*prefix || strncmp(src, "base/", 5) || strncmp(dst, "base/", 5))
		return false;
	name = get_database_name(source);
	if (!name || strncmp(name, prefix, strlen(prefix)))
		return false;

	ref.source = source;
	for (ref.generation = 0; ref.generation < FC_GENERATIONS; ref.generation++)
	{
		snprintf(cache, sizeof(cache), "pg_fastclone/template-%u-%u", source, ref.generation);
		snprintf(retired, sizeof(retired), "%s/retired", cache);
		if (!fc_exists(retired))
			break;
	}
	if (ref.generation == FC_GENERATIONS)
		return false;
	snprintf(lower, sizeof(lower), "%s/lower", cache);
	snprintf(ready, sizeof(ready), "%s/ready", cache);
	if (!fc_exists(ready))
	{
		/* Concurrent creators and failed seals use normal copydir. */
		if (MakePGDirectory(cache))
		{
			if (errno == EEXIST)
				return false;
			elog(ERROR, "cannot reserve fastclone snapshot: %m");
		}
		copydir(src, lower, false);
		if (MakePGDirectory(ready))
			elog(ERROR, "cannot publish fastclone snapshot: %m");
	}

	/* These are opened outside smgr. Relcache init files are regenerated. */
	if (MakePGDirectory(dst))
		elog(ERROR, "cannot create fastclone directory: %m");
	snprintf(path, sizeof(path), "%s/PG_VERSION", lower);
	snprintf(dest, sizeof(dest), "%s/PG_VERSION", dst);
	copy_file(path, dest);
	snprintf(path, sizeof(path), "%s/pg_filenode.map", lower);
	snprintf(dest, sizeof(dest), "%s/pg_filenode.map", dst);
	copy_file(path, dest);
	snprintf(dest, sizeof(dest), "%s/FC_SOURCE", dst);
	fd = OpenTransientFile(dest, O_CREAT | O_EXCL | O_WRONLY | PG_BINARY);
	if (fd < 0 || write(fd, &ref, sizeof(ref)) != sizeof(ref) || CloseTransientFile(fd))
		elog(ERROR, "cannot record fastclone source: %m");
	elog(DEBUG1, "fastclone created database %u", target);
	return true;
}
