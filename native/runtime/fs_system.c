#include "runtime.h"

/* std.fs on the operating system: files and directories by path, either as the process sees them or confined to a
   directory (a root) that nothing reached through it can leave. Plain C over the system's own calls, so it builds and is
   tested without HashLink; fs.c binds it for std.fs.

   Both kinds of resolution share every operation. An operation opens what it acts on through `hx_fs_open`, or
   names it as a place (a directory and a name in it) through `hx_fs_place_of`; only those two differ:

   - for the process's own view (`root` NULL), a path is the system's: absolute, or against the working directory, with
     `..` and symbolic links followed;
   - for a root, a path is relative to it, and `..` is refused. Linux resolves it with openat2 and RESOLVE_BENEATH, macOS
     with O_RESOLVE_BENEATH, both in the kernel, so a symbolic link is followed only while it stays beneath the root.
     Windows opens by path and keeps the handle only when its final path is still beneath the root; it creates, deletes
     and renames by name relative to such a handle (NtCreateFile, SetFileInformationByHandle), so no path is walked
     again after the check. Other systems answer Unsupported for a root.

   Each operation answers true, or false after recording why (`hx_fs_kind`, `hx_fs_code`) on its thread. */

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#include <sys/stat.h>
#include <sys/types.h>
#else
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
#endif

#include "fs_system.h"






HX_FS_TLS int hx_fs_kind;
HX_FS_TLS int hx_fs_code;




bool hx_fs_succeed( void ) {
	hx_fs_kind = HX_FS_OK;
	hx_fs_code = 0;
	return true;
}

static bool hx_fs_refuse( int kind ) {
	hx_fs_kind = kind;
	hx_fs_code = 0;
	return false;
}


/* Whether a root may reach `path`, normalized by std.fs.Path: "." or names joined by "/", none of them ".." (nor, on
   Windows, holding ":", which names a drive or a stream). */
static bool hx_fs_confined( const hx_fs_char *path ) {
	if( path[0] == '/' ) return false;
	const hx_fs_char *start = path;
	for( const hx_fs_char *at = path;; at++ ) {
		if( *at == '/' || *at == 0 ) {
			if( at - start == 2 && start[0] == '.' && start[1] == '.' ) return false;
			if( *at == 0 ) return true;
			start = at + 1;
		}
#ifdef _WIN32
		if( *at == ':' || *at == '\\' ) return false;
#endif
	}
}

static bool hx_fs_is_self( const hx_fs_char *path ) {
	return path[0] == '.' && path[1] == 0;
}

#ifdef _WIN32
/* ------------------------------------------------------------------------------------------------ Windows */

#ifndef FILE_OPEN
#define FILE_OPEN 0x00000001
#endif
#ifndef FILE_CREATE
#define FILE_CREATE 0x00000002
#endif
#ifndef FILE_OVERWRITE
#define FILE_OVERWRITE 0x00000004
#endif
#ifndef FILE_DIRECTORY_FILE
#define FILE_DIRECTORY_FILE 0x00000001
#endif
#ifndef FILE_SYNCHRONOUS_IO_NONALERT
#define FILE_SYNCHRONOUS_IO_NONALERT 0x00000020
#endif
#ifndef FILE_NON_DIRECTORY_FILE
#define FILE_NON_DIRECTORY_FILE 0x00000040
#endif
#ifndef FILE_OPEN_REPARSE_POINT
#define FILE_OPEN_REPARSE_POINT 0x00200000
#endif
#ifndef FILE_OPEN_FOR_BACKUP_INTENT
#define FILE_OPEN_FOR_BACKUP_INTENT 0x00004000
#endif
#ifndef OBJ_CASE_INSENSITIVE
#define OBJ_CASE_INSENSITIVE 0x00000040
#endif

#define HX_FS_SHARE_ALL (FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)

/* The NT structures NtCreateFile and NtSetInformationFile take, as winternl.h declares them; declared here because
   HashLink's headers define names winternl.h uses. */
typedef struct {
	USHORT Length;
	USHORT MaximumLength;
	PWSTR Buffer;
} hx_fs_unicode_string;

typedef struct {
	ULONG Length;
	HANDLE RootDirectory;
	hx_fs_unicode_string *ObjectName;
	ULONG Attributes;
	PVOID SecurityDescriptor;
	PVOID SecurityQualityOfService;
} hx_fs_object_attributes;

typedef struct {
	union {
		LONG Status;
		PVOID Pointer;
	};
	ULONG_PTR Information;
} hx_fs_io_status;

typedef LONG (NTAPI *hx_fs_nt_create_file)( PHANDLE, ACCESS_MASK, hx_fs_object_attributes *,
	hx_fs_io_status *, PLARGE_INTEGER, ULONG, ULONG, ULONG, ULONG, PVOID, ULONG );
typedef ULONG (NTAPI *hx_fs_nt_status_error)( LONG );
typedef LONG (NTAPI *hx_fs_nt_set_information)( HANDLE, hx_fs_io_status *, PVOID, ULONG, ULONG );

/* FILE_RENAME_INFORMATION, whose RootDirectory NtSetInformationFile honours. */
typedef struct {
	BOOLEAN ReplaceIfExists;
	HANDLE RootDirectory;
	ULONG FileNameLength;
	WCHAR FileName[1];
} hx_fs_rename_information;
#define HX_FS_FILE_RENAME_INFORMATION 10

static hx_fs_nt_create_file hx_fs_create_file;
static hx_fs_nt_status_error hx_fs_status_error;
static hx_fs_nt_set_information hx_fs_set_information;

static int hx_fs_kind_of( DWORD error ) {
	switch( error ) {
	case ERROR_FILE_NOT_FOUND: case ERROR_PATH_NOT_FOUND: case ERROR_INVALID_DRIVE: case ERROR_BAD_NETPATH:
	case ERROR_BAD_NET_NAME:
		return HX_FS_NOT_FOUND;
	case ERROR_FILE_EXISTS: case ERROR_ALREADY_EXISTS:
		return HX_FS_ALREADY_EXISTS;
	case ERROR_DIR_NOT_EMPTY:
		return HX_FS_NOT_EMPTY;
	case ERROR_DIRECTORY:
		return HX_FS_NOT_A_DIRECTORY;
	case ERROR_ACCESS_DENIED: case ERROR_WRITE_PROTECT: case ERROR_PRIVILEGE_NOT_HELD: case ERROR_SHARING_VIOLATION:
	case ERROR_LOCK_VIOLATION:
		return HX_FS_PERMISSION_DENIED;
	default:
		return HX_FS_IO;
	}
}

