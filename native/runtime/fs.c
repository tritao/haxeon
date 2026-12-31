#define HL_GC_WRITE_FAMILY "runtime/fs"
#include "runtime.h"

/* std.fs's natives (std.fs.FileNatives): fs_system.c's operations for HashLink. Each takes a root first, null for the
   process's own view of the filesystem, and answers its value, or null or false after recording why; std.fs reads the
   reason back (`__fs_error`, its system code and message) on the same thread before anything else runs on it. */

#include "fs_system.h"
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#else
#include <unistd.h>
#endif

/* A root as std.fs.Root holds it: closed when it is disposed of, or when it is collected. */
typedef struct {
	void (*finalize)( void * );
	hx_fs_directory directory;
	bool open;
} hx_fs_root;

static void hx_fs_root_finalize( void *value ) {
	hx_fs_root *root = (hx_fs_root *)value;
	if( root->open ) hx_fs_root_close(&root->directory);
	root->open = false;
}

/* The directory a root resolves in, or NULL for the process's own view. */
static hx_fs_directory *hx_fs_resolver( hx_fs_root *root ) {
	return root == NULL ? NULL : &root->directory;
}

#ifdef HL_WIN
#define HX_FS_PATH( name, value ) const hx_fs_char *name = (const hx_fs_char *)hx_string_ustr(value)
#define HX_FS_PATH_END( name )
#else
#define HX_FS_PATH( name, value ) HX_UTF8_BEGIN(name,value)
#define HX_FS_PATH_END( name ) HX_UTF8_END(name)
#endif

HL_PRIM int HL_NAME(__fs_error)( void ) {
	return hx_fs_kind;
}
DEFINE_PRIM(_I32,__fs_error,_NO_ARG);

/* The last failure as a stream's: std.io.IoError's case (HX_IO_*). */
HL_PRIM int HL_NAME(__fs_stream_error)( void ) {
	if( hx_fs_kind == HX_FS_UNSUPPORTED ) return HX_IO_UNSUPPORTED;
	return hx_fs_code == 0 ? HX_IO_OTHER : hx_fs_stream_kind_of(hx_fs_code);
}
DEFINE_PRIM(_I32,__fs_stream_error,_NO_ARG);

HL_PRIM int HL_NAME(__fs_error_code)( void ) {
	return hx_fs_code;
}
DEFINE_PRIM(_I32,__fs_error_code,_NO_ARG);

/* The system's description of the last failure's code. */
HL_PRIM vstring *HL_NAME(__fs_error_message)( void ) {
	hx_fs_char *message = hx_fs_message();
	if( message == NULL ) return hx_string_from_utf8("unknown error");
#ifdef HL_WIN
	vstring *result = hx_string_of_ustr((const uchar *)message);
#else
	vstring *result = hx_string_from_utf8(message);
#endif
	free(message);
	return result;
}
DEFINE_PRIM(_STRING,__fs_error_message,_NO_ARG);

HL_PRIM hx_fs_root *HL_NAME(__fs_root_open)( vstring *path ) {
	HX_FS_PATH(native,path);
	hx_fs_root *root = (hx_fs_root *)hl_gc_alloc_finalizer(sizeof(hx_fs_root));
	root->finalize = hx_fs_root_finalize;
	root->open = false;
	bool opened = hx_fs_root_open(&root->directory,native);
	HX_FS_PATH_END(native);
	if( !opened ) return NULL;
	root->open = true;
	return root;
}
DEFINE_PRIM(_ABSTRACT(hx_fs_root),__fs_root_open,_STRING);

HL_PRIM void HL_NAME(__fs_root_close)( hx_fs_root *root ) {
	if( root != NULL ) hx_fs_root_finalize(root);
}
DEFINE_PRIM(_VOID,__fs_root_close,_ABSTRACT(hx_fs_root));

/* The whole file, or null. */
HL_PRIM hx_bytes *HL_NAME(__fs_read)( hx_fs_root *root, vstring *path ) {
	unsigned char *data = NULL;
	int length = 0;
	HX_FS_PATH(native,path);
	bool read = hx_fs_read(hx_fs_resolver(root),native,&data,&length);
	HX_FS_PATH_END(native);
	if( !read ) return NULL;
	/* Bytes keep their data in the collector's memory, freed with them: a copy. */
	hx_bytes *result = hx_bytes_make(length);
	if( length > 0 ) memcpy(result->data,data,(size_t)length);
	free(data);
	return result;
}
DEFINE_PRIM(_ABSTRACT(hx_bytes),__fs_read,_ABSTRACT(hx_fs_root) _STRING);

