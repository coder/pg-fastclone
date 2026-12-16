/* Included after MdfdVec in md.c. No writable descriptor ever targets a seal. */
#include "storage/fastclone_path.h"
#include "storage/copydir.h"

static File
fc_open(const char *path, int flags, Oid *inherited)
{
	char lower[MAXPGPATH];
	Oid db;
	File fd;

	*inherited = InvalidOid;
	if (flags & O_CREAT)
	{
		/* Extension can revisit an inherited inactive segment. */
		if (fc_lower(path, lower, &db))
		{
			if (flags & O_EXCL)
			{
				errno = EEXIST;
				return -1;
			}
			flags &= ~O_CREAT;
		}
	}
	fd = PathNameOpenFile(path, flags);
	if (fd < 0 && errno == ENOENT)
	{
		if (!fc_lower(path, lower, &db))
		{
			errno = ENOENT;
			return -1;
		}
		fd = PathNameOpenFile(lower, O_RDONLY | PG_BINARY);
		if (fd < 0)
			elog(ERROR, "cannot open sealed relation %s: %m", lower);
		*inherited = db;
	}
	return fd;
}

/* A different backend may have copied this file since we opened the seal.
 * Recheck on each read/size until switched; never cache a negative lookup. */
static File
fc_file(MdfdVec *seg, bool writing)
{
	char path[MAXPGPATH], temp[MAXPGPATH];
	char *lower;
	File fd;

	if (!OidIsValid(seg->fc_db))
		return seg->mdfd_vfd;
	lower = FilePathName(seg->mdfd_vfd);
	snprintf(path, sizeof(path), "base/%u/%s", seg->fc_db, strrchr(lower, '/') + 1);
	if (access(path, F_OK))
	{
		if (errno != ENOENT)
			elog(ERROR, "cannot check private relation: %m");
		if (!writing)
			return seg->mdfd_vfd;
		/* Publish only a complete private file. link never replaces a winner
		 * and never links the original. Each backend owns its scratch name. */
		snprintf(temp, sizeof(temp), "base/%u/FC_TMP_%d", seg->fc_db, MyProcPid);
		if (unlink(temp) && errno != ENOENT)
			elog(ERROR, "cannot clean fastclone scratch file: %m");
		/* copy_file checks interrupts. An smgr release barrier from an
		 * unrelated DROP can otherwise invalidate both seg and lower inside
		 * this call. Defer processing until back outside the md operation. */
		HOLD_INTERRUPTS();
		copy_file(lower, temp);
		RESUME_INTERRUPTS();
#ifdef WIN32
		/* MoveFile does not replace an existing file and works even on
		 * RAM drives without hard links. */
		if (!MoveFileA(temp, path))
		{
			DWORD code = GetLastError();

			if (code != ERROR_FILE_EXISTS && code != ERROR_ALREADY_EXISTS)
				elog(ERROR, "cannot publish private relation %s: Windows error %lu", path, (unsigned long) code);
			if (unlink(temp))
				elog(ERROR, "cannot remove fastclone scratch file: %m");
		}
#else
		if (link(temp, path) && errno != EEXIST)
			elog(ERROR, "cannot publish private relation %s: %m", path);
		if (unlink(temp))
			elog(ERROR, "cannot remove fastclone scratch file: %m");
#endif
	}
	fd = PathNameOpenFile(path, O_RDWR | PG_BINARY);
	if (fd < 0)
		elog(ERROR, "cannot reopen private relation %s: %m", path);
	FileClose(seg->mdfd_vfd);
	seg->mdfd_vfd = fd;
	seg->fc_db = InvalidOid;
	return fd;
}

/* mdunlinkfork first truncates each segment, then unlinks it immediately or
 * at checkpoint. Supply the usual zero-length placeholder for a lower file. */
static void
fc_hide(const char *path)
{
	char lower[MAXPGPATH], gone[MAXPGPATH];
	Oid db;
	int fd;

	if (!fc_lower(path, lower, &db))
		return;
	snprintf(gone, sizeof(gone), "%s.gone", path);
	fd = OpenTransientFile(gone, O_WRONLY | O_CREAT | PG_BINARY);
	if (fd < 0 || CloseTransientFile(fd))
		elog(PANIC, "cannot hide dropped fastclone relation: %m");
	fd = OpenTransientFile(path, O_WRONLY | O_CREAT | PG_BINARY);
	if (fd < 0 || CloseTransientFile(fd))
		elog(PANIC, "cannot create fastclone drop placeholder: %m");
}