/* A stream's failure (std.io.IoError): the other end gone, a wait run out, or what the handle cannot do. */
int hx_fs_stream_kind_of( int code ) {
	DWORD error = (DWORD)code;
	if( error == ERROR_BROKEN_PIPE || error == ERROR_NO_DATA || error == ERROR_PIPE_NOT_CONNECTED
		|| error == ERROR_NETNAME_DELETED )
		return HX_IO_CLOSED;
	if( error == ERROR_SEM_TIMEOUT || error == ERROR_TIMEOUT || error == WAIT_TIMEOUT )
		return HX_IO_TIMED_OUT;
	/* Writing a handle opened only to read, or seeking a pipe. */
	if( error == ERROR_NOT_SUPPORTED || error == ERROR_INVALID_FUNCTION || error == ERROR_ACCESS_DENIED )
		return HX_IO_UNSUPPORTED;
	return HX_IO_OTHER;
}

bool hx_fs_fail( DWORD error ) {
	hx_fs_code = (int)error;
	hx_fs_kind = hx_fs_kind_of(error);
	return false;
}

/* NtCreateFile, NtSetInformationFile and the status-to-error mapping, from ntdll, which every process has loaded. */
static bool hx_fs_nt( void ) {
	if( hx_fs_create_file != NULL ) return true;
	HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");
	if( ntdll == NULL ) return hx_fs_refuse(HX_FS_UNSUPPORTED);
	hx_fs_status_error = (hx_fs_nt_status_error)(void *)GetProcAddress(ntdll,"RtlNtStatusToDosError");
	hx_fs_set_information = (hx_fs_nt_set_information)(void *)GetProcAddress(ntdll,"NtSetInformationFile");
	hx_fs_create_file = (hx_fs_nt_create_file)(void *)GetProcAddress(ntdll,"NtCreateFile");
	if( hx_fs_create_file == NULL || hx_fs_status_error == NULL || hx_fs_set_information == NULL ) {
		hx_fs_create_file = NULL;
		return hx_fs_refuse(HX_FS_UNSUPPORTED);
	}
	return true;
}

static wchar_t *hx_fs_concat( const wchar_t *a, const wchar_t *b, const wchar_t *c ) {
	size_t la = wcslen(a), lb = wcslen(b), lc = wcslen(c);
	wchar_t *result = (wchar_t *)malloc((la + lb + lc + 1) * sizeof(wchar_t));
	if( result == NULL ) return NULL;
	memcpy(result,a,la * sizeof(wchar_t));
	memcpy(result + la,b,lb * sizeof(wchar_t));
	memcpy(result + la + lb,c,lc * sizeof(wchar_t));
	result[la + lb + lc] = 0;
	return result;
}

/* `path` made absolute against the working directory, with `\` separators; NULL after recording why. */
static wchar_t *hx_fs_full_path( const wchar_t *path ) {
	DWORD needed = GetFullPathNameW(path,0,NULL,NULL);
	if( needed == 0 ) {
		hx_fs_fail(GetLastError());
		return NULL;
	}
	wchar_t *full = (wchar_t *)malloc(needed * sizeof(wchar_t));
	if( full == NULL ) {
		hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
		return NULL;
	}
	if( GetFullPathNameW(path,needed,full,NULL) == 0 ) {
		hx_fs_fail(GetLastError());
		free(full);
		return NULL;
	}
	return full;
}

/* An absolute Win32 path as the NT object name NtCreateFile and renames take: `\??\C:\...` or `\??\UNC\server\...`. */
static wchar_t *hx_fs_nt_name( const wchar_t *full ) {
	if( wcsncmp(full,L"\\\\?\\",4) == 0 || wcsncmp(full,L"\\\\.\\",4) == 0 ) return hx_fs_concat(L"\\??\\",full + 4,L"");
	if( wcsncmp(full,L"\\\\",2) == 0 ) return hx_fs_concat(L"\\??\\UNC\\",full + 2,L"");
	return hx_fs_concat(L"\\??\\",full,L"");
}

/* Windows answers "path not found" where a part of the way to `path` is a file; POSIX answers ENOTDIR, which is what the
   failure is. `path` is a Win32 path, or an NT name (`\??\...`), which `\\?\` names for the Win32 calls. */
