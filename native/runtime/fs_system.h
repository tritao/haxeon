/* std.fs on the operating system (fs_system.c): plain C over the system's own calls, which fs.c binds for std.fs. Each
   operation answers true, or false after recording why (`hx_fs_kind`, `hx_fs_code`) on its thread. */
#ifndef HX_FS_SYSTEM_H
#define HX_FS_SYSTEM_H
#include <stdbool.h>
#include <stdint.h>
#ifdef _WIN32
#include <windows.h>
#endif

#if defined(_MSC_VER)
#define HX_FS_TLS __declspec(thread)
#else
#define HX_FS_TLS _Thread_local
#endif

#if defined(_WIN32)
#define HX_FS_API
#else
#define HX_FS_API __attribute__((visibility("hidden")))
#endif

/* Why an operation failed: std.fs.FileError's cases, in their order. */
enum {
	HX_FS_OK,
	HX_FS_NOT_FOUND,
	HX_FS_ALREADY_EXISTS,
	HX_FS_NOT_EMPTY,
	HX_FS_NOT_A_DIRECTORY,
	HX_FS_IS_A_DIRECTORY,
	HX_FS_PERMISSION_DENIED,
	HX_FS_ESCAPES_ROOT,
	HX_FS_UNSUPPORTED,
	HX_FS_IO
};

/* What an entry is: std.fs.EntryKind's cases, in their order. */
enum { HX_FS_FILE, HX_FS_DIRECTORY, HX_FS_LINK, HX_FS_OTHER };

/* How a write opens its file: replacing what it holds, adding to its end, or only when nothing is there. */
enum { HX_FS_REPLACE, HX_FS_APPEND, HX_FS_CREATE };

/* The code of an Io failure that is not the system's: a file read as text holds a NUL character, which a String cannot. */
#define HX_FS_TEXT_NUL (-1)

typedef struct {
	int kind;
	int64_t size;
	/* The last modification, in seconds since 1970-01-01 UTC. */
	double modified;
	/* The last change of its status (content, permissions, name), in the same seconds. */
	double changed;
	/* The device it is on and its number there: together they name one file. */
	uint64_t device, file;
	/* POSIX st_mode: the type and permission bits; on Windows, made from the attributes. */
	int mode;
} hx_fs_metadata;

/* Called once per entry of a listing, with its name (not NUL-terminated) and kind. */
typedef void (*hx_fs_emit)( void *context, const void *name, int length, int kind );

#ifdef _WIN32
typedef wchar_t hx_fs_char;

/* A root: a handle on its directory, the directory's final path (`\\?\C:\...`), and its identity, by which a root whose
   path was replaced is told apart. */
typedef struct {
	HANDLE handle;
	wchar_t *path;
	DWORD volume;
	DWORD index_high;
	DWORD index_low;
} hx_fs_directory;
#else
typedef char hx_fs_char;

/* A root: a descriptor of its directory, or -1 once closed. */
typedef struct {
	int fd;
} hx_fs_directory;
#endif

/* An open file (std.fs.FileHandle): opened by mode, then read, written and moved through until it is closed. */
enum { HX_FS_STREAM_READ, HX_FS_STREAM_WRITE, HX_FS_STREAM_APPEND, HX_FS_STREAM_READ_WRITE,
	HX_FS_STREAM_CREATE_NEW };

extern HX_FS_TLS int hx_fs_kind;
extern HX_FS_TLS int hx_fs_code;

#ifdef _WIN32
typedef struct {
	HANDLE handle;
} hx_fs_stream;
#else
typedef struct {
	int fd;
} hx_fs_stream;
#endif

