#include "runtime.h"

/* std.fs's operations on POSIX systems (fs_system.c says what they promise). */

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/syscall.h>
#endif
#if defined(__linux__) && defined(__has_include)
#if __has_include(<linux/openat2.h>)
#include <linux/openat2.h>
#include <sys/syscall.h>
#if defined(SYS_openat2)
#define HX_FS_OPENAT2 1
#endif
#endif
#endif
#if defined(__APPLE__) && !defined(ENOTCAPABLE)
/* Public SDK headers can lag the kernel; see XNU tests/vfs/resolve_beneath.c. */
#define ENOTCAPABLE 107
#endif

#include "fs_platform.h"

bool hx_fs_forbidden_under_root( char c ) {
	(void)c;
	return false;
}

static int hx_fs_kind_of( int error ) {
	switch( error ) {
	case ENOENT:
		return HX_FS_NOT_FOUND;
	case EEXIST:
		return HX_FS_ALREADY_EXISTS;
	case ENOTEMPTY:
		return HX_FS_NOT_EMPTY;
	case ENOTDIR:
		return HX_FS_NOT_A_DIRECTORY;
	case EISDIR:
		return HX_FS_IS_A_DIRECTORY;
	case EACCES: case EPERM: case EROFS:
		return HX_FS_PERMISSION_DENIED;
	default:
		return HX_FS_IO;
	}
}

/* A stream's failure (std.io.IoError): the other end gone, a wait run out, or what the descriptor cannot do. */
int hx_fs_stream_kind_of( int error ) {
	if( error == EPIPE || error == ECONNRESET || error == ENOTCONN || error == ESHUTDOWN )
		return HX_IO_CLOSED;
	if( error == ETIMEDOUT || error == EAGAIN || error == EWOULDBLOCK )
		return HX_IO_TIMED_OUT;
	/* Writing a descriptor opened only to read, or seeking a pipe. */
	if( error == EBADF || error == ESPIPE || error == ENOTSUP || error == EOPNOTSUPP || error == ENOSYS )
		return HX_IO_UNSUPPORTED;
	return HX_IO_OTHER;
}

bool hx_fs_fail( int error ) {
	hx_fs_code = error;
	hx_fs_kind = hx_fs_kind_of(error);
	return false;
}

#if defined(__APPLE__)
/* Whether a symbolic link is on `path` beneath `directory`, its last part included; no link is followed. */
static bool hx_fs_link_on_path( int directory, const char *path ) {
	size_t length = strlen(path);
	char *prefix = (char *)malloc(length + 1);
	if( prefix == NULL ) return false;
	memcpy(prefix,path,length + 1);
	bool found = false;
	for( size_t at = 1; at <= length && !found; at++ ) {
		if( prefix[at] != '/' && prefix[at] != 0 ) continue;
		char kept = prefix[at];
		prefix[at] = 0;
		struct stat info;
		found = fstatat(directory,prefix,&info,AT_SYMLINK_NOFOLLOW) == 0 && S_ISLNK(info.st_mode);
		prefix[at] = kept;
	}
	free(prefix);
	return found;
}
#endif

/* A failure resolving `path` beneath the directory `directory`: the kernel's refusal to leave it is EscapesRoot, its lack
   of the resolution Unsupported. macOS refuses with EACCES, which a permission also answers: the refusal is an escape when
   a symbolic link is on the path, since one that stayed beneath would have been followed. */
static bool hx_fs_fail_beneath( int error, int directory, const char *path ) {
#if defined(HX_FS_OPENAT2)
	(void)directory; (void)path;
	if( error == EXDEV ) return hx_fs_refuse(HX_FS_ESCAPES_ROOT);
	if( error == ENOSYS || error == E2BIG ) return hx_fs_refuse(HX_FS_UNSUPPORTED);
#elif defined(__APPLE__)
	if( error == ENOTCAPABLE ) return hx_fs_refuse(HX_FS_ESCAPES_ROOT);
	if( error == EACCES && hx_fs_link_on_path(directory,path) ) return hx_fs_refuse(HX_FS_ESCAPES_ROOT);
#else
	(void)directory; (void)path;
#endif
	return hx_fs_fail(error);
}