static void hx_fs_classify_missing( const wchar_t *path ) {
	if( hx_fs_code != ERROR_PATH_NOT_FOUND ) return;
	wchar_t *prefix = wcsncmp(path,L"\\??\\",4) == 0 ? hx_fs_concat(L"\\\\?\\",path + 4,L"")
		: hx_fs_concat(path,L"",L"");
	if( prefix == NULL ) return;
	for(;;) {
		wchar_t *cut = NULL;
		for( wchar_t *at = prefix; *at; at++ )
			if( *at == L'\\' || *at == L'/' ) cut = at;
		if( cut == NULL || cut == prefix ) break;
		*cut = 0;
		DWORD attributes = GetFileAttributesW(prefix);
		if( attributes != INVALID_FILE_ATTRIBUTES ) {
			if( (attributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ) hx_fs_kind = HX_FS_NOT_A_DIRECTORY;
			break;
		}
	}
	free(prefix);
}

static bool hx_fs_final_path( HANDLE handle, wchar_t **out ) {
	DWORD capacity = 512;
	for(;;) {
		wchar_t *buffer = (wchar_t *)malloc(capacity * sizeof(wchar_t));
		if( buffer == NULL ) return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
		DWORD count = GetFinalPathNameByHandleW(handle,buffer,capacity,FILE_NAME_NORMALIZED | VOLUME_NAME_DOS);
		if( count == 0 ) {
			free(buffer);
			return hx_fs_fail(GetLastError());
		}
		if( count < capacity ) {
			*out = buffer;
			return true;
		}
		free(buffer);
		capacity = count + 1;
	}
}

/* Whether the final path `path` is `root` or beneath it, compared as the filesystem compares names. */
static bool hx_fs_within( const wchar_t *path, const wchar_t *root ) {
	int root_length = (int)wcslen(root), length = (int)wcslen(path);
	if( length < root_length || CompareStringOrdinal(path,root_length,root,root_length,TRUE) != CSTR_EQUAL ) return false;
	return length == root_length || root[root_length - 1] == L'\\' || path[root_length] == L'\\';
}

static bool hx_fs_identity( HANDLE handle, DWORD *volume, DWORD *high, DWORD *low ) {
	BY_HANDLE_FILE_INFORMATION information;
	if( !GetFileInformationByHandle(handle,&information) ) return false;
	*volume = information.dwVolumeSerialNumber;
	*high = information.nFileIndexHigh;
	*low = information.nFileIndexLow;
	return true;
}

/* Whether the root's path still names its directory, not one put in its place. */
static bool hx_fs_root_holds( const hx_fs_directory *root ) {
	HANDLE current = CreateFileW(root->path,FILE_READ_ATTRIBUTES,HX_FS_SHARE_ALL,NULL,OPEN_EXISTING,
		FILE_FLAG_BACKUP_SEMANTICS,NULL);
	if( current == INVALID_HANDLE_VALUE ) return false;
	DWORD volume, high, low;
	bool same = hx_fs_identity(current,&volume,&high,&low) && volume == root->volume && high == root->index_high
		&& low == root->index_low;
	CloseHandle(current);
	return same;
}

static bool hx_fs_attributes_of( HANDLE handle, FILE_ATTRIBUTE_TAG_INFO *tag ) {
	if( GetFileInformationByHandleEx(handle,FileAttributeTagInfo,tag,sizeof(*tag)) ) return true;
	return hx_fs_fail(GetLastError());
}

static bool hx_fs_is_link( const FILE_ATTRIBUTE_TAG_INFO *tag ) {
	return (tag->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
		&& (tag->ReparseTag == IO_REPARSE_TAG_SYMLINK || tag->ReparseTag == IO_REPARSE_TAG_MOUNT_POINT);
}

static bool hx_fs_names_directory( const wchar_t *path ) {
	DWORD attributes = GetFileAttributesW(path);
	return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
}

/* Opens what is at `path` with `access` (FILE_FLAG_OPEN_REPARSE_POINT in `flags` opens a link itself), or answers
   INVALID_HANDLE_VALUE after recording why. A root's handle is kept only when its final path is beneath the root. */
static HANDLE hx_fs_open( hx_fs_directory *root, const wchar_t *path, DWORD access, DWORD flags ) {
	wchar_t *owned = NULL;
	const wchar_t *target = path;
	if( root != NULL ) {
		if( root->handle == INVALID_HANDLE_VALUE ) {
			hx_fs_fail(ERROR_INVALID_HANDLE);
			return INVALID_HANDLE_VALUE;
		}
		if( !hx_fs_confined(path) ) {
			hx_fs_refuse(HX_FS_ESCAPES_ROOT);
			return INVALID_HANDLE_VALUE;
		}
		if( hx_fs_is_self(path) ) target = root->path;
		else {
			owned = hx_fs_concat(root->path,L"\\",path);
			if( owned == NULL ) {
				hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
				return INVALID_HANDLE_VALUE;
			}
			for( wchar_t *at = owned; *at; at++ )
				if( *at == L'/' ) *at = L'\\';
			target = owned;
		}
	}
	HANDLE handle = INVALID_HANDLE_VALUE;
	for( int attempt = 0;; attempt++ ) {
		handle = CreateFileW(target,access,HX_FS_SHARE_ALL,NULL,OPEN_EXISTING,FILE_FLAG_BACKUP_SEMANTICS | flags,NULL);
		if( handle != INVALID_HANDLE_VALUE ) break;
		DWORD error = GetLastError();
		/* A process that holds the file without sharing it (a scanner, an indexer) lets go within a moment, and a file an
		   atomic write is replacing refuses opens while the replaced one is pending deletion. */
		bool transient = error == ERROR_SHARING_VIOLATION || error == ERROR_LOCK_VIOLATION || error == ERROR_DELETE_PENDING
			|| (error == ERROR_ACCESS_DENIED && !hx_fs_names_directory(target));
		if( !transient || attempt == 20 ) {
			hx_fs_fail(error);
			hx_fs_classify_missing(target);
			free(owned);
			return INVALID_HANDLE_VALUE;
		}
		Sleep(attempt < 5 ? 10 : 50);
	}
	free(owned);
	if( root != NULL ) {
		wchar_t *resolved = NULL;
		bool inside = hx_fs_final_path(handle,&resolved) && hx_fs_within(resolved,root->path)
			&& hx_fs_root_holds(root);
		free(resolved);
		if( !inside ) {
			CloseHandle(handle);
			hx_fs_refuse(HX_FS_ESCAPES_ROOT);
			return INVALID_HANDLE_VALUE;
		}
	}
	return handle;
}

/* Where an operation that names its target acts: a directory handle and a name in it, or (no handle) an NT path. */
typedef struct {
	HANDLE directory;
	wchar_t *name;
} hx_fs_place;

/* `path` as a place, or false after recording why; the root itself (".") fails with `self_error`. */
static bool hx_fs_place_of( hx_fs_directory *root, const wchar_t *path, hx_fs_place *place,
	DWORD self_error ) {
	place->directory = NULL;
	place->name = NULL;
	if( !hx_fs_nt() ) return false;
	if( root == NULL ) {
		wchar_t *full = hx_fs_full_path(path);
		if( full == NULL ) return false;
		place->name = hx_fs_nt_name(full);
		free(full);
		return place->name != NULL || hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
	}
	if( !hx_fs_confined(path) ) return hx_fs_refuse(HX_FS_ESCAPES_ROOT);
	if( hx_fs_is_self(path) ) return hx_fs_fail(self_error);
	const wchar_t *slash = wcsrchr(path,L'/');
	const wchar_t *name = slash == NULL ? path : slash + 1;
	HANDLE directory;
	if( slash == NULL ) directory = hx_fs_open(root,L".",FILE_LIST_DIRECTORY | FILE_TRAVERSE | SYNCHRONIZE,0);
	else {
		size_t length = (size_t)(slash - path);
		wchar_t *parent = (wchar_t *)malloc((length + 1) * sizeof(wchar_t));
		if( parent == NULL ) return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
		memcpy(parent,path,length * sizeof(wchar_t));
		parent[length] = 0;
		directory = hx_fs_open(root,parent,FILE_LIST_DIRECTORY | FILE_TRAVERSE | SYNCHRONIZE,0);
		free(parent);
	}
	if( directory == INVALID_HANDLE_VALUE ) return false;
	/* CreateFileW opens a file as readily as a directory; names are looked up only in a directory. */
	FILE_ATTRIBUTE_TAG_INFO tag;
	bool described = hx_fs_attributes_of(directory,&tag);
	if( !described || (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0 ) {
		CloseHandle(directory);
		return described ? hx_fs_fail(ERROR_DIRECTORY) : false;
	}
	place->directory = directory;
	place->name = hx_fs_concat(name,L"",L"");
	if( place->name == NULL ) {
		CloseHandle(directory);
		place->directory = NULL;
		return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
	}
	return true;
}

static void hx_fs_place_release( hx_fs_place *place ) {
	if( place->directory != NULL ) CloseHandle(place->directory);
	free(place->name);
	place->directory = NULL;
	place->name = NULL;
}

/* Opens `name` in the place's directory (or the place's own name, when `name` is NULL). */
static bool hx_fs_open_at( const hx_fs_place *place, const wchar_t *name, ACCESS_MASK access,
	ULONG disposition, ULONG options, HANDLE *out ) {
	const wchar_t *object = name == NULL ? place->name : name;
	hx_fs_unicode_string text;
	text.Buffer = (PWSTR)object;
	text.Length = (USHORT)(wcslen(object) * sizeof(wchar_t));
	text.MaximumLength = text.Length;
	hx_fs_object_attributes attributes;
	memset(&attributes,0,sizeof(attributes));
	attributes.Length = sizeof(attributes);
	attributes.RootDirectory = place->directory;
	attributes.ObjectName = &text;
	attributes.Attributes = OBJ_CASE_INSENSITIVE;
	hx_fs_io_status status;
	LONG result = hx_fs_create_file(out,access | SYNCHRONIZE,&attributes,&status,NULL,FILE_ATTRIBUTE_NORMAL,
		HX_FS_SHARE_ALL,disposition,options | FILE_SYNCHRONOUS_IO_NONALERT | FILE_OPEN_FOR_BACKUP_INTENT,NULL,0);
	if( result < 0 ) {
		*out = INVALID_HANDLE_VALUE;
		hx_fs_fail(hx_fs_status_error(result));
		if( place->directory == NULL ) hx_fs_classify_missing(object);
		return false;
	}
	return true;
}

/* Moves the open `handle` to the place's name, replacing a file there when `replace`. */
static bool hx_fs_rename_handle( HANDLE handle, const hx_fs_place *place, bool replace ) {
	size_t length = wcslen(place->name);
	size_t size = sizeof(hx_fs_rename_information) + length * sizeof(wchar_t);
	hx_fs_rename_information *information = (hx_fs_rename_information *)calloc(1,size);
	if( information == NULL ) return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
	information->ReplaceIfExists = replace;
	information->RootDirectory = place->directory;
	information->FileNameLength = (ULONG)(length * sizeof(wchar_t));
	memcpy(information->FileName,place->name,length * sizeof(wchar_t));
	DWORD error = ERROR_SUCCESS;
	/* A process that has the target open without FILE_SHARE_DELETE refuses the rename for a moment. */
	for( int attempt = 0;; attempt++ ) {
		hx_fs_io_status status;
		LONG result = hx_fs_set_information(handle,&status,information,(ULONG)size,HX_FS_FILE_RENAME_INFORMATION);
		error = result >= 0 ? ERROR_SUCCESS : hx_fs_status_error(result);
		if( error == ERROR_SUCCESS || (error != ERROR_ACCESS_DENIED && error != ERROR_SHARING_VIOLATION
			&& error != ERROR_LOCK_VIOLATION) || attempt == 20 )
			break;
		Sleep(attempt < 5 ? 10 : 50);
	}
	free(information);
	return error == ERROR_SUCCESS || hx_fs_fail(error);
}

static bool hx_fs_dispose( HANDLE handle ) {
	FILE_DISPOSITION_INFO disposition;
	disposition.DeleteFile = TRUE;
	return SetFileInformationByHandle(handle,FileDispositionInfo,&disposition,sizeof(disposition))
		|| hx_fs_fail(GetLastError());
}

static bool hx_fs_read_handle( HANDLE handle, unsigned char **data, int *length ) {
	FILE_ATTRIBUTE_TAG_INFO tag;
	LARGE_INTEGER size;
	if( !hx_fs_attributes_of(handle,&tag) ) {
		CloseHandle(handle);
		return false;
	}
	if( tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY ) {
		CloseHandle(handle);
		return hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
	}
	if( !GetFileSizeEx(handle,&size) ) {
		DWORD error = GetLastError();
		CloseHandle(handle);
		return hx_fs_fail(error);
	}
	if( size.QuadPart > 0x7FFFFFFF ) {
		CloseHandle(handle);
		return hx_fs_fail(ERROR_FILE_TOO_LARGE);
	}
	/* One byte past the end stays free, for a caller that ends the data with a NUL. */
	int capacity = (int)size.QuadPart, used = 0;
	unsigned char *buffer = (unsigned char *)malloc((size_t)capacity + 1);
	if( buffer == NULL ) {
		CloseHandle(handle);
		return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
	}
	while( used < capacity ) {
		DWORD got = 0;
		if( !ReadFile(handle,buffer + used,(DWORD)(capacity - used),&got,NULL) ) {
			DWORD error = GetLastError();
			free(buffer);
			CloseHandle(handle);
			return hx_fs_fail(error);
		}
		if( got == 0 ) break;
		used += (int)got;
	}
	CloseHandle(handle);
	*data = buffer;
	*length = used;
	return hx_fs_succeed();
}

static bool hx_fs_write_handle( HANDLE handle, const unsigned char *data, int length ) {
	int offset = 0;
	while( offset < length ) {
		DWORD written = 0;
		if( !WriteFile(handle,data + offset,(DWORD)(length - offset),&written,NULL) || written == 0 ) {
			DWORD error = GetLastError();
			return hx_fs_fail(error == ERROR_SUCCESS ? ERROR_WRITE_FAULT : error);
		}
		offset += (int)written;
	}
	return true;
}

/* The whole file, in a buffer the caller frees, with one byte free past its end. */
bool hx_fs_read( hx_fs_directory *root, const wchar_t *path, unsigned char **data, int *length ) {
	HANDLE handle = hx_fs_open(root,path,GENERIC_READ,0);
	return handle != INVALID_HANDLE_VALUE && hx_fs_read_handle(handle,data,length);
}

/* Opens the file `path` to write it as `mode` says (replacing what it holds, appending, or only creating it), with
   `extra` access beside writing (GENERIC_READ for a stream that reads too); INVALID_HANDLE_VALUE after recording why. A
   link is written through, to what it points to, which for a root must be beneath it too. */
static HANDLE hx_fs_open_written( hx_fs_directory *root, const wchar_t *path, int mode, ACCESS_MASK extra ) {
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,ERROR_ACCESS_DENIED) ) {
		if( hx_fs_is_self(path) ) hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
		return INVALID_HANDLE_VALUE;
	}
	ACCESS_MASK access = (mode == HX_FS_APPEND ? FILE_APPEND_DATA : GENERIC_WRITE) | FILE_READ_ATTRIBUTES | extra;
	HANDLE handle = INVALID_HANDLE_VALUE;
	bool opened = false;
	for( int attempt = 0; attempt < 4 && !opened; attempt++ ) {
		HANDLE probe;
		if( !hx_fs_open_at(&place,NULL,FILE_READ_ATTRIBUTES,FILE_OPEN,FILE_OPEN_REPARSE_POINT,&probe) ) {
			if( hx_fs_kind != HX_FS_NOT_FOUND ) break;
			/* Nothing there: create it; another process may make it meanwhile, so look again. */
			opened = hx_fs_open_at(&place,NULL,access,FILE_CREATE,FILE_NON_DIRECTORY_FILE,&handle);
			if( !opened && hx_fs_kind != HX_FS_ALREADY_EXISTS ) break;
			if( !opened && mode == HX_FS_CREATE ) break;
			continue;
		}
		FILE_ATTRIBUTE_TAG_INFO tag;
		bool described = hx_fs_attributes_of(probe,&tag);
		CloseHandle(probe);
		if( !described ) break;
		if( mode == HX_FS_CREATE ) {
			hx_fs_fail(ERROR_FILE_EXISTS);
			break;
		}
		if( hx_fs_is_link(&tag) ) {
			/* A link is written through, to what it points to, which for a root must be beneath it too. */
			handle = hx_fs_open(root,path,access,0);
			if( handle == INVALID_HANDLE_VALUE ) break;
			FILE_ATTRIBUTE_TAG_INFO target;
			if( !hx_fs_attributes_of(handle,&target) ) break;
			if( target.FileAttributes & FILE_ATTRIBUTE_DIRECTORY ) {
				hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
				break;
			}
			FILE_END_OF_FILE_INFO end;
			end.EndOfFile.QuadPart = 0;
			opened = mode != HX_FS_REPLACE
				|| SetFileInformationByHandle(handle,FileEndOfFileInfo,&end,sizeof(end))
				|| hx_fs_fail(GetLastError());
			break;
		}
		if( tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY ) {
			hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
			break;
		}
		opened = hx_fs_open_at(&place,NULL,access,mode == HX_FS_REPLACE ? FILE_OVERWRITE : FILE_OPEN,
			FILE_NON_DIRECTORY_FILE,&handle);
		if( !opened && hx_fs_kind != HX_FS_NOT_FOUND ) break;
	}
	hx_fs_place_release(&place);
	if( !opened ) {
		if( handle != INVALID_HANDLE_VALUE ) CloseHandle(handle);
		return INVALID_HANDLE_VALUE;
	}
	return handle;
}

bool hx_fs_write( hx_fs_directory *root, const wchar_t *path, const unsigned char *data, int length,
	int mode ) {
	HANDLE handle = hx_fs_open_written(root,path,mode,0);
	if( handle == INVALID_HANDLE_VALUE ) return false;
	bool written = hx_fs_write_handle(handle,data,length);
	if( !CloseHandle(handle) && written ) return hx_fs_fail(GetLastError());
	return written && hx_fs_succeed();
}

bool hx_fs_write_atomic( hx_fs_directory *root, const wchar_t *path, const unsigned char *data,
	int length, bool replace ) {
	static volatile LONG sequence = 0;
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,ERROR_ACCESS_DENIED) ) {
		if( hx_fs_is_self(path) ) hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
		return false;
	}
	HANDLE probe;
	if( hx_fs_open_at(&place,NULL,FILE_READ_ATTRIBUTES,FILE_OPEN,FILE_OPEN_REPARSE_POINT,&probe) ) {
		FILE_ATTRIBUTE_TAG_INFO tag;
		bool described = hx_fs_attributes_of(probe,&tag);
		CloseHandle(probe);
		if( !described ) {
			hx_fs_place_release(&place);
			return false;
		}
		if( (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) && !hx_fs_is_link(&tag) ) {
			hx_fs_place_release(&place);
			return hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
		}
	} else if( hx_fs_kind != HX_FS_NOT_FOUND ) {
		hx_fs_place_release(&place);
		return false;
	}
	size_t name_length = wcslen(place.name);
	wchar_t *temporary = (wchar_t *)malloc((name_length + 64) * sizeof(wchar_t));
	if( temporary == NULL ) {
		hx_fs_place_release(&place);
		return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
	}
	HANDLE handle = INVALID_HANDLE_VALUE;
	bool created = false;
	for( int attempt = 0; attempt < 128 && !created; attempt++ ) {
		_snwprintf(temporary,name_length + 64,L"%ls.%lu.%ld.tmp",place.name,(unsigned long)GetCurrentProcessId(),
			(long)InterlockedIncrement(&sequence));
		created = hx_fs_open_at(&place,temporary,GENERIC_WRITE | DELETE,FILE_CREATE,FILE_NON_DIRECTORY_FILE,&handle);
		if( !created && hx_fs_kind != HX_FS_ALREADY_EXISTS ) break;
	}
	free(temporary);
	bool done = created && hx_fs_write_handle(handle,data,length)
		&& (FlushFileBuffers(handle) || hx_fs_fail(GetLastError()))
		&& hx_fs_rename_handle(handle,&place,replace);
	if( created && !done ) {
		int kind = hx_fs_kind, code = hx_fs_code;
		hx_fs_dispose(handle);
		hx_fs_kind = kind;
		hx_fs_code = code;
	}
	if( handle != INVALID_HANDLE_VALUE ) CloseHandle(handle);
	hx_fs_place_release(&place);
	return done && hx_fs_succeed();
}