/* The whole file as UTF-8 text, or null; a file holding a NUL character fails as Io (HX_FS_TEXT_NUL). */
HL_PRIM vstring *HL_NAME(__fs_read_text)( hx_fs_root *root, vstring *path ) {
	unsigned char *data = NULL;
	int length = 0;
	HX_FS_PATH(native,path);
	bool read = hx_fs_read(hx_fs_resolver(root),native,&data,&length);
	HX_FS_PATH_END(native);
	if( !read ) return NULL;
	if( length > 0 && memchr(data,0,(size_t)length) != NULL ) {
		free(data);
		hx_fs_kind = HX_FS_IO;
		hx_fs_code = HX_FS_TEXT_NUL;
		return NULL;
	}
	data[length] = 0;
	vstring *result = hx_string_from_utf8((const char *)data);
	free(data);
	return result;
}
DEFINE_PRIM(_STRING,__fs_read_text,_ABSTRACT(hx_fs_root) _STRING);

/* What kind of entry is at `path` (std.fs.EntryKind), or -1. */
HL_PRIM int HL_NAME(__fs_kind)( hx_fs_root *root, vstring *path, bool follow ) {
	int kind = -1;
	HX_FS_PATH(native,path);
	bool found = hx_fs_kind_at(hx_fs_resolver(root),native,follow,&kind);
	HX_FS_PATH_END(native);
	return found ? kind : -1;
}
DEFINE_PRIM(_I32,__fs_kind,_ABSTRACT(hx_fs_root) _STRING _BOOL);

/* `path` as an absolute path, its links resolved on POSIX, or null. */
HL_PRIM vstring *HL_NAME(__fs_absolute)( vstring *path ) {
	HX_FS_PATH(native,path);
	hx_fs_char *absolute = hx_fs_absolute(native);
	HX_FS_PATH_END(native);
	if( absolute == NULL ) return NULL;
#ifdef HL_WIN
	vstring *result = hx_string_of_ustr((const uchar *)absolute);
#else
	vstring *result = hx_string_from_utf8(absolute);
#endif
	free(absolute);
	return result;
}
DEFINE_PRIM(_STRING,__fs_absolute,_STRING);

/* What `path` names, absolute with its links resolved on every system, or null. */
HL_PRIM vstring *HL_NAME(__fs_canonical)( vstring *path ) {
	HX_FS_PATH(native,path);
	hx_fs_char *canonical = hx_fs_canonical(native);
	HX_FS_PATH_END(native);
	if( canonical == NULL ) return NULL;
#ifdef HL_WIN
	vstring *result = hx_string_of_ustr((const uchar *)canonical);
#else
	vstring *result = hx_string_from_utf8(canonical);
#endif
	free(canonical);
	return result;
}
DEFINE_PRIM(_STRING,__fs_canonical,_STRING);

/* Haxe's FileStat of `path` as eleven Ints (gid, uid, atime, mtime, ctime, size, dev, ino, nlink, rdev, mode), or null. */
HL_PRIM varray *HL_NAME(__fs_stat)( vstring *path ) {
	int values[11];
	HX_FS_PATH(native,path);
	bool found = hx_fs_stat(native,values);
	HX_FS_PATH_END(native);
	if( !found ) return NULL;
	varray *result = hl_alloc_array(&hlt_i32,11);
	memcpy(hl_aptr(result,int),values,sizeof(values));
	return result;
}
DEFINE_PRIM(_ARR,__fs_stat,_STRING);

/* Writes `content` as `mode` says: replacing the file, adding to its end, or only creating it. */
HL_PRIM bool HL_NAME(__fs_write)( hx_fs_root *root, vstring *path, hx_bytes *content, int mode ) {
	HX_FS_PATH(native,path);
	bool written = hx_fs_write(hx_fs_resolver(root),native,content->data,content->length,mode);
	HX_FS_PATH_END(native);
	return written;
}
DEFINE_PRIM(_BOOL,__fs_write,_ABSTRACT(hx_fs_root) _STRING _ABSTRACT(hx_bytes) _I32);