/* Opens `path` beneath the directory `directory`: a symbolic link is followed only while it stays beneath it. */
static int hx_fs_open_beneath( int directory, const char *path, int flags, int mode ) {
#if defined(HX_FS_OPENAT2)
	struct open_how how;
	memset(&how,0,sizeof(how));
	how.flags = (uint64_t)(unsigned)flags;
	how.mode = (flags & O_CREAT) ? (uint64_t)mode : 0;
	how.resolve = RESOLVE_BENEATH | RESOLVE_NO_MAGICLINKS;
	return (int)syscall(SYS_openat2,directory,path,&how,sizeof(how));
#elif defined(__APPLE__) && defined(O_RESOLVE_BENEATH)
	return openat(directory,path,flags | O_RESOLVE_BENEATH,mode);
#else
	(void)directory; (void)path; (void)flags; (void)mode;
	errno = ENOSYS;
	return -1;
#endif
}

/* Opens what is at `path` with `flags`, or answers -1 after recording why. */
static int hx_fs_open( hx_fs_directory *root, const char *path, int flags, int mode ) {
	if( root == NULL ) {
		int fd = open(path,flags,mode);
		if( fd < 0 ) hx_fs_fail(errno);
		return fd;
	}
	if( root->fd < 0 ) {
		hx_fs_fail(EBADF);
		return -1;
	}
	if( !hx_fs_confined(path) ) {
		hx_fs_refuse(HX_FS_ESCAPES_ROOT);
		return -1;
	}
	int fd = hx_fs_open_beneath(root->fd,path,flags,mode);
	if( fd < 0 ) hx_fs_fail_beneath(errno,root->fd,path);
	return fd;
}

/* Where an operation that names its target acts: a directory descriptor and a name in it. The process's own view is
   the working directory and the whole path. */
typedef struct {
	int directory;
	const char *name;
	bool owned;
} hx_fs_place;

/* `path` as a place, or false after recording why; the root itself (".") fails with `self_error`. */
static bool hx_fs_place_of( hx_fs_directory *root, const char *path, hx_fs_place *place,
	int self_error ) {
	place->owned = false;
	if( root == NULL ) {
		place->directory = AT_FDCWD;
		place->name = path;
		return true;
	}
	if( root->fd < 0 ) return hx_fs_fail(EBADF);
	if( !hx_fs_confined(path) ) return hx_fs_refuse(HX_FS_ESCAPES_ROOT);
	if( hx_fs_is_self(path) ) return hx_fs_fail(self_error);
	const char *slash = strrchr(path,'/');
	if( slash == NULL ) {
		place->directory = root->fd;
		place->name = path;
		return true;
	}
	size_t length = (size_t)(slash - path);
	char *parent = (char *)malloc(length + 1);
	if( parent == NULL ) return hx_fs_fail(ENOMEM);
	memcpy(parent,path,length);
	parent[length] = 0;
	int fd = hx_fs_open_beneath(root->fd,parent,O_RDONLY | O_DIRECTORY | O_CLOEXEC,0);
	if( fd < 0 ) {
		bool failed = hx_fs_fail_beneath(errno,root->fd,parent);
		free(parent);
		return failed;
	}
	free(parent);
	place->directory = fd;
	place->name = slash + 1;
	place->owned = true;
	return true;
}

static void hx_fs_place_release( hx_fs_place *place ) {
	if( place->owned ) close(place->directory);
	place->owned = false;
}