static double hx_fs_unix_seconds( LARGE_INTEGER time ) {
	/* FILETIME counts 100 ns from 1601; Unix seconds count from 1970. */
	return (double)(time.QuadPart - 116444736000000000LL) / 1e7;
}

bool hx_fs_metadata_of( hx_fs_directory *root, const wchar_t *path, bool follow,
	hx_fs_metadata *out ) {
	HANDLE handle = hx_fs_open(root,path,FILE_READ_ATTRIBUTES,follow ? 0 : FILE_FLAG_OPEN_REPARSE_POINT);
	if( handle == INVALID_HANDLE_VALUE ) return false;
	FILE_BASIC_INFO basic;
	FILE_STANDARD_INFO standard;
	FILE_ATTRIBUTE_TAG_INFO tag;
	if( !GetFileInformationByHandleEx(handle,FileBasicInfo,&basic,sizeof(basic))
		|| !GetFileInformationByHandleEx(handle,FileStandardInfo,&standard,sizeof(standard))
		|| !GetFileInformationByHandleEx(handle,FileAttributeTagInfo,&tag,sizeof(tag)) ) {
		DWORD error = GetLastError();
		CloseHandle(handle);
		return hx_fs_fail(error);
	}
	/* The file's identity, which some filesystems do not give: then zeros. */
	BY_HANDLE_FILE_INFORMATION identity;
	if( !GetFileInformationByHandle(handle,&identity) )
		memset(&identity,0,sizeof(identity));
	CloseHandle(handle);
	out->kind = !follow && hx_fs_is_link(&tag) ? HX_FS_LINK
		: standard.Directory ? HX_FS_DIRECTORY
		: (tag.FileAttributes & FILE_ATTRIBUTE_DEVICE) ? HX_FS_OTHER : HX_FS_FILE;
	out->size = out->kind == HX_FS_FILE ? (int64_t)standard.EndOfFile.QuadPart : 0;
	out->modified = hx_fs_unix_seconds(basic.LastWriteTime);
	out->changed = hx_fs_unix_seconds(basic.ChangeTime);
	out->device = (uint64_t)identity.dwVolumeSerialNumber;
	out->file = ((uint64_t)identity.nFileIndexHigh << 32) | (uint64_t)identity.nFileIndexLow;
	/* S_IFDIR or S_IFREG, readable by all, writable unless read-only, a directory searchable. */
	out->mode = (standard.Directory ? 0040111 : 0100000)
		| ((tag.FileAttributes & FILE_ATTRIBUTE_READONLY) ? 0444 : 0666);
	return hx_fs_succeed();
}