/* Puts `content` at `path` in one step; without `replace`, fails where something is already there. */
HL_PRIM bool HL_NAME(__fs_write_atomic)( hx_fs_root *root, vstring *path, hx_bytes *content, bool replace ) {
	HX_FS_PATH(native,path);
	bool written = hx_fs_write_atomic(hx_fs_resolver(root),native,content->data,content->length,replace);
	HX_FS_PATH_END(native);
	return written;
}
DEFINE_PRIM(_BOOL,__fs_write_atomic,_ABSTRACT(hx_fs_root) _STRING _ABSTRACT(hx_bytes) _BOOL);

/* Fills `out` with what is at `path`: its kind (std.fs.EntryKind) as an Int32 at 0, its size in bytes as an Int64 at 8,
   and its last modification as Unix seconds, a Float64 at 16. A buffer of 52 bytes or more also takes its last status
   change (Float64 at 24), device and file number (Int64 at 32 and 40) and mode (Int32 at 48). A symbolic link is
   described itself, not what it points to, unless `follow`. */
static HX_NOINLINE bool hx_fs_metadata_path( hx_fs_root *root, vstring *path, bool follow, hx_fs_metadata *metadata ) {
	HX_FS_PATH(native,path);
	bool found = hx_fs_metadata_of(hx_fs_resolver(root),native,follow,metadata);
	HX_FS_PATH_END(native);
	return found;
}

HL_PRIM bool HL_NAME(__fs_metadata)( hx_fs_root *root, vstring *path, bool follow, hx_bytes *out ) {
	if( out == NULL || out->length < 24 ) hl_error("metadata buffer is too small");
	hx_fs_metadata metadata;
	if( !hx_fs_metadata_path(root,path,follow,&metadata) ) return false;
	int32_t kind = metadata.kind;
	memcpy(out->data,&kind,4);
	memcpy(out->data + 8,&metadata.size,8);
	memcpy(out->data + 16,&metadata.modified,8);
	if( out->length >= 52 ) {
		int32_t mode = metadata.mode;
		memcpy(out->data + 24,&metadata.changed,8);
		memcpy(out->data + 32,&metadata.device,8);
		memcpy(out->data + 40,&metadata.file,8);
		memcpy(out->data + 48,&mode,4);
	}
	return true;
}
DEFINE_PRIM(_BOOL,__fs_metadata,_ABSTRACT(hx_fs_root) _STRING _BOOL _ABSTRACT(hx_bytes));

/* Sets POSIX permission bits (`permissions & 0777`) on `path`; no-op (after checking existence) on Windows. */
HL_PRIM bool HL_NAME(__fs_set_permissions)( hx_fs_root *root, vstring *path, int permissions ) {
	HX_FS_PATH(native,path);
	bool updated = hx_fs_set_permissions(hx_fs_resolver(root),native,permissions);
	HX_FS_PATH_END(native);
	return updated;
}
DEFINE_PRIM(_BOOL,__fs_set_permissions,_ABSTRACT(hx_fs_root) _STRING _I32);

typedef struct {
	varray *array;
	vstring **items;
	int capacity;
	int count;
	vstring *markers[4];
} hx_fs_listing;

/* Making a name may run a collection, after which the array is an old block: it takes the name through the barrier. */
static void hx_fs_listing_add( hx_fs_listing *listing, vstring *value ) {
	hl_gc_store_ref(&listing->items[listing->count++],value,hl_string_type);
}

static void hx_fs_listed( void *context, const void *name, int length, int kind ) {
	hx_fs_listing *listing = (hx_fs_listing *)context;
	hx_directory_entries_reserve(&listing->array,&listing->items,&listing->capacity,listing->count + 2,listing->count);
#ifdef HL_WIN
	hx_fs_listing_add(listing,hx_string_of_ustr_units((const uchar *)name,length));
#else
	char *text = (char *)malloc((size_t)length + 1);
	if( text == NULL ) hl_error("Could not allocate a file name");
	memcpy(text,name,(size_t)length);
	text[length] = 0;
	hx_fs_listing_add(listing,hx_string_from_utf8(text));
	free(text);
#endif
	hx_fs_listing_add(listing,listing->markers[kind]);
}

/* The entries of a directory as name and kind (std.fs.EntryKind as one character: "f", "d", "l", "o"), in the order
   the system lists them, without "." and "..". Null on failure. */