/* Makes the place's directory entries durable, after a rename into it. */
static int hx_fs_sync_directory( const hx_fs_place *place ) {
	if( place->directory != AT_FDCWD ) return fsync(place->directory) == 0 ? 0 : errno;
	char *parent = strdup(place->name);
	if( parent == NULL ) return ENOMEM;
	char *slash = strrchr(parent,'/');
	if( slash == NULL ) strcpy(parent,".");
	else if( slash == parent ) slash[1] = 0;
	else *slash = 0;
	int fd = open(parent,O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	free(parent);
	if( fd < 0 ) return errno;
	int result = fsync(fd) == 0 ? 0 : errno;
	close(fd);
	return result;
}

static bool hx_fs_read_descriptor( int fd, unsigned char **data, int *length ) {
	struct stat info;
	if( fstat(fd,&info) != 0 ) {
		int error = errno;
		close(fd);
		return hx_fs_fail(error);
	}
	if( S_ISDIR(info.st_mode) ) {
		close(fd);
		return hx_fs_fail(EISDIR);
	}
	/* The measured size is only a first capacity: /proc files and pipes report 0, so read to the end. One byte past the
	   end stays free, for a caller that ends the data with a NUL. */
	size_t capacity = info.st_size > 0 ? (size_t)info.st_size + 1 : 4096, used = 0;
	unsigned char *buffer = (unsigned char *)malloc(capacity);
	if( buffer == NULL ) {
		close(fd);
		return hx_fs_fail(ENOMEM);
	}
	for(;;) {
		if( used + 1 >= capacity ) {
			if( capacity >= 0x40000000 ) {
				free(buffer);
				close(fd);
				return hx_fs_fail(EFBIG);
			}
			unsigned char *grown = (unsigned char *)realloc(buffer,capacity * 2);
			if( grown == NULL ) {
				free(buffer);
				close(fd);
				return hx_fs_fail(ENOMEM);
			}
			buffer = grown;
			capacity *= 2;
		}
		ssize_t got = read(fd,buffer + used,capacity - used);
		if( got < 0 && errno == EINTR ) continue;
		if( got < 0 ) {
			int error = errno;
			free(buffer);
			close(fd);
			return hx_fs_fail(error);
		}
		if( got == 0 ) break;
		used += (size_t)got;
	}
	close(fd);
	if( used > 0x7FFFFFFF ) {
		free(buffer);
		return hx_fs_fail(EFBIG);
	}
	*data = buffer;
	*length = (int)used;
	return hx_fs_succeed();
}

static int hx_fs_write_descriptor( int fd, const unsigned char *data, int length ) {
	int offset = 0;
	while( offset < length ) {
		ssize_t written = write(fd,data + offset,(size_t)(length - offset));
		if( written < 0 && errno == EINTR ) continue;
		if( written <= 0 ) return written < 0 ? errno : EIO;
		offset += (int)written;
	}
	return 0;
}

/* The whole file, in a buffer the caller frees, with one byte free past its end. */
bool hx_fs_read( hx_fs_directory *root, const char *path, unsigned char **data, int *length ) {
	int fd = hx_fs_open(root,path,O_RDONLY | O_CLOEXEC | O_NOCTTY,0);
	return fd >= 0 && hx_fs_read_descriptor(fd,data,length);
}

bool hx_fs_write( hx_fs_directory *root, const char *path, const unsigned char *data, int length,
	int mode ) {
	int flags = O_WRONLY | O_CREAT | O_CLOEXEC | O_NOCTTY
		| (mode == HX_FS_REPLACE ? O_TRUNC : mode == HX_FS_APPEND ? O_APPEND : O_EXCL);
	int fd = hx_fs_open(root,path,flags,0666);
	if( fd < 0 ) return false;
	int error = hx_fs_write_descriptor(fd,data,length);
	if( close(fd) != 0 && error == 0 ) error = errno;
	return error == 0 ? hx_fs_succeed() : hx_fs_fail(error);
}

bool hx_fs_write_atomic( hx_fs_directory *root, const char *path, const unsigned char *data,
	int length, bool replace ) {
	static unsigned sequence = 0;
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,EISDIR) ) return false;
	struct stat info;
	int status = fstatat(place.directory,place.name,&info,AT_SYMLINK_NOFOLLOW), error = 0;
	if( status != 0 && errno != ENOENT ) error = errno;
	else if( status == 0 && S_ISDIR(info.st_mode) ) error = EISDIR;
	size_t name_length = strlen(place.name);
	char *temporary = (char *)malloc(name_length + 48);
	if( temporary == NULL && error == 0 ) error = ENOMEM;
	int fd = -1;
	for( int attempt = 0; error == 0 && fd < 0 && attempt < 128; attempt++ ) {
		snprintf(temporary,name_length + 48,"%s.%ld.%u.tmp",place.name,(long)getpid(),
			__atomic_add_fetch(&sequence,1,__ATOMIC_RELAXED));
		fd = openat(place.directory,temporary,O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,0666);
		if( fd < 0 && errno != EEXIST ) error = errno;
	}
	if( error == 0 && fd < 0 ) error = EEXIST;
	if( error == 0 && status == 0 && S_ISREG(info.st_mode) && fchmod(fd,info.st_mode & 07777) != 0 ) error = errno;
	if( error == 0 ) error = hx_fs_write_descriptor(fd,data,length);
	if( error == 0 && fsync(fd) != 0 ) error = errno;
	if( fd >= 0 && close(fd) != 0 && error == 0 ) error = errno;
	/* Without `replace`, a link fails where something is already there, which a rename would replace. */
	if( error == 0 && replace && renameat(place.directory,temporary,place.directory,place.name) != 0 ) error = errno;
	if( error == 0 && !replace && linkat(place.directory,temporary,place.directory,place.name,0) != 0 ) error = errno;
	if( !replace && fd >= 0 ) unlinkat(place.directory,temporary,0);
	if( error == 0 ) error = hx_fs_sync_directory(&place);
	else if( replace && fd >= 0 ) unlinkat(place.directory,temporary,0);
	free(temporary);
	hx_fs_place_release(&place);
	return error == 0 ? hx_fs_succeed() : hx_fs_fail(error);
}