bool hx_fs_list( hx_fs_directory *root, const wchar_t *path, hx_fs_emit emit, void *context ) {
	HANDLE handle = hx_fs_open(root,path,FILE_LIST_DIRECTORY | SYNCHRONIZE,0);
	if( handle == INVALID_HANDLE_VALUE ) return false;
	FILE_ATTRIBUTE_TAG_INFO tag;
	if( !hx_fs_attributes_of(handle,&tag) ) {
		CloseHandle(handle);
		return false;
	}
	if( !(tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) ) {
		CloseHandle(handle);
		return hx_fs_fail(ERROR_DIRECTORY);
	}
	enum { capacity = 64 * 1024 };
	unsigned char *buffer = (unsigned char *)malloc(capacity);
	if( buffer == NULL ) {
		CloseHandle(handle);
		return hx_fs_fail(ERROR_NOT_ENOUGH_MEMORY);
	}
	bool first = true;
	for(;;) {
		if( !GetFileInformationByHandleEx(handle,first ? FileIdBothDirectoryRestartInfo : FileIdBothDirectoryInfo,buffer,
			capacity) ) {
			DWORD error = GetLastError();
			free(buffer);
			CloseHandle(handle);
			return error == ERROR_NO_MORE_FILES ? hx_fs_succeed() : hx_fs_fail(error);
		}
		first = false;
		FILE_ID_BOTH_DIR_INFO *item = (FILE_ID_BOTH_DIR_INFO *)buffer;
		for(;;) {
			int name_length = (int)(item->FileNameLength / sizeof(wchar_t));
			bool dots = item->FileName[0] == L'.' && (name_length == 1 || (name_length == 2 && item->FileName[1] == L'.'));
			if( !dots ) {
				/* A reparse point's tag is where the extended attributes' size would be. */
				bool link = (item->FileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0
					&& (item->EaSize == IO_REPARSE_TAG_SYMLINK || item->EaSize == IO_REPARSE_TAG_MOUNT_POINT);
				int kind = link ? HX_FS_LINK : (item->FileAttributes & FILE_ATTRIBUTE_DIRECTORY) ? HX_FS_DIRECTORY
					: (item->FileAttributes & FILE_ATTRIBUTE_DEVICE) ? HX_FS_OTHER : HX_FS_FILE;
				emit(context,item->FileName,name_length,kind);
			}
			if( item->NextEntryOffset == 0 ) break;
			item = (FILE_ID_BOTH_DIR_INFO *)((unsigned char *)item + item->NextEntryOffset);
		}
	}
}

bool hx_fs_create_directory( hx_fs_directory *root, const wchar_t *path ) {
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,ERROR_ALREADY_EXISTS) ) return false;
	HANDLE handle;
	bool created = hx_fs_open_at(&place,NULL,FILE_LIST_DIRECTORY,FILE_CREATE,FILE_DIRECTORY_FILE,&handle);
	if( created ) CloseHandle(handle);
	hx_fs_place_release(&place);
	return created && hx_fs_succeed();
}