HL_PRIM varray *HL_NAME(__fs_list)( hx_fs_root *root, vstring *path ) {
	hx_fs_listing listing;
	memset(&listing,0,sizeof(listing));
	HX_FS_PATH(native,path);
	listing.markers[HX_FS_FILE] = hx_string_from_utf8("f");
	listing.markers[HX_FS_DIRECTORY] = hx_string_from_utf8("d");
	listing.markers[HX_FS_LINK] = hx_string_from_utf8("l");
	listing.markers[HX_FS_OTHER] = hx_string_from_utf8("o");
	bool listed = hx_fs_list(hx_fs_resolver(root),native,hx_fs_listed,&listing);
	HX_FS_PATH_END(native);
	if( !listed ) return NULL;
	if( listing.array == NULL ) listing.array = hl_alloc_array(hl_string_type,0);
	listing.array->size = listing.count;
	return listing.array;
}
DEFINE_PRIM(_ARR,__fs_list,_ABSTRACT(hx_fs_root) _STRING);

/* Creates the directory `path`, whose parent must exist. */
HL_PRIM bool HL_NAME(__fs_create_directory)( hx_fs_root *root, vstring *path ) {
	HX_FS_PATH(native,path);
	bool done = hx_fs_create_directory(hx_fs_resolver(root),native);
	HX_FS_PATH_END(native);
	return done;
}
DEFINE_PRIM(_BOOL,__fs_create_directory,_ABSTRACT(hx_fs_root) _STRING);

/* Deletes the file or symbolic link `path`; a link to a directory goes, not the directory. */
HL_PRIM bool HL_NAME(__fs_delete_file)( hx_fs_root *root, vstring *path ) {
	HX_FS_PATH(native,path);
	bool done = hx_fs_delete_file(hx_fs_resolver(root),native);
	HX_FS_PATH_END(native);
	return done;
}
DEFINE_PRIM(_BOOL,__fs_delete_file,_ABSTRACT(hx_fs_root) _STRING);

/* Removes the empty directory `path`. */
HL_PRIM bool HL_NAME(__fs_delete_directory)( hx_fs_root *root, vstring *path ) {
	HX_FS_PATH(native,path);
	bool done = hx_fs_delete_directory(hx_fs_resolver(root),native);
	HX_FS_PATH_END(native);
	return done;
}
DEFINE_PRIM(_BOOL,__fs_delete_directory,_ABSTRACT(hx_fs_root) _STRING);

/* Moves `path` to `target`, replacing a file there. */
HL_PRIM bool HL_NAME(__fs_rename)( hx_fs_root *root, vstring *path, vstring *target ) {
	HX_FS_PATH(from,path);
	HX_FS_PATH(to,target);
	bool moved = hx_fs_rename(hx_fs_resolver(root),from,to);
	HX_FS_PATH_END(from);
	HX_FS_PATH_END(to);
	return moved;
}
DEFINE_PRIM(_BOOL,__fs_rename,_ABSTRACT(hx_fs_root) _STRING _STRING);

/* Renames `path` over `target` without waiting for its contents to be written out (hx_fs_publish). */
HL_PRIM bool HL_NAME(__fs_publish)( vstring *path, vstring *target ) {
	HX_FS_PATH(from,path);
	HX_FS_PATH(to,target);
	bool moved = hx_fs_publish(from,to);
	HX_FS_PATH_END(from);
	HX_FS_PATH_END(to);
	return moved;
}
DEFINE_PRIM(_BOOL,__fs_publish,_STRING _STRING);

/* Starts writing a published file's contents out, without waiting. */
HL_PRIM void HL_NAME(__fs_start_writeback)( vstring *path ) {
	HX_FS_PATH(native,path);
	hx_fs_start_writeback(native);
	HX_FS_PATH_END(native);
}
DEFINE_PRIM(_VOID,__fs_start_writeback,_STRING);

/* An open file as std.fs.FileHandle holds it: closed when it is, or when it is collected. */
typedef struct {
	void (*finalize)( void * );
	hx_fs_stream stream;
	bool open;
} hx_fs_handle;

static void hx_fs_handle_finalize( void *value ) {
	hx_fs_handle *handle = (hx_fs_handle *)value;
	if( handle->open ) hx_fs_stream_close(&handle->stream);
	handle->open = false;
}

/* Opens the file `path` as `mode` says (std.fs.OpenMode's index), or null. */
HL_PRIM hx_fs_handle *HL_NAME(__fs_stream_open)( hx_fs_root *root, vstring *path, int mode ) {
	HX_FS_PATH(native,path);
	hx_fs_handle *handle = (hx_fs_handle *)hl_gc_alloc_finalizer(sizeof(hx_fs_handle));
	handle->finalize = hx_fs_handle_finalize;
	handle->open = false;
	bool opened = hx_fs_stream_open(hx_fs_resolver(root),native,mode,&handle->stream);
	HX_FS_PATH_END(native);
	if( !opened ) return NULL;
	handle->open = true;
	return handle;
}
DEFINE_PRIM(_ABSTRACT(hx_fs_handle),__fs_stream_open,_ABSTRACT(hx_fs_root) _STRING _I32);