static int hx_fs_kind_of_mode( mode_t mode ) {
	return S_ISREG(mode) ? HX_FS_FILE : S_ISDIR(mode) ? HX_FS_DIRECTORY : S_ISLNK(mode) ? HX_FS_LINK
		: HX_FS_OTHER;
}

bool hx_fs_metadata_of( hx_fs_directory *root, const char *path, bool follow,
	hx_fs_metadata *out ) {
	struct stat info;
	if( root == NULL ) {
		if( (follow ? stat(path,&info) : lstat(path,&info)) != 0 ) return hx_fs_fail(errno);
	} else if( hx_fs_is_self(path) ) {
		if( root->fd < 0 ) return hx_fs_fail(EBADF);
		if( fstat(root->fd,&info) != 0 ) return hx_fs_fail(errno);
	} else {
		hx_fs_place place;
		if( !hx_fs_place_of(root,path,&place,EACCES) ) return false;
		int status = fstatat(place.directory,place.name,&info,AT_SYMLINK_NOFOLLOW);
		int error = errno;
		hx_fs_place_release(&place);
		if( status != 0 ) return hx_fs_fail(error);
		if( follow && S_ISLNK(info.st_mode) ) {
			/* What the link points to, which must be beneath the root too. */
#ifdef O_PATH
			int fd = hx_fs_open(root,path,O_PATH | O_CLOEXEC,0);
#else
			int fd = hx_fs_open(root,path,O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY,0);
#endif
			if( fd < 0 ) return false;
			status = fstat(fd,&info);
			error = errno;
			close(fd);
			if( status != 0 ) return hx_fs_fail(error);
		}
	}
	out->kind = hx_fs_kind_of_mode(info.st_mode);
	out->size = (int64_t)info.st_size;
#if defined(__APPLE__)
	out->modified = (double)info.st_mtimespec.tv_sec + (double)info.st_mtimespec.tv_nsec / 1e9;
	out->changed = (double)info.st_ctimespec.tv_sec + (double)info.st_ctimespec.tv_nsec / 1e9;
#else
	out->modified = (double)info.st_mtim.tv_sec + (double)info.st_mtim.tv_nsec / 1e9;
	out->changed = (double)info.st_ctim.tv_sec + (double)info.st_ctim.tv_nsec / 1e9;
#endif
	out->device = (uint64_t)info.st_dev;
	out->file = (uint64_t)info.st_ino;
	out->mode = (int)info.st_mode;
	return hx_fs_succeed();
}

bool hx_fs_set_permissions( hx_fs_directory *root, const char *path, int permissions ) {
	mode_t mode = (mode_t)(permissions & 0777);
	if( root == NULL )
		return chmod(path,mode) == 0 ? hx_fs_succeed() : hx_fs_fail(errno);
	if( hx_fs_is_self(path) ) {
		if( root->fd < 0 ) return hx_fs_fail(EBADF);
		return fchmod(root->fd,mode) == 0 ? hx_fs_succeed() : hx_fs_fail(errno);
	}
	int fd = hx_fs_open(root,path,O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOCTTY,0);
	if( fd < 0 ) return false;
	int status = fchmod(fd,mode), error = errno;
	close(fd);
	return status == 0 ? hx_fs_succeed() : hx_fs_fail(error);
}