/* Deletes what `handle` is open on although it is marked read-only, which Windows refuses and POSIX does not (Git writes its
   objects so): the attribute is cleared, then put back, as the file's other hard links share it. `handle` was opened with
   FILE_WRITE_ATTRIBUTES for this, as ReOpenFile can be refused on a handle opened to delete. */
static bool hx_fs_dispose_read_only( HANDLE handle, DWORD attributes ) {
	/* Zero times are left as they are, and so would zero attributes be: NORMAL says there are none. */
	FILE_BASIC_INFO basic;
	memset(&basic,0,sizeof(basic));
	basic.FileAttributes = attributes & ~(DWORD)FILE_ATTRIBUTE_READONLY;
	if( basic.FileAttributes == 0 ) basic.FileAttributes = FILE_ATTRIBUTE_NORMAL;
	if( !SetFileInformationByHandle(handle,FileBasicInfo,&basic,sizeof(basic)) ) return hx_fs_fail(GetLastError());
	bool deleted = hx_fs_dispose(handle);
	basic.FileAttributes = attributes;
	SetFileInformationByHandle(handle,FileBasicInfo,&basic,sizeof(basic));
	return deleted;
}

/* Deletes what the place names: a file or link when `directory` is false, an empty directory when it is true. */
static bool hx_fs_delete( hx_fs_directory *root, const wchar_t *path, bool directory ) {
	hx_fs_place place;
	if( !hx_fs_place_of(root,path,&place,ERROR_ACCESS_DENIED) ) return false;
	HANDLE handle;
	ACCESS_MASK access = DELETE | FILE_READ_ATTRIBUTES;
	/* Permissions can allow the delete and refuse writing attributes, which only a read-only target needs. */
	bool opened = hx_fs_open_at(&place,NULL,access | FILE_WRITE_ATTRIBUTES,FILE_OPEN,FILE_OPEN_REPARSE_POINT,&handle)
		|| (hx_fs_code == ERROR_ACCESS_DENIED
			&& hx_fs_open_at(&place,NULL,access,FILE_OPEN,FILE_OPEN_REPARSE_POINT,&handle));
	hx_fs_place_release(&place);
	if( !opened ) return false;
	FILE_ATTRIBUTE_TAG_INFO tag;
	bool deleted = hx_fs_attributes_of(handle,&tag);
	if( deleted ) {
		bool is_directory = (tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0 && !hx_fs_is_link(&tag);
		if( !directory && is_directory ) deleted = hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
		else if( directory && !(tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) ) deleted = hx_fs_fail(ERROR_DIRECTORY);
		else deleted = hx_fs_dispose(handle)
			|| ((tag.FileAttributes & FILE_ATTRIBUTE_READONLY) && hx_fs_dispose_read_only(handle,tag.FileAttributes));
	}
	CloseHandle(handle);
	return deleted && hx_fs_succeed();
}

bool hx_fs_delete_file( hx_fs_directory *root, const wchar_t *path ) {
	return hx_fs_delete(root,path,false);
}

bool hx_fs_delete_directory( hx_fs_directory *root, const wchar_t *path ) {
	return hx_fs_delete(root,path,true);
}

bool hx_fs_rename( hx_fs_directory *root, const wchar_t *path, const wchar_t *target ) {
	hx_fs_place from, to;
	if( !hx_fs_place_of(root,path,&from,ERROR_ACCESS_DENIED) ) return false;
	if( !hx_fs_place_of(root,target,&to,ERROR_ACCESS_DENIED) ) {
		hx_fs_place_release(&from);
		return false;
	}
	HANDLE handle;
	bool moved = hx_fs_open_at(&from,NULL,DELETE | FILE_READ_ATTRIBUTES,FILE_OPEN,FILE_OPEN_REPARSE_POINT,&handle);
	if( moved ) {
		moved = hx_fs_rename_handle(handle,&to,true);
		CloseHandle(handle);
	}
	hx_fs_place_release(&from);
	hx_fs_place_release(&to);
	return moved && hx_fs_succeed();
}

bool hx_fs_publish( const wchar_t *path, const wchar_t *target ) {
	return hx_fs_rename(NULL,path,target);
}

void hx_fs_start_writeback( const wchar_t *path ) {
	(void)path;
}

bool hx_fs_root_open( hx_fs_directory *out, const wchar_t *path ) {
	out->handle = INVALID_HANDLE_VALUE;
	out->path = NULL;
	if( !hx_fs_nt() ) return false;
	wchar_t *full = hx_fs_full_path(path);
	if( full == NULL ) return false;
	HANDLE handle = CreateFileW(full,FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES | FILE_TRAVERSE | SYNCHRONIZE,
		HX_FS_SHARE_ALL,NULL,OPEN_EXISTING,FILE_FLAG_BACKUP_SEMANTICS,NULL);
	free(full);
	if( handle == INVALID_HANDLE_VALUE ) return hx_fs_fail(GetLastError());
	FILE_ATTRIBUTE_TAG_INFO tag;
	if( !hx_fs_attributes_of(handle,&tag) ) {
		CloseHandle(handle);
		return false;
	}
	if( !(tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY) ) {
		CloseHandle(handle);
		return hx_fs_fail(ERROR_DIRECTORY);
	}
	if( !hx_fs_identity(handle,&out->volume,&out->index_high,&out->index_low) ) {
		DWORD error = GetLastError();
		CloseHandle(handle);
		return hx_fs_fail(error);
	}
	if( !hx_fs_final_path(handle,&out->path) ) {
		CloseHandle(handle);
		return false;
	}
	out->handle = handle;
	return hx_fs_succeed();
}

void hx_fs_root_close( hx_fs_directory *root ) {
	if( root->handle != INVALID_HANDLE_VALUE ) CloseHandle(root->handle);
	free(root->path);
	root->handle = INVALID_HANDLE_VALUE;
	root->path = NULL;
}

#else
/* ------------------------------------------------------------------------------------------------ POSIX */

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
#endif

/* The system's description of the last failure on this thread, in a buffer the caller frees. */
hx_fs_char *hx_fs_message( void ) {
#ifdef _WIN32
	if( hx_fs_code == HX_FS_TEXT_NUL ) return hx_fs_concat(L"the file holds a NUL character, which a String cannot",L"",L"");
	wchar_t *message = NULL;
	DWORD length = FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
		NULL,(DWORD)hx_fs_code,0,(wchar_t *)&message,0,NULL);
	if( length == 0 ) return hx_fs_concat(L"unknown Windows error",L"",L"");
	while( length > 0 && (message[length - 1] == L'\r' || message[length - 1] == L'\n' || message[length - 1] == L'.') )
		length--;
	message[length] = 0;
	wchar_t *result = hx_fs_concat(message,L"",L"");
	LocalFree(message);
	return result;
#else
	if( hx_fs_code == HX_FS_TEXT_NUL ) return strdup("the file holds a NUL character, which a String cannot");
	return strdup(strerror(hx_fs_code));
#endif
}