static bool hx_fs_handle_live( hx_fs_handle *handle ) {
	if( handle == NULL || !handle->open ) hl_error("std.fs.FileHandle is closed");
	return true;
}

/* Reads up to `length` bytes into `buffer` at `offset`: how many, 0 at the end, -1 on failure. */
HL_PRIM int HL_NAME(__fs_stream_read)( hx_fs_handle *handle, hx_bytes *buffer, int offset, int length ) {
	hx_fs_handle_live(handle);
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("read outside the buffer");
	if( length == 0 ) return 0;
	vbyte *data = hx_bytes_pin(buffer);
	hl_blocking(true);
	int read = hx_fs_stream_read(&handle->stream,data + offset,length);
	hl_blocking(false);
	hx_bytes_unpin(data);
	return read;
}
DEFINE_PRIM(_I32,__fs_stream_read,_ABSTRACT(hx_fs_handle) _ABSTRACT(hx_bytes) _I32 _I32);

/* Writes `length` bytes of `buffer` from `offset`, all of them, or answers false. */
HL_PRIM bool HL_NAME(__fs_stream_write)( hx_fs_handle *handle, hx_bytes *buffer, int offset, int length ) {
	hx_fs_handle_live(handle);
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("write outside the buffer");
	vbyte *data = hx_bytes_pin(buffer);
	hl_blocking(true);
	bool written = hx_fs_stream_write(&handle->stream,data + offset,length);
	hl_blocking(false);
	hx_bytes_unpin(data);
	return written;
}
DEFINE_PRIM(_BOOL,__fs_stream_write,_ABSTRACT(hx_fs_handle) _ABSTRACT(hx_bytes) _I32 _I32);

/* Moves by the Int64 at 0 of `place` from `origin` (0 start, 1 here, 2 end), writing the new position there. */
HL_PRIM bool HL_NAME(__fs_stream_seek)( hx_fs_handle *handle, hx_bytes *place, int origin ) {
	hx_fs_handle_live(handle);
	if( place == NULL || place->length < 8 ) hl_error("seek buffer is too small");
	int64_t offset, position = 0;
	memcpy(&offset,place->data,8);
	if( !hx_fs_stream_seek(&handle->stream,offset,origin,&position) ) return false;
	memcpy(place->data,&position,8);
	return true;
}
DEFINE_PRIM(_BOOL,__fs_stream_seek,_ABSTRACT(hx_fs_handle) _ABSTRACT(hx_bytes) _I32);

/* Writes the file's size, an Int64, at 0 of `out`. */
HL_PRIM bool HL_NAME(__fs_stream_size)( hx_fs_handle *handle, hx_bytes *out ) {
	hx_fs_handle_live(handle);
	if( out == NULL || out->length < 8 ) hl_error("size buffer is too small");
	int64_t size = 0;
	if( !hx_fs_stream_size(&handle->stream,&size) ) return false;
	memcpy(out->data,&size,8);
	return true;
}
DEFINE_PRIM(_BOOL,__fs_stream_size,_ABSTRACT(hx_fs_handle) _ABSTRACT(hx_bytes));

/* Makes the file as long as the Int64 at 0 of `length`, cutting it or padding it with zeros. */
HL_PRIM bool HL_NAME(__fs_stream_set_length)( hx_fs_handle *handle, hx_bytes *length ) {
	hx_fs_handle_live(handle);
	if( length == NULL || length->length < 8 ) hl_error("length buffer is too small");
	int64_t value;
	memcpy(&value,length->data,8);
	return hx_fs_stream_set_length(&handle->stream,value);
}
DEFINE_PRIM(_BOOL,__fs_stream_set_length,_ABSTRACT(hx_fs_handle) _ABSTRACT(hx_bytes));

/* Waits until what was written is on the disk. */
HL_PRIM bool HL_NAME(__fs_stream_sync)( hx_fs_handle *handle ) {
	hx_fs_handle_live(handle);
	hl_blocking(true);
	bool synced = hx_fs_stream_sync(&handle->stream);
	hl_blocking(false);
	return synced;
}
DEFINE_PRIM(_BOOL,__fs_stream_sync,_ABSTRACT(hx_fs_handle));