bool hx_fs_list( hx_fs_directory *root, const char *path, hx_fs_emit emit, void *context ) {
	int fd = hx_fs_open(root,path,O_RDONLY | O_DIRECTORY | O_CLOEXEC,0);
	if( fd < 0 ) return false;
	DIR *directory = fdopendir(fd);
	if( directory == NULL ) {
		int error = errno;
		close(fd);
		return hx_fs_fail(error);
	}
	for(;;) {
		errno = 0;
		struct dirent *entry = readdir(directory);
		if( entry == NULL ) {
			int error = errno;
			closedir(directory);
			return error == 0 ? hx_fs_succeed() : hx_fs_fail(error);
		}
		const char *name = entry->d_name;
		if( name[0] == '.' && (name[1] == 0 || (name[1] == '.' && name[2] == 0)) ) continue;
		int kind;
#ifdef DT_UNKNOWN
		if( entry->d_type != DT_UNKNOWN )
			kind = entry->d_type == DT_REG ? HX_FS_FILE : entry->d_type == DT_DIR ? HX_FS_DIRECTORY
				: entry->d_type == DT_LNK ? HX_FS_LINK : HX_FS_OTHER;
		else
#endif
		{
			struct stat info;
			if( fstatat(dirfd(directory),name,&info,AT_SYMLINK_NOFOLLOW) != 0 ) continue;
			kind = hx_fs_kind_of_mode(info.st_mode);
		}
		emit(context,name,(int)strlen(name),kind);
	}
}

bool hx_fs_create_directory( hx_fs_directory *root, const char *path ) {
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,EEXIST) ) return false;
	int status = mkdirat(place.directory,place.name,0777), error = errno;
	hx_fs_place_release(&place);
	return status == 0 ? hx_fs_succeed() : hx_fs_fail(error);
}

/* Deletes the file or symbolic link `path`; a link to a directory goes, not the directory. */
bool hx_fs_delete_file( hx_fs_directory *root, const char *path ) {
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,EISDIR) ) return false;
	struct stat info;
	int status = fstatat(place.directory,place.name,&info,AT_SYMLINK_NOFOLLOW), error = errno;
	/* macOS answers EPERM for a directory, where Linux answers EISDIR. */
	if( status == 0 && S_ISDIR(info.st_mode) ) error = EISDIR;
	else if( status == 0 ) {
		status = unlinkat(place.directory,place.name,0);
		error = errno;
	}
	hx_fs_place_release(&place);
	return status == 0 && error != EISDIR ? hx_fs_succeed() : hx_fs_fail(error);
}

bool hx_fs_delete_directory( hx_fs_directory *root, const char *path ) {
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,EACCES) ) return false;
	int status = unlinkat(place.directory,place.name,AT_REMOVEDIR), error = errno;
	hx_fs_place_release(&place);
	/* POSIX lets rmdir answer EEXIST for a directory that is not empty. */
	return status == 0 ? hx_fs_succeed() : hx_fs_fail(error == EEXIST ? ENOTEMPTY : error);
}

bool hx_fs_rename( hx_fs_directory *root, const char *path, const char *target ) {
	hx_fs_place from, to;
	if( !hx_fs_place_of(root,path,&from,EACCES) ) return false;
	if( !hx_fs_place_of(root,target,&to,EACCES) ) {
		hx_fs_place_release(&from);
		return false;
	}
	int status = renameat(from.directory,from.name,to.directory,to.name), error = errno;
	hx_fs_place_release(&from);
	hx_fs_place_release(&to);
	return status == 0 ? hx_fs_succeed() : hx_fs_fail(error);
}

#if defined(__linux__) && defined(SYS_renameat2)
#define HX_FS_EXCHANGE 2 /* RENAME_EXCHANGE */

/* Puts `path` in `target`'s place by exchanging the two files and deleting the old one. False, with both as they were, when
   that is not possible here: a plain rename then does it or says why not. */
static bool hx_fs_publish_exchanging( const char *path, const char *target ) {
	struct stat from, to;
	if( lstat(path,&from) != 0 || lstat(target,&to) != 0 || !S_ISREG(from.st_mode) || !S_ISREG(to.st_mode) )
		return false;
	/* Two names of one file: exchanging them changes nothing, and deleting one would lose a name rename keeps. */
	if( from.st_dev != to.st_dev || from.st_ino == to.st_ino ) return false;
	if( syscall(SYS_renameat2,AT_FDCWD,path,AT_FDCWD,target,HX_FS_EXCHANGE) != 0 ) return false;
	if( unlink(path) == 0 ) return true;
	/* The old file cannot be deleted: put it back, unless that fails too, when the new one is in place all the same. */
	return syscall(SYS_renameat2,AT_FDCWD,path,AT_FDCWD,target,HX_FS_EXCHANGE) != 0;
}
#endif