/* What kind of entry is at `path` (std.fs.EntryKind), or false: `exists` and `isDirectory` without the rest of the
   metadata. */
bool hx_fs_kind_at( hx_fs_directory *root, const hx_fs_char *path, bool follow, int *kind ) {
#ifdef _WIN32
	if( root == NULL ) {
		DWORD attributes = GetFileAttributesW(path);
		if( attributes == INVALID_FILE_ATTRIBUTES ) return hx_fs_fail(GetLastError());
		if( (attributes & FILE_ATTRIBUTE_REPARSE_POINT) == 0 ) {
			*kind = (attributes & FILE_ATTRIBUTE_DIRECTORY) ? HX_FS_DIRECTORY
				: (attributes & FILE_ATTRIBUTE_DEVICE) ? HX_FS_OTHER : HX_FS_FILE;
			return hx_fs_succeed();
		}
	}
#endif
	hx_fs_metadata metadata;
	if( !hx_fs_metadata_of(root,path,follow,&metadata) ) return false;
	*kind = metadata.kind;
	return true;
}

/* `path` as an absolute path, in a buffer the caller frees, or NULL after recording why: with its symbolic links
   resolved on POSIX (realpath), resolved against the working directory on Windows (GetFullPathNameW). */
hx_fs_char *hx_fs_absolute( const hx_fs_char *path ) {
#ifdef _WIN32
	return hx_fs_full_path(path);
#else
	char *resolved = realpath(path,NULL);
	if( resolved == NULL ) hx_fs_fail(errno);
	else hx_fs_succeed();
	return resolved;
#endif
}

