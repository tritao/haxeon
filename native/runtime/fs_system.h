/* std.fs on the operating system (fs_system.c): plain C over the system's own calls, which fs.c binds for std.fs. Each
   operation answers true, or false after recording why (`realtime_fs_kind`, `realtime_fs_code`) on its thread. */
#ifndef REALTIME_FS_SYSTEM_H
#define REALTIME_FS_SYSTEM_H
#include <stdbool.h>
#include <stdint.h>
#ifdef _WIN32
#include <windows.h>
#endif

#if defined(_MSC_VER)
#define REALTIME_FS_TLS __declspec(thread)
#else
#define REALTIME_FS_TLS _Thread_local
#endif

#if defined(_WIN32)
#define REALTIME_FS_API
#else
#define REALTIME_FS_API __attribute__((visibility("hidden")))
#endif

/* Why an operation failed: std.fs.FileError's cases, in their order. */
enum {
	REALTIME_FS_OK,
	REALTIME_FS_NOT_FOUND,
	REALTIME_FS_ALREADY_EXISTS,
	REALTIME_FS_NOT_EMPTY,
	REALTIME_FS_NOT_A_DIRECTORY,
	REALTIME_FS_IS_A_DIRECTORY,
	REALTIME_FS_PERMISSION_DENIED,
	REALTIME_FS_ESCAPES_ROOT,
	REALTIME_FS_UNSUPPORTED,
	REALTIME_FS_IO
};

/* What an entry is: std.fs.EntryKind's cases, in their order. */
enum { REALTIME_FS_FILE, REALTIME_FS_DIRECTORY, REALTIME_FS_LINK, REALTIME_FS_OTHER };

/* How a write opens its file: replacing what it holds, adding to its end, or only when nothing is there. */
enum { REALTIME_FS_REPLACE, REALTIME_FS_APPEND, REALTIME_FS_CREATE };

/* The code of an Io failure that is not the system's: a file read as text holds a NUL character, which a String cannot. */
#define REALTIME_FS_TEXT_NUL (-1)

typedef struct {
	int kind;
	int64_t size;
	/* The last modification, in seconds since 1970-01-01 UTC. */
	double modified;
} realtime_fs_metadata;

/* Called once per entry of a listing, with its name (not NUL-terminated) and kind. */
typedef void (*realtime_fs_emit)( void *context, const void *name, int length, int kind );

#ifdef _WIN32
typedef wchar_t realtime_fs_char;

/* A root: a handle on its directory, the directory's final path (`\\?\C:\...`), and its identity, by which a root whose
   path was replaced is told apart. */
typedef struct {
	HANDLE handle;
	wchar_t *path;
	DWORD volume;
	DWORD index_high;
	DWORD index_low;
} realtime_fs_directory;
#else
typedef char realtime_fs_char;

/* A root: a descriptor of its directory, or -1 once closed. */
typedef struct {
	int fd;
} realtime_fs_directory;
#endif

/* An open file (std.fs.FileHandle): opened by mode, then read, written and moved through until it is closed. */
enum { REALTIME_FS_STREAM_READ, REALTIME_FS_STREAM_WRITE, REALTIME_FS_STREAM_APPEND, REALTIME_FS_STREAM_READ_WRITE,
	REALTIME_FS_STREAM_CREATE_NEW };

extern REALTIME_FS_TLS int realtime_fs_kind;
extern REALTIME_FS_TLS int realtime_fs_code;

#ifdef _WIN32
typedef struct {
	HANDLE handle;
} realtime_fs_stream;
#else
typedef struct {
	int fd;
} realtime_fs_stream;
#endif