/* Renames `path` over `target` without waiting for its contents to be written out. ext4 (`auto_da_alloc`) allocates and
   submits a file's pending pages inside a rename that replaces another, so that a crash soon after does not leave an empty
   file: for a module of megabytes that is most of the time it takes to publish it. Exchanging the two names is as atomic to
   whoever opens `target`, and writes nothing. The caller asks for the pages once nobody waits (hx_fs_start_writeback). */
bool hx_fs_publish( const char *path, const char *target ) {
#if defined(__linux__) && defined(SYS_renameat2)
	if( hx_fs_publish_exchanging(path,target) ) return hx_fs_succeed();
#endif
	return hx_fs_rename(NULL,path,target);
}

/* Starts writing the file's pending pages, without waiting for them; where the system cannot, it writes them in its time. */
void hx_fs_start_writeback( const char *path ) {
#if defined(__linux__) && defined(SYNC_FILE_RANGE_WRITE)
	int fd = open(path,O_RDONLY | O_CLOEXEC);
	if( fd < 0 ) return;
	(void)sync_file_range(fd,0,0,SYNC_FILE_RANGE_WRITE);
	close(fd);
#else
	(void)path;
#endif
}

bool hx_fs_root_open( hx_fs_directory *out, const char *path ) {
	out->fd = -1;
	int fd = open(path,O_RDONLY | O_DIRECTORY | O_CLOEXEC);
	if( fd < 0 ) return hx_fs_fail(errno);
#if defined(HX_FS_OPENAT2)
	/* A kernel before 5.6 has no openat2; never fall back to a resolution that can leave the root. */
	int probe = hx_fs_open_beneath(fd,".",O_RDONLY | O_DIRECTORY | O_CLOEXEC,0);
	if( probe < 0 ) {
		int error = errno;
		close(fd);
		return error == ENOSYS || error == E2BIG || error == EINVAL ? hx_fs_refuse(HX_FS_UNSUPPORTED)
			: hx_fs_fail(error);
	}
	close(probe);
#elif defined(__APPLE__) && defined(O_RESOLVE_BENEATH)
	/* An older kernel may ignore the flag it does not know: require it to refuse an escape, with EACCES as macOS 15 does or
	   ENOTCAPABLE. */
	int escaped = openat(fd,"..",O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_RESOLVE_BENEATH);
	int error = errno;
	if( escaped >= 0 ) close(escaped);
	if( escaped >= 0 || (error != ENOTCAPABLE && error != EACCES) ) {
		close(fd);
		return hx_fs_refuse(HX_FS_UNSUPPORTED);
	}
#else
	close(fd);
	return hx_fs_refuse(HX_FS_UNSUPPORTED);
#endif
	out->fd = fd;
	return hx_fs_succeed();
}

void hx_fs_root_close( hx_fs_directory *root ) {
	if( root->fd >= 0 ) close(root->fd);
	root->fd = -1;
}

/* The system's description of the last failure on this thread, in a buffer the caller frees. */
hx_fs_char *hx_fs_message( void ) {
	if( hx_fs_code == HX_FS_TEXT_NUL ) return strdup("the file holds a NUL character, which a String cannot");
	return strdup(strerror(hx_fs_code));
}

/* What kind of entry is at `path` (std.fs.EntryKind), or false: `exists` and `isDirectory` without the rest of the
   metadata. */
bool hx_fs_kind_at( hx_fs_directory *root, const hx_fs_char *path, bool follow, int *kind ) {
	hx_fs_metadata metadata;
	if( !hx_fs_metadata_of(root,path,follow,&metadata) ) return false;
	*kind = metadata.kind;
	return true;
}

/* `path` as an absolute path, in a buffer the caller frees, or NULL after recording why: with its symbolic links
   resolved on POSIX (realpath), resolved against the working directory on Windows (GetFullPathNameW). */
hx_fs_char *hx_fs_absolute( const hx_fs_char *path ) {
	char *resolved = realpath(path,NULL);
	if( resolved == NULL ) hx_fs_fail(errno);
	else hx_fs_succeed();
	return resolved;
}