HX_FS_API bool hx_fs_succeed( void );
HX_FS_API void hx_fs_root_close( hx_fs_directory *root );
HX_FS_API hx_fs_char *hx_fs_message( void );
HX_FS_API bool hx_fs_kind_at( hx_fs_directory *root, const hx_fs_char *path, bool follow, int *kind );
HX_FS_API hx_fs_char *hx_fs_absolute( const hx_fs_char *path );
HX_FS_API hx_fs_char *hx_fs_canonical( const hx_fs_char *path );
HX_FS_API bool hx_fs_stat( const hx_fs_char *path, int values[11] );
HX_FS_API int hx_fs_stream_read( hx_fs_stream *stream, unsigned char *data, int length );
HX_FS_API bool hx_fs_stream_write( hx_fs_stream *stream, const unsigned char *data, int length );
HX_FS_API bool hx_fs_stream_seek( hx_fs_stream *stream, int64_t offset, int origin, int64_t *position );
HX_FS_API bool hx_fs_stream_size( hx_fs_stream *stream, int64_t *size );
HX_FS_API bool hx_fs_stream_set_length( hx_fs_stream *stream, int64_t length );
HX_FS_API bool hx_fs_stream_sync( hx_fs_stream *stream );
HX_FS_API bool hx_fs_stream_close( hx_fs_stream *stream );

#ifdef _WIN32
HX_FS_API int hx_fs_stream_kind_of( int code );
HX_FS_API bool hx_fs_fail( DWORD error );
HX_FS_API bool hx_fs_read( hx_fs_directory *root, const wchar_t *path, unsigned char **data, int *length );
HX_FS_API bool hx_fs_write( hx_fs_directory *root, const wchar_t *path, const unsigned char *data, int length, int mode );
HX_FS_API bool hx_fs_write_atomic( hx_fs_directory *root, const wchar_t *path, const unsigned char *data, int length, bool replace );
HX_FS_API bool hx_fs_metadata_of( hx_fs_directory *root, const wchar_t *path, bool follow, hx_fs_metadata *out );
HX_FS_API bool hx_fs_set_permissions( hx_fs_directory *root, const wchar_t *path, int permissions );
HX_FS_API bool hx_fs_list( hx_fs_directory *root, const wchar_t *path, hx_fs_emit emit, void *context );
HX_FS_API bool hx_fs_create_directory( hx_fs_directory *root, const wchar_t *path );
HX_FS_API bool hx_fs_delete_file( hx_fs_directory *root, const wchar_t *path );
HX_FS_API bool hx_fs_delete_directory( hx_fs_directory *root, const wchar_t *path );
HX_FS_API bool hx_fs_rename( hx_fs_directory *root, const wchar_t *path, const wchar_t *target );
HX_FS_API bool hx_fs_publish( const wchar_t *path, const wchar_t *target );
HX_FS_API void hx_fs_start_writeback( const wchar_t *path );
HX_FS_API bool hx_fs_root_open( hx_fs_directory *out, const wchar_t *path );
HX_FS_API bool hx_fs_stream_open( hx_fs_directory *root, const wchar_t *path, int mode, hx_fs_stream *stream );
#else
HX_FS_API int hx_fs_stream_kind_of( int error );
HX_FS_API bool hx_fs_fail( int error );
HX_FS_API bool hx_fs_read( hx_fs_directory *root, const char *path, unsigned char **data, int *length );
HX_FS_API bool hx_fs_write( hx_fs_directory *root, const char *path, const unsigned char *data, int length, int mode );
HX_FS_API bool hx_fs_write_atomic( hx_fs_directory *root, const char *path, const unsigned char *data, int length, bool replace );
HX_FS_API bool hx_fs_metadata_of( hx_fs_directory *root, const char *path, bool follow, hx_fs_metadata *out );
HX_FS_API bool hx_fs_set_permissions( hx_fs_directory *root, const char *path, int permissions );
HX_FS_API bool hx_fs_list( hx_fs_directory *root, const char *path, hx_fs_emit emit, void *context );
HX_FS_API bool hx_fs_create_directory( hx_fs_directory *root, const char *path );
HX_FS_API bool hx_fs_delete_file( hx_fs_directory *root, const char *path );
HX_FS_API bool hx_fs_delete_directory( hx_fs_directory *root, const char *path );
HX_FS_API bool hx_fs_rename( hx_fs_directory *root, const char *path, const char *target );
HX_FS_API bool hx_fs_publish( const char *path, const char *target );
HX_FS_API void hx_fs_start_writeback( const char *path );
HX_FS_API bool hx_fs_root_open( hx_fs_directory *out, const char *path );
HX_FS_API bool hx_fs_stream_open( hx_fs_directory *root, const char *path, int mode, hx_fs_stream *stream );
#endif

#endif