/* What `path` names, as one absolute path with every symbolic link on the way resolved, in a buffer the caller frees;
   NULL after recording why, NotFound when nothing is there. Two paths to one entry answer the same. */
hx_fs_char *hx_fs_canonical( const hx_fs_char *path ) {
#ifdef _WIN32
	HANDLE handle = hx_fs_open(NULL,path,FILE_READ_ATTRIBUTES,0);
	if( handle == INVALID_HANDLE_VALUE ) return NULL;
	wchar_t *final = NULL;
	bool found = hx_fs_final_path(handle,&final);
	CloseHandle(handle);
	if( !found ) return NULL;
	/* The final path is in the `\\?\` namespace; the plain spelling is the one everything else takes. */
	if( wcsncmp(final,L"\\\\?\\UNC\\",8) == 0 ) {
		memmove(final + 2,final + 8,(wcslen(final + 8) + 1) * sizeof(wchar_t));
	} else if( wcsncmp(final,L"\\\\?\\",4) == 0 )
		memmove(final,final + 4,(wcslen(final + 4) + 1) * sizeof(wchar_t));
	hx_fs_succeed();
	return final;
#else
	char *resolved = realpath(path,NULL);
	if( resolved == NULL ) hx_fs_fail(errno);
	else hx_fs_succeed();
	return resolved;
#endif
}

/* Haxe's FileStat of `path`, in its order: gid, uid, atime, mtime, ctime, size, dev, ino, nlink, rdev, mode. */
bool hx_fs_stat( const hx_fs_char *path, int values[11] ) {
#ifdef _WIN32
	struct _stat64 info;
	if( _wstat64(path,&info) != 0 ) return hx_fs_fail(GetLastError());
#else
	struct stat info;
	if( stat(path,&info) != 0 ) return hx_fs_fail(errno);
#endif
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

#ifdef _WIN32
/* Opens the file `path` as `mode` says into `stream`, or answers false after recording why. */
bool hx_fs_stream_open( hx_fs_directory *root, const wchar_t *path, int mode, hx_fs_stream *stream ) {
	HANDLE handle;
	if( mode == HX_FS_STREAM_READ || mode == HX_FS_STREAM_READ_WRITE ) {
		handle = hx_fs_open(root,path,GENERIC_READ | (mode == HX_FS_STREAM_READ_WRITE ? GENERIC_WRITE : 0),0);
		if( handle == INVALID_HANDLE_VALUE ) return false;
		FILE_ATTRIBUTE_TAG_INFO tag;
		if( !hx_fs_attributes_of(handle,&tag) ) {
			CloseHandle(handle);
			return false;
		}
		if( tag.FileAttributes & FILE_ATTRIBUTE_DIRECTORY ) {
			CloseHandle(handle);
			return hx_fs_refuse(HX_FS_IS_A_DIRECTORY);
		}
	} else {
		int written = mode == HX_FS_STREAM_APPEND ? HX_FS_APPEND
			: mode == HX_FS_STREAM_CREATE_NEW ? HX_FS_CREATE : HX_FS_REPLACE;
		handle = hx_fs_open_written(root,path,written,0);
		if( handle == INVALID_HANDLE_VALUE ) return false;
	}
	stream->handle = handle;
	return hx_fs_succeed();
}

/* Reads up to `length` bytes into `data`: how many it read, 0 at the end, -1 after recording why. */
int hx_fs_stream_read( hx_fs_stream *stream, unsigned char *data, int length ) {
	DWORD read = 0;
	if( !ReadFile(stream->handle,data,(DWORD)length,&read,NULL) ) {
		DWORD error = GetLastError();
		if( error == ERROR_HANDLE_EOF || error == ERROR_BROKEN_PIPE ) {
			hx_fs_succeed();
			return 0;
		}
		hx_fs_fail(error);
		return -1;
	}
	hx_fs_succeed();
	return (int)read;
}

bool hx_fs_stream_write( hx_fs_stream *stream, const unsigned char *data, int length ) {
	return hx_fs_write_handle(stream->handle,data,length) && hx_fs_succeed();
}

/* Moves to `offset` from the start (0), the current position (1) or the end (2), answering the new position. */
bool hx_fs_stream_seek( hx_fs_stream *stream, int64_t offset, int origin, int64_t *position ) {
	LARGE_INTEGER distance, moved;
	distance.QuadPart = offset;
	DWORD method = origin == 0 ? FILE_BEGIN : origin == 1 ? FILE_CURRENT : FILE_END;
	if( !SetFilePointerEx(stream->handle,distance,&moved,method) ) return hx_fs_fail(GetLastError());
	*position = moved.QuadPart;
	return hx_fs_succeed();
}

bool hx_fs_stream_size( hx_fs_stream *stream, int64_t *size ) {
	LARGE_INTEGER value;
	if( !GetFileSizeEx(stream->handle,&value) ) return hx_fs_fail(GetLastError());
	*size = value.QuadPart;
	return hx_fs_succeed();
}

bool hx_fs_stream_set_length( hx_fs_stream *stream, int64_t length ) {
	FILE_END_OF_FILE_INFO end;
	end.EndOfFile.QuadPart = length;
	if( !SetFileInformationByHandle(stream->handle,FileEndOfFileInfo,&end,sizeof(end)) )
		return hx_fs_fail(GetLastError());
	return hx_fs_succeed();
}

bool hx_fs_stream_sync( hx_fs_stream *stream ) {
	if( !FlushFileBuffers(stream->handle) ) return hx_fs_fail(GetLastError());
	return hx_fs_succeed();
}

bool hx_fs_stream_close( hx_fs_stream *stream ) {
	HANDLE handle = stream->handle;
	stream->handle = INVALID_HANDLE_VALUE;
	if( handle != INVALID_HANDLE_VALUE && !CloseHandle(handle) ) return hx_fs_fail(GetLastError());
	return hx_fs_succeed();
}

#else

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
#endif
