/* Only PostgreSQL-generated relation paths may enter these helpers. */
#ifndef FASTCLONE_PATH_H
#define FASTCLONE_PATH_H
#include <fcntl.h>
#include <unistd.h>
#include "miscadmin.h"
#include "storage/fd.h"

typedef struct FcSource
{
	Oid source;
	uint32 generation;
} FcSource;

static inline bool
fc_source(Oid db, FcSource *ref)
{
	static Oid cached_db = InvalidOid;
	static FcSource cached;
	char marker[64];
	int fd;

	/* Only a connected backend pins the database's lifetime. Background
	 * writers must not retain a reference after DROP and OID reuse. */
	if (db == cached_db && OidIsValid(db) && db == MyDatabaseId)
	{
		*ref = cached;
		return OidIsValid(ref->source);
	}
	snprintf(marker, sizeof(marker), "base/%u/FC_SOURCE", db);
	fd = OpenTransientFile(marker, O_RDONLY | PG_BINARY);
	if (fd < 0)
	{
		if (errno != ENOENT)
			elog(ERROR, "cannot open fastclone reference: %m");
		ref->source = InvalidOid;
		ref->generation = 0;
	}
	else if (read(fd, ref, sizeof(*ref)) != sizeof(*ref) || CloseTransientFile(fd) ||
			 !OidIsValid(ref->source))
		elog(ERROR, "invalid fastclone reference for database %u", db);
	if (db == MyDatabaseId)
	{
		cached_db = db;
		cached = *ref;
	}
	return OidIsValid(ref->source);
}

/* A tombstone survives physical unlink, including delayed checkpoint unlink. */
static inline bool
fc_lower(const char *path, char *lower, Oid *db)
{
	FcSource ref;
	const char *name;
	char gone[MAXPGPATH];

	if (!getenv("PG_FASTCLONE_PREFIX") || strncmp(path, "base/", 5))
		return false;
	name = strchr(path + 5, '/');
	if (!name || name[1] < '0' || name[1] > '9')
		return false;
	*db = (Oid) strtoul(path + 5, NULL, 10);
	if (!fc_source(*db, &ref))
		return false;
	snprintf(lower, MAXPGPATH, "pg_fastclone/template-%u-%u/lower/%s",
			 ref.source, ref.generation, name + 1);
	if (access(lower, F_OK))
	{
		if (errno != ENOENT)
			elog(ERROR, "cannot inspect fastclone snapshot: %m");
		return false;
	}
	snprintf(gone, sizeof(gone), "%s.gone", path);
	if (access(gone, F_OK) == 0)
		return false;
	if (errno != ENOENT)
		elog(ERROR, "cannot inspect fastclone tombstone: %m");
	return true;
}

static inline const char *
fc_resolve(const char *path, char *lower)
{
	Oid db;

	if (getenv("PG_FASTCLONE_PREFIX") && access(path, F_OK) && errno == ENOENT &&
		fc_lower(path, lower, &db))
		return lower;
	return path;
}
#endif