REALTIME_FS_API bool realtime_fs_succeed( void );
REALTIME_FS_API void realtime_fs_root_close( realtime_fs_directory *root );
REALTIME_FS_API realtime_fs_char *realtime_fs_message( void );
REALTIME_FS_API bool realtime_fs_kind_at( realtime_fs_directory *root, const realtime_fs_char *path, bool follow, int *kind );
REALTIME_FS_API realtime_fs_char *realtime_fs_absolute( const realtime_fs_char *path );
REALTIME_FS_API realtime_fs_char *realtime_fs_canonical( const realtime_fs_char *path );
REALTIME_FS_API bool realtime_fs_stat( const realtime_fs_char *path, int values[11] );
REALTIME_FS_API int realtime_fs_stream_read( realtime_fs_stream *stream, unsigned char *data, int length );
REALTIME_FS_API bool realtime_fs_stream_write( realtime_fs_stream *stream, const unsigned char *data, int length );
REALTIME_FS_API bool realtime_fs_stream_seek( realtime_fs_stream *stream, int64_t offset, int origin, int64_t *position );
REALTIME_FS_API bool realtime_fs_stream_size( realtime_fs_stream *stream, int64_t *size );
REALTIME_FS_API bool realtime_fs_stream_set_length( realtime_fs_stream *stream, int64_t length );
REALTIME_FS_API bool realtime_fs_stream_sync( realtime_fs_stream *stream );
REALTIME_FS_API bool realtime_fs_stream_close( realtime_fs_stream *stream );

#ifdef _WIN32
REALTIME_FS_API int realtime_fs_stream_kind_of( int code );
REALTIME_FS_API bool realtime_fs_fail( DWORD error );
REALTIME_FS_API bool realtime_fs_read( realtime_fs_directory *root, const wchar_t *path, unsigned char **data, int *length );
REALTIME_FS_API bool realtime_fs_write( realtime_fs_directory *root, const wchar_t *path, const unsigned char *data, int length, int mode );
REALTIME_FS_API bool realtime_fs_write_atomic( realtime_fs_directory *root, const wchar_t *path, const unsigned char *data, int length, bool replace );
REALTIME_FS_API bool realtime_fs_metadata_of( realtime_fs_directory *root, const wchar_t *path, bool follow, realtime_fs_metadata *out );
REALTIME_FS_API bool realtime_fs_list( realtime_fs_directory *root, const wchar_t *path, realtime_fs_emit emit, void *context );
REALTIME_FS_API bool realtime_fs_create_directory( realtime_fs_directory *root, const wchar_t *path );
REALTIME_FS_API bool realtime_fs_delete_file( realtime_fs_directory *root, const wchar_t *path );
REALTIME_FS_API bool realtime_fs_delete_directory( realtime_fs_directory *root, const wchar_t *path );
REALTIME_FS_API bool realtime_fs_rename( realtime_fs_directory *root, const wchar_t *path, const wchar_t *target );
REALTIME_FS_API bool realtime_fs_root_open( realtime_fs_directory *out, const wchar_t *path );
REALTIME_FS_API bool realtime_fs_stream_open( realtime_fs_directory *root, const wchar_t *path, int mode, realtime_fs_stream *stream );
#else
REALTIME_FS_API int realtime_fs_stream_kind_of( int error );
REALTIME_FS_API bool realtime_fs_fail( int error );
REALTIME_FS_API bool realtime_fs_read( realtime_fs_directory *root, const char *path, unsigned char **data, int *length );
REALTIME_FS_API bool realtime_fs_write( realtime_fs_directory *root, const char *path, const unsigned char *data, int length, int mode );
REALTIME_FS_API bool realtime_fs_write_atomic( realtime_fs_directory *root, const char *path, const unsigned char *data, int length, bool replace );
REALTIME_FS_API bool realtime_fs_metadata_of( realtime_fs_directory *root, const char *path, bool follow, realtime_fs_metadata *out );
REALTIME_FS_API bool realtime_fs_list( realtime_fs_directory *root, const char *path, realtime_fs_emit emit, void *context );
REALTIME_FS_API bool realtime_fs_create_directory( realtime_fs_directory *root, const char *path );
REALTIME_FS_API bool realtime_fs_delete_file( realtime_fs_directory *root, const char *path );
REALTIME_FS_API bool realtime_fs_delete_directory( realtime_fs_directory *root, const char *path );
REALTIME_FS_API bool realtime_fs_rename( realtime_fs_directory *root, const char *path, const char *target );
REALTIME_FS_API bool realtime_fs_root_open( realtime_fs_directory *out, const char *path );
REALTIME_FS_API bool realtime_fs_stream_open( realtime_fs_directory *root, const char *path, int mode, realtime_fs_stream *stream );
#endif

#endif