/* What `path` names, as one absolute path with every symbolic link on the way resolved, in a buffer the caller frees;
   NULL after recording why, NotFound when nothing is there. Two paths to one entry answer the same. */
hx_fs_char *hx_fs_canonical( const hx_fs_char *path ) {
	char *resolved = realpath(path,NULL);
	if( resolved == NULL ) hx_fs_fail(errno);
	else hx_fs_succeed();
	return resolved;
}

/* Haxe's FileStat of `path`, in its order: gid, uid, atime, mtime, ctime, size, dev, ino, nlink, rdev, mode. */
bool hx_fs_stat( const hx_fs_char *path, int values[11] ) {
	struct stat info;
	if( stat(path,&info) != 0 ) return hx_fs_fail(errno);
	values[0] = (int)info.st_gid;
	values[1] = (int)info.st_uid;
	values[2] = (int)info.st_atime;
	values[3] = (int)info.st_mtime;
	values[4] = (int)info.st_ctime;
	values[5] = (int)info.st_size;
	values[6] = (int)info.st_dev;
	values[7] = (int)info.st_ino;
	values[8] = (int)info.st_nlink;
	values[9] = (int)info.st_rdev;
	values[10] = (int)info.st_mode;
	return hx_fs_succeed();
}

bool hx_fs_stream_open( hx_fs_directory *root, const char *path, int mode, hx_fs_stream *stream ) {
	int flags = O_CLOEXEC | O_NOCTTY | (mode == HX_FS_STREAM_READ ? O_RDONLY
		: mode == HX_FS_STREAM_READ_WRITE ? O_RDWR
		: mode == HX_FS_STREAM_APPEND ? O_WRONLY | O_CREAT | O_APPEND
		: mode == HX_FS_STREAM_CREATE_NEW ? O_WRONLY | O_CREAT | O_EXCL
		: O_WRONLY | O_CREAT | O_TRUNC);
	int fd = hx_fs_open(root,path,flags,0666);
	if( fd < 0 ) return false;
	/* A directory opens for reading; as a file it is the wrong kind. */
	struct stat info;
	if( fstat(fd,&info) != 0 ) {
		int error = errno;
		close(fd);
		return hx_fs_fail(error);
	}
	if( S_ISDIR(info.st_mode) ) {
		close(fd);
		return hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
	}
	stream->fd = fd;
	return hx_fs_succeed();
}

int hx_fs_stream_read( hx_fs_stream *stream, unsigned char *data, int length ) {
	for(;;) {
		ssize_t read_bytes = read(stream->fd,data,(size_t)length);
		if( read_bytes >= 0 ) {
			hx_fs_succeed();
			return (int)read_bytes;
		}
		if( errno != EINTR ) {
			hx_fs_fail(errno);
			return -1;
		}
	}
}

bool hx_fs_stream_write( hx_fs_stream *stream, const unsigned char *data, int length ) {
	int error = hx_fs_write_descriptor(stream->fd,data,length);
	return error == 0 ? hx_fs_succeed() : hx_fs_fail(error);
}

bool hx_fs_stream_seek( hx_fs_stream *stream, int64_t offset, int origin, int64_t *position ) {
	off_t moved = lseek(stream->fd,(off_t)offset,origin == 0 ? SEEK_SET : origin == 1 ? SEEK_CUR : SEEK_END);
	if( moved < 0 ) return hx_fs_fail(errno);
	*position = (int64_t)moved;
	return hx_fs_succeed();
}

bool hx_fs_stream_size( hx_fs_stream *stream, int64_t *size ) {
	struct stat info;
	if( fstat(stream->fd,&info) != 0 ) return hx_fs_fail(errno);
	*size = (int64_t)info.st_size;
	return hx_fs_succeed();
}

bool hx_fs_stream_set_length( hx_fs_stream *stream, int64_t length ) {
	if( ftruncate(stream->fd,(off_t)length) != 0 ) return hx_fs_fail(errno);
	return hx_fs_succeed();
}

bool hx_fs_stream_sync( hx_fs_stream *stream ) {
	if( fsync(stream->fd) != 0 ) return hx_fs_fail(errno);
	return hx_fs_succeed();
}

bool hx_fs_stream_close( hx_fs_stream *stream ) {
	int fd = stream->fd;
	stream->fd = -1;
	if( fd >= 0 && close(fd) != 0 ) return hx_fs_fail(errno);
	return hx_fs_succeed();
}