/* Closes the file; false when the system reported a failure doing so (a write it could not finish). */
HL_PRIM bool HL_NAME(__fs_stream_close)( hx_fs_handle *handle ) {
	if( handle == NULL || !handle->open ) return true;
	handle->open = false;
	return hx_fs_stream_close(&handle->stream);
}
DEFINE_PRIM(_BOOL,__fs_stream_close,_ABSTRACT(hx_fs_handle));

/*
 * The process's standard streams (std.io.Stdio). Output goes through C's stdout and stderr, which Sys.print, trace and
 * native libraries write to as well, so everything arrives in the order it was written. Input is read from the descriptor
 * as a pipe or terminal delivers it, where C's fread would wait for a full buffer.
 */
static bool hx_fs_standard_failed( void ) {
#ifdef HL_WIN
	return hx_fs_fail(_doserrno != 0 ? (DWORD)_doserrno : ERROR_WRITE_FAULT);
#else
	return hx_fs_fail(errno);
#endif
}

/* Reads up to `length` bytes of standard input into `buffer` at `offset`: how many, 0 at its end, -1 on failure. A prompt
 * written without a newline must show before the program waits for its answer, so standard output is flushed first, as
 * HashLink's own reads of standard input do. */
HL_PRIM int HL_NAME(__fs_standard_read)( hx_bytes *buffer, int offset, int length ) {
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("read outside the buffer");
	if( length == 0 ) return 0;
	hx_fs_stream input;
#ifdef HL_WIN
	input.handle = GetStdHandle(STD_INPUT_HANDLE);
#else
	input.fd = 0;
#endif
	vbyte *data = hx_bytes_pin(buffer);
	hl_blocking(true);
	fflush(stdout);
	int read = hx_fs_stream_read(&input,data + offset,length);
	hl_blocking(false);
	hx_bytes_unpin(data);
	return read;
}
DEFINE_PRIM(_I32,__fs_standard_read,_ABSTRACT(hx_bytes) _I32 _I32);

/* Makes standard input and output carry bytes unchanged: on Windows C's runtime otherwise writes "\n" as "\r\n" and reads
 * "\r\n" as "\n". Elsewhere they always do. */
HL_PRIM void HL_NAME(__fs_standard_binary)( void ) {
#ifdef HL_WIN
	if( _setmode(_fileno(stdin),_O_BINARY) == -1 || _setmode(_fileno(stdout),_O_BINARY) == -1 )
		hl_error("Could not switch the standard streams to binary mode");
#endif
}
DEFINE_PRIM(_VOID,__fs_standard_binary,_NO_ARG);

/* Writes `length` bytes of `buffer` from `offset` to standard output (`stream` 1) or error (2), or answers false. */
HL_PRIM bool HL_NAME(__fs_standard_write)( int stream, hx_bytes *buffer, int offset, int length ) {
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("write outside the buffer");
	if( length == 0 ) return hx_fs_succeed();
	vbyte *data = hx_bytes_pin(buffer);
	hl_blocking(true);
	size_t written = fwrite(data + offset,1,(size_t)length,stream == 2 ? stderr : stdout);
	hl_blocking(false);
	hx_bytes_unpin(data);
	return written == (size_t)length ? hx_fs_succeed() : hx_fs_standard_failed();
}
DEFINE_PRIM(_BOOL,__fs_standard_write,_I32 _ABSTRACT(hx_bytes) _I32 _I32);

/* Hands what C holds for standard output (`stream` 1) or error (2) to the system. */
HL_PRIM bool HL_NAME(__fs_standard_flush)( int stream ) {
	hl_blocking(true);
	bool flushed = fflush(stream == 2 ? stderr : stdout) == 0;
	hl_blocking(false);
	return flushed ? hx_fs_succeed() : hx_fs_standard_failed();
}
DEFINE_PRIM(_BOOL,__fs_standard_flush,_I32);

/* Makes `path` the process's working directory. */
HL_PRIM bool HL_NAME(__fs_set_working_directory)( vstring *path ) {
	HX_FS_PATH(native,path);
#ifdef HL_WIN
	bool done = SetCurrentDirectoryW(native) ? hx_fs_succeed() : hx_fs_fail(GetLastError());
#else
	bool done = chdir(native) == 0 ? hx_fs_succeed() : hx_fs_fail(errno);
#endif
	HX_FS_PATH_END(native);
	return done;
}
DEFINE_PRIM(_BOOL,__fs_set_working_directory,_STRING);
